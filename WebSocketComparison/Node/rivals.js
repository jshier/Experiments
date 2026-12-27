// `ws` for Node, and Node's own client:
//   node rivals.js memory                                    ws' receiver and sender alone
//   node rivals.js ws echo PORT [CERT KEY]
//   node rivals.js ws|node client PORT SIZE IN-FLIGHT CONNECTIONS [CA]
import fs from 'node:fs';
import https from 'node:https';
import WebSocketOfWs, { WebSocketServer, Receiver, Sender } from 'ws';

const [library, job, ...rest] = process.argv.slice(2);
const limit = 64 << 20;

if (library === 'memory') await memory();
else if (job === 'echo') echo(...rest);
else client(Number(rest[0]), Number(rest[1]), Number(rest[2]), Number(rest[3]), rest[4]);

function echo(port, cert, key) {
  const options = { maxPayload: limit, perMessageDeflate: false };
  let server;
  if (cert) {
    const secure = https.createServer({ cert: fs.readFileSync(cert), key: fs.readFileSync(key) });
    server = new WebSocketServer({ ...options, server: secure });
    secure.listen(Number(port), '127.0.0.1', () => console.log('ready'));
  } else server = new WebSocketServer({ ...options, port: Number(port), host: '127.0.0.1', backlog: 1024 }, () => console.log('ready'));
  server.on('connection', (socket) => {
    socket.on('error', () => {});
    socket.on('message', (data, isBinary) => socket.send(data, { binary: isBinary }));
  });
}

function client(port, size, inFlight, connections, ca) {
  const payload = Buffer.alloc(size, 0x61);
  const url = ca ? `wss://localhost:${port}/` : `ws://127.0.0.1:${port}/`;
  let left = connections;
  // (One after another: the system lets no more than 128 wait to be accepted.)
  const open = () => {
    if (left-- === 0) return;
    const socket = library === 'ws' ? new WebSocketOfWs(url, { perMessageDeflate: false, maxPayload: limit, ca: ca && fs.readFileSync(ca) }) : new WebSocket(url);
    socket.binaryType = 'arraybuffer';
    socket.onopen = () => {
      for (let j = 0; j < inFlight; j++) socket.send(payload);
      open();
    };
    socket.onmessage = (event) => {
      if (event.data.byteLength !== size) throw new Error('another size');
      socket.send(payload);
    };
    socket.onclose = () => { throw new Error('closed'); };
    socket.onerror = (event) => { throw event.error ?? new Error('failed'); };
  };
  open();
}

/// Counts of instructions can't be had from inside: `-`.
async function memory() {
  const key = Buffer.from([0x37, 0xfa, 0x21, 0x3d]);
  const measure = async (name, messages, setup, work) => {
    let least = Infinity;
    for (let round = 0; round < 6; round++) {
      const state = setup(), start = process.hrtime.bigint();
      await work(state);
      least = Math.min(least, Number(process.hrtime.bigint() - start) / messages);
    }
    console.log(`ws (Node)\t${name}\t${least.toFixed(1)}\t-`);
  };
  for (const size of [16, 125, 1024, 16384, 1 << 20]) {
    const batch = Math.max(1, Math.floor((256 * 1024) / (size + 14)));
    const repeat = Math.min(Math.max(Math.floor((16 << 20) / (size * batch)), 4), 20), messages = batch * repeat;
    for (const kind of ['binary', 'text']) {
      const payload = Buffer.alloc(size);
      let x = 0x9e3779b9;
      for (let i = 0; i < size; i++) {
        x ^= x << 13; x ^= x >>> 17; x ^= x << 5;
        payload[i] = kind === 'text' ? 'the quick brown fox jumps over it; '.charCodeAt(i % 35) : x;
      }
      for (const role of ['client', 'server']) {
        const masked = role === 'server';
        const frame = Buffer.concat(Sender.frame(Buffer.from(payload), { fin: true, rsv1: false, opcode: kind === 'text' ? 1 : 2, mask: masked, readOnly: false, maskBuffer: masked ? Buffer.alloc(4) : undefined, generateMask: (m) => key.copy(m) }));
        const input = Buffer.concat(Array(batch).fill(frame));
        await measure(`receive\t${role}\t${kind}\t${size}`, messages, () => Array.from({ length: repeat }, () => Buffer.from(input)), (buffers) => new Promise((done) => {
          const receiver = new Receiver({ isServer: masked, maxPayload: limit, allowSynchronousEvents: true });
          let total = 0;
          receiver.on('message', (data) => { total += data.length; if (total === size * messages) done(); });
          for (const buffer of buffers) receiver.write(buffer);
        }));
        const socket = { cork() {}, uncork() {}, write() {} };
        const sender = new Sender(socket);
        await measure(`send\t${role}\t${kind}\t${size}`, messages, () => {}, () => {
          for (let i = 0; i < messages; i++) sender.send(payload, { fin: true, binary: kind === 'binary', mask: role === 'client', compress: false }, undefined);
        });
      }
    }
  }
}
