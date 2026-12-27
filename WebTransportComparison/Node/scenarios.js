// The scenarios of Rust/src/scenarios.rs by the browsers' API, for Chrome's own WebTransport and Node's package.
// `host`: WebTransport, start() and end(result) around what's measured (awaited), now() in milliseconds, and `breathe` if
// the library takes datagrams without end: { every, pause() }.
export async function run(host, o) {
  const encoder = new TextEncoder();
  const connect = async (path) => {
    const options = o.hash ? { serverCertificateHashes: [{ algorithm: 'sha-256', value: Uint8Array.from(o.hash.match(/../g), (h) => parseInt(h, 16)) }] } : {};
    const session = new host.WebTransport(o.url + path, { ...options, ...host.options });
    // (Said by whoever waits; not twice.)
    session.closed.catch(() => {});
    await session.ready;
    return session;
  };
  const datagrams = (session) => {
    const d = session.datagrams;
    // Room for what comes at once; what goes out may wait 10 s before it is dropped for its age.
    try { d.incomingHighWaterMark = 100_000; d.outgoingMaxAge = 10_000; } catch {}
    return { reader: d.readable.getReader(), writer: (d.createWritable?.() ?? d.writable).getWriter() };
  };
  const u64 = (...values) => {
    const view = new DataView(new ArrayBuffer(8 * values.length));
    values.forEach((v, i) => view.setBigUint64(8 * i, BigInt(v)));
    return new Uint8Array(view.buffer);
  };
  const number = (bytes) => Number(new DataView(bytes.buffer, bytes.byteOffset).getBigUint64(0));
  // Everything to the stream's end; the bytes themselves if they're wanted.
  const drain = async (stream, parts) => {
    const reader = stream.getReader();
    let total = 0;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return total;
      total += value.byteLength;
      parts?.push(value);
    }
  };
  const answer = async (stream) => {
    const parts = [];
    await drain(stream, parts);
    const all = new Uint8Array(parts.reduce((n, p) => n + p.byteLength, 0));
    parts.reduce((at, p) => (all.set(p, at), at + p.byteLength), 0);
    return all;
  };
  const say = async (stream, ...chunks) => {
    const writer = stream.writable.getWriter();
    for (const c of chunks) { await writer.ready; writer.write(c).catch(() => {}); }
    await writer.close();
  };
  const exchange = async (session, payload) => {
    const stream = await session.createBidirectionalStream();
    const said = say(stream, payload);
    const total = await drain(stream.readable);
    await said;
    if (total !== payload.byteLength) throw new Error(`${total} bytes back`);
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const { scenario } = o;
  // `work` gives { operations, until, trips, lost }.
  const measured = async (name, work) => {
    await host.start();
    const start = host.now(), r = await work(), end = r.until ?? host.now();
    let p50 = '-', p99 = '-';
    if (r.trips) {
      r.trips.sort((a, b) => a - b);
      [p50, p99] = [0.5, 0.99].map((p) => (r.trips[Math.floor((r.trips.length - 1) * p)] * 1000).toFixed(1));
    }
    await host.end({ scenario: name, operations: r.operations, seconds: (end - start) / 1000, p50, p99, lost: r.lost ?? '-' });
  };
  const times = async (count, work) => {
    const trips = [];
    for (let i = 0; i < count; i++) { const since = host.now(); await work(i); trips.push(host.now() - since); }
    return trips;
  };

  if (scenario === 'echo') {
    const session = await connect('/echo');
    const stream = await session.createBidirectionalStream();
    const said = say(stream, encoder.encode('hello'));
    const back = new TextDecoder().decode(await answer(stream.readable));
    await said;
    const { reader, writer } = datagrams(session);
    await writer.write(encoder.encode('datagram'));
    const d = await Promise.race([reader.read(), sleep(1000).then(() => ({}))]);
    await host.say(`echo\tstream ${back === 'hello' ? 'ok' : 'WRONG'}\tdatagram ${d.value && new TextDecoder().decode(d.value) === 'datagram' ? 'ok' : 'LOST'}`);
  } else if (scenario === 'setup') {
    const count = o.count ?? 200;
    const visit = async () => { const s = await connect('/echo'); return s; };
    for (let i = 0; i < Math.max(1, Math.min(count / 10, 20)); i++) (await visit()).close();
    await measured(scenario, async () => {
      const trips = [];
      for (let i = 0; i < count; i++) { const since = host.now(), s = await visit(); trips.push(host.now() - since); s.close(); }
      return { operations: count, trips };
    });
  } else if (scenario === 'datagram-trip') {
    const count = o.count ?? 10_000, size = o.size ?? 32, { reader, writer } = datagrams(await connect('/echo'));
    let lost = 0, reading;
    const trip = async (i) => {
      const d = new Uint8Array(size).fill(0x61);
      d.set(u64(i));
      for (;;) {
        await writer.write(d);
        let timer;
        const late = new Promise((r) => { timer = setTimeout(r, 100, null); });
        for (;;) {
          reading ??= reader.read();
          const r = await Promise.race([reading, late]);
          if (!r) { lost++; break; }
          reading = undefined;
          if (number(r.value) === i) { clearTimeout(timer); return; }
        }
      }
    };
    await times(count / 10, trip);
    lost = 0;
    await measured(scenario, async () => { const trips = await times(count, (i) => trip(count + i)); return { operations: count, trips, lost }; });
  } else if (scenario === 'stream-trip') {
    const count = o.count ?? 10_000, payload = new Uint8Array(o.size ?? 32).fill(0x61), session = await connect('/echo');
    await times(count / 10, () => exchange(session, payload));
    await measured(scenario, async () => ({ operations: count, trips: await times(count, () => exchange(session, payload)) }));
  } else if (scenario === 'message-trip') {
    const count = o.count ?? 10_000, payload = new Uint8Array(o.size ?? 32).fill(0x61);
    const stream = await (await connect('/echo')).createBidirectionalStream();
    const writer = stream.writable.getWriter(), reader = stream.readable.getReader();
    const trip = async () => {
      // (A write is done when the library has it, which nobody has to wait for.)
      writer.write(payload.slice()).catch(() => {});
      for (let n = 0; n < payload.length;) n += (await reader.read()).value.byteLength;
    };
    await times(count / 10, trip);
    await measured(scenario, async () => ({ operations: count, trips: await times(count, trip) }));
  } else if (scenario === 'streams') {
    const count = o.count ?? 20_000, payload = new Uint8Array(o.size ?? 1024).fill(0x61), session = await connect('/echo');
    const all = async (n) => { let started = 0; await Promise.all(Array.from({ length: o.parallel ?? 100 }, async () => { while (started++ < n) await exchange(session, payload); })); };
    await all(count / 10);
    await measured(scenario, async () => { await all(count); return { operations: count }; });
  } else if (scenario === 'download' || scenario === 'upload') {
    const count = o.count ?? 256 << 20, parallel = o.parallel ?? 1, down = scenario === 'download', session = await connect(down ? '/source' : '/sink');
    const chunk = new Uint8Array(64 << 10).fill(0x61);
    const all = (bytes) => Promise.all(Array.from({ length: parallel }, async () => {
      const share = Math.floor(bytes / parallel), stream = await session.createBidirectionalStream();
      if (down) {
        const said = say(stream, u64(share)), total = await drain(stream.readable);
        await said;
        if (total !== share) throw new Error(`${total} of ${share}`);
      } else {
        const writer = stream.writable.getWriter();
        for (let left = share; left > 0; left -= chunk.length) { await writer.ready; writer.write(left < chunk.length ? chunk.subarray(0, left) : chunk).catch(() => {}); }
        const ended = writer.close(), told = number(await answer(stream.readable));
        await ended;
        if (told !== share) throw new Error(`${told} of ${share}`);
      }
    }));
    await all(count / 8);
    await measured(`${scenario}-${parallel}`, async () => { await all(count); return { operations: Math.floor(count / parallel) * parallel }; });
  } else if (scenario === 'datagrams-in') {
    const count = o.count ?? 100_000, size = o.size ?? 1000, session = await connect('/datagram-source'), { reader } = datagrams(session);
    let reading;
    const all = async (n) => {
      const stream = await session.createBidirectionalStream();
      let ended = false, got = 0, seen = -1, until = host.now(), quiet;
      const said = say(stream, u64(n, size));
      drain(stream.readable).then(() => { ended = true; });
      await said;
      const over = new Promise((r) => { quiet = setInterval(() => { if (ended && got === seen) r(null); seen = got; }, 50); });
      while (got < n) {
        reading ??= reader.read();
        const r = await Promise.race([reading, over]);
        if (!r) break;
        reading = undefined;
        if (r.value.byteLength !== size) continue;
        if (++got % 64 === 0 || got === n) until = host.now();
      }
      clearInterval(quiet);
      return { operations: got, until, lost: n - got };
    };
    await all(count / 10);
    await measured(scenario, () => all(count));
  } else if (scenario === 'datagrams-out') {
    const count = o.count ?? 100_000, payload = new Uint8Array(o.size ?? 1000).fill(0x61), session = await connect('/datagram-sink'), { writer } = datagrams(session);
    // The server's count once all are there (`whole`) or it hasn't grown for 100 ms, and when it was first told.
    const all = async (n, whole) => {
      for (let i = 0; i < n; i++) {
        await writer.write(payload);
        if (host.breathe && i % host.breathe.every === 0) await host.breathe.pause();
      }
      let told = 0, until = host.now();
      while (told < whole && host.now() - until < 100) {
        const stream = await session.createBidirectionalStream();
        await stream.writable.getWriter().close();
        const now = number(await answer(stream.readable));
        if (now !== told) [told, until] = [now, host.now()];
        if (told < whole) await sleep(5);
      }
      return { told, until };
    };
    const before = (await all(count / 10, count / 10)).told;
    await measured(scenario, async () => { const { told, until } = await all(count, before + count); return { operations: told - before, until, lost: Math.max(0, count - (told - before)) }; });
  } else throw new Error(`no scenario ${scenario}`);
}
