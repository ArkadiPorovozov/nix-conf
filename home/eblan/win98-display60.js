#!/usr/bin/env node
'use strict';

// Держит все подключённые выходы Niri (физический монитор и виртуальные
// дисплеи) в режиме 60 Гц: Niri по умолчанию выбирает предпочтительный режим
// монитора (у 75-Гц панелей это ~74.9 Гц). Это аналог выбора «60 Гц» в
// панели NVIDIA, только для Wayland/Niri. Скрипт не трогает разрешение:
// ищет режим 60 Гц с тем же WxH, что и текущий, и переключает через
// `niri msg output <name> mode ...`. Периодически повторяет проверку, потому
// что после переподключения монитора, появления нового выхода или
// перезагрузки конфига Niri возвращает режим по умолчанию.

const { execFileSync } = require('node:child_process');

const TARGET_MHZ = 60000;
const MIN_60_MHZ = 59500;
const MAX_60_MHZ = 60500;
const INTERVAL_MS = 3000;

function niri(args) {
  return execFileSync('niri', args, {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
    timeout: 5000,
  });
}

function pickMode(modes, current) {
  const candidates = modes
    .map((m) => m)
    .filter((m) => m && m.refresh_rate >= MIN_60_MHZ && m.refresh_rate <= MAX_60_MHZ);
  if (candidates.length === 0) return null;

  const sameResolution = candidates.filter(
    (m) => m.width === current.width && m.height === current.height,
  );
  const pool = sameResolution.length > 0 ? sameResolution : candidates;
  pool.sort(
    (a, b) =>
      Math.abs(a.refresh_rate - TARGET_MHZ) - Math.abs(b.refresh_rate - TARGET_MHZ) ||
      b.width * b.height - a.width * a.height,
  );
  return pool[0];
}

function apply() {
  let raw;
  try {
    raw = niri([ 'msg', '--json', 'outputs' ]);
  } catch {
    return; // Niri ещё не запущен / сессия завершается.
  }

  let outputs;
  try {
    outputs = JSON.parse(raw);
  } catch {
    return;
  }

  for (const [ name, out ] of Object.entries(outputs || {})) {
    if (!out || out.current_mode == null || !Array.isArray(out.modes)) continue;
    const current = out.modes[out.current_mode];
    if (!current) continue;
    if (current.refresh_rate >= MIN_60_MHZ && current.refresh_rate <= MAX_60_MHZ) continue;

    const target = pickMode(out.modes, current);
    if (!target) continue;

    const from = `${(current.refresh_rate / 1000).toFixed(3)}`;
    const mode = `${target.width}x${target.height}@${(target.refresh_rate / 1000).toFixed(3)}`;
    try {
      niri([ 'msg', 'output', name, 'mode', mode ]);
      console.error(`[win98-display60] ${name}: ${current.width}x${current.height}@${from} -> ${mode}`);
    } catch (err) {
      console.error(`[win98-display60] ${name}: не удалось включить ${mode}: ${err.message}`);
    }
  }
}

apply();
setInterval(apply, INTERVAL_MS);
