//! Zstandard, written in [Goose](https://github.com/aardappel/goose) and compiled into Rust by
//! [gosling](https://github.com/Azazel-Labs/gosling).

mod decode {
    gosling::goose_file!("src/decode.goose");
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
        0.. => return Ok(n as usize),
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
