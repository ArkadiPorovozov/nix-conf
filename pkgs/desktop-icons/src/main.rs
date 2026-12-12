// Рабочий стол в стиле Win98 для niri.
//
// Это отдельная layer-shell поверхность на слое bottom: она лежит выше обоев
// Noctalia (те рисуются на слое background), но ниже обычных окон, не
// появляется в таскбаре и не отнимает место у тайлов.
// Иконки — файлы из ~/Desktop, позиции свободные (без сетки), хранятся в
// ~/.local/state/desktop-icons/positions.json.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::rc::Rc;
use std::time::Duration;

use gtk::gdk;
use gtk::gio;
use gtk::gio::prelude::*;
use gtk::glib;
use gtk::glib::types::StaticType;
use gtk::pango;
use gtk::prelude::*;
use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};

const ICON_SIZE: i32 = 64;
const TILE_W: i32 = 96;
const TILE_H: i32 = 100;
// Дока слева больше нет — иконки начинаются от левого края.
const MARGIN_X: f64 = 24.0;
const MARGIN_Y: f64 = 24.0;

const CSS: &str = r#"
window.desktop-root,
window.desktop-root.background,
window.desktop-root.csd,
window.desktop-root.ssd,
window.desktop-root > contents,
window.desktop-root > contents > *,
.desktop-canvas {
  background: none;
  background-color: transparent;
  background-image: none;
  border: none;
  box-shadow: none;
}
.desktop-canvas {
  background-color: transparent;
}
.desktop-icon {
  padding: 4px;
  border-radius: 0;
}
.desktop-icon:hover {
  background-color: rgba(255, 255, 255, 0.07);
}
.desktop-icon.selected {
  background-color: #333333;
}
.desktop-icon label {
  color: #ffffff;
  font-family: "Monocraft", monospace;
  font-size: 11px;
  text-shadow: 1px 1px 0 #000000;
}
"#;

#[derive(Clone, Copy, Default, serde::Serialize, serde::Deserialize)]
struct Pos {
    x: f64,
    y: f64,
}

#[derive(Default, serde::Serialize, serde::Deserialize)]
struct StateFile {
    #[serde(default)]
    positions: BTreeMap<String, Pos>,
}

#[derive(Clone)]
struct Item {
    name: String,
    is_dir: bool,
}

struct Clipboard {
    paths: Vec<PathBuf>,
    cut: bool,
}

/// Отменяемая операция на рабочем столе.
#[derive(Clone)]
enum Edit {
    Move(Vec<(String, Pos, Pos)>),
    Rename { old: String, new: String },
    NewFolder { name: String, pos: Pos },
}

#[derive(Default)]
struct History {
    undo: Vec<Edit>,
    redo: Vec<Edit>,
}

struct App {
    window: gtk::Window,
    fixed: gtk::Fixed,
    backdrop: gtk::DrawingArea,
    desktop: PathBuf,
    state_path: PathBuf,
    positions: RefCell<BTreeMap<String, Pos>>,
    selected: RefCell<HashSet<String>>,
    clipboard: RefCell<Option<Clipboard>>,
    tiles: RefCell<Vec<(String, gtk::Box)>>,
    // Позиция иконки, с которой начали drag: нужна для внутреннего drop,
    // чтобы сохранить взаимное расположение выделенных иконок.
    drag_anchor: RefCell<Option<(String, Pos)>>,
    drag_active: Cell<bool>,
    history: RefCell<History>,
    last_sig: RefCell<String>,
    sel_rect: Rc<RefCell<Option<(f64, f64, f64, f64)>>>,
    last_bg: Cell<(f64, f64)>,
    screen: (i32, i32),
}

impl App {
    fn reload(self: &Rc<Self>, force: bool) {
        if self.drag_active.get() && !force {
            return;
        }

        let items = read_items(&self.desktop);
        let sig = signature(&items);
        if !force && *self.last_sig.borrow() == sig {
            return;
        }
        *self.last_sig.borrow_mut() = sig;

        let existing: HashSet<String> = items.iter().map(|i| i.name.clone()).collect();
        self.positions
            .borrow_mut()
            .retain(|k, _| existing.contains(k));

        for (_, old) in std::mem::take(&mut *self.tiles.borrow_mut()) {
            old.unparent();
        }

        let height = if self.fixed.height() > TILE_H {
            self.fixed.height()
        } else {
            self.screen.1
        };
        let width = if self.fixed.width() > TILE_W {
            self.fixed.width()
        } else {
            self.screen.0
        };
        self.backdrop.set_size_request(width, height);
        let mut tiles = Vec::new();

        for (idx, item) in items.iter().enumerate() {
            let pos = self.position_for(&item.name, idx, width, height);
            let tile = self.build_tile(item);
            self.fixed.put(&tile, pos.x, pos.y);
            tiles.push((item.name.clone(), tile));
        }

        *self.tiles.borrow_mut() = tiles;
        self.update_selection_classes();
        self.save_state();
    }

    fn position_for(&self, name: &str, idx: usize, width: i32, height: i32) -> Pos {
        let existing = self.positions.borrow().get(name).copied();
        let p = match existing {
            Some(p) => Pos {
                x: p.x.clamp(0.0, (width - TILE_W).max(0) as f64),
                y: p.y.clamp(0.0, (height - TILE_H).max(0) as f64),
            },
            None => default_pos(idx, height),
        };
        self.positions.borrow_mut().insert(name.to_string(), p);
        p
    }

    fn tile_widget(&self, name: &str) -> Option<gtk::Box> {
        self.tiles
            .borrow()
            .iter()
            .find(|(n, _)| n == name)
            .map(|(_, w)| w.clone())
    }

    fn tile_pos(&self, name: &str) -> Option<(f64, f64)> {
        self.positions.borrow().get(name).map(|p| (p.x, p.y))
    }

    fn focus(&self) {
        self.window.grab_focus();
    }

    fn select(&self, name: Option<&str>, additive: bool) {
        {
            let mut sel = self.selected.borrow_mut();
            if !additive {
                sel.clear();
            }
            if let Some(n) = name {
                if additive && sel.contains(n) {
                    sel.remove(n);
                } else {
                    sel.insert(n.to_string());
                }
            }
        }
        self.update_selection_classes();
    }

    fn update_selection_classes(&self) {
        let selected = self.selected.borrow();
        for (name, tile) in self.tiles.borrow().iter() {
            if selected.contains(name) {
                tile.add_css_class("selected");
            } else {
                tile.remove_css_class("selected");
            }
        }
    }

    fn build_tile(self: &Rc<Self>, item: &Item) -> gtk::Box {
        let tile = gtk::Box::new(gtk::Orientation::Vertical, 2);
        tile.add_css_class("desktop-icon");
        tile.set_size_request(TILE_W, -1);
        tile.set_halign(gtk::Align::Center);
        tile.set_valign(gtk::Align::Start);
        tile.set_tooltip_text(Some(&item.name));

        let image = make_icon(&item.path(&self.desktop));
        tile.append(&image);

        let label = gtk::Label::new(Some(&item.name));
        label.set_wrap(true);
        label.set_wrap_mode(pango::WrapMode::WordChar);
        label.set_lines(2);
        label.set_ellipsize(pango::EllipsizeMode::End);
        label.set_justify(gtk::Justification::Center);
        label.set_max_width_chars(14);
        tile.append(&label);

        // Выбор / открытие.
        let click = gtk::GestureClick::new();
        click.set_button(1);
        {
            let this = self.clone();
            let name = item.name.clone();
            click.connect_pressed(move |gesture, n_press, _x, _y| {
                let additive = gesture
                    .current_event_state()
                    .contains(gdk::ModifierType::CONTROL_MASK);
                this.focus();
                if n_press == 2 {
                    this.select(Some(&name), false);
                    this.open(&name);
                } else {
                    this.select(Some(&name), additive);
                }
            });
        }
        tile.add_controller(click);

        // Правый клик — меню файла.
        let ctx = gtk::GestureClick::new();
        ctx.set_button(3);
        {
            let this = self.clone();
            let name = item.name.clone();
            ctx.connect_pressed(move |_gesture, _n, _x, _y| {
                this.select(Some(&name), false);
                let (x, y) = this.tile_pos(&name).unwrap_or((MARGIN_X, MARGIN_Y));
                this.show_menu(Some(&name), x, y);
            });
        }
        tile.add_controller(ctx);

        // Перетаскивание: и перестановка по столу, и вынос в PCManFM/другие окна.
        // Источник отдаёт text/uri-list; внутренний drop двигает иконки,
        // внешний — обычный DnD файла.
        let drag = gtk::DragSource::new();
        drag.set_actions(gdk::DragAction::COPY | gdk::DragAction::MOVE);
        {
            let this = self.clone();
            let name = item.name.clone();
            drag.connect_prepare(move |_source, _x, _y| {
                let is_selected = this.selected.borrow().contains(&name);
                if !is_selected {
                    this.select(Some(&name), false);
                }
                *this.drag_anchor.borrow_mut() = this
                    .positions
                    .borrow()
                    .get(&name)
                    .copied()
                    .map(|pos| (name.clone(), pos));
                this.uri_provider()
            });
        }
        {
            let this = self.clone();
            drag.connect_drag_begin(move |_, _| {
                this.drag_active.set(true);
            });
        }
        {
            let this = self.clone();
            drag.connect_drag_end(move |_, _drag, _cancelled| {
                this.drag_active.set(false);
                this.drag_anchor.borrow_mut().take();
                this.reload(true);
            });
        }
        tile.add_controller(drag);

        tile
    }

    fn show_menu(self: &Rc<Self>, name: Option<&str>, x: f64, y: f64) {
        let pop = gtk::Popover::new();
        pop.set_parent(&self.fixed);
        pop.set_has_arrow(false);
        pop.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));

        let bx = gtk::Box::new(gtk::Orientation::Vertical, 0);
        bx.add_css_class("win98-menu");
        pop.set_child(Some(&bx));

        let add = |label: &str, cb: Rc<dyn Fn()>| {
            let button = gtk::Button::with_label(label);
            button.add_css_class("flat");
            button.set_halign(gtk::Align::Fill);
            let p = pop.clone();
            button.connect_clicked(move |_| {
                p.popdown();
                cb();
            });
            bx.append(&button);
        };

        if let Some(n) = name {
            let n = n.to_string();

            let this = self.clone();
            let n1 = n.clone();
            add("Открыть", Rc::new(move || this.open(&n1)));

            let this = self.clone();
            let n2 = n.clone();
            add(
                "Открыть в PCManFM",
                Rc::new(move || this.open_in_file_manager(&n2)),
            );

            let this = self.clone();
            let n3 = n.clone();
            add("Переименовать", Rc::new(move || this.rename_dialog(&n3)));

            let this = self.clone();
            let n4 = n.clone();
            add(
                "Копировать",
                Rc::new(move || {
                    this.select(Some(&n4), false);
                    this.copy_selection(false);
                }),
            );

            let this = self.clone();
            let n5 = n.clone();
            add(
                "Вырезать",
                Rc::new(move || {
                    this.select(Some(&n5), false);
                    this.copy_selection(true);
                }),
            );

            let this = self.clone();
            let n6 = n.clone();
            add("Свойства", Rc::new(move || this.properties(&n6)));

            let this = self.clone();
            add("Удалить", Rc::new(move || this.delete_selected(false)));

            let this = self.clone();
            add(
                "Удалить безвозвратно",
                Rc::new(move || this.delete_selected(true)),
            );
        } else {
            let this = self.clone();
            add("Отменить", Rc::new(move || this.undo()));

            let this = self.clone();
            add("Повторить", Rc::new(move || this.redo()));

            let this = self.clone();
            add("Новая папка", Rc::new(move || this.new_folder()));

            let this = self.clone();
            add("Вставить", Rc::new(move || this.paste()));

            let this = self.clone();
            add("Упорядочить иконки", Rc::new(move || this.arrange()));

            let this = self.clone();
            add("Обновить", Rc::new(move || this.reload(true)));
        }

        pop.connect_closed(|p| p.unparent());
        pop.popup();
    }

    fn open(&self, name: &str) {
        let path = self.desktop.join(name);
        if path.is_dir() {
            let _ = Command::new("pcmanfm").arg(&path).spawn();
            return;
        }

        if path.extension().and_then(|e| e.to_str()) == Some("desktop") {
            if let Some(exec) = desktop_entry_value(&path, "Exec") {
                let command = strip_field_codes(&exec);
                if let Err(err) = Command::new("sh").arg("-c").arg(&command).spawn() {
                    self.message("Не удалось запустить", &err.to_string());
                }
                return;
            }
        }

        let uri = gio::File::for_path(&path).uri().to_string();
        if let Err(err) = gio::AppInfo::launch_default_for_uri(&uri, None::<&gio::AppLaunchContext>)
        {
            if Command::new("xdg-open").arg(&path).spawn().is_err() {
                self.message("Не удалось открыть", &err.to_string());
            }
        }
    }

    fn open_in_file_manager(&self, name: &str) {
        let path = self.desktop.join(name);
        let target = if path.is_dir() {
            path
        } else {
            path.parent()
                .map(Path::to_path_buf)
                .unwrap_or(self.desktop.clone())
        };
        let _ = Command::new("pcmanfm").arg(target).spawn();
    }

    fn message(&self, title: &str, text: &str) {
        let dialog = gtk::AlertDialog::builder()
            .message(title)
            .detail(text)
            .build();
        dialog.show(Some(&self.window));
    }

    fn rename_dialog(self: &Rc<Self>, name: &str) {
        let win = gtk::Window::builder()
            .title("Переименовать")
            .modal(true)
            .transient_for(&self.window)
            .resizable(false)
            .default_width(360)
            .build();

        let root = gtk::Box::new(gtk::Orientation::Vertical, 8);
        root.set_margin_top(12);
        root.set_margin_bottom(12);
        root.set_margin_start(12);
        root.set_margin_end(12);
        win.set_child(Some(&root));

        let entry = gtk::Entry::new();
        entry.set_text(name);
        entry.select_region(0, -1);
        root.append(&entry);

        let buttons = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        buttons.set_halign(gtk::Align::End);
        root.append(&buttons);

        let cancel = gtk::Button::with_label("Отмена");
        let ok = gtk::Button::with_label("ОК");
        buttons.append(&cancel);
        buttons.append(&ok);

        let this = self.clone();
        let old = name.to_string();
        let win2 = win.clone();
        let entry2 = entry.clone();
        let do_rename: Rc<dyn Fn()> = Rc::new(move || {
            let new_name = entry2.text().to_string();
            if new_name.is_empty() || new_name == old || new_name.contains('/') {
                return;
            }
            let src = this.desktop.join(&old);
            let dst = this.desktop.join(&new_name);
            if dst.exists() {
                this.message("Переименовать", "Файл с таким именем уже есть");
                return;
            }
            if let Err(err) = fs::rename(&src, &dst) {
                this.message("Не удалось переименовать", &err.to_string());
                return;
            }
            if let Some(p) = this.positions.borrow_mut().remove(&old) {
                this.positions.borrow_mut().insert(new_name.clone(), p);
            }
            {
                let mut sel = this.selected.borrow_mut();
                if sel.remove(&old) {
                    sel.insert(new_name.clone());
                }
            }
            this.push_edit(Edit::Rename {
                old: old.clone(),
                new: new_name.clone(),
            });
            this.save_state();
            win2.close();
            this.reload(true);
        });

        {
            let f = do_rename.clone();
            entry.connect_activate(move |_| f());
        }
        {
            let f = do_rename.clone();
            ok.connect_clicked(move |_| f());
        }
        {
            let w = win.clone();
            cancel.connect_clicked(move |_| w.close());
        }

        win.present();
        entry.grab_focus();
    }

    fn properties(&self, name: &str) {
        let path = self.desktop.join(name);
        let meta = fs::metadata(&path).ok();
        let kind = if path.is_dir() {
            "Папка"
        } else {
            "Файл"
        };
        let size = meta
            .as_ref()
            .map(|m| {
                if m.is_dir() {
                    String::new()
                } else {
                    human_size(m.len())
                }
            })
            .unwrap_or_default();
        let modified = meta
            .as_ref()
            .and_then(|m| m.modified().ok())
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .and_then(|d| glib::DateTime::from_unix_local(d.as_secs() as i64).ok())
            .and_then(|dt| dt.format("%d.%m.%Y %H:%M").ok())
            .map(|s| s.to_string())
            .unwrap_or_default();

        let text = format!(
            "{}\nТип: {}\nРазмер: {}\nИзменён: {}",
            name,
            kind,
            if size.is_empty() { "—" } else { &size },
            if modified.is_empty() {
                "—"
            } else {
                &modified
            }
        );

        let dialog = gtk::AlertDialog::builder()
            .message("Свойства")
            .detail(text)
            .build();
        dialog.show(Some(&self.window));
    }

    fn delete_selected(self: &Rc<Self>, permanent: bool) {
        let names: Vec<String> = self.selected.borrow().iter().cloned().collect();
        if names.is_empty() {
            return;
        }

        if permanent {
            let detail = if names.len() == 1 {
                names[0].clone()
            } else {
                format!("{} объектов", names.len())
            };
            let dialog = gtk::AlertDialog::builder()
                .message("Удалить безвозвратно?")
                .detail(detail)
                .buttons(["Отмена", "Удалить"])
                .cancel_button(0)
                .default_button(0)
                .build();
            let this = self.clone();
            let names2 = names.clone();
            dialog.choose(Some(&self.window), None::<&gio::Cancellable>, move |res| {
                if let Ok(1) = res {
                    for name in &names2 {
                        let path = this.desktop.join(name);
                        let _ = remove_path(&path);
                    }
                    this.selected.borrow_mut().clear();
                    this.history.borrow_mut().undo.clear();
                    this.history.borrow_mut().redo.clear();
                    this.reload(true);
                }
            });
            return;
        }

        let mut failed = Vec::new();
        for name in &names {
            let path = self.desktop.join(name);
            if let Err(err) = gio::File::for_path(&path).trash(None::<&gio::Cancellable>) {
                failed.push(format!("{}: {}", name, err));
            }
        }
        if !failed.is_empty() {
            self.message("Не удалось удалить", &failed.join("\n"));
        }
        self.selected.borrow_mut().clear();
        self.history.borrow_mut().undo.clear();
        self.history.borrow_mut().redo.clear();
        self.reload(true);
    }

    /// text/uri-list для DragSource: выделенные файлы рабочего стола.
    fn uri_provider(&self) -> Option<gdk::ContentProvider> {
        let names: Vec<String> = self.selected.borrow().iter().cloned().collect();
        if names.is_empty() {
            return None;
        }
        let uris = names
            .iter()
            .map(|n| gio::File::for_path(self.desktop.join(n)).uri().to_string())
            .collect::<Vec<_>>()
            .join("\r\n");
        Some(gdk::ContentProvider::for_bytes(
            "text/uri-list",
            &glib::Bytes::from_owned(uris.into_bytes()),
        ))
    }

    fn set_tile_pos(&self, name: &str, pos: Pos) {
        self.positions.borrow_mut().insert(name.to_string(), pos);
        if let Some(w) = self.tile_widget(name) {
            self.fixed.move_(&w, pos.x, pos.y);
        }
    }

    fn push_edit(&self, edit: Edit) {
        let mut history = self.history.borrow_mut();
        history.undo.push(edit);
        history.redo.clear();
    }

    fn apply_edit(&self, edit: &Edit, forward: bool) -> bool {
        match edit {
            Edit::Move(items) => {
                for (name, old, new) in items {
                    self.set_tile_pos(name, if forward { *new } else { *old });
                }
                true
            }
            Edit::Rename { old, new } => {
                let (src_name, dst_name) = if forward { (old, new) } else { (new, old) };
                let src = self.desktop.join(src_name);
                let dst = self.desktop.join(dst_name);
                if !src.exists() {
                    self.message("Отмена", &format!("Файл не найден: {}", src_name));
                    return false;
                }
                if dst.exists() {
                    self.message("Отмена", &format!("Уже существует: {}", dst_name));
                    return false;
                }
                if let Err(err) = fs::rename(&src, &dst) {
                    self.message("Ошибка переименования", &err.to_string());
                    return false;
                }
                if let Some(pos) = self.positions.borrow_mut().remove(src_name) {
                    self.positions.borrow_mut().insert(dst_name.clone(), pos);
                }
                {
                    let mut sel = self.selected.borrow_mut();
                    if sel.remove(src_name) {
                        sel.insert(dst_name.clone());
                    }
                }
                true
            }
            Edit::NewFolder { name, pos } => {
                if forward {
                    if let Err(err) = fs::create_dir(self.desktop.join(name)) {
                        self.message("Ошибка создания папки", &err.to_string());
                        return false;
                    }
                    self.positions.borrow_mut().insert(name.clone(), *pos);
                } else {
                    let path = self.desktop.join(name);
                    // remove_dir (не all): непустую папку отменять не будем.
                    if let Err(err) = fs::remove_dir(&path) {
                        self.message("Отмена", &err.to_string());
                        return false;
                    }
                    self.positions.borrow_mut().remove(name);
                }
                true
            }
        }
    }

    fn undo(self: &Rc<Self>) {
        let edit = self.history.borrow_mut().undo.pop();
        let Some(edit) = edit else {
            return;
        };
        if self.apply_edit(&edit, false) {
            self.history.borrow_mut().redo.push(edit);
            self.save_state();
            self.reload(true);
        } else {
            self.history.borrow_mut().undo.push(edit);
        }
    }

    fn redo(self: &Rc<Self>) {
        let edit = self.history.borrow_mut().redo.pop();
        let Some(edit) = edit else {
            return;
        };
        if self.apply_edit(&edit, true) {
            self.history.borrow_mut().undo.push(edit);
            self.save_state();
            self.reload(true);
        } else {
            self.history.borrow_mut().redo.push(edit);
        }
    }

    fn copy_selection(&self, cut: bool) {
        let names: Vec<String> = self.selected.borrow().iter().cloned().collect();
        if names.is_empty() {
            return;
        }

        let paths: Vec<PathBuf> = names.iter().map(|n| self.desktop.join(n)).collect();
        let uris = paths
            .iter()
            .map(|p| gio::File::for_path(p).uri().to_string())
            .collect::<Vec<_>>()
            .join("\r\n");

        if let Some(display) = gdk::Display::default() {
            let provider = gdk::ContentProvider::for_bytes(
                "text/uri-list",
                &glib::Bytes::from_owned(uris.as_bytes().to_vec()),
            );
            let _ = display.clipboard().set_content(Some(&provider));
        }

        *self.clipboard.borrow_mut() = Some(Clipboard { paths, cut });
    }

    fn paste(self: &Rc<Self>) {
        let clip = {
            let guard = self.clipboard.borrow();
            guard.as_ref().map(|clip| Clipboard {
                paths: clip.paths.clone(),
                cut: clip.cut,
            })
        };
        if let Some(clip) = clip {
            self.paste_paths(clip.paths, clip.cut);
            return;
        }

        // Ничего не копировали на самом рабочем столе — пробуем системный
        // буфер (PCManFM и другие файловые менеджеры кладут туда
        // text/uri-list, который читается как обычный текст).
        if let Some(display) = gdk::Display::default() {
            let this = self.clone();
            display
                .clipboard()
                .read_text_async(None::<&gio::Cancellable>, move |res| {
                    let Ok(Some(text)) = res else {
                        return;
                    };
                    let mut paths: Vec<PathBuf> = Vec::new();
                    for line in text.lines() {
                        let line = line.trim();
                        if line.is_empty() || line.starts_with('#') {
                            continue;
                        }
                        if let Some(path) = gio::File::for_uri(line).path() {
                            paths.push(path);
                        }
                    }
                    if !paths.is_empty() {
                        this.paste_paths(paths, false);
                    }
                });
        }
    }

    fn paste_paths(self: &Rc<Self>, paths: Vec<PathBuf>, cut: bool) {
        let mut failed = Vec::new();
        for src in &paths {
            let Some(name) = src.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let dest = unique_path(&self.desktop, name);
            let result = if cut {
                fs::rename(src, &dest)
                    .or_else(|_| copy_recursive(src, &dest).and_then(|_| remove_path(src)))
            } else {
                copy_recursive(src, &dest)
            };
            if let Err(err) = result {
                failed.push(format!("{}: {}", name, err));
            }
        }

        if cut {
            *self.clipboard.borrow_mut() = None;
        }
        if !failed.is_empty() {
            self.message("Не удалось вставить", &failed.join("\n"));
        }
        self.reload(true);
    }

    fn new_folder(self: &Rc<Self>) {
        let base = "Новая папка";
        let mut name = base.to_string();
        let mut n = 2;
        while self.desktop.join(&name).exists() {
            name = format!("{} ({})", base, n);
            n += 1;
        }
        if let Err(err) = fs::create_dir(self.desktop.join(&name)) {
            self.message("Не удалось создать папку", &err.to_string());
            return;
        }
        let (x, y) = self.last_bg.get();
        let pos = Pos {
            x: x.max(0.0),
            y: y.max(0.0),
        };
        self.positions.borrow_mut().insert(name.clone(), pos);
        self.push_edit(Edit::NewFolder {
            name: name.clone(),
            pos,
        });
        self.select(Some(&name), false);
        self.reload(true);
    }

    fn arrange(self: &Rc<Self>) {
        self.positions.borrow_mut().clear();
        self.selected.borrow_mut().clear();
        self.history.borrow_mut().undo.clear();
        self.history.borrow_mut().redo.clear();
        self.reload(true);
    }

    fn save_state(&self) {
        let state = StateFile {
            positions: self.positions.borrow().clone(),
        };
        if let Some(dir) = self.state_path.parent() {
            let _ = fs::create_dir_all(dir);
        }
        if let Ok(text) = serde_json::to_string_pretty(&state) {
            let _ = fs::write(&self.state_path, text);
        }
    }
}

fn default_pos(idx: usize, height: i32) -> Pos {
    let rows = (((height as f64) - MARGIN_Y * 2.0) / TILE_H as f64)
        .floor()
        .max(1.0) as usize;
    let col = idx / rows;
    let row = idx % rows;
    Pos {
        x: MARGIN_X + col as f64 * TILE_W as f64,
        y: MARGIN_Y + row as f64 * TILE_H as f64,
    }
}

impl Item {
    fn path(&self, dir: &Path) -> PathBuf {
        dir.join(&self.name)
    }
}

fn read_items(dir: &Path) -> Vec<Item> {
    let mut out = Vec::new();
    if let Ok(read) = fs::read_dir(dir) {
        for entry in read.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('.') {
                continue;
            }
            let is_dir = fs::metadata(entry.path())
                .map(|m| m.is_dir())
                .unwrap_or(false);
            out.push(Item { name, is_dir });
        }
    }
    out.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    out
}

fn signature(items: &[Item]) -> String {
    items
        .iter()
        .map(|i| format!("{}:{}", i.name, i.is_dir))
        .collect::<Vec<_>>()
        .join("\n")
}

fn make_icon(path: &Path) -> gtk::Image {
    let Some(display) = gdk::Display::default() else {
        return gtk::Image::from_icon_name("text-x-generic");
    };
    let theme = gtk::IconTheme::for_display(&display);

    if path.extension().and_then(|e| e.to_str()) == Some("desktop") {
        if let Some(name) = desktop_entry_value(path, "Icon") {
            let name = name.trim();
            if !name.is_empty() {
                let paintable = theme.lookup_icon(
                    name,
                    &[] as &[&str],
                    ICON_SIZE,
                    1,
                    gtk::TextDirection::None,
                    gtk::IconLookupFlags::empty(),
                );
                let image = gtk::Image::from_paintable(Some(&paintable));
                image.set_pixel_size(ICON_SIZE);
                image.set_size_request(ICON_SIZE, ICON_SIZE);
                return image;
            }
        }
    }

    let (content_type, _) = gio::content_type_guess(Some(path), None::<&[u8]>);
    let icon = gio::content_type_get_icon(&content_type);
    let paintable = theme.lookup_by_gicon(
        &icon,
        ICON_SIZE,
        1,
        gtk::TextDirection::None,
        gtk::IconLookupFlags::empty(),
    );
    let image = gtk::Image::from_paintable(Some(&paintable));
    image.set_pixel_size(ICON_SIZE);
    image.set_size_request(ICON_SIZE, ICON_SIZE);
    image
}

/// Читает значение ключа из секции [Desktop Entry] .desktop-файла.
fn desktop_entry_value(path: &Path, key: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let mut in_entry = false;
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            in_entry = line == "[Desktop Entry]";
            continue;
        }
        if !in_entry {
            continue;
        }
        if let Some(rest) = line.strip_prefix(key) {
            if let Some(value) = rest.strip_prefix('=') {
                return Some(value.to_string());
            }
        }
    }
    None
}

/// Убирает %f/%U и прочие field codes из Exec=.
fn strip_field_codes(exec: &str) -> String {
    let mut out = String::new();
    let mut chars = exec.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '%' {
            if let Some(next) = chars.peek() {
                if matches!(
                    next,
                    'f' | 'F' | 'u' | 'U' | 'd' | 'D' | 'n' | 'N' | 'i' | 'c' | 'k' | 'v' | 'm'
                ) {
                    chars.next();
                    continue;
                }
            }
        }
        out.push(ch);
    }
    out.trim().to_string()
}

fn unique_path(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let path = Path::new(name);
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or(name);
    let ext = path.extension().and_then(|s| s.to_str());
    let mut n = 2;
    loop {
        let new_name = match ext {
            Some(ext) => format!("{} ({}).{}", stem, n, ext),
            None => format!("{} ({})", stem, n),
        };
        let candidate = dir.join(&new_name);
        if !candidate.exists() {
            return candidate;
        }
        n += 1;
    }
}

fn copy_recursive(src: &Path, dst: &Path) -> std::io::Result<()> {
    if src.is_dir() {
        fs::create_dir_all(dst)?;
        for entry in fs::read_dir(src)? {
            let entry = entry?;
            copy_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        fs::copy(src, dst).map(|_| ())
    }
}

fn remove_path(path: &Path) -> std::io::Result<()> {
    if path.is_dir() {
        fs::remove_dir_all(path)
    } else {
        fs::remove_file(path)
    }
}

fn human_size(bytes: u64) -> String {
    const UNITS: [&str; 4] = ["Б", "КБ", "МБ", "ГБ"];
    let mut size = bytes as f64;
    let mut unit = 0;
    while size >= 1024.0 && unit < UNITS.len() - 1 {
        size /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{} {}", bytes, UNITS[unit])
    } else {
        format!("{:.1} {}", size, UNITS[unit])
    }
}

fn desktop_dir() -> PathBuf {
    if let Some(dir) = glib::user_special_dir(glib::UserDirectory::Desktop) {
        return dir;
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    home.join("Desktop")
}

fn load_state(path: &Path) -> StateFile {
    fs::read_to_string(path)
        .ok()
        .and_then(|text| serde_json::from_str(&text).ok())
        .unwrap_or_default()
}

/// ~/.local/state/desktop-icons/positions.json (с учётом XDG_STATE_HOME).
fn state_file() -> PathBuf {
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/state")))
        .unwrap_or_else(|| PathBuf::from(".local/state"));
    base.join("desktop-icons").join("positions.json")
}

fn build_ui(app: &gtk::Application) {
    if let Some(existing) = app.active_window() {
        existing.present();
        return;
    }

    let display = gdk::Display::default().expect("no display");
    let provider = gtk::CssProvider::new();
    provider.load_from_data(CSS);
    gtk::style_context_add_provider_for_display(
        &display,
        &provider,
        gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
    );

    let window = gtk::Window::builder()
        .application(app)
        .title("Desktop")
        .decorated(false)
        .build();
    window.add_css_class("desktop-root");
    window.set_can_focus(true);

    window.init_layer_shell();
    window.set_namespace(Some("desktop-icons"));
    window.set_layer(Layer::Bottom);
    for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
        window.set_anchor(edge, true);
    }
    window.set_exclusive_zone(0);
    window.set_keyboard_mode(KeyboardMode::OnDemand);

    let mut screen = (1920, 1080);
    if let Some(monitor) = display
        .monitors()
        .item(0)
        .and_then(|monitor| monitor.downcast::<gdk::Monitor>().ok())
    {
        let geometry = monitor.geometry();
        if geometry.width() > 0 && geometry.height() > 0 {
            screen = (geometry.width(), geometry.height());
        }
        window.set_monitor(Some(&monitor));
    }

    let backdrop = gtk::DrawingArea::new();
    backdrop.add_css_class("desktop-canvas");
    backdrop.set_size_request(screen.0, screen.1);

    let fixed = gtk::Fixed::new();
    fixed.set_hexpand(true);
    fixed.set_vexpand(true);
    fixed.put(&backdrop, 0.0, 0.0);
    window.set_child(Some(&fixed));

    let desktop = desktop_dir();
    let _ = fs::create_dir_all(&desktop);
    let state_path = state_file();
    let state = load_state(&state_path);

    let app_state = Rc::new(App {
        window: window.clone(),
        fixed: fixed.clone(),
        backdrop: backdrop.clone(),
        desktop,
        state_path,
        positions: RefCell::new(state.positions),
        selected: RefCell::new(HashSet::new()),
        clipboard: RefCell::new(None),
        tiles: RefCell::new(Vec::new()),
        drag_anchor: RefCell::new(None),
        drag_active: Cell::new(false),
        history: RefCell::new(History::default()),
        last_sig: RefCell::new(String::new()),
        sel_rect: Rc::new(RefCell::new(None)),
        last_bg: Cell::new((MARGIN_X, MARGIN_Y)),
        screen,
    });

    // Лассо / рамка выделения.
    {
        let this = app_state.clone();
        let rect = app_state.sel_rect.clone();
        backdrop.set_draw_func(move |_area, cr, _w, _h| {
            let Some((x0, y0, x1, y1)) = *rect.borrow() else {
                return;
            };
            let x = x0.min(x1);
            let y = y0.min(y1);
            let w = (x1 - x0).abs();
            let h = (y1 - y0).abs();
            cr.set_source_rgba(1.0, 1.0, 1.0, 0.12);
            cr.rectangle(x, y, w, h);
            let _ = cr.fill();
            cr.set_source_rgba(0.85, 0.85, 0.85, 0.8);
            cr.set_line_width(1.0);
            cr.rectangle(x + 0.5, y + 0.5, w, h);
            let _ = cr.stroke();
            let _ = &this;
        });
    }

    // Клик по пустому месту.
    {
        let this = app_state.clone();
        let click = gtk::GestureClick::new();
        click.set_button(1);
        click.connect_pressed(move |gesture, _n, x, y| {
            this.focus();
            let ctrl = gesture
                .current_event_state()
                .contains(gdk::ModifierType::CONTROL_MASK);
            this.last_bg.set((x, y));
            if !ctrl {
                this.select(None, false);
            }
        });
        backdrop.add_controller(click);
    }

    // Правый клик по пустому месту.
    {
        let this = app_state.clone();
        let click = gtk::GestureClick::new();
        click.set_button(3);
        click.connect_pressed(move |_gesture, _n, x, y| {
            this.focus();
            this.last_bg.set((x, y));
            this.select(None, false);
            this.show_menu(None, x, y);
        });
        backdrop.add_controller(click);
    }

    // Лассо.
    {
        let this = app_state.clone();
        let drag = gtk::GestureDrag::new();
        drag.set_button(1);
        {
            let this = this.clone();
            drag.connect_drag_begin(move |_, x, y| {
                this.sel_rect.replace(Some((x, y, x, y)));
                this.backdrop.queue_draw();
            });
        }
        {
            let this = this.clone();
            drag.connect_drag_update(move |_, dx, dy| {
                let start = *this.sel_rect.borrow();
                if let Some((x0, y0, _, _)) = start {
                    this.sel_rect.replace(Some((x0, y0, x0 + dx, y0 + dy)));
                    this.backdrop.queue_draw();
                }
            });
        }
        {
            let this = this.clone();
            drag.connect_drag_end(move |_, dx, dy| {
                if let Some((x0, y0, _, _)) = *this.sel_rect.borrow() {
                    let x1 = x0 + dx;
                    let y1 = y0 + dy;
                    let (left, right) = if x1 < x0 { (x1, x0) } else { (x0, x1) };
                    let (top, bottom) = if y1 < y0 { (y1, y0) } else { (y0, y1) };
                    let mut sel = HashSet::new();
                    for (name, pos) in this.positions.borrow().iter() {
                        let ix = pos.x + TILE_W as f64;
                        let iy = pos.y + TILE_H as f64;
                        if pos.x < right && ix > left && pos.y < bottom && iy > top {
                            sel.insert(name.clone());
                        }
                    }
                    *this.selected.borrow_mut() = sel;
                    this.update_selection_classes();
                }
                this.sel_rect.replace(None);
                this.backdrop.queue_draw();
            });
        }
        backdrop.add_controller(drag);
    }

    // Приём файлов: из PCManFM — копируем на стол; свои же иконки —
    // переставляем (drop внутри рабочего стола, без копирования).
    {
        let this = app_state.clone();
        let drop = gtk::DropTarget::new(
            gdk::FileList::static_type(),
            gdk::DragAction::COPY | gdk::DragAction::MOVE,
        );
        drop.connect_drop(move |_target, value, x, y| {
            let Ok(list) = value.get::<gdk::FileList>() else {
                return false;
            };

            let mut incoming: Vec<(PathBuf, String)> = Vec::new();
            for file in list.files() {
                let Some(src) = file.path() else {
                    continue;
                };
                let Some(name) = src.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                let name = name.to_string();
                incoming.push((src, name));
            }
            if incoming.is_empty() {
                return false;
            }

            let internal = incoming
                .iter()
                .all(|(src, _)| src.parent() == Some(this.desktop.as_path()));

            if internal {
                let delta = this
                    .drag_anchor
                    .borrow()
                    .as_ref()
                    .map(|(_, anchor)| (x - anchor.x, y - anchor.y))
                    .unwrap_or((0.0, 0.0));
                let width = this.fixed.width().max(TILE_W) as f64;
                let height = this.fixed.height().max(TILE_H) as f64;
                let mut edited = Vec::new();
                for (_, name) in &incoming {
                    let old = this.positions.borrow().get(name).copied();
                    let Some(old) = old else {
                        continue;
                    };
                    let pos = Pos {
                        x: (old.x + delta.0).clamp(0.0, (width - TILE_W as f64).max(0.0)),
                        y: (old.y + delta.1).clamp(0.0, (height - TILE_H as f64).max(0.0)),
                    };
                    this.set_tile_pos(name, pos);
                    edited.push((name.clone(), old, pos));
                }
                if !edited.is_empty() {
                    this.push_edit(Edit::Move(edited));
                    this.save_state();
                }
                return true;
            }

            let mut failed = Vec::new();
            for (src, name) in &incoming {
                let dest = unique_path(&this.desktop, name);
                if let Err(err) = copy_recursive(src, &dest) {
                    failed.push(format!("{}: {}", name, err));
                    continue;
                }
                let new_name = dest
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| name.to_string());
                this.positions.borrow_mut().insert(
                    new_name,
                    Pos {
                        x: (x - (TILE_W as f64) / 2.0).max(0.0),
                        y: (y - 20.0).max(0.0),
                    },
                );
            }
            if !failed.is_empty() {
                this.message("Не удалось скопировать", &failed.join("\n"));
            }
            this.reload(true);
            true
        });
        fixed.add_controller(drop);
    }

    // Горячие клавиши (работают, когда фокус на рабочем столе).
    {
        let this = app_state.clone();
        let key = gtk::EventControllerKey::new();
        key.connect_key_pressed(move |_, keyval, _code, state| {
            let ctrl = state.contains(gdk::ModifierType::CONTROL_MASK);
            let shift = state.contains(gdk::ModifierType::SHIFT_MASK);

            if keyval == gdk::Key::Delete {
                this.delete_selected(shift);
                return glib::Propagation::Stop;
            }
            if keyval == gdk::Key::F2 {
                let name = this.selected.borrow().iter().next().cloned();
                if let Some(name) = name {
                    this.rename_dialog(&name);
                }
                return glib::Propagation::Stop;
            }
            if keyval == gdk::Key::F5 {
                this.reload(true);
                return glib::Propagation::Stop;
            }
            if keyval == gdk::Key::Escape {
                this.select(None, false);
                return glib::Propagation::Stop;
            }
            if ctrl {
                match keyval.to_unicode().map(|c| c.to_ascii_lowercase()) {
                    Some('a') => {
                        let names: Vec<String> =
                            this.tiles.borrow().iter().map(|(n, _)| n.clone()).collect();
                        *this.selected.borrow_mut() = names.into_iter().collect();
                        this.update_selection_classes();
                        return glib::Propagation::Stop;
                    }
                    Some('c') => {
                        this.copy_selection(false);
                        return glib::Propagation::Stop;
                    }
                    Some('x') => {
                        this.copy_selection(true);
                        return glib::Propagation::Stop;
                    }
                    Some('v') => {
                        this.paste();
                        return glib::Propagation::Stop;
                    }
                    Some('z') => {
                        if shift {
                            this.redo();
                        } else {
                            this.undo();
                        }
                        return glib::Propagation::Stop;
                    }
                    Some('y') => {
                        this.redo();
                        return glib::Propagation::Stop;
                    }
                    _ => {}
                }
            }
            glib::Propagation::Proceed
        });
        window.add_controller(key);
    }

    // Перечитываем папку, когда на экране что-то поменялось.
    {
        let this = app_state.clone();
        let _ = glib::timeout_add_local(Duration::from_millis(1000), move || {
            this.reload(false);
            glib::ControlFlow::Continue
        });
    }

    {
        let this = app_state.clone();
        window.connect_map(move |_| {
            this.reload(true);
        });
    }

    window.present();

    // После первого кадра окно уже знает реальный размер монитора —
    // пересчитываем позиции ещё раз.
    {
        let this = app_state.clone();
        let _ = glib::timeout_add_local_once(Duration::from_millis(400), move || {
            this.reload(true);
        });
    }
}

fn main() -> glib::ExitCode {
    let app = gtk::Application::builder()
        .application_id("ru.eblan.DesktopIcons")
        .build();
    app.connect_activate(build_ui);
    app.run()
}
