// @fails-components/webtransport's client on Node (Google's quiche, on Node's event loop).
import { WebTransport, quicheLoaded } from '@fails-components/webtransport';
import { line, options, used } from './common.js';
import { run } from './scenarios.js';

const name = 'fails-components (Node)', o = options('node Node/node.js');
await quicheLoaded;
let before;
await run({
  WebTransport,
  now: () => performance.now(),
  // Its datagram writer neither waits nor tells when quiche has too many (it drops them): the event loop gets a turn after each, and most are lost all the same.
  breathe: { every: 1, pause: () => new Promise((r) => setImmediate(r)) },
  start: () => { before = used([process.pid]); },
  end: (r) => { console.log(line(name, r, used([process.pid], before))); },
  say: (text) => { console.log(`${name}\t${text}`); },
}, o).catch((e) => { console.error(`${o.scenario}: ${e?.stack ?? e}`); process.exit(1); });
process.exit(0);
