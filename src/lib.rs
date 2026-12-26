//! Zstandard, written in [Goose](https://github.com/aardappel/goose) and compiled into Rust by
//! [gosling](https://github.com/Azazel-Labs/gosling).

mod decode {
    gosling::goose_file!("src/decode.goose");
}
mod encode {
    gosling::goose_file!("src/encode.goose");
}

/// Why something could not be decompressed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The input ends too early.
    Truncated,
    /// The input is not Zstandard.
    Magic,
    /// The input is damaged.
    Corrupt,
    /// What came out is not what went in, by its checksum.
    Checksum,
    /// The input was made with a dictionary, which this does not support.
    Dictionary,
    /// The output does not fit in the space there is.
    TooSmall,
    /// The header has something in it that this version of the format does not.
    Header,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str(match self {
            Error::Truncated => "the input ends too early",
            Error::Magic => "the input is not Zstandard",
            Error::Corrupt => "the input is damaged",
            Error::Checksum => "the checksum does not match",
            Error::Dictionary => "the input needs a dictionary",
            Error::TooSmall => "the output does not fit",
            Error::Header => "the header is not one this version of the format has",
        })
    }
}
impl std::error::Error for Error {}

fn result(n: i64) -> Result<usize, Error> {
    Err(match n {
        // More than there are addresses for, on a 32-bit system.
        0.. => return usize::try_from(n).map_err(|_| Error::TooSmall),
        -1 => Error::Truncated,
        -2 => Error::Magic,
        -4 => Error::Checksum,
        -5 => Error::Dictionary,
        -6 => Error::TooSmall,
        -7 => Error::Header,
        _ => Error::Corrupt,
    })
}

/// Decompresses all the frames in `src` into `dst`, and says how much that was.
pub fn decompress_into(src: &[u8], dst: &mut [u8]) -> Result<usize, Error> {
    result(decode::decompress(src, dst))
}

/// How much `src` decompresses to: exactly if its frames say so, as nearly all do, or else at most.
pub fn decompressed_size(src: &[u8]) -> Result<usize, Error> {
    result(decode::decompressed_size(src))
}

/// Decompresses all the frames in `src`.
///
/// A few bytes can stand for many: 128 KiB for every four. Where the input is not yours, look at
/// [`decompressed_size`] first.
pub fn decompress(src: &[u8]) -> Result<Vec<u8>, Error> {
    let mut out = vec![0; decompressed_size(src)?];
    let n = decompress_into(src, &mut out)?;
    out.truncate(n);
    Ok(out)
}

/// How hard to look for matches.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Level {
    /// Like the C library's level 1.
    Fast,
    /// Like its level 3, its default.
    #[default]
    Normal,
}

/// Matches do not reach across a part of this size, so that positions fit in 32 bits.
const PART: usize = 1 << 30;

/// The most that `n` bytes can compress to.
pub const fn compress_bound(n: usize) -> usize {
    // Three bytes for each block, at least one, and the largest header and checksum.
    n + (n >> 17) * 3 + 3 + 18 + 4
}

/// Compresses `src` into one frame, with its size in the header.
pub fn compress(src: &[u8], level: Level) -> Vec<u8> {
    write(src, level, false)
}

/// The same with a checksum of `src` at the end.
pub fn compress_with_checksum(src: &[u8], level: Level) -> Vec<u8> {
    write(src, level, true)
}

fn write(src: &[u8], level: Level, checksum: bool) -> Vec<u8> {
    let level = level as i64 + 1;
    let mut out = vec![0; compress_bound(src.len())];
    let mut at = encode::frame_start(src.len() as i64, level, checksum, &mut out) as usize;
    let parts = src.len().div_ceil(PART).max(1);
    for i in 0..parts {
        let part = &src[i * PART..src.len().min((i + 1) * PART)];
        let n = encode::blocks(part, level, i == 0, i == parts - 1, &mut out[at..]);
        at += usize::try_from(n).expect("the bound holds");
    }
    if checksum {
        out[at..at + 4].copy_from_slice(&(encode::checksum(src) as u32).to_le_bytes());
        at += 4;
    }
    out.truncate(at);
    out
}
