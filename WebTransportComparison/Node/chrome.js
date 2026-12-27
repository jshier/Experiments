// Chrome's own WebTransport: headless, with a profile of its own that's deleted after, on a page that runs scenarios.js and posts what it finds.
// What's told of CPU and memory is all of Chrome's processes together.
import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import http from 'node:http';
import { line, options, root, used } from './common.js';

const o = options('node Node/chrome.js');
const program = process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const profile = mkdtempSync(`${root}.build/chrome-`);
let chrome, before;

function family() {
  const children = new Map(), all = [chrome.pid];
  for (const row of execFileSync('ps', ['-axo', 'pid=,ppid='], { encoding: 'utf8' }).trim().split('\n')) {
    const [pid, parent] = row.trim().split(/\s+/).map(Number);
    children.set(parent, [...(children.get(parent) ?? []), pid]);
  }
  for (const pid of all) all.push(...(children.get(pid) ?? []));
  return all;
}
function leave(code) {
  chrome.removeAllListeners('exit');
  chrome.on('exit', () => {
    // (Its helpers write for a moment after it.)
    rmSync(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    process.exit(code);
  });
  chrome.kill();
}

const page = `<!doctype html><meta charset="utf-8"><script type="module">
import { run } from './scenarios.js';
const post = (path, body) => fetch(path, { method: 'POST', body: JSON.stringify(body) });
run({ WebTransport, now: () => performance.now(), start: () => post('/start'), end: (r) => post('/end', r), say: (t) => post('/say', t) }, ${JSON.stringify(o)})
  .then(() => post('/done'), (e) => post('/failed', String(e?.stack ?? e) + (e?.source ? ' (' + e.source + ')' : '')));
</script>`;

const server = http.createServer(async (request, response) => {
  // Isolated, the page's clock counts in 5 microseconds rather than 100.
  const headers = { 'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp' };
  let body = '';
  for await (const part of request) body += part;
  const said = body ? JSON.parse(body) : undefined;
  const version = () => `Chrome ${execFileSync(program, ['--version'], { encoding: 'utf8' }).match(/\d+/)[0]}`;
  switch (request.url) {
    case '/': response.writeHead(200, { ...headers, 'Content-Type': 'text/html' }).end(page); return;
    case '/scenarios.js': response.writeHead(200, { ...headers, 'Content-Type': 'text/javascript' }).end(readFileSync(`${root}Node/scenarios.js`)); return;
    case '/start': before = used(family()); break;
    case '/end': { const after = used(family(), before); console.log(line(version(), said, after)); break; }
    case '/say': console.log(`${version()}\t${said}`); break;
    case '/done': response.end(); leave(0); return;
    case '/failed': console.error(`${o.scenario}: ${said}`); response.end(); leave(1); return;
    default: response.writeHead(404);
  }
  response.end();
});
let port = 29290;
server.on('error', (e) => { if (e.code === 'EADDRINUSE' && port < 29299) server.listen(++port, '127.0.0.1'); else throw e; });
server.on('listening', () => {
  chrome = spawn(program, ['--headless=new', `--user-data-dir=${profile}`, '--no-first-run', '--no-default-browser-check', '--disable-background-networking', '--disable-component-update', '--disable-sync', '--disable-extensions',
    '--use-mock-keychain', '--metrics-recording-only', '--disable-renderer-backgrounding', `http://127.0.0.1:${port}/`], { stdio: process.env.CHROME_LOG ? 'inherit' : 'ignore' });
  chrome.on('exit', (code) => { console.error(`Chrome left: ${code}`); process.exit(1); });
});
process.on('SIGTERM', () => leave(1)).on('SIGINT', () => leave(1));
server.listen(port, '127.0.0.1');
