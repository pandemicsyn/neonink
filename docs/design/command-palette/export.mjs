// Build an offline copy without a server or package install.
// node docs/design/command-palette/export.mjs > ~/Downloads/Neon-Ink-Command-Palette.html
import { readFileSync } from 'node:fs';
const read = (file, encoding = 'utf8') => readFileSync(new URL(file, import.meta.url), encoding);
const data = (file, type) => 'data:' + type + ';base64,' + read(file, 'base64');
const logo = '../../../site/src/assets/logo.svg';
const sky = '../../../demo/Field%20Notes/Iceland/sky.png';
const font = 'instrument-serif-latin-400-normal.woff2';
const name = process.argv.includes('--conversation') ? 'conversation' :
  process.argv.includes('--saved') ? 'saved' : 'palette';
const css = read(name + '.css')
  .replaceAll(sky, data(sky, 'image/png'))
  .replaceAll(font, data(font, 'font/woff2'));
let html = read(name === 'palette' ? 'index.html' : name + '.html')
  .replaceAll(logo, data(logo, 'image/svg+xml'))
  .replace(
    /<link rel="stylesheet" href="(?:palette|saved|conversation)\.css"\s*\/?>/,
    () => '<style>\n/* ' + read('OFL.txt') + ' */\n' + css + '</style>'
  )
  .replace(/<script src="(shared|saved|palette|conversation)\.js"><\/script>/g, (_, name) =>
    '<script>\n' + read(name + '.js') + '</script>'
  );
if (process.argv.includes('--inline'))
  html = html.replace('<html lang="en">', '<html lang="en" class="embedded">');
if (
  !html.includes('<style>') ||
  !html.includes('<script>') ||
  /(?:src|href)="(?!data:)|url\(["']?(?!data:|["'])[^)]*\)/.test(html)
) {
  throw new Error('The study has an external dependency. Check the asset paths before sharing.');
}
process.stdout.write(html);
