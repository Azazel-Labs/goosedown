// What the reader and the writer share.

import std;
import binary;

let MAGIC: u32 = 0xFD2FB528;
let BLOCK_MAX = 131072;

// Eight bytes as a number. From a slice, so that the offsets are constants and it becomes a single load.
inline fn word(src: const u8[:], at: i64) -> u64 {
    let b = src[at..at + 8];
    b[0] | b[1] as u64 << 8 | b[2] as u64 << 16 | b[3] as u64 << 24
        | b[4] as u64 << 32 | b[5] as u64 << 40 | b[6] as u64 << 48 | b[7] as u64 << 56
}

inline fn put64(dst: u8[:], at: i64, v: u64) {
    let one: u64[1] = [v];
    dst[at..at + 8].move_from(bytes_of(one));
}
inline fn copy8(dst: u8[:], at: i64, src: const u8[:], from: i64) { dst[at..at + 8].move_from(src[from..from + 8]); }
inline fn copy16(dst: u8[:], at: i64, src: const u8[:], from: i64) { dst[at..at + 16].move_from(src[from..from + 16]); }

// The values that the codes of literal lengths and match lengths start at, and their extra bits.
const LL_BASE: u32[36] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 40, 48, 64,
    128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536];
const LL_BITS: u8[36] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11,
    12, 13, 14, 15, 16];
const ML_BASE: u32[53] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27,
    28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195,
    16387, 32771, 65539];
const ML_BITS: u8[53] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
const LL_NORM: i8[36] = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
    -1, -1, -1, -1];
const ML_NORM: i8[53] = [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1];
const OF_NORM: i8[29] = [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1];

// And the codes of the lower values, for match lengths less 3.
const LL_CODE: u8[64] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 20, 20, 21, 21,
    21, 21, 22, 22, 22, 22, 22, 22, 22, 22, 23, 23, 23, 23, 23, 23, 23, 23, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24,
    24, 24, 24, 24, 24, 24];
const ML_CODE: u8[128] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
    30, 31, 32, 32, 33, 33, 34, 34, 35, 35, 36, 36, 36, 36, 37, 37, 37, 37, 38, 38, 38, 38, 38, 38, 38, 38, 39, 39,
    39, 39, 39, 39, 39, 39, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 41, 41, 41, 41, 41, 41,
    41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42,
    42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42];

// The checksum, XXH64.
let P1: u64 = 11400714785074694791;
let P2: u64 = 14029467366897019727;
let P3: u64 = 1609587929392839161;
let P4: u64 = 9650029242287828579;
let P5: u64 = 2870177450012600261;

inline fn xx_round(a: u64, v: u64) -> u64 { rotl(a + v * P2, 31) * P1 }
inline fn xx_merge(h: u64, a: u64) -> u64 { (h ^ xx_round(0, a)) * P1 + P4 }

fn xxh64(data: const u8[:]) -> u64 {
    var at = 0;
    var h = P5;
    if data.len >= 32 {
        var a = P1 + P2; var b = P2; var c: u64 = 0; var d: u64 = 0 - P1;
        while at + 32 <= data.len {
            a = xx_round(a, word(data, at));
            b = xx_round(b, word(data, at + 8));
            c = xx_round(c, word(data, at + 16));
            d = xx_round(d, word(data, at + 24));
            at += 32;
        }
        h = rotl(a, 1) + rotl(b, 7) + rotl(c, 12) + rotl(d, 18);
        h = xx_merge(xx_merge(xx_merge(xx_merge(h, a), b), c), d);
    }
    h += data.len as! u64;
    while at + 8 <= data.len { h = rotl(h ^ xx_round(0, word(data, at)), 27) * P1 + P4; at += 8; }
    if at + 4 <= data.len { h = rotl(h ^ binary::u32le(data, at) * P1, 23) * P2 + P3; at += 4; }
    while at < data.len { h = rotl(h ^ data[at] * P5, 11) * P1; at += 1; }
    h = (h ^ (h >> 33)) * P2;
    h = (h ^ (h >> 29)) * P3;
    return h ^ (h >> 32);
}
