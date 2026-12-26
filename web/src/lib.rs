//! What `run.mjs` calls. `who` is 0 for the C zstd, 1 for goosedown and 2 for ruzstd.

use std::io::Read;

/// Space for `n` bytes, which stays.
#[unsafe(no_mangle)]
pub extern "C" fn space(n: usize) -> *mut u8 {
    vec![0u8; n].leak().as_mut_ptr()
}

/// Decompresses into `dst`. Gives how much that was, or -1.
///
/// # Safety
/// Both are from `space`, and as long as they are said to be.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn read(who: i32, src: *const u8, n: usize, dst: *mut u8, m: usize) -> i32 {
    let (src, dst) = unsafe {
        (
            std::slice::from_raw_parts(src, n),
            std::slice::from_raw_parts_mut(dst, m),
        )
    };
    let made = match who {
        0 => zstd::bulk::decompress_to_buffer(src, dst).ok(),
        1 => goosedown::decompress_into(src, dst).ok(),
        _ => ruzstd::decoding::StreamingDecoder::new(src).ok().and_then(|mut d| {
            let mut at = 0;
            while at < dst.len() {
                match d.read(&mut dst[at..]).ok()? {
                    0 => break,
                    k => at += k,
                }
            }
            Some(at)
        }),
    };
    made.map_or(-1, |n| n as i32)
}

/// Compresses into `dst`, at the C library's `level`, of which goosedown has 1 and 3. Gives the size, or -1.
///
/// # Safety
/// As for `read`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn write(who: i32, level: i32, src: *const u8, n: usize, dst: *mut u8, m: usize) -> i32 {
    let (src, dst) = unsafe {
        (
            std::slice::from_raw_parts(src, n),
            std::slice::from_raw_parts_mut(dst, m),
        )
    };
    let made = match who {
        0 => zstd::bulk::compress(src, level).ok(),
        _ => Some(goosedown::compress(
            src,
            if level == 1 {
                goosedown::Level::Fast
            } else {
                goosedown::Level::Normal
            },
        )),
    };
    let Some(made) = made.filter(|v| v.len() <= m) else {
        return -1;
    };
    dst[..made.len()].copy_from_slice(&made);
    made.len() as i32
}

/// The most that `n` bytes compress to.
#[unsafe(no_mangle)]
pub extern "C" fn bound(n: usize) -> usize {
    goosedown::compress_bound(n).max(zstd::zstd_safe::compress_bound(n))
}
