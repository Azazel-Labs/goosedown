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
* It is on 64-bit systems only, as gosling is.
* Building it takes a C++ compiler for now, which builds Goose's own compiler.

The tests read what the C `zstd` writes at levels from -20 to 22, and damaged versions of it, and compare. What this
writes is read back by the C library. Where a Huffman stream does not end exactly where it should, this gives an error,
as the specification says to, and the C library sometimes does not.

## How fast it is

Run the `Bench` workflow for tables from GitHub's machines, over the Silesia corpus. To make them of your own files:

```
cargo run --release --example bench -- [--levels 1,3,19] [--read] [--write] FILE...
```

It takes turns between the C `zstd`, this and, for reading, `ruzstd`, on one thread, and the best run of each counts.

## License

Apache-2.0.
