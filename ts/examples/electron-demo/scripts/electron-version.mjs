#!/usr/bin/env node
// Print the Electron version, release mirror, or headers dist-url for a target platform.
//
// Linux and macOS use the official Electron version locked in ts/pnpm-lock.yaml.
// Windows (both x64 and ia32) uses Alex313031/electron-legacy so packaged apps
// keep running on legacy Windows releases (XP/Vista/7/8.1) as well as 10/11
// and retain 32-bit x86 builds dropped by upstream Electron 44.
//
// Usage:
//   node electron-version.mjs [--platform=linux|darwin|win32] [--mirror|--dist-url]
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const WIN32_LEGACY_VERSION = '44.12.2';
const WIN32_LEGACY_MIRROR = 'https://github.com/Alex313031/electron-legacy/releases/download/';
const WIN32_LEGACY_DIST_URL = 'https://thorium.rocks/electron-legacy/headers';
const OFFICIAL_DIST_URL = 'https://electronjs.org/headers';

let platform = '';
let mode = 'version';
for (const arg of process.argv.slice(2)) {
    if (arg.startsWith('--platform=')) {
        platform = arg.slice('--platform='.length);
    } else if (arg === '--mirror') {
        mode = 'mirror';
    } else if (arg === '--dist-url') {
        mode = 'dist-url';
    } else {
        console.error(`electron-version: unknown argument ${arg}`);
        process.exit(2);
    }
}

if (platform === 'win32' || platform === 'win64' || platform === 'windows') {
    if (mode === 'mirror') console.log(WIN32_LEGACY_MIRROR);
    else if (mode === 'dist-url') console.log(WIN32_LEGACY_DIST_URL);
    else console.log(WIN32_LEGACY_VERSION);
    process.exit(0);
}

if (mode === 'mirror') {
    process.exit(0);
}
if (mode === 'dist-url') {
    console.log(OFFICIAL_DIST_URL);
    process.exit(0);
}

const lock = readFileSync(
    resolve(dirname(fileURLToPath(import.meta.url)), '../../../pnpm-lock.yaml'),
    'utf8',
);
const importer = lock.split(/\n  (?=\S)/).find((s) => s.startsWith('examples/electron-demo:'));
const m = importer?.match(/\n {6}electron:\n {8}specifier: .*\n {8}version: (\d+\.\d+\.\d+)/);
if (!m) {
    console.error('electron-version: electron not found in the electron-demo importer');
    process.exit(1);
}
console.log(m[1]);
