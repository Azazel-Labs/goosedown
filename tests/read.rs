//! What the C zstd writes, read back.

use goosedown::{Error, decompress, decompress_into, decompressed_size};
use std::io::Write;

struct Random(u64);
impl Random {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0.wrapping_mul(0x2545F4914F6CDD1D)
    }
    fn below(&mut self, n: usize) -> usize {
        ((self.next() >> 32) as usize * n) >> 32
    }
}

/// Bytes of many kinds: even ones, skewed ones, runs, words, numbers, copies of what came before.
fn data(seed: u64, n: usize) -> Vec<u8> {
    let mut r = Random(seed.wrapping_mul(0x9E3779B97F4A7C15) | 1);
    let mut out = Vec::with_capacity(n);
    let words: Vec<Vec<u8>> = (0..300)
        .map(|_| (0..2 + r.below(9)).map(|_| b'a' + r.below(26) as u8).collect())
        .collect();
    let mut kind = r.below(7);
    while out.len() < n {
        if r.below(40) == 0 {
            kind = r.below(7);
        }
        match kind {
            0 => out.extend((0..r.below(500)).map(|_| r.next() as u8)),
            1 => out.extend((0..r.below(500)).map(|_| (r.next() & r.next() & r.next()) as u8)),
            2 => {
                let b = r.next() as u8;
                let n = r.below(3000);
                out.extend(std::iter::repeat_n(b, n));
            }
            3 => {
                for _ in 0..r.below(60) {
                    let k = r.below(300);
                    out.extend(&words[k * k / 300]);
                    out.push(b' ');
                }
            }
            4 => write!(out, "{},", r.next() >> r.below(60)).unwrap(),
            5 => {
                // A repeat with a short period, or a long copy from anywhere.
                if out.is_empty() {
                    out.push(1);
                }
                let back = 1 + if r.below(2) == 0 {
                    r.below(20.min(out.len()))
                } else {
                    r.below(out.len())
                };
                for _ in 0..r.below(400) {
                    out.push(out[out.len() - back]);
                }
            }
            _ => out.extend((0..r.below(300)).map(|i| (i / 3) as u8)),
        }
    }
    out.truncate(n);
    out
}

fn c(src: &[u8], level: i32) -> Vec<u8> {
    zstd::bulk::compress(src, level).unwrap()
}

#[test]
fn every_size_and_level() {
    let mut sizes: Vec<usize> = (0..70).collect();
    sizes.extend([
        100, 255, 256, 257, 1000, 1023, 1024, 4096, 10_000, 65_791, 65_792, 131_071, 131_072, 131_073, 300_000,
        1_500_000,
    ]);
    for (i, &n) in sizes.iter().enumerate() {
        for level in [-20, -5, -1, 1, 3, 6, 9, 13, 16, 19, 22] {
            let raw = data((i * 100) as u64 + level as u64 % 50, n);
            let packed = c(&raw, level);
            assert_eq!(decompressed_size(&packed), Ok(n));
            assert!(
                decompress(&packed).as_deref() == Ok(&raw[..]),
                "size {n}, level {level}"
            );
        }
    }
}

#[test]
fn many_small_ones() {
    for seed in 0..3000 {
        let raw = data(seed, (seed * 7 % 9000) as usize);
        let packed = c(&raw, (seed % 22) as i32 + 1);
        assert!(decompress(&packed).as_deref() == Ok(&raw[..]), "seed {seed}");
    }
}

#[test]
fn streamed_with_checksum_and_no_size() {
    for seed in 0..60 {
        let raw = data(seed, 40_000 + seed as usize * 9000);
        let mut w = zstd::Encoder::new(Vec::new(), 1 + seed as i32 % 19).unwrap();
        w.include_checksum(true).unwrap();
        for part in raw.chunks(1 + seed as usize * 700) {
            w.write_all(part).unwrap();
            if seed % 5 == 0 {
                w.flush().unwrap();
            }
        }
        let mut packed = w.finish().unwrap();
        assert!(decompress(&packed).as_deref() == Ok(&raw[..]), "seed {seed}");
        let end = packed.len() - 1;
        packed[end] ^= 1;
        assert_eq!(decompress(&packed), Err(Error::Checksum));
    }
}

#[test]
fn frames_in_a_row() {
    let (a, b) = (data(1, 5000), data(2, 200_000));
    let mut packed = c(&a, 3);
    packed.extend([0x53, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 9, 9, 9]);
    packed.extend(c(&b, 5));
    assert_eq!(decompress(&packed).unwrap(), [a, b].concat());
}

#[test]
fn errors() {
    assert_eq!(decompress(b""), Err(Error::Truncated));
    assert_eq!(decompress(b"hello, world"), Err(Error::Magic));
    let raw = data(3, 100_000);
    let packed = c(&raw, 3);
    assert_eq!(decompress_into(&packed, &mut vec![0; 99_999]), Err(Error::TooSmall));
    for n in 0..packed.len() {
        assert!(decompress(&packed[..n]).is_err());
    }
}

/// Damaged input is an error or other output, and never a panic. Where the C reads it too, it is the same.
#[test]
fn damaged() {
    let rounds = std::env::var("ROUNDS")
        .ok()
        .and_then(|n| n.parse().ok())
        .unwrap_or(20_000);
    let mut r = Random(77);
    let (mut same, mut both_fail) = (0, 0);
    for seed in 0..rounds {
        let raw = data(seed % 500, 20 + r.below(if seed % 50 == 0 { 200_000 } else { 6000 }));
        let mut packed = c(&raw, 1 + r.below(19) as i32);
        for _ in 0..1 + r.below(4) {
            let at = r.below(packed.len());
            packed[at] = if r.below(2) == 0 {
                r.next() as u8
            } else {
                packed[at] ^ (1 << r.below(8))
            };
        }
        let room = raw.len() + 1000;
        let mut ours = vec![0; room];
        let ours = decompress_into(&packed, &mut ours).map(|n| ours[..n].to_vec());
        let theirs = zstd::bulk::decompress(&packed, room);
        match (ours, theirs) {
            (Ok(a), Ok(b)) => {
                assert!(a == b, "seed {seed}: both read it, and differ");
                same += 1;
            }
            (Err(_), Err(_)) => both_fail += 1,
            (Ok(_), Err(e)) => println!("seed {seed}: only we read it; C says {e}"),
            (Err(e), Ok(_)) => println!("seed {seed}: only C reads it; we say {e}"),
        }
    }
    println!("{same} read the same, {both_fail} refused by both, of {rounds}");
}
