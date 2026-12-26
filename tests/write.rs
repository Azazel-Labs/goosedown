//! What this writes, read by the C zstd and by the reader here.

use goosedown::{Level, compress, compress_bound, compress_with_checksum, decompress};

mod common;
use common::{Random, data};

fn check(raw: &[u8], what: &str) {
    for level in [Level::Fast, Level::Normal] {
        let packed = compress(raw, level);
        assert!(packed.len() <= compress_bound(raw.len()), "{what}, {level:?}");
        match zstd::bulk::decompress(&packed, raw.len()) {
            Ok(back) => assert!(back == raw, "{what}, {level:?}: C reads something else"),
            Err(e) => panic!("{what}, {level:?}: C says {e}"),
        }
        assert!(
            decompress(&packed).as_deref() == Ok(raw),
            "{what}, {level:?}: we read something else"
        );
    }
}

#[test]
fn every_size() {
    for n in (0..400).chain([
        1000, 1023, 1024, 1025, 16383, 16384, 16385, 65791, 65792, 131071, 131072, 131073,
    ]) {
        for seed in 0..4 {
            check(&data(seed * 1000 + n as u64, n), &format!("size {n}, seed {seed}"));
        }
    }
}

#[test]
fn many() {
    let rounds = std::env::var("ROUNDS")
        .ok()
        .and_then(|n| n.parse().ok())
        .unwrap_or(3000);
    let mut r = Random(5);
    for seed in 0..rounds {
        let most = if seed % 40 == 0 { 1_500_000 } else { 30_000 };
        check(&data(seed, r.below(most)), &format!("seed {seed}"));
    }
}

#[test]
fn of_one_kind() {
    let mut r = Random(9);
    for n in [1, 30, 64, 5000, 300_000] {
        check(&vec![7; n], "one byte");
        check(&(0..n).map(|_| r.next() as u8).collect::<Vec<_>>(), "all random");
        check(&(0..n).map(|i| i as u8).collect::<Vec<_>>(), "counting");
        for bits in 1..8 {
            check(
                &(0..n).map(|_| r.next() as u8 & ((1 << bits) - 1)).collect::<Vec<_>>(),
                "few bits",
            );
        }
        // Very uneven, for codes that have to be cut to eleven bits.
        check(
            &(0..n)
                .map(|_| (r.next() | 1 << 40).trailing_zeros() as u8 * 5)
                .collect::<Vec<_>>(),
            "uneven",
        );
        // Matches far away, and long ones.
        let one: Vec<u8> = (0..n).map(|_| r.next() as u8).collect();
        check(&[&one[..], &one, &[1, 2, 3], &one].concat(), "copies");
    }
}

#[test]
fn checksum() {
    for n in [0, 1, 31, 32, 100, 200_000] {
        let raw = data(n as u64, n);
        let mut packed = compress_with_checksum(&raw, Level::Normal);
        assert!(zstd::bulk::decompress(&packed, n).unwrap() == raw);
        let end = packed.len() - 1;
        packed[end] ^= 1;
        assert!(zstd::bulk::decompress(&packed, n).is_err());
    }
}
