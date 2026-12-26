//! `bench [--levels 1,3,19] [--ms 700] [--read] [--write] FILE...`: how fast each reads what the C zstd wrote, and how
//! fast each writes, in MB/s of what is not compressed. They take turns, so that a machine that slows down does so for
//! all, and the best run of each counts. One thread.

use goosedown::Level;
use std::hint::black_box;
use std::io::Read;
use std::time::{Duration, Instant};

/// Runs each in turn for a while, and gives the MB/s of the best run of each.
fn race<const N: usize>(bytes: usize, ms: u64, mut run: impl FnMut(usize)) -> [f64; N] {
    let mut least = [Duration::MAX; N];
    let start = Instant::now();
    let mut round = 0;
    while round < 5 || start.elapsed() < Duration::from_millis(ms) {
        for (i, least) in least.iter_mut().enumerate() {
            // The third is slow, and only there for comparison.
            if i == 2 && round >= 3 {
                continue;
            }
            let t = Instant::now();
            run(i);
            *least = t.elapsed().min(*least);
        }
        round += 1;
    }
    least.map(|t| bytes as f64 / t.as_secs_f64() / 1e6)
}

fn mean(name: &str, ratios: &[f64]) {
    let sum: f64 = ratios.iter().map(|r| r.ln()).sum();
    println!(
        "\n{name}, geometric mean: **{:.3}**\n",
        (sum / ratios.len() as f64).exp()
    );
}

fn main() {
    let mut files = Vec::new();
    let mut levels = vec![1, 3, 19];
    let mut ms = 700;
    let (mut read, mut write) = (false, false);
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--levels" => levels = args.next().unwrap().split(',').map(|l| l.parse().unwrap()).collect(),
            "--ms" => ms = args.next().unwrap().parse().unwrap(),
            "--read" => read = true,
            "--write" => write = true,
            _ => files.push(a),
        }
    }
    let files: Vec<(String, Vec<u8>)> = files
        .iter()
        .map(|f| {
            (
                f.rsplit(['/', '\\']).next().unwrap().to_string(),
                std::fs::read(f).unwrap(),
            )
        })
        .collect();
    println!("{} {}\n", std::env::consts::OS, std::env::consts::ARCH);

    if read || !write {
        println!("| reading | level | size | C zstd | goosedown | ruzstd | goosedown / C |");
        println!("|---|---|---|---|---|---|---|");
        let mut ratios = Vec::new();
        for (name, raw) in &files {
            for &level in &levels {
                let packed = zstd::bulk::compress(raw, level).unwrap();
                let mut out = vec![0u8; raw.len()];
                let mut d = zstd::bulk::Decompressor::new().unwrap();
                let [c, ours, ru] = race(raw.len(), ms, |i| {
                    match i {
                        0 => assert_eq!(d.decompress_to_buffer(&packed, &mut out[..]).unwrap(), raw.len()),
                        1 => assert_eq!(goosedown::decompress_into(&packed, &mut out).unwrap(), raw.len()),
                        _ => {
                            let mut r = &packed[..];
                            ruzstd::decoding::StreamingDecoder::new(&mut r)
                                .unwrap()
                                .read_exact(&mut out)
                                .unwrap()
                        }
                    }
                    black_box(&mut out);
                });
                assert!(goosedown::decompress(&packed).unwrap() == *raw);
                ratios.push(ours / c);
                println!(
                    "| {name} | {level} | {} | {c:.0} | {ours:.0} | {ru:.0} | {:.2} |",
                    raw.len(),
                    ours / c
                );
            }
        }
        mean("reading, goosedown / C", &ratios);
    }

    if write || !read {
        println!(
            "| writing | level | C zstd | goosedown | goosedown / C | C's size | goosedown's size | goosedown / C |"
        );
        println!("|---|---|---|---|---|---|---|---|");
        let mut means = Vec::new();
        for (level, ours) in [(1, Level::Fast), (3, Level::Normal)] {
            let (mut speeds, mut sizes) = (Vec::new(), Vec::new());
            for (name, raw) in &files {
                let mut c = zstd::bulk::Compressor::new(level).unwrap();
                let mut size = [0; 2];
                let [theirs, mine] = race(raw.len(), ms, |i| {
                    let out = if i == 0 {
                        c.compress(raw).unwrap()
                    } else {
                        goosedown::compress(raw, ours)
                    };
                    size[i] = black_box(out).len();
                });
                assert!(zstd::bulk::decompress(&goosedown::compress(raw, ours), raw.len()).unwrap() == *raw);
                let (speed, more) = (mine / theirs, size[1] as f64 / size[0] as f64);
                speeds.push(speed);
                sizes.push(more);
                println!(
                    "| {name} | {level} | {theirs:.0} | {mine:.0} | {speed:.2} | {} | {} | {more:.3} |",
                    size[0], size[1]
                );
            }
            means.push((format!("writing at level {level}, speed, goosedown / C"), speeds));
            means.push((format!("writing at level {level}, size, goosedown / C"), sizes));
        }
        for (name, ratios) in &means {
            mean(name, ratios);
        }
    }
}
