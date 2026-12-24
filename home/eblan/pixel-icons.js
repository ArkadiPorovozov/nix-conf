#!/usr/bin/env node
/* pixel-icons — собрать полную пиксельную тему иконок из уже установленных тем.
 *
 * Проходит по всем установленным темам иконок (hicolor, Papirus, Adwaita,
 * Chicago95, ...), берёт для каждого имени/контекста лучший исходник (PNG
 * или SVG), пикселизирует и складывает в ~/.local/share/icons/Pixel.
 *
 *   pixel-icons [--force]
 *
 *   --force  перегенерировать всё заново.
 *
 * Настройки (env): PIXEL_SCALE (размер блока, по умолчанию 2),
 * PIXEL_COLORS (максимум цветов на иконку, 16), PIXEL_MERGE (порог слияния
 * похожих цветов, 2000).
 *
 * Зависимости: только Node.js (zlib встроен) и rsvg-convert для SVG.
 */
"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const zlib = require("node:zlib");
const { spawnSync } = require("node:child_process");

const SIZES = [16, 20, 22, 24, 28, 32, 48, 64];

// Версия генерации. Меняется вместе с алгоритмом/масштабом:
// при несовпадении с сохранённой темой она один раз пересобирается целиком.
const VERSION = "10";

// Размер блока (экранных пикселей на один логический). 2×2 — оптимально:
// блоки видно, но иконка не превращается в 5–8 квадратов и не «мылится»
// при отрисовке. Больше — через PIXEL_SCALE.
const PIXEL_SCALE = Math.max(1, Number(process.env.PIXEL_SCALE || 3));
const SMALL_BLOCK = Math.max(2, PIXEL_SCALE);

// Максимум цветов в одной иконке. Палитра строится под конкретную иконку
// (median cut), поэтому небо, огонь и папки остаются узнаваемыми, но без
// цветного шума и дизеринга.
const PIXEL_COLORS = Math.max(4, Number(process.env.PIXEL_COLORS || 16));

// Насколько близкие цвета палитры сливать в один при перцептивной метрике
// (2·ΔR² + 4·ΔG² + 3·ΔB²). Убирает «полосы» из градиентов: одна и та же
// заливка перестаёт рассыпаться на пяток почти одинаковых оттенков.
const PIXEL_MERGE = Math.max(0, Number(process.env.PIXEL_MERGE || 2000));

// SVG рендерим крупно: усреднение с высокого разрешения даёт чистые блоки,
// без лесенок и случайных цветов на границах.
const MASTER_SIZE = 256;

// Насколько непрозрачным должен быть пиксель, чтобы попасть в границы иконки.
// Мягкие тени/свечения отбрасываем, иначе иконка «плавает» в пустом квадрате.
const BOUNDS_ALPHA = 24;

const PNG_SIG = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);

const THEME_SCORE = {
  Chicago95: 96,
  hicolor: 90,
  "Papirus-Dark": 80,
  Papirus: 75,
  Adwaita: 60,
};

const CONTEXT_TITLE = {
  apps: "Applications",
  places: "Places",
  mimetypes: "MimeTypes",
  status: "Status",
  devices: "Devices",
  actions: "Actions",
  categories: "Categories",
  emblems: "Emblems",
  emotes: "Emotes",
  animations: "Animations",
  panel: "Panel",
  notifications: "Notifications",
  stock: "Stock",
  tools: "Tools",
};

/* ------------------------------------------------------------------ PNG --- */

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const out = Buffer.alloc(12 + data.length);
  out.writeUInt32BE(data.length, 0);
  out.write(type, 4, "latin1");
  data.copy(out, 8);
  out.writeUInt32BE(crc32(out.subarray(4, 8 + data.length)), 8 + data.length);
  return out;
}

function readChunks(buf) {
  if (buf.length < 8 || !buf.subarray(0, 8).equals(PNG_SIG)) throw new Error("not a PNG");
  const chunks = [];
  let off = 8;
  while (off + 8 <= buf.length) {
    const len = buf.readUInt32BE(off);
    const type = buf.toString("latin1", off + 4, off + 8);
    if (off + 12 + len > buf.length) throw new Error("truncated PNG");
    chunks.push({ type, data: buf.subarray(off + 8, off + 8 + len) });
    off += 12 + len;
    if (type === "IEND") break;
  }
  return chunks;
}

function sampleAt(row, index, depth) {
  if (depth === 8) return row[index];
  if (depth === 16) return row.readUInt16BE(index * 2);
  const bit = index * depth;
  const byte = row[bit >> 3];
  const shift = 8 - depth - (bit & 7);
  return (byte >> shift) & ((1 << depth) - 1);
}

/** PNG -> { width, height, rgba: Buffer } (только RGBA8, не interlaced). */
function decodePng(buf) {
  const chunks = readChunks(buf);
  const ihdrChunk = chunks.find((c) => c.type === "IHDR");
  if (!ihdrChunk) throw new Error("no IHDR");
  const ihdr = ihdrChunk.data;
  const width = ihdr.readUInt32BE(0);
  const height = ihdr.readUInt32BE(4);
  const depth = ihdr[8];
  const colorType = ihdr[9];
  const interlace = ihdr[12];
  if (interlace !== 0) throw new Error("interlaced PNG");
  const channels = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 }[colorType];
  if (!channels) throw new Error("unsupported color type " + colorType);
  if (![1, 2, 4, 8, 16].includes(depth)) throw new Error("bad bit depth");

  const plte = chunks.find((c) => c.type === "PLTE")?.data;
  const trns = chunks.find((c) => c.type === "tRNS");
  const idat = Buffer.concat(chunks.filter((c) => c.type === "IDAT").map((c) => c.data));
  const raw = zlib.inflateSync(idat);

  const bitsPerPixel = channels * depth;
  const bpp = Math.max(1, Math.ceil(bitsPerPixel / 8));
  const rowBytes = Math.ceil((width * bitsPerPixel) / 8);
  if (raw.length < (rowBytes + 1) * height) throw new Error("short image data");

  const pixels = Buffer.alloc(rowBytes * height);
  let pos = 0;
  for (let y = 0; y < height; y++) {
    const filter = raw[pos++];
    const row = raw.subarray(pos, pos + rowBytes);
    pos += rowBytes;
    const o = y * rowBytes;
    for (let x = 0; x < rowBytes; x++) {
      const a = x >= bpp ? pixels[o + x - bpp] : 0;
      const b = y > 0 ? pixels[o - rowBytes + x] : 0;
      const c = y > 0 && x >= bpp ? pixels[o - rowBytes + x - bpp] : 0;
      let v = row[x];
      if (filter === 1) v = (v + a) & 0xff;
      else if (filter === 2) v = (v + b) & 0xff;
      else if (filter === 3) v = (v + ((a + b) >> 1)) & 0xff;
      else if (filter === 4) {
        const p = a + b - c;
        const pa = Math.abs(p - a);
        const pb = Math.abs(p - b);
        const pc = Math.abs(p - c);
        v = (v + (pa <= pb && pa <= pc ? a : pb <= pc ? b : c)) & 0xff;
      } else if (filter !== 0) throw new Error("bad filter " + filter);
      pixels[o + x] = v;
    }
  }

  const maxVal = (1 << Math.min(depth, 8)) - 1;
  const scale = depth === 16 ? 1 / 257 : depth === 8 ? 1 : 255 / maxVal;
  const to8 = (v) => (depth === 16 ? v >> 8 : depth === 8 ? v : Math.round(v * scale));

  const rgba = Buffer.alloc(width * height * 4);
  const trnsGray = trns && (colorType === 0 || colorType === 2) && trns.data.length >= 2
    ? trns.data.readUInt16BE(0)
    : -1;
  const trnsRgb = colorType === 2 && trns && trns.data.length >= 6
    ? [trns.data.readUInt16BE(0), trns.data.readUInt16BE(2), trns.data.readUInt16BE(4)]
    : null;

  for (let y = 0; y < height; y++) {
    const row = pixels.subarray(y * rowBytes, (y + 1) * rowBytes);
    for (let x = 0; x < width; x++) {
      let r = 0, g = 0, b = 0, a = 255;
      if (colorType === 0) {
        const s = sampleAt(row, x, depth);
        r = g = b = to8(s);
        if (trnsGray >= 0 && s === trnsGray) a = 0;
      } else if (colorType === 2) {
        const sr = sampleAt(row, x * 3 + 0, depth);
        const sg = sampleAt(row, x * 3 + 1, depth);
        const sb = sampleAt(row, x * 3 + 2, depth);
        r = to8(sr);
        g = to8(sg);
        b = to8(sb);
        if (trnsRgb && sr === trnsRgb[0] && sg === trnsRgb[1] && sb === trnsRgb[2]) a = 0;
      } else if (colorType === 3) {
        const idx = sampleAt(row, x, depth);
        if (!plte) throw new Error("no PLTE");
        r = plte[idx * 3] || 0;
        g = plte[idx * 3 + 1] || 0;
        b = plte[idx * 3 + 2] || 0;
        if (trns && idx < trns.data.length) a = trns.data[idx];
      } else if (colorType === 4) {
        const s = sampleAt(row, x * 2, depth);
        r = g = b = to8(s);
        a = to8(sampleAt(row, x * 2 + 1, depth));
      } else {
        r = to8(sampleAt(row, x * 4 + 0, depth));
        g = to8(sampleAt(row, x * 4 + 1, depth));
        b = to8(sampleAt(row, x * 4 + 2, depth));
        a = to8(sampleAt(row, x * 4 + 3, depth));
      }
      const p = (y * width + x) * 4;
      rgba[p] = r;
      rgba[p + 1] = g;
      rgba[p + 2] = b;
      rgba[p + 3] = a;
    }
  }
  return { width, height, rgba };
}

/** RGBA8 -> PNG. */
function encodePng(rgba, width, height) {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;
  ihdr[9] = 6;
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;

  const stride = width * 4;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    raw[y * (stride + 1)] = 0;
    rgba.copy(raw, y * (stride + 1) + 1, y * stride, (y + 1) * stride);
  }
  return Buffer.concat([
    PNG_SIG,
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", zlib.deflateSync(raw, { level: 6 })),
    pngChunk("IEND", Buffer.alloc(0)),
  ]);
}

/* -------------------------------------------------------------- images --- */

function alphaBounds(img) {
  const { width, height, rgba } = img;
  let minX = width, minY = height, maxX = -1, maxY = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (rgba[(y * width + x) * 4 + 3] === 0) continue;
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
  }
  if (maxX < 0) return null;
  return { x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1 };
}

/** Обрезать по непрозрачным пикселям и вписать в квадрат (без искажений). */
function square(img) {
  const { width, height } = img;
  let minX = width, minY = height, maxX = -1, maxY = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (img.rgba[(y * width + x) * 4 + 3] < BOUNDS_ALPHA) continue;
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
  }
  if (maxX < 0) return null;
  const b = { x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1 };
  const side = Math.max(b.w, b.h);
  const rgba = Buffer.alloc(side * side * 4);
  const dx = (side - b.w) >> 1;
  const dy = (side - b.h) >> 1;
  for (let y = 0; y < b.h; y++) {
    const src = ((b.y + y) * img.width + b.x) * 4;
    const dst = ((dy + y) * side + dx) * 4;
    img.rgba.copy(rgba, dst, src, src + b.w * 4);
  }
  return { width: side, height: side, rgba };
}

/** Уменьшить/увеличить квадрат до grid×grid: BOX с учётом альфы. */
function toGrid(sq, grid) {
  const S = sq.width;
  const rgba = Buffer.alloc(grid * grid * 4);
  if (grid >= S) {
    for (let y = 0; y < grid; y++) {
      const sy = Math.min(S - 1, Math.floor((y * S) / grid));
      for (let x = 0; x < grid; x++) {
        const sx = Math.min(S - 1, Math.floor((x * S) / grid));
        const s = (sy * S + sx) * 4;
        const d = (y * grid + x) * 4;
        rgba[d] = sq.rgba[s];
        rgba[d + 1] = sq.rgba[s + 1];
        rgba[d + 2] = sq.rgba[s + 2];
        rgba[d + 3] = sq.rgba[s + 3];
      }
    }
    return rgba;
  }

  for (let cy = 0; cy < grid; cy++) {
    const y0 = Math.floor((cy * S) / grid);
    const y1 = Math.max(y0 + 1, Math.floor(((cy + 1) * S) / grid));
    for (let cx = 0; cx < grid; cx++) {
      const x0 = Math.floor((cx * S) / grid);
      const x1 = Math.max(x0 + 1, Math.floor(((cx + 1) * S) / grid));
      let sa = 0, sr = 0, sg = 0, sb = 0;
      const n = (x1 - x0) * (y1 - y0);
      for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
          const s = (y * S + x) * 4;
          const a = sq.rgba[s + 3];
          if (a === 0) continue;
          // Усредняем в premultiplied-виде. Раньше брался самый непрозрачный
          // пиксель ячейки — из-за этого на границах и градиентах возникала
          // цветная рябь, а тонкие линии рвались на случайные точки.
          sa += a;
          sr += sq.rgba[s] * a;
          sg += sq.rgba[s + 1] * a;
          sb += sq.rgba[s + 2] * a;
        }
      }
      const d = (cy * grid + cx) * 4;
      const a = Math.round(sa / n);
      if (a <= 0) continue;
      rgba[d] = Math.round(sr / sa);
      rgba[d + 1] = Math.round(sg / sa);
      rgba[d + 2] = Math.round(sb / sa);
      rgba[d + 3] = a;
    }
  }
  return rgba;
}

/** Сколько логических пикселей у иконки данного размера. */
function gridSizeFor(size) {
  const block = size < 32 ? SMALL_BLOCK : PIXEL_SCALE;
  return Math.max(8, Math.round(size / block));
}

/** Жёсткая альфа + убрать одиночные пиксели и однопиксельные дырки. */
function cleanAlpha(cells, grid) {
  const ops = [];
  for (let y = 0; y < grid; y++) {
    for (let x = 0; x < grid; x++) {
      const p = (y * grid + x) * 4;
      let opaque = 0;
      let r = 0, g = 0, b = 0;
      for (let dy = -1; dy <= 1; dy++) {
        for (let dx = -1; dx <= 1; dx++) {
          if (!dx && !dy) continue;
          const nx = x + dx;
          const ny = y + dy;
          if (nx < 0 || ny < 0 || nx >= grid || ny >= grid) continue;
          const q = (ny * grid + nx) * 4;
          if (cells[q + 3] < 128) continue;
          opaque++;
          r += cells[q];
          g += cells[q + 1];
          b += cells[q + 2];
        }
      }
      const self = cells[p + 3] >= 128;
      if (self && opaque === 0) {
        ops.push({ p, a: 0 });
      } else if (!self && opaque >= 7) {
        ops.push({
          p,
          a: 255,
          r: Math.round(r / opaque),
          g: Math.round(g / opaque),
          b: Math.round(b / opaque),
        });
      }
    }
  }
  for (let i = 0; i < grid * grid; i++) {
    cells[i * 4 + 3] = cells[i * 4 + 3] >= 128 ? 255 : 0;
  }
  for (const op of ops) {
    cells[op.p] = op.r || 0;
    cells[op.p + 1] = op.g || 0;
    cells[op.p + 2] = op.b || 0;
    cells[op.p + 3] = op.a;
  }
}

function weightedAverage(entries) {
  let r = 0, g = 0, b = 0, n = 0;
  for (const e of entries) {
    r += e.r * e.n;
    g += e.g * e.n;
    b += e.b * e.n;
    n += e.n;
  }
  return [Math.round(r / n), Math.round(g / n), Math.round(b / n)];
}

/** Перцептивная метрика (глаз чувствительнее к зелёному, потом к синему). */
function colorDist2(a, b) {
  const dr = a[0] - b[0];
  const dg = a[1] - b[1];
  const db = a[2] - b[2];
  return dr * dr * 2 + dg * dg * 4 + db * db * 3;
}

/** Слить почти одинаковые цвета палитры — иначе градиенты «полосят». */
function mergePalette(palette, maxDist) {
  const pal = palette.map((c) => c.slice());
  while (pal.length > 2) {
    let bi = -1, bj = -1, bd = Infinity;
    for (let i = 0; i < pal.length; i++) {
      for (let j = i + 1; j < pal.length; j++) {
        const d = colorDist2(pal[i], pal[j]);
        if (d < bd) {
          bd = d;
          bi = i;
          bj = j;
        }
      }
    }
    if (bd > maxDist) break;
    pal[bi] = [
      Math.round((pal[bi][0] + pal[bj][0]) / 2),
      Math.round((pal[bi][1] + pal[bj][1]) / 2),
      Math.round((pal[bi][2] + pal[bj][2]) / 2),
    ];
    pal.splice(bj, 1);
  }
  return pal;
}

/** Адаптивная палитра иконки: median cut по гистограмме 32×32×32. */
function buildPalette(cells, grid, maxColors) {
  const SHIFT = 3;
  const bins = new Map();
  for (let i = 0; i < grid * grid; i++) {
    const p = i * 4;
    if (cells[p + 3] < 128) continue;
    const r = cells[p], g = cells[p + 1], b = cells[p + 2];
    const key = ((r >> SHIFT) << 10) | ((g >> SHIFT) << 5) | (b >> SHIFT);
    let e = bins.get(key);
    if (!e) {
      e = { r: 0, g: 0, b: 0, n: 0 };
      bins.set(key, e);
    }
    e.r += r;
    e.g += g;
    e.b += b;
    e.n++;
  }

  const entries = [];
  for (const e of bins.values()) {
    entries.push({ r: e.r / e.n, g: e.g / e.n, b: e.b / e.n, n: e.n });
  }
  if (!entries.length) return [];
  if (entries.length <= maxColors) {
    return entries.map((e) => [Math.round(e.r), Math.round(e.g), Math.round(e.b)]);
  }

  const boxes = [entries];
  while (boxes.length < maxColors) {
    let pick = -1;
    let pickScore = -1;
    let pickCh = 0;
    for (let i = 0; i < boxes.length; i++) {
      const box = boxes[i];
      if (box.length < 2) continue;
      const min = [255, 255, 255];
      const max = [0, 0, 0];
      let total = 0;
      for (const e of box) {
        min[0] = Math.min(min[0], e.r);
        max[0] = Math.max(max[0], e.r);
        min[1] = Math.min(min[1], e.g);
        max[1] = Math.max(max[1], e.g);
        min[2] = Math.min(min[2], e.b);
        max[2] = Math.max(max[2], e.b);
        total += e.n;
      }
      let ch = 0;
      if (max[1] - min[1] > max[ch] - min[ch]) ch = 1;
      if (max[2] - min[2] > max[ch] - min[ch]) ch = 2;
      const score = (max[ch] - min[ch]) * Math.log2(1 + total);
      if (score > pickScore) {
        pickScore = score;
        pick = i;
        pickCh = ch;
      }
    }
    if (pick < 0) break;

    const ch = ["r", "g", "b"][pickCh];
    const sorted = boxes[pick].slice().sort((a, b) => a[ch] - b[ch]);
    let total = 0;
    for (const e of sorted) total += e.n;
    let acc = 0;
    let cut = 1;
    for (let i = 0; i < sorted.length - 1; i++) {
      acc += sorted[i].n;
      cut = i + 1;
      if (acc >= total / 2) break;
    }
    boxes.splice(pick, 1, sorted.slice(0, cut), sorted.slice(cut));
  }
  return boxes.map((box) => weightedAverage(box));
}

function applyPalette(cells, grid, palette) {
  for (let i = 0; i < grid * grid; i++) {
    const p = i * 4;
    if (cells[p + 3] < 128) continue;
    let best = 0;
    let bestDist = Infinity;
    for (let j = 0; j < palette.length; j++) {
      const dist = colorDist2(cells.subarray(p, p + 3), palette[j]);
      if (dist < bestDist) {
        bestDist = dist;
        best = j;
      }
    }
    const c = palette[best];
    cells[p] = c[0];
    cells[p + 1] = c[1];
    cells[p + 2] = c[2];
  }
}

/** Убрать одиночные цветные пиксели, оставшиеся после квантизации. */
function despeckle(cells, grid) {
  const src = Buffer.from(cells);
  for (let y = 0; y < grid; y++) {
    for (let x = 0; x < grid; x++) {
      const p = (y * grid + x) * 4;
      if (src[p + 3] < 128) continue;
      const counts = new Map();
      let same = 0;
      for (let dy = -1; dy <= 1; dy++) {
        for (let dx = -1; dx <= 1; dx++) {
          if (!dx && !dy) continue;
          const nx = x + dx;
          const ny = y + dy;
          if (nx < 0 || ny < 0 || nx >= grid || ny >= grid) continue;
          const q = (ny * grid + nx) * 4;
          if (src[q + 3] < 128) continue;
          if (src[q] === src[p] && src[q + 1] === src[p + 1] && src[q + 2] === src[p + 2]) {
            same++;
            continue;
          }
          const key = (src[q] << 16) | (src[q + 1] << 8) | src[q + 2];
          counts.set(key, (counts.get(key) || 0) + 1);
        }
      }
      // Тонкие линии и углы трогать нельзя: у них всегда есть сосед своего
      // цвета. Перекрашиваем только настоящие одиночки.
      if (same > 0) continue;
      let bestKey = -1;
      let bestN = 0;
      for (const [key, n] of counts) {
        if (n > bestN) {
          bestN = n;
          bestKey = key;
        }
      }
      if (bestN < 5) continue;
      cells[p] = (bestKey >> 16) & 255;
      cells[p + 1] = (bestKey >> 8) & 255;
      cells[p + 2] = bestKey & 255;
    }
  }
}

/** Итоговая иконка size×size: жёсткая альфа, плоские цвета, NEAREST. */
function pixelate(sq, size) {
  const grid = gridSizeFor(size);
  const cells = toGrid(sq, grid);

  cleanAlpha(cells, grid);

  const maxColors = Math.min(PIXEL_COLORS, Math.max(8, Math.round((grid * grid) / 8)));
  let palette = buildPalette(cells, grid, maxColors);
  if (PIXEL_MERGE > 0) palette = mergePalette(palette, PIXEL_MERGE);
  if (palette.length) applyPalette(cells, grid, palette);
  despeckle(cells, grid);

  const out = Buffer.alloc(size * size * 4);
  for (let y = 0; y < size; y++) {
    const gy = Math.min(grid - 1, Math.floor((y * grid) / size));
    for (let x = 0; x < size; x++) {
      const gx = Math.min(grid - 1, Math.floor((x * grid) / size));
      const s = (gy * grid + gx) * 4;
      const d = (y * size + x) * 4;
      out[d] = cells[s];
      out[d + 1] = cells[s + 1];
      out[d + 2] = cells[s + 2];
      out[d + 3] = cells[s + 3] >= 128 ? 255 : 0;
    }
  }
  return out;
}

/* ------------------------------------------------------------- sources --- */

function themeRank(name) {
  if (Object.hasOwn(THEME_SCORE, name)) return THEME_SCORE[name];
  const low = name.toLowerCase();
  if (low.includes("papirus")) return 74;
  if (low.includes("adwaita")) return 58;
  if (low.includes("chicago")) return 94;
  return 30;
}

function iconDirs() {
  const out = [];
  if (process.env.XDG_DATA_HOME) out.push(path.join(process.env.XDG_DATA_HOME, "icons"));
  out.push(path.join(os.homedir(), ".local", "share", "icons"));
  for (const d of (process.env.XDG_DATA_DIRS || "").split(":")) {
    if (d) out.push(path.join(d, "icons"));
  }
  out.push(path.join(os.homedir(), ".nix-profile", "share", "icons"));
  out.push(path.join("/etc/profiles/per-user", os.userInfo().username, "share", "icons"));
  out.push("/run/current-system/sw/share/icons");
  out.push(path.join(os.homedir(), ".local", "share", "flatpak", "exports", "share", "icons"));
  out.push("/var/lib/flatpak/exports/share/icons");
  return [...new Set(out)];
}

function estimateSize(parts) {
  let best = 16;
  for (const p of parts) {
    if (p === "scalable") best = Math.max(best, 512);
    const m = /^(\d+)x(\d+)$/.exec(p);
    if (m) best = Math.max(best, Math.min(Number(m[1]), Number(m[2])));
    else if (/^\d+$/.test(p)) best = Math.max(best, Math.min(512, Number(p)));
  }
  return best;
}

function parseRel(parts) {
  const name = path.basename(parts[parts.length - 1], path.extname(parts[parts.length - 1]));
  let ctx = null;
  for (const p of parts.slice(0, -1)) {
    if (p.startsWith("scalable") || p.endsWith("x") || /^\d+$/.test(p)) continue;
    if (/^\d+x\d+$/.test(p)) continue;
    ctx = p;
  }
  // Chicago95 хранит MIME-иконки в каталоге "mimes", остальные темы — в
  // "mimetypes"; сводим к одному контексту, иначе дубли не сравниваются.
  if (ctx === "mimes" || ctx === "mime") ctx = "mimetypes";
  return ctx ? { ctx, name } : null;
}

function collect(dirs) {
  const best = new Map();
  const skip = new Set(["pixel", "pixel.new", "pixel.old"]);
  for (const base of dirs) {
    let themes;
    try {
      themes = fs.readdirSync(base, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const theme of themes) {
      if (!theme.isDirectory() || skip.has(theme.name.toLowerCase())) continue;
      const rank = themeRank(theme.name);
      const root = path.join(base, theme.name);
      const stack = [root];
      while (stack.length) {
        const dir = stack.pop();
        let entries;
        try {
          entries = fs.readdirSync(dir, { withFileTypes: true });
        } catch {
          continue;
        }
        for (const e of entries) {
          const full = path.join(dir, e.name);
          if (e.isDirectory()) {
            stack.push(full);
            continue;
          }
          const ext = path.extname(e.name).toLowerCase();
          if (ext !== ".png" && ext !== ".svg") continue;
          const rel = path.relative(root, full).split(path.sep);
          const parsed = parseRel(rel);
          if (!parsed) continue;
          const key = parsed.ctx + "\u0000" + parsed.name;
          // Сначала реальное разрешение источника, потом качество темы.
          // Иначе иконка 16×16 из hicolor (rank 100) побеждала 256×256 из
          // Papirus (rank 85) — и после пикселизации получалась каша.
          const resolution = ext === ".svg" ? 4096 : estimateSize(rel);
          // Приоритет темы важнее разрешения: иначе SVG Papirus всегда
          // перебивал бы аутентичные пиксельные PNG Chicago95.
          const score =
            rank * 1e7 +
            resolution * 1e3 +
            (ext === ".png" ? 500 : 0) -
            rel.length;
          const prev = best.get(key);
          if (!prev || score > prev.score) {
            best.set(key, { score, ctx: parsed.ctx, name: parsed.name, file: full, ext });
          }
        }
      }
    }
  }
  return [...best.values()];
}

function renderMaster(file, ext) {
  if (ext === ".svg") {
    const r = spawnSync("rsvg-convert", ["-w", String(MASTER_SIZE), file], {
      maxBuffer: 64 * 1024 * 1024,
    });
    if (r.status !== 0 || !r.stdout || !r.stdout.length) return null;
    return decodePng(r.stdout);
  }
  try {
    return decodePng(fs.readFileSync(file));
  } catch {
    // редкие PNG (interlaced, нестандартные) — пусть их приведёт ImageMagick
    const r = spawnSync("magick", [file, "-depth", "8", "PNG32:-"], {
      maxBuffer: 64 * 1024 * 1024,
    });
    if (r.status !== 0 || !r.stdout || !r.stdout.length) return null;
    try {
      return decodePng(r.stdout);
    } catch {
      return null;
    }
  }
}

/* ---------------------------------------------------------------- theme --- */

function loadVersion(dir) {
  try {
    return fs.readFileSync(path.join(dir, ".version"), "utf8").trim();
  } catch {
    return "";
  }
}

function writeThemeIndex(dir, contexts) {
  const dirs = [];
  for (const c of [...contexts].sort()) for (const s of SIZES) dirs.push(`${s}x${s}/${c}`);
  const lines = [
    "[Icon Theme]",
    "Name=Pixel",
    "Comment=Pixelated icons",
    "Inherits=Chicago95,Adwaita,hicolor",
    "",
    "Directories=" + dirs.join(","),
    "",
  ];
  for (const c of [...contexts].sort()) {
    const title = CONTEXT_TITLE[c] || c.charAt(0).toUpperCase() + c.slice(1);
    for (const s of SIZES) {
      lines.push(`[${s}x${s}/${c}]`, `Size=${s}`, `Context=${title}`, "Type=Fixed", "");
    }
  }
  const indexPath = path.join(dir, "index.theme");
  const content = lines.join("\n");
  let prev = null;
  try {
    prev = fs.readFileSync(indexPath, "utf8");
  } catch {}
  let changed = false;
  if (prev !== content) {
    fs.writeFileSync(indexPath, content);
    changed = true;
  }
  if (loadVersion(dir) !== VERSION) {
    fs.writeFileSync(path.join(dir, ".version"), VERSION + "\n");
    changed = true;
  }
  return changed;
}

function updateCache(dir) {
  spawnSync("gtk-update-icon-cache", ["-f", "-t", dir], { stdio: "ignore" });
  spawnSync("gsettings", ["set", "org.gnome.desktop.interface", "icon-theme", "Pixel"], {
    stdio: "ignore",
  });
}

function main() {
  const force = process.argv.includes("--force") || process.argv.includes("-f");
  const dataHome = process.env.XDG_DATA_HOME || path.join(os.homedir(), ".local", "share");
  const iconsRoot = path.join(dataHome, "icons");
  const dst = path.join(iconsRoot, "Pixel");

  const full = force || loadVersion(dst) !== VERSION;
  const staging = path.join(iconsRoot, "Pixel.new");
  if (full) fs.rmSync(staging, { recursive: true, force: true });
  const target = full ? staging : dst;
  fs.mkdirSync(target, { recursive: true });

  const sources = collect(iconDirs());
  console.log(`pixel-icons: istochnikov naydeno: ${sources.length} (versiya ${VERSION})`);

  const contexts = new Set();
  let made = 0;
  let failed = 0;
  let changed = full;
  for (const src of sources) {
    contexts.add(src.ctx);
    const outs = SIZES.map((s) => path.join(target, `${s}x${s}`, src.ctx, `${src.name}.png`));
    if (!full && outs.every((o) => fs.existsSync(o))) continue;

    const master = renderMaster(src.file, src.ext);
    if (!master) {
      failed++;
      continue;
    }
    const sq = square(master);
    if (!sq) continue;

    for (let i = 0; i < SIZES.length; i++) {
      const o = outs[i];
      if (!full && fs.existsSync(o)) continue;
      fs.mkdirSync(path.dirname(o), { recursive: true });
      const tmp = o + ".tmp";
      fs.writeFileSync(tmp, encodePng(pixelate(sq, SIZES[i]), SIZES[i], SIZES[i]));
      fs.renameSync(tmp, o);
      made++;
    }
  }

  if (writeThemeIndex(target, contexts)) changed = true;
  if (made > 0) changed = true;

  if (full) {
    const old = path.join(iconsRoot, "Pixel.old");
    fs.rmSync(old, { recursive: true, force: true });
    if (fs.existsSync(dst)) fs.renameSync(dst, old);
    fs.renameSync(staging, dst);
    fs.rmSync(old, { recursive: true, force: true });
  }

  // Пересобираем кэш GTK и gsettings только если что-то реально изменилось:
  // иначе каждый rebuild впустую гоняет gtk-update-icon-cache по тысячам иконок.
  if (changed) updateCache(dst);
  console.log(`pixel-icons: gotovo, novyh faylov: ${made}, propushcheno: ${failed} -> ${dst}`);
}

if (require.main === module) main();

module.exports = {
  decodePng,
  encodePng,
  pixelate,
  square,
  toGrid,
  alphaBounds,
  gridSizeFor,
  cleanAlpha,
  buildPalette,
  mergePalette,
  colorDist2,
  applyPalette,
  despeckle,
};
