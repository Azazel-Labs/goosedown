//! `bench [--levels 1,3,19] [--ms 700] FILE...`: how fast each reads what the C zstd wrote, in MB/s of output.
//! They take turns, so that a machine that slows down does so for all, and the best run of each counts.

use std::hint::black_box;
use std::io::Read;
use std::time::{Duration, Instant};

fn main() {
    let mut files = Vec::new();
    let mut levels = vec![1, 3, 19];
    let mut ms = 700;
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--levels" => levels = args.next().unwrap().split(',').map(|l| l.parse().unwrap()).collect(),
            "--ms" => ms = args.next().unwrap().parse().unwrap(),
            _ => files.push(a),
        }
    }
    println!("| file | level | size | ratio | C zstd | goosedown | ruzstd | goosedown / C |");
    println!("|---|---|---|---|---|---|---|---|");
    let (mut sum, mut n) = (0.0, 0);
    for file in &files {
        let raw = std::fs::read(file).unwrap();
        let name = file.rsplit(['/', '\\']).next().unwrap();
        for &level in &levels {
            let packed = zstd::bulk::compress(&raw, level).unwrap();
            let mut out = vec![0u8; raw.len()];
            let mut d = zstd::bulk::Decompressor::new().unwrap();
            let mut least = [Duration::MAX; 3];
            let start = Instant::now();
            let mut round = 0;
            while round < 5 || start.elapsed() < Duration::from_millis(ms) {
                for (i, least) in least.iter_mut().enumerate() {
                    if i == 2 && round >= 3 {
                        continue;
                    }
                    let t = Instant::now();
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
                    *least = t.elapsed().min(*least);
                    black_box(&mut out);
                    if round == 0 {
                        assert!(out == raw);
                    }
                }
                round += 1;
            }
            let [c, ours, ru] = least.map(|t| raw.len() as f64 / t.as_secs_f64() / 1e6);
            sum += (ours / c).ln();
            n += 1;
            println!(
                "| {name} | {level} | {} | {:.2} | {c:.0} | {ours:.0} | {ru:.0} | {:.2} |",
                raw.len(),
                raw.len() as f64 / packed.len() as f64,
                ours / c
            );
        }
    }
    println!("\ngoosedown / C, geometric mean: {:.3}", (sum / n as f64).exp());
}
