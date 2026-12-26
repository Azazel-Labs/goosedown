# goosedown

An experiment: [Zstandard](https://datatracker.ietf.org/doc/html/rfc8878) written from its specification in
[Goose](https://github.com/aardappel/goose), and compiled into a Rust crate by
[gosling](https://github.com/Azazel-Labs/gosling). There is no C in what it builds to. The question is whether that can
be as fast as the C `zstd`, or faster.

```rust
let packed = goosedown::compress(&raw, goosedown::Level::Normal);
let raw = goosedown::decompress(&packed)?;
```

## Where it is

* It reads `.zst`: all block and table types, frames in a row, skippable frames, checksums. Not dictionaries.
* It writes at two levels, which are like the C library's 1 and 3.
* It runs on 64-bit systems and in WebAssembly. `web/` has a module to try, and to time, in Node.
* Building it takes a C++ compiler for now, which builds Goose's own compiler.

The tests read what the C `zstd` writes at levels from -20 to 22, and damaged versions of it, and compare. What this
writes is read back by the C library. Where a Huffman stream does not end exactly where it should, this gives an error,
as the specification says to, and the C library sometimes does not.

## How fast it is

So far: not faster than the C library on Linux, a little faster on Windows, and mostly faster at reading in WebAssembly.
This is its speed divided by the C library's, on one thread, so above 1 is faster. It is the geometric mean over the 12
files of the Silesia corpus, on GitHub's machines, on 2026-12-26. The same code varies by up to 15% from run to run.

| | reading | writing, level 1 | writing, level 3 |
|---|---|---|---|
| Linux, x86-64 | 0.87 | 0.86 | 0.96 |
| Linux, ARM | 0.96 | 0.85 | 0.93 |
| Windows, x86-64 | 1.04 | 1.02 | 1.08 |

| in Node | reading | writing, both levels |
|---|---|---|
| WebAssembly, on x86-64 | 0.96 | 0.98 |
| WebAssembly with SIMD, on x86-64 | 1.10 | 0.97 |
| WebAssembly, on ARM | 1.20 | 0.99 |
| WebAssembly with SIMD, on ARM | 1.24 | 0.99 |

What it writes is 0.2% to 0.3% larger than what the C library does. Outside of WebAssembly it reads 3.5 to 4 times as
fast as `ruzstd`, which is written in Rust.

Run the `Bench` workflow for the tables behind this. To make them of your own files:

```
cargo run --release --example bench -- [--levels 1,3,19] [--read] [--write] FILE...
```

It takes turns between the C `zstd`, this and, for reading, `ruzstd`, on one thread, and the best run of each counts.

## License

Apache-2.0.
