//! Things to compress.

use std::io::Write;

pub struct Random(pub u64);
impl Random {
    pub fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0.wrapping_mul(0x2545F4914F6CDD1D)
    }
    pub fn below(&mut self, n: usize) -> usize {
        ((self.next() >> 32) as usize * n) >> 32
    }
}

/// Bytes of many kinds: even ones, skewed ones, runs, words, numbers, copies of what came before.
pub fn data(seed: u64, n: usize) -> Vec<u8> {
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
