#!/usr/bin/env node
/* perlin-wallpaper — анимированные обои: плавный шум Перлина,
 * градиент от чёрного к серому (#808080), бесшовный цикл.
 *
 *   perlin-wallpaper [--force]
 *
 * Генерирует ~/.local/share/wallpapers/perlin.mp4 (H.264), который играет
 * mpvpaper. Версия хранится в .perlin-version: если совпала — ничего не делает.
 *
 * Зависимости: Node.js + ffmpeg.
 */
"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

const VERSION = "3";

const WIDTH = 480;
const HEIGHT = 270;
const FPS = 60;
const SECONDS = 8;
const FRAMES = FPS * SECONDS;

// Максимальная яркость (чёрный -> серый). Меньше — темнее и «чернее».
const MAX_GRAY = 120;
// Порог вспышек и гамма: выше гамма — больше чёрного.
const V_LOW = -0.3;
const V_HIGH = 0.55;
const GAMMA = 1.45;

/* --------------------------------------------------------- Perlin noise --- */

const PERM = new Uint8Array(512);
(() => {
  const p = Array.from({ length: 256 }, (_, i) => i);
  let seed = 0x9e3779b9;
  for (let i = 255; i > 0; i--) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const j = seed % (i + 1);
    const t = p[i];
    p[i] = p[j];
    p[j] = t;
  }
  for (let i = 0; i < 512; i++) PERM[i] = p[i & 255];
})();

const fade = (t) => t * t * t * (t * (t * 6 - 15) + 10);
const lerp = (a, b, t) => a + (b - a) * t;

function grad(hash, x, y) {
  switch (hash & 3) {
    case 0:
      return x + y;
    case 1:
      return -x + y;
    case 2:
      return x - y;
    default:
      return -x - y;
  }
}

function perlin(x, y) {
  const xi = Math.floor(x);
  const yi = Math.floor(y);
  const xf = x - xi;
  const yf = y - yi;
  const X = xi & 255;
  const Y = yi & 255;
  const u = fade(xf);
  const v = fade(yf);
  const aa = PERM[PERM[X] + Y];
  const ab = PERM[PERM[X] + Y + 1];
  const ba = PERM[PERM[X + 1] + Y];
  const bb = PERM[PERM[X + 1] + Y + 1];
  const x1 = lerp(grad(aa, xf, yf), grad(ba, xf - 1, yf), u);
  const x2 = lerp(grad(ab, xf, yf - 1), grad(bb, xf - 1, yf - 1), u);
  return lerp(x1, x2, v);
}

function fbm(x, y) {
  let value = 0;
  let amplitude = 0.7;
  let frequency = 1;
  for (let octave = 0; octave < 3; octave++) {
    value += amplitude * perlin(x * frequency, y * frequency);
    frequency *= 2;
    amplitude *= 0.4;
  }
  return value;
}

function smoothstep(edge0, edge1, x) {
  const t = Math.min(1, Math.max(0, (x - edge0) / (edge1 - edge0)));
  return t * t * (3 - 2 * t);
}

/* -------------------------------------------------------------- frames --- */

function renderFrame(frame) {
  const t = frame / FRAMES;
  const angle = t * Math.PI * 2;

  // Две октавы дрейфуют по замкнутым окружностям — на стыке цикла кадры
  // совпадают, поэтому видео зацикливается без рывка. Радиусы маленькие:
  // «шаг» на кадр минимальный, движение плавное.
  const ox1 = Math.cos(angle) * 0.35;
  const oy1 = Math.sin(angle) * 0.35;
  const angle2 = angle + 2.1;
  const ox2 = Math.cos(angle2) * 0.7;
  const oy2 = Math.sin(angle2) * 0.7;

  const scale = 1.7;
  const buf = Buffer.alloc(WIDTH * HEIGHT * 3);

  for (let y = 0; y < HEIGHT; y++) {
    const ny = (y / HEIGHT) * scale;
    const vertical = 0.45 + 0.55 * (1 - y / HEIGHT);
    for (let x = 0; x < WIDTH; x++) {
      const nx = (x / HEIGHT) * scale;
      const n =
        0.72 * fbm(nx + ox1, ny + oy1) +
        0.28 * fbm(nx * 2.05 - ox2, ny * 2.05 - oy2);

      // Порог выше и гамма «в чёрное»: больше тёмного, серый только вспышками.
      let v = smoothstep(V_LOW, V_HIGH, n);
      v = Math.pow(v, GAMMA);

      const dither = ((x * 7 + y * 13 + frame * 3) % 3) - 1;
      const g = Math.max(0, Math.min(MAX_GRAY, Math.round(MAX_GRAY * v * vertical) + dither));

      const p = (y * WIDTH + x) * 3;
      buf[p] = g;
      buf[p + 1] = g;
      buf[p + 2] = g;
    }
  }
  return buf;
}

function main() {
  const force = process.argv.includes("--force") || process.argv.includes("-f");
  const outDir = path.join(os.homedir(), ".local", "share", "wallpapers");
  const outFile = path.join(outDir, "perlin.mp4");
  const versionFile = path.join(outDir, ".perlin-version");

  if (!force) {
    try {
      if (
        fs.readFileSync(versionFile, "utf8").trim() === VERSION &&
        fs.existsSync(outFile)
      ) {
        return;
      }
    } catch {
      /* нет версии — генерируем */
    }
  }

  fs.mkdirSync(outDir, { recursive: true });

  const frames = Buffer.concat(
    Array.from({ length: FRAMES }, (_, i) => renderFrame(i)),
  );

  const tmpFile = outFile + ".tmp.mp4";
  const ff = spawn(
    "ffmpeg",
    [
      "-y",
      "-loglevel",
      "error",
      "-f",
      "rawvideo",
      "-pix_fmt",
      "rgb24",
      "-s",
      `${WIDTH}x${HEIGHT}`,
      "-r",
      String(FPS),
      "-i",
      "-",
      "-c:v",
      "libx264",
      "-preset",
      "veryfast",
      "-crf",
      "20",
      "-pix_fmt",
      "yuv420p",
      "-movflags",
      "+faststart",
      tmpFile,
    ],
    { stdio: ["pipe", "inherit", "inherit"] },
  );

  ff.on("error", (err) => {
    console.error(`perlin-wallpaper: ffmpeg не запустился: ${err.message}`);
    process.exitCode = 1;
  });

  ff.on("close", (code) => {
    if (code === 0) {
      fs.renameSync(tmpFile, outFile);
      fs.writeFileSync(versionFile, VERSION + "\n");
      console.log(`perlin-wallpaper: готово -> ${outFile}`);
    } else {
      console.error(`perlin-wallpaper: ffmpeg завершился с кодом ${code}`);
      process.exitCode = 1;
    }
  });

  ff.stdin.on("error", () => {});
  ff.stdin.end(frames);
}

if (require.main === module) main();