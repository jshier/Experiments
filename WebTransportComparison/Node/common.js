import { createRequire } from 'node:module';
import { parseArgs } from 'node:util';

export const root = new URL('../', import.meta.url).pathname;
export const usage = createRequire(import.meta.url)(`${root}.build/bin/usage.node`);

export function options(program) {
  const text = { type: 'string' };
  const { values, positionals } = parseArgs({ allowPositionals: true, options: { url: text, count: text, size: text, parallel: text, 'certificate-hash': text } });
  if (positionals.length !== 1 || !values.url || !values['certificate-hash']) {
    console.error(`${program} SCENARIO --url https://127.0.0.1:PORT --certificate-hash HEX [--count N] [--size B] [--parallel P]`);
    process.exit(2);
  }
  const number = (v) => (v === undefined ? undefined : Number(v));
  return { scenario: positionals[0], url: values.url.replace(/\/$/, ''), hash: values['certificate-hash'], count: number(values.count), size: number(values.size), parallel: number(values.parallel) };
}

/// What these processes have used since `before`: CPU seconds, instructions, cycles; and their peak footprints.
export function used(pids, before) {
  const total = [0, 0, 0, 0];
  for (const pid of pids) usage(pid).forEach((v, i) => { total[i] += v; });
  return before ? total.map((v, i) => (i < 3 ? v - before[i] : v)) : total;
}

export function line(name, r, [cpu, instructions, cycles, peak]) {
  return [name, r.scenario, r.operations, r.seconds.toFixed(6), cpu.toFixed(6), instructions, cycles, peak, r.p50, r.p99, r.lost].join('\t');
}
