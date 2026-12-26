// node run.mjs MODULE.wasm test            checks goosedown in WebAssembly against the C zstd
// node run.mjs MODULE.wasm FILE...         times both, and ruzstd, in MB/s of what is not compressed
// Node has the same engine as Chrome.

import { readFileSync } from "node:fs";
import { basename } from "node:path";

const [wasm, ...args] = process.argv.slice(2);
const make = async () => (await WebAssembly.instantiate(readFileSync(wasm), {})).instance.exports;
const [C, GOOSE, RUZSTD] = [0, 1, 2];

// Memory may move when it grows, so views of it are made as they are needed.
const view = (z, at, n) => new Uint8Array(z.memory.buffer, at, n);
const same = (z, a, b, n) => Buffer.compare(view(z, a, n), view(z, b, n)) === 0;
const check = (ok, what) => {
  if (!ok) throw new Error(what);
};

async function test() {
  const z = await make();
  const most = 1 << 21;
  const [raw, packed, out] = [z.space(most), z.space(z.bound(most)), z.space(most)];
  let seed = 88172645463325252n;
  const random = (n) => {
    seed ^= (seed << 13n) & 0xffffffffffffffffn;
    seed ^= seed >> 7n;
    seed ^= (seed << 17n) & 0xffffffffffffffffn;
    return Number((seed >> 11n) % BigInt(n));
  };
  let [good, damaged, noticed] = [0, 0, 0];
  for (let i = 0; i < 400; i++) {
    const n = i < 100 ? i : random(i % 20 ? 1 << 15 : most);
    // Random bytes of few or many kinds, and pieces of what was before.
    const kinds = 1 + random(256);
    const bytes = view(z, raw, most);
    for (let at = 0; at < n; ) {
      const len = Math.min(n - at, 1 + random(random(2) ? 20 : 400));
      if (at > 0 && random(3)) {
        const back = 1 + random(Math.min(at, random(2) ? 20 : at));
        for (let k = 0; k < len; k++) bytes[at + k] = bytes[at + k - back];
      } else for (let k = 0; k < len; k++) bytes[at + k] = random(kinds);
      at += len;
    }
    for (const level of [1, 3, 19]) {
      const size = z.write(C, level, raw, n, packed, z.bound(most));
      check(size > 0 && z.read(GOOSE, packed, size, out, n) === n && same(z, raw, out, n), `reading ${n} at ${level}`);
      good++;
      // Whatever is wrong with it, it is an end or an error, and not a trap.
      for (let k = 0; k < 4; k++) {
        const at = packed + random(size);
        const was = view(z, at, 1)[0];
        view(z, at, 1)[0] = random(256);
        if (z.read(GOOSE, packed, size, out, n) < 0) noticed++;
        view(z, at, 1)[0] = was;
        damaged++;
      }
    }
    for (const level of [1, 3]) {
      const size = z.write(GOOSE, level, raw, n, packed, z.bound(most));
      for (const who of [C, GOOSE]) {
        view(z, out, n).fill(0);
        check(size > 0 && z.read(who, packed, size, out, n) === n && same(z, raw, out, n), `writing ${n} at ${level} for ${who}`);
      }
      good++;
    }
  }
  console.log(`${good} files right, ${noticed} of ${damaged} damaged ones refused and the others read without a trap`);
}

const mean = (v) => Math.exp(v.reduce((a, x) => a + Math.log(x), 0) / v.length).toFixed(3);

/// The best time of each, taking turns. The engine compiles in the background at first, so the first rounds do not count.
function race(run, whos, ms) {
  const least = whos.map(() => Infinity);
  const start = performance.now();
  for (let round = 0; round < 6 || performance.now() - start < ms; round++) {
    whos.forEach((who, i) => {
      if (who === RUZSTD && round > 4) return;
      const t = performance.now();
      run(who);
      const took = performance.now() - t;
      if (round > 1) least[i] = Math.min(least[i], took);
    });
  }
  return least;
}

async function time(files) {
  console.log(`WebAssembly in Node ${process.version}, ${process.arch}\n`);
  const [reading, writing] = [[], []];
  const lines = [[], []];
  for (const file of files) {
    const z = await make();
    const data = readFileSync(file);
    const n = data.length;
    const [raw, packed, out] = [z.space(n), z.space(z.bound(n)), z.space(n)];
    view(z, raw, n).set(data);
    const speed = (ms) => (n / ms / 1000).toFixed(0);
    for (const level of [1, 3, 19]) {
      const size = z.write(C, level, raw, n, packed, z.bound(n));
      const [c, ours, ru] = race((who) => check(z.read(who, packed, size, out, n) === n, `${file} ${who}`), [C, GOOSE, RUZSTD], 500);
      check(same(z, raw, out, n), file);
      reading.push(c / ours);
      lines[0].push(`| ${basename(file)} | ${level} | ${speed(c)} | ${speed(ours)} | ${speed(ru)} | ${(c / ours).toFixed(2)} |`);
    }
    for (const level of [1, 3]) {
      const sizes = [];
      const [c, ours] = race((who) => (sizes[who] = z.write(who, level, raw, n, packed, z.bound(n))), [C, GOOSE], 500);
      writing.push(c / ours);
      lines[1].push(`| ${basename(file)} | ${level} | ${speed(c)} | ${speed(ours)} | ${(c / ours).toFixed(2)} | ${(sizes[1] / sizes[0]).toFixed(3)} |`);
    }
  }
  console.log("| reading | level | C zstd | goosedown | ruzstd | goosedown / C |\n|---|---|---|---|---|---|");
  console.log(lines[0].join("\n"));
  console.log(`\nreading, goosedown / C, geometric mean: **${mean(reading)}**\n`);
  console.log("| writing | level | C zstd | goosedown | goosedown / C | size, goosedown / C |\n|---|---|---|---|---|---|");
  console.log(lines[1].join("\n"));
  console.log(`\nwriting, goosedown / C, geometric mean: **${mean(writing)}**\n`);
}

await (args[0] === "test" ? test() : time(args));
