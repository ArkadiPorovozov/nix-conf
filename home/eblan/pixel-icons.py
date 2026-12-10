#!/usr/bin/env python3
"""pixel-icons — собрать полную пиксельную тему иконок из уже установленных тем.

Проходит по всем установленным темам иконок (hicolor, Papirus, Adwaita,
Chicago95, ...), берёт для каждого имени/контекста лучший исходник (PNG
или SVG), пикселизирует и складывает в ~/.local/share/icons/Pixel. Ничего
не пропускает: чего нет в одной теме — берётся из другой.

  pixel-icons [--force]

  --force  перегенерировать всё заново.
"""
import io
import os
import shutil
import subprocess
import sys
from pathlib import Path

from PIL import Image

SIZES = [16, 22, 24, 32, 48]

# Версия генерации. Меняется вместе с алгоритмом/масштабом пикселей:
# при несовпадении с сохранённой темой вся тема один раз пересобирается
# (после обновления конфига), дальше — быстрое инкрементальное добора
# недостающих иконок.
VERSION = "2"

# Сколько экранных пикселей на один «логический» пиксель иконки.
# Больше — крупнее блоки. Можно менять без правки кода:
#   PIXEL_SCALE=4 pixel-icons --force
PIXEL_SCALE = max(1, int(os.environ.get("PIXEL_SCALE", "3")))

# чем больше — тем приоритетнее тема как источник
THEME_SCORE = {
    "hicolor": 100,
    "Papirus-Dark": 85,
    "Papirus": 80,
    "Adwaita": 70,
    "Chicago95": 45,
}

CONTEXT_TITLE = {
    "apps": "Applications",
    "places": "Places",
    "mimetypes": "MimeTypes",
    "status": "Status",
    "devices": "Devices",
    "actions": "Actions",
    "categories": "Categories",
    "emblems": "Emblems",
    "emotes": "Emotes",
    "animations": "Animations",
    "panel": "Panel",
    "notifications": "Notifications",
    "stock": "Stock",
    "tools": "Tools",
}


def theme_rank(name: str) -> int:
    if name in THEME_SCORE:
        return THEME_SCORE[name]
    low = name.lower()
    if "papirus" in low:
        return 78
    if "adwaita" in low:
        return 68
    if "chicago" in low:
        return 44
    return 30


def icon_dirs():
    out = []
    xdg_home = os.environ.get("XDG_DATA_HOME")
    if xdg_home:
        out.append(Path(xdg_home) / "icons")
    out.append(Path.home() / ".local" / "share" / "icons")
    for d in os.environ.get("XDG_DATA_DIRS", "").split(":"):
        if d:
            out.append(Path(d) / "icons")
    out.append(Path.home() / ".nix-profile" / "share" / "icons")
    out.append(Path("/run/current-system/sw/share/icons"))
    seen = set()
    res = []
    for d in out:
        s = str(d)
        if s not in seen:
            seen.add(s)
            res.append(d)
    return res


def parse_rel(rel_parts):
    """CONTEXT/SIZE/NAME или SIZE/CONTEXT/NAME -> (context, name)."""
    name = Path(rel_parts[-1]).stem
    ctx = None
    for p in rel_parts[:-1]:
        if p.startswith("scalable") or p.endswith("x") or p.isdigit():
            continue
        if "x" in p and p.split("x")[0].isdigit():
            continue
        ctx = p
    if ctx is None:
        return None
    return ctx, name


def collect(dirs):
    best = {}
    for base in dirs:
        if not base.is_dir():
            continue
        for theme in sorted(base.iterdir()):
            if not theme.is_dir():
                continue
            rank = theme_rank(theme.name)
            try:
                walker = theme.rglob("*")
                for f in walker:
                    if not f.is_file():
                        continue
                    suf = f.suffix.lower()
                    if suf not in (".png", ".svg"):
                        continue
                    parsed = parse_rel(f.relative_to(theme).parts)
                    if not parsed:
                        continue
                    ctx, name = parsed
                    score = rank * 10000 + (5000 if suf == ".png" else 0)
                    key = (ctx, name)
                    if key not in best or score > best[key][0]:
                        best[key] = (score, f)
            except OSError:
                continue
    return best


def master(path: Path):
    if path.suffix.lower() == ".svg":
        try:
            p = subprocess.run(
                ["rsvg-convert", "-w", "64", "-h", "64", str(path)],
                capture_output=True,
            )
        except FileNotFoundError:
            return None
        if p.returncode != 0 or not p.stdout:
            return None
        try:
            return Image.open(io.BytesIO(p.stdout)).convert("RGBA")
        except Exception:
            return None
    try:
        return Image.open(path).convert("RGBA")
    except Exception:
        return None


def square(img: Image.Image) -> Image.Image:
    bbox = img.getbbox()
    if bbox:
        img = img.crop(bbox)
    w, h = img.size
    s = max(w, h, 1)
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    canvas.paste(img, ((s - w) // 2, (s - h) // 2), img)
    return canvas


def pixelate(img: Image.Image, size: int) -> Image.Image:
    grid = max(1, round(size / PIXEL_SCALE))
    small = square(img).resize((grid, grid), Image.Resampling.BOX)
    alpha = small.getchannel("A").point(lambda v: 255 if v >= 110 else 0)
    small.putalpha(alpha)
    return small.resize((size, size), Image.Resampling.NEAREST)


def main():
    force = "--force" in sys.argv or "-f" in sys.argv
    dst = Path(
        os.environ.get("XDG_DATA_HOME", str(Path.home() / ".local" / "share"))
    ) / "icons" / "Pixel"

    # Один раз после обновления (смена VERSION или PIXEL_SCALE) — полная
    # пересборка темы, чтобы старые мелкие пиксели не остались.
    stamp = dst / ".version"
    have = stamp.read_text().strip() if stamp.is_file() else ""
    if force or have != VERSION:
        if dst.exists():
            shutil.rmtree(dst, ignore_errors=True)
        force = True
    dst.mkdir(parents=True, exist_ok=True)
    stamp.write_text(VERSION + "\n")

    sources = collect(icon_dirs())
    print(f"pixel-icons: istochnikov naydeno: {len(sources)}")

    contexts = set()
    made = 0
    for (ctx, name), (_score, path) in sources.items():
        contexts.add(ctx)
        outs = [dst / f"{s}x{s}" / ctx / f"{name}.png" for s in SIZES]
        if not force and all(o.exists() for o in outs):
            continue
        base = master(path)
        if base is None:
            continue
        for s, o in zip(SIZES, outs):
            if o.exists() and not force:
                continue
            o.parent.mkdir(parents=True, exist_ok=True)
            pixelate(base, s).save(o, optimize=True)
            made += 1

    lines = ["[Icon Theme]", "Name=Pixel", "Comment=Pixelated icons", "Inherits=hicolor", "", "Directories=" + ",".join(
        f"{s}x{s}/{c}" for c in sorted(contexts) for s in SIZES
    ), ""]
    for ctx in sorted(contexts):
        title = CONTEXT_TITLE.get(ctx, ctx.capitalize())
        for s in SIZES:
            lines += [f"[{s}x{s}/{ctx}]", f"Size={s}", f"Context={title}", "Type=Fixed", ""]
    (dst / "index.theme").write_text("\n".join(lines))

    subprocess.run(["gtk-update-icon-cache", "-f", "-t", str(dst)], capture_output=True)
    subprocess.run(
        ["gsettings", "set", "org.gnome.desktop.interface", "icon-theme", "Pixel"],
        capture_output=True,
    )
    print(f"pixel-icons: gotovo, novykh faylov: {made} -> {dst}")


if __name__ == "__main__":
    main()
