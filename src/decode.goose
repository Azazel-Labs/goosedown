// Reads Zstandard frames (RFC 8878).
//
// All state is in fixed arrays, so nothing here allocates or grows a data stack. Bit streams are read
// backwards by position: `p` is how many bits of the input lie below the next one to read, counted from the
// start of the input. A read of the 64 bits below `p` may touch bytes in front of its stream. Those are
// other parts of the frame, there are always eight of them, and a stream that went that far is found out
// at its end, where it has to stop exactly at its start.

import std;
import binary;
import common;

extern pure fn deposit(x: u64, mask: u64) -> u64 = "gosling_deposit";
extern pure fn fast_deposit() -> bool = "gosling_fast_deposit";

// How far past its end a copy in the fast loops may write or read.
let WILD = 32;

let E_TRUNCATED = -1;
let E_MAGIC = -2;
let E_CORRUPT = -3;
let E_CHECKSUM = -4;
let E_DICTIONARY = -5;
let E_SMALL = -6;
let E_HEADER = -7;

// ---------------------------------------------------------------------------------------------------- state

// Eleven bits of input to a byte: the byte << 8 | how many of the bits it takes.
var huf1: u16[2048] = [0; 2048];
// And to as many as two: both << 16 | how many << 8 | the bits they take.
var huf2: u32[2048] = [0; 2048];
var huf_known = false;

// What a state of a sequence code means. The three that a sequence is read by are added up, for what is common to them:
//   bits 0 to 7    how many bits it takes, and 64 more for a length that has extra bits
//   bits 8 to 36   where the next state counts from, twice that, and a one where its lowest bit from the stream goes: for
//                  offsets from bit 8 on, match lengths from 17 and literal lengths from 27. So the bits below
//                  the lowest one in each are as many as there are to read.
//   bits 37 to 40  how many those are
//   bits 42 to 46  a length's extra bits
//   bits 47 to 63  the length, without them. An offset has its code, which is also how many extra bits it has, in 59 to 63.
let OF_LANE = 8;
let ML_LANE = 17;
let LL_LANE = 27;
let LANES: u64 = 0x8020100;
// The state of each, from all three in one number.
inline fn of_state(s: u64) -> i64 { ((s >> 9) & 255) as! i64 }
inline fn ml_state(s: u64) -> i64 { ((s >> 18) & 511) as! i64 }
inline fn ll_state(s: u64) -> i64 { ((s >> 28) & 511) as! i64 }
struct Tables { ll: u64[512], ml: u64[512], of: u64[256] }
var tables: Tables = default<Tables>();
var ll_log = -1;
var ml_log = -1;
var of_log = -1;

var literals: u8[131072 + 64] = [0; 131072 + 64];

var norm: i32[256] = [0; 256];
var spread: u8[512] = [0; 512];
var in_a_row: u8[520] = [0; 520];
var next: u16[256] = [0; 256];
var weights: u8[256] = [0; 256];

struct Frame { header: i64, content: i64, window: i64, checksum: bool, known: bool }
struct Reader { p: i64, states: u64, r1: u32, r2: u32, r3: u32 }
// A sequence that was read, but is still to be done.
struct Left { ll: i64, ml: i64, off: i64 }
struct Writer { at: i64, lit: i64, r1: u32, r2: u32, r3: u32 }

// ----------------------------------------------------------------------------------------------------- bits

// A place in a stream that is read backwards is the number of the bit to read next.
// Where the eight bytes start that end with the one that p is in.
inline fn eight(p: i64) -> i64 { (p >> 3) - 7 }
// Bit p at the top, and 56 or more below it, given eight(p). The rest is zeros.
inline fn bits_at(src: const u8[:], at: i64, p: i64) -> u64 { word(src, at) << (~p & 7) }
// The same where it is not known to be inside src: zeros if it is not.
inline fn bits(src: const u8[:], p: i64) -> u64 {
    let at = eight(p);
    if at < 0 || at > src.len - 8 { return 0; }
    bits_at(src, at, p)
}
// The lowest n of w, for n below 64.
inline fn low(w: u64, n: u64) -> u64 { w & (((1 as u64) << (n & 63)) - 1) }
// The top n of w, for n in 0..=63 in the low six bits of what is passed.
inline fn top(w: u64, n: u64) -> u64 { (w >> 1) >> (~n & 63) }

// Where a stream that ends at `end` starts to be read, below its marker bit. -1 if it has none.
// It is over once it is at the bit before its first one, `over`.
fn stream_top(src: const u8[:], end: i64) -> i64 {
    let last = src[end - 1];
    if last == 0 { return -1; }
    end * 8 - 9 + ilog2(last)
}

inline fn over(start: i64) -> i64 { start * 8 - 1 }

// ------------------------------------------------------------------------------------------ probabilities

// Reads a table of probabilities into `norm`. Gives its accuracy, how many symbols it has and how many bytes it took.
fn read_norm(src: const u8[:], symbols: i64, max_log: i64) -> i64, i64, i64 {
    if src.len < 1 { return E_TRUNCATED, 0, 0; }
    let log = (src[0] & 15) as i64 + 5;
    if log > max_log { return E_CORRUPT, 0, 0; }
    var bit = 4;
    var left = (1 << log) + 1;
    var s = 0;
    fn peek(src: const u8[:], bit: i64) -> i64 {
        let at = bit >> 3;
        if at >= 0 && at <= src.len - 8 { return (word(src, at) >> (bit & 7)) as! u32; }
        var v: u32 = 0;
        for k in 4 { if at + k < src.len { v |= src[at + k] as u32 << (8 * k); } }
        v >> (bit & 7)
    }
    while left > 1 && s < symbols {
        // Values below `low` take one bit less.
        let bits = ilog2(left) + 1;
        let low = (1 << bits) - 1 - left;
        let v = peek(src, bit);
        var value = v & ((1 << (bits - 1)) - 1);
        if value < low { bit += bits - 1; }
        else {
            value = v & ((1 << bits) - 1);
            if value >= 1 << (bits - 1) { value -= low; }
            bit += bits;
        }
        let prob = value - 1;
        norm[s & 255] = prob as! i32;
        s++;
        left -= if prob < 0 { 1 } else { prob };
        if prob == 0 {
            loop {
                let zeros = peek(src, bit) & 3;
                bit += 2;
                for z in zeros {
                    if s >= symbols { return E_CORRUPT, 0, 0; }
                    norm[s & 255] = 0;
                    s++;
                }
                if zeros != 3 { break; }
                if bit > src.len * 8 { return E_TRUNCATED, 0, 0; }
            }
        }
        if bit > src.len * 8 { return E_TRUNCATED, 0, 0; }
    }
    if left != 1 { return E_CORRUPT, 0, 0; }
    return log, s, (bit + 7) >> 3;
}

// Puts the symbols of `norm` in their places, and into `next` what each one's states count from.
fn spread_symbols(log: i64, symbols: i64) {
    let size = 1 << log;
    var high = size - 1;
    for s in symbols {
        let n = norm[s & 255];
        if n < 0 { spread[high & 511] = s as! u8; high -= 1; next[s & 255] = 1; }
        else { next[s & 255] = n as! u16; }
    }
    let step = (size >> 1) + (size >> 3) + 3;
    if high == size - 1 {
        // None are rarer than one state, so nothing is in the way: the symbols in a row first, then each to its place.
        var n = 0;
        for s in symbols {
            let all = (s as! u64) * 0x0101010101010101;
            let runs = norm[s & 255];
            var k = 0;
            while k < runs {
                if n + k < 0 || n + k > 512 { break; }
                put64(in_a_row, n + k, all);
                k += 8;
            }
            n += runs;
        }
        for i in size { spread[(i * step) & (size - 1) & 511] = in_a_row[i & 511]; }
        return;
    }
    var at = 0;
    for s in symbols {
        for k in norm[s & 255] {
            spread[at & 511] = s as! u8;
            at = (at + step) & (size - 1);
            while at > high { at = (at + step) & (size - 1); }
        }
    }
}

// ---------------------------------------------------------------------------------------- Huffman's tables

// Makes huf1 of weights[..n].
fn huffman_table(n: i64) -> i64 {
    var count: i64[13] = [0; 13];
    var total = 0;
    for s in n {
        let w = weights[s & 255] as i64;
        if w > 11 { return E_CORRUPT; }
        count[w] += 1;
        if w > 0 { total += 1 << (w - 1); }
    }
    if total == 0 { return E_CORRUPT; }
    // The last symbol's weight is what the others leave of a power of two.
    let bits = ilog2(total) + 1;
    if bits > 11 || n > 255 { return E_CORRUPT; }
    let rest = (1 << bits) - total;
    if rest & (rest - 1) != 0 { return E_CORRUPT; }
    let last = ilog2(rest) + 1;
    weights[n & 255] = last as! u8;
    count[last % 13] += 1;
    // Two of the longest codes at least, and an even number.
    if count[1] < 2 || count[1] & 1 != 0 { return E_CORRUPT; }

    var start: i64[13] = [0; 13];
    var at = 0;
    for w in 1..13 {
        start[w] = at;
        at += count[w] << (w - 1) << (11 - bits);
    }
    if at != 2048 { return E_CORRUPT; }
    for s in n + 1 {
        let w = weights[s & 255] as i64;
        if w == 0 || w > 11 { continue; }
        let run = 1 << (w - 1) << (11 - bits);
        let from = start[w];
        if from + run > 2048 { return E_CORRUPT; }
        let entry = (s as! u16) << 8 | (bits + 1 - w) as! u16;
        for &e in huf1[from..from + run] { e = entry; }
        start[w] = from + run;
    }
    huf_known = true;
    return 0;
}

// Reads the description of a Huffman tree. Gives its size.
fn read_huffman(whole: const u8[:], from: i64, to: i64) -> i64 {
    let src = whole[from..to];
    if src.len < 1 { return E_TRUNCATED; }
    let head = src[0] as i64;
    huf_known = false;
    if head >= 128 {
        let n = head - 127;
        let size = (n + 1) >> 1;
        if 1 + size > src.len { return E_TRUNCATED; }
        for i in size {
            let b = src[1 + i];
            weights[(2 * i) & 255] = b >> 4;
            weights[(2 * i + 1) & 255] = b & 15;
        }
        let err = huffman_table(n);
        if err < 0 { return err; }
        return 1 + size;
    }
    if head < 2 || 1 + head > src.len { return E_CORRUPT; }
    let log, symbols, used = read_norm(src[1..1 + head], 256, 6);
    if log < 0 { return log; }
    if used >= head { return E_CORRUPT; }
    spread_symbols(log, symbols);
    // symbol, bits, base of the next state
    var width: u8[64] = [0; 64];
    var base: u8[64] = [0; 64];
    for i in 1 << log {
        let s = spread[i & 511];
        let x = next[s] as i64;
        next[s] += 1;
        let b = log - ilog2(x);
        width[i & 63] = b as! u8;
        base[i & 63] = ((x << b) - (1 << log)) as! u8;
    }
    // Two states in turn, from the end of the description to the end of the probabilities.
    let floor = (from + 1 + used) * 8 - 1;
    var p = stream_top(whole, from + 1 + head);
    if p < 0 { return E_CORRUPT; }
    // Bits below the start read as zeros.
    inline fn take(n: i64) -> i64 {
        p -= n;
        let v = top(bits(whole, p + n), n as! u64) as! i64;
        if p >= floor { return v; }
        let under = min(floor - p, 63);
        (v >> under) << under
    }
    var a = take(log);
    var b = take(log);
    if p < floor { return E_CORRUPT; }
    var n = 0;
    loop {
        if n > 253 { return E_CORRUPT; }
        weights[n & 255] = spread[a & 63];
        n++;
        a = base[a & 63] + take(width[a & 63]);
        if p < floor { weights[n & 255] = spread[b & 63]; n++; break; }
        if n > 253 { return E_CORRUPT; }
        weights[n & 255] = spread[b & 63];
        n++;
        b = base[b & 63] + take(width[b & 63]);
        if p < floor { weights[n & 255] = spread[a & 63]; n++; break; }
    }
    let err = huffman_table(n);
    if err < 0 { return err; }
    return 1 + head;
}

// huf2 of huf1: a second byte where the bits left over are enough for one.
simd fn pairs() {
    for i in 2048 {
        let a = huf1[i] as u32;
        let used = a & 63;
        let b = huf1[(i << used) & 2047] as u32;
        let both = used + (b & 63);
        huf2[i] = if both <= 11 { (a >> 8) << 16 | (b >> 8) << 24 | 2 << 8 | both }
                  else { (a >> 8) << 16 | 1 << 8 | used };
    }
}

// ---------------------------------------------------------------------------------------- Huffman's streams

inline fn eleven(w: u64) -> i64 { ((w >> 53) & 2047) as! i64 }

// One stream into all of out. Gives where it stopped reading, or 0 if that was far too early.
simd fn huffman_one(huf1: const u16[2048]&, src: const u8[:], out: u8[:], from: i64) -> i64 {
    var p = from;
    var o = 0;
    while o <= out.len - 5 {
        let at = eight(p);
        if at < 0 || at > src.len - 8 { return 0; }
        var w = bits_at(src, at, p) | 1;
        const for <K> in [0, 1, 2, 3, 4] {
            let e = huf1[eleven(w)];
            w <<= e & 63;
            out[o + K] = (e >> 8) as! u8;
        }
        p -= ctz(w);
        o += 5;
    }
    while o < out.len {
        let e = huf1[eleven(bits(src, p))];
        out[o] = (e >> 8) as! u8;
        p -= e & 63;
        o += 1;
    }
    return p;
}

struct Four { a: i64, b: i64, c: i64, d: i64 }

// Four streams, a byte at a time, for as long as the shortest of the outputs lasts.
simd fn huffman_four(huf1: const u16[2048]&, src: const u8[:], out: u8[:], seg: i64, last: i64, p: Four&) -> i64 {
    let oa = out[..last];
    let ob = out[seg..seg + last];
    let oc = out[seg * 2..seg * 2 + last];
    let od = out[seg * 3..seg * 3 + last];
    var a = p.a; var b = p.b; var c = p.c; var d = p.d;
    var o = 0;
    inline fn five(to: u8[:], o: i64, q: i64&) -> bool {
        let at = eight(q);
        if at < 0 || at > src.len - 8 { return false; }
        var w = bits_at(src, at, q) | 1;
        const for <K> in [0, 1, 2, 3, 4] {
            let e = huf1[eleven(w)];
            w <<= e & 63;
            to[o + K] = (e >> 8) as! u8;
        }
        q -= ctz(w);
        true
    }
    while o <= oa.len - 5 && o <= ob.len - 5 && o <= oc.len - 5 && o <= od.len - 5 {
        if !five(oa, o, a) { return -1; }
        if !five(ob, o, b) { return -1; }
        if !five(oc, o, c) { return -1; }
        if !five(od, o, d) { return -1; }
        o += 5;
    }
    p.a = a; p.b = b; p.c = c; p.d = d;
    return o;
}

// The same with one or two bytes a time. Each stream gets as far as it gets, which is put in `o`.
simd fn huffman_four_pairs(huf2: const u32[2048]&, src: const u8[:], out: u8[:], seg: i64, p: Four&, o: Four&) -> bool {
    let oa = out[..seg];
    let ob = out[seg..seg * 2];
    let oc = out[seg * 2..seg * 3];
    let od = out[seg * 3..];
    var a = p.a; var b = p.b; var c = p.c; var d = p.d;
    var oi = 0; var oj = 0; var ok = 0; var ol = 0;
    inline fn five(out: u8[:], o: i64, q: i64&) -> i64 {
        let at = eight(q);
        if at < 0 || at > src.len - 8 { return -1; }
        let to = out[o..o + 16];
        var w = bits_at(src, at, q) | 1;
        inline fn one(n: i64) -> i64 {
            let e = huf2[eleven(w)];
            w <<= e & 63;
            to[n] = (e >> 16) as! u8;
            to[n + 1] = (e >> 24) as! u8;
            n + ((e >> 8) & 3)
        }
        let n1 = one(0);
        let n2 = one(n1);
        let n3 = one(n2);
        let n4 = one(n3);
        let n5 = one(n4);
        q -= ctz(w);
        n5
    }
    while oi <= oa.len - 16 && oj <= ob.len - 16 && ok <= oc.len - 16 && ol <= od.len - 16 {
        let i = five(oa, oi, a);
        if i < 0 { return false; }
        let j = five(ob, oj, b);
        if j < 0 { return false; }
        let k = five(oc, ok, c);
        if k < 0 { return false; }
        let l = five(od, ol, d);
        if l < 0 { return false; }
        oi += i; oj += j; ok += k; ol += l;
    }
    p.a = a; p.b = b; p.c = c; p.d = d;
    o.a = oi; o.b = oj; o.c = ok; o.d = ol;
    return true;
}

fn huffman_streams(src: const u8[:], at: i64, end: i64, out: u8[:], four: bool) -> i64 {
    if !four {
        if end - at < 1 { return E_CORRUPT; }
        let p = stream_top(src, end);
        if p < 0 { return E_CORRUPT; }
        return if huffman_one(huf1, src, out, p) == over(at) { 0 } else { E_CORRUPT };
    }
    if end - at < 10 || out.len < 6 { return E_CORRUPT; }
    let seg = (out.len + 3) >> 2;
    let last = out.len - seg * 3;
    let sa = at + 6;
    let sb = sa + binary::u16le(src, at);
    let sc = sb + binary::u16le(src, at + 2);
    let sd = sc + binary::u16le(src, at + 4);
    if sd >= end || sb == sa || sc == sb || sd == sc || last < 0 { return E_CORRUPT; }
    var p = Four { stream_top(src, sb), stream_top(src, sc), stream_top(src, sd), stream_top(src, end) };
    if p.a < 0 || p.b < 0 || p.c < 0 || p.d < 0 { return E_CORRUPT; }
    var o = Four { 0, 0, 0, 0 };
    // Pairs pay where codes are short enough for two to fit, and there is enough to make up for the table.
    if out.len >= 4096 && (end - sa) * 4 < out.len * 3 {
        pairs();
        if !huffman_four_pairs(huf2, src, out, seg, p, o) { return E_CORRUPT; }
    } else {
        let n = huffman_four(huf1, src, out, seg, last, p);
        if n < 0 { return E_CORRUPT; }
        o = Four { n, n, n, n };
    }
    let ok = huffman_one(huf1, src, out[o.a..seg], p.a) == over(sa)
        && huffman_one(huf1, src, out[seg + o.b..seg * 2], p.b) == over(sb)
        && huffman_one(huf1, src, out[seg * 2 + o.c..seg * 3], p.c) == over(sc)
        && huffman_one(huf1, src, out[seg * 3 + o.d..], p.d) == over(sd);
    return if ok { 0 } else { E_CORRUPT };
}

// ------------------------------------------------------------------------------------------ sequence tables

fn length(base: u64, bits: u64) -> u64 { base << 47 | bits << 42 | (if bits > 0 { bits + 64 } else { 0 as u64 }) }
fn ll_value(s: i64) -> u64 { let k = s % 36; length(LL_BASE[k], LL_BITS[k]) }
fn ml_value(s: i64) -> u64 { let k = s % 53; length(ML_BASE[k], ML_BITS[k]) }
fn of_value(s: i64) -> u64 { let k = (s & 31) as! u64; k << 59 | k }

// The table one of the three codes is to use, as its two bits of the modes say. Gives the bytes it took.
fn sequence_table<N, V>(src: const u8[:], mode: i64, table: N&, log: i64&, max_log: i64, symbols: i64, preset: const i8[:], preset_log: i64, lane: i64) -> i64 {
    var used = 0;
    var n = 0;
    if mode == 3 { return if log < 0 { E_CORRUPT } else { 0 }; }
    if mode == 1 {
        if src.len < 1 { return E_TRUNCATED; }
        let s = src[0] as i64;
        if s >= symbols { return E_CORRUPT; }
        table[0] = V(s) + ((1 as u64) << lane);
        log = 0;
        return 1;
    }
    if mode == 0 {
        for v, i in preset { norm[i & 255] = v; }
        log = preset_log;
        n = preset.len;
    } else {
        let l, count, bytes = read_norm(src, symbols, max_log);
        if l < 0 { log = -1; return l; }
        log = l;
        n = count;
        used = bytes;
    }
    spread_symbols(log, n);
    for i in 1 << log {
        let s = spread[i & 511];
        let x = next[s] as i64;
        next[s] += 1;
        let b = log - ilog2(x);
        table[i % table.len] = V(s) + (((((x << b) - (1 << log)) << 1 | 1 << b) as! u64) << lane | (b as! u64) << 37) + b as! u64;
    }
    return used;
}

// ------------------------------------------------------------------------------------------------ sequences

// The offset that a sequence means where it is one of the last three, r1 to r3, or if there are no literals the second,
// the third, or one less than the first. No branches here: which it is cannot be guessed. Gives what the three then are.
inline fn again(value: u64, ll: u64, r1: u32, r2: u32, r3: u32) -> u32, u32, u32 {
    let which = value + (if ll == 0 { 1 as u64 } else { 0 as u64 });
    let all: u32[4] = [r1, r2, r3, r1 - 1];
    let off = all[((which - 1) & 3) as! i64];
    return off, if which == 1 { r2 } else { r1 }, if which <= 2 { r3 } else { r2 };
}

// What to multiply the first bytes of a run of 1 to 7 by, for eight bytes of the run.
const REPEAT: u64[8] = [0, 0x0101010101010101, 0x0001000100010001, 0x0001000001000001, 0x0000000100000001,
    0x0000010000000001, 0x0001000000000001, 0x0100000000000001];
// The least multiple of each that is eight or more.
const STRIDE: i64[8] = [8, 8, 8, 9, 8, 10, 12, 14];

// Does one sequence that is too near an end for the copies that go too far.
fn careful(dst: u8[:], lits: const u8[:], lit_end: i64, w: Writer&, s: const Left&) -> i64 {
    let at = w.at;
    let lit = w.lit;
    let ll = s.ll;
    let ml = s.ml;
    let mid = at + ll;
    let from = mid - s.off;
    if from < 0 || from >= mid { return E_CORRUPT; }
    w.at = mid + ml;
    w.lit = lit + ll;
    if mid + ml > dst.len { return E_SMALL; }
    if lit + ll > lit_end { return E_CORRUPT; }
    dst[at..mid].move_from(lits[lit..lit + ll]);
    if from + ml <= mid { dst[mid..mid + ml].move_from(dst[from..from + ml]); return 0; }
    let to = dst[mid..mid + ml];
    let fr = dst[from..from + ml];
    for k in ml { to[k] = fr[k]; }
    return 0;
}

// Reads one sequence, wherever it is and however many bits it has. After the last one the states do not step.
fn read_one(t: const Tables&, src: const u8[:], r: Reader&, s: Left&, last: bool) {
    let l = t.ll[ll_state(r.states)];
    let m = t.ml[ml_state(r.states)];
    let o = t.of[of_state(r.states)];
    var p = r.p;
    inline fn take(n: u64) -> u64 {
        let v = top(bits(src, p), n);
        p -= n as! i64;
        v
    }
    let value = ((1 as u64) << (o >> 59)) + take(o >> 59);
    s.ml = ((m >> 47) + take((m >> 42) & 31)) as! i64;
    let ll = (l >> 47) + take((l >> 42) & 31);
    s.ll = ll as! i64;
    if !last {
        let sum = l + m + o;
        var next = sum & (sum - LANES);
        next += take((l >> 37) & 15) << (LL_LANE + 1);
        next += take((m >> 37) & 15) << (ML_LANE + 1);
        next += take((o >> 37) & 15) << (OF_LANE + 1);
        r.states = next;
    }
    r.p = p;
    if value > 3 {
        r.r3 = r.r2;
        r.r2 = r.r1;
        r.r1 = (value - 3) as! u32;
    } else {
        let a, b, c = again(value, ll, r.r1, r.r2, r.r3);
        r.r1 = a; r.r2 = b; r.r3 = c;
    }
    s.off = r.r1 as i64;
}

// Reads sequences, and does each, until one of n is left. dst is one frame's output, in which w.at is where to go on.
// Gives how many are left. It also stops at one that it cannot do: in front of it if it has too many bits for one read,
// or else behind it, with it in `rest`. There is no call in here, not even for those, as then most of what the loop
// keeps in registers would not be. dst is at most 4 GiB, so that places in it are 32-bit numbers. Then the compiler knows
// that sums of them and of lengths are not less than either, and does not check. lits has WILD bytes more than there are
// literals, or fewer, so their end needs no check of its own.
// `quick` is whether `deposit` is.
inline fn read_and_run(t: const Tables&, src: const u8[:], r: Reader&, dst: u8[:], lits: const u8[:], w: Writer&, rest: Left&, n: i64, quick: bool) -> i64 {
    var at32 = w.at as! u32;
    var lit32 = w.lit as! u32;
    // How far the copies that write or read too much may go.
    let dst_most = dst.len - WILD;
    let lit_most = lits.len - WILD;
    let src_most = src.len - 8;
    if src_most < 0 { return E_CORRUPT; }
    var p = r.p;
    var states = r.states;
    var r1 = r.r1; var r2 = r.r2; var r3 = r.r3;
    var left = n;
    while left > 1 {
        let l = t.ll[ll_state(states)];
        let m = t.ml[ml_state(states)];
        let o = t.of[of_state(states)];
        let sum = l + m + o;
        var total = sum & 255;
        var ll_value = l >> 47;
        var ml_value = m >> 47;
        let code = o >> 59;
        let e = eight(p);
        if e < 0 || e > src_most { left = E_CORRUPT; break; }
        let y = bits_at(src, e, p);
        if total > 57 {
            // There are extra bits for the lengths, or too many bits, or both.
            let lb = (l >> 42) & 31;
            let mb = (m >> 42) & 31;
            total -= (if lb > 0 { 64 as u64 } else { 0 as u64 }) + (if mb > 0 { 64 as u64 } else { 0 as u64 });
            if total > 57 { break; }
            let after = y << code;
            ml_value += top(after, mb) & 0xffff;
            ll_value += top(after << mb, lb) & 0xffff;
        }
        let ll = ll_value as! i64;
        let ml = ml_value as! i64;
        p -= total as! i64;
        left -= 1;
        // The last of the bits are for the next states.
        var x = y >> ((0 - total) & 63);
        let less = sum - LANES;
        if quick { states = (sum & less) + (deposit(x, ~sum & less) << 1); }
        else {
            let ob = (o >> 37) & 15;
            let nb = (m >> 37) & 15;
            states = (sum & less) + (low(x, ob) << (OF_LANE + 1));
            x >>= ob;
            states += low(x, nb) << (ML_LANE + 1);
            states += low(x >> nb, (l >> 37) & 15) << (LL_LANE + 1);
        }
        // An offset's bits come first, with a one above them. What kind it is does not wait for them.
        let value = (y >> 1 | (1 as u64) << 63) >> (63 - code);
        if code > 1 {
            r3 = r2;
            r2 = r1;
            r1 = (value - 3) as! u32;
        } else {
            let a, b, c = again(value, ll_value, r1, r2, r3);
            if a == 0 { left = E_CORRUPT; break; }
            r1 = a; r2 = b; r3 = c;
        }
        let off = r1 as i64;

        let at = at32 as i64;
        let lit = lit32 as i64;
        let mid = at + ll;
        let end = mid + ml;
        let next = lit + ll;
        let from = mid - off;
        if from >= 0 && from <= mid && end <= dst_most && next <= lit_most && mid <= end && at <= mid && lit <= next && at >= 0 && lit >= 0 {
            copy16(dst, at, lits, lit);
            copy16(dst, at + 16, lits, lit + 16);
            if ll > 32 {
                var to = at + 32;
                var fr = lit + 32;
                while to < mid && fr < next { copy16(dst, to, lits, fr); to += 16; fr += 16; }
            }
            if off >= 16 {
                copy16(dst, mid, dst, from);
                copy16(dst, mid + 16, dst, from + 16);
                if ml > 32 {
                    var to = mid + 32;
                    var fr = from + 32;
                    while to < end && fr <= to { copy16(dst, to, dst, fr); to += 16; fr += 16; }
                }
            } else {
                var fr = from + 8;
                if off < 8 {
                    let few = word(dst, from) & (((1 as u64) << (off * 8)) - 1);
                    put64(dst, mid, few * REPEAT[off & 7]);
                    fr = mid + 8 - STRIDE[off & 7];
                } else { copy8(dst, mid, dst, from); }
                var to = mid + 8;
                while to < end && fr >= 0 && fr <= to { copy8(dst, to, dst, fr); to += 8; fr += 8; }
            }
        } else {
            rest.ll = ll; rest.ml = ml; rest.off = off;
            break;
        }
        at32 = end as! u32;
        lit32 = next as! u32;
    }
    r.p = p;
    r.states = states;
    r.r1 = r1; r.r2 = r2; r.r3 = r3;
    w.at = at32; w.lit = lit32;
    return left;
}
simd fn run(t: const Tables&, src: const u8[:], r: Reader&, dst: u8[:], lits: const u8[:], w: Writer&, rest: Left&, n: i64) -> i64 {
    read_and_run(t, src, r, dst, lits, w, rest, n, false)
}
simd fn run_quick(t: const Tables&, src: const u8[:], r: Reader&, dst: u8[:], lits: const u8[:], w: Writer&, rest: Left&, n: i64) -> i64 {
    read_and_run(t, src, r, dst, lits, w, rest, n, true)
}

// --------------------------------------------------------------------------------------------------- blocks

// The sequences of src[at..end], and after them the literals that are left.
fn sequences(src: const u8[:], from: i64, end: i64, dst: u8[:], lits: const u8[:], lit_end: i64, w: Writer&) -> i64 {
    var at = from;
    if at >= end { return E_CORRUPT; }
    var n = src[at] as i64;
    at += 1;
    if n >= 128 {
        if n == 255 {
            if at + 2 > end { return E_CORRUPT; }
            n = binary::u16le(src, at) as i64 + 0x7F00;
            at += 2;
        } else {
            if at + 1 > end { return E_CORRUPT; }
            n = (n - 128) << 8 | src[at];
            at += 1;
        }
    }
    w.lit = 0;
    if n > 0 {
        if at >= end { return E_CORRUPT; }
        let modes = src[at] as i64;
        at += 1;
        if modes & 3 != 0 { return E_CORRUPT; }
        let a = sequence_table(src[at..end], modes >> 6, tables.ll, ll_log, 9, 36, LL_NORM, 6, LL_LANE, ll_value);
        if a < 0 { return a; }
        at += a;
        if at > end { return E_CORRUPT; }
        let b = sequence_table(src[at..end], (modes >> 4) & 3, tables.of, of_log, 8, 32, OF_NORM, 5, OF_LANE, of_value);
        if b < 0 { return b; }
        at += b;
        if at > end { return E_CORRUPT; }
        let c = sequence_table(src[at..end], (modes >> 2) & 3, tables.ml, ml_log, 9, 53, ML_NORM, 6, ML_LANE, ml_value);
        if c < 0 { return c; }
        at += c;
        if at >= end { return E_CORRUPT; }

        var r = Reader { stream_top(src, end), 0, w.r1, w.r2, w.r3 };
        if r.p < over(at) + ll_log + of_log + ml_log { return E_CORRUPT; }
        // 26 bits at most.
        let first = bits(src, r.p);
        r.states = top(first, ll_log as! u64) << (LL_LANE + 1)
            | top(first << ll_log, of_log as! u64) << (OF_LANE + 1)
            | top(first << (ll_log + of_log), ml_log as! u64) << (ML_LANE + 1);
        r.p -= ll_log + of_log + ml_log;

        let some = lits[..min(lits.len, lit_end + WILD)];
        var rest = Left { 0, 0, 0 };
        while n > 0 {
            // What is within 2 GiB of here. The rest is for `careful`.
            let base = max(w.at - (1 << 31), 0);
            let near = dst[base..min(dst.len, w.at + (1 << 30))];
            w.at -= base;
            n = if fast_deposit() { run_quick(tables, src, r, near, some, w, rest, n) }
                else { run(tables, src, r, near, some, w, rest, n) };
            w.at += base;
            if n < 0 { return n; }
            if rest.off == 0 {
                read_one(tables, src, r, rest, n == 1);
                n -= 1;
            }
            let err = careful(dst, lits, lit_end, w, rest);
            if err < 0 { return err; }
            rest.off = 0;
        }
        if r.p != over(at) { return E_CORRUPT; }
        w.r1 = r.r1; w.r2 = r.r2; w.r3 = r.r3;
    }
    let rest = lit_end - w.lit;
    if w.at + rest > dst.len { return E_SMALL; }
    dst[w.at..w.at + rest].move_from(lits[w.lit..lit_end]);
    w.at += rest;
    return 0;
}

// A compressed block: src[from..end].
fn packed_block(src: const u8[:], from: i64, end: i64, dst: u8[:], w: Writer&) -> i64 {
    if end - from < 2 { return E_CORRUPT; }
    let head = src[from];
    let kind = head & 3;
    let form = (head >> 2) & 3;
    var at = from;
    if kind < 2 {
        var n = 0;
        if form & 1 == 0 { n = head >> 3; at += 1; }
        else if form == 1 { n = binary::u16le(src, at) >> 4; at += 2; }
        else {
            if end - from < 3 { return E_CORRUPT; }
            n = (head >> 4) | src[at + 1] as i64 << 4 | src[at + 2] as i64 << 12;
            at += 3;
        }
        if n > BLOCK_MAX { return E_CORRUPT; }
        if kind == 0 {
            if at + n > end { return E_CORRUPT; }
            // Where they are will do, and what is behind them may be read with them.
            return sequences(src, at + n, end, dst, src[at..], n, w);
        }
        if at + 1 > end { return E_CORRUPT; }
        fill(literals[..n], src[at]);
        return sequences(src, at + 1, end, dst, literals, n, w);
    }
    let width = if form < 2 { 10 } else { form * 4 + 6 };
    let size = if form < 2 { 3 } else { form + 2 };
    if end - from < size { return E_CORRUPT; }
    var bits: u64 = 0;
    for k in size { bits |= src[from + k] as u64 << (8 * k); }
    let n = ((bits >> 4) & ((1 << width) - 1)) as! i64;
    let packed = ((bits >> (4 + width)) & ((1 << width) - 1)) as! i64;
    at += size;
    if n > BLOCK_MAX || at + packed > end { return E_CORRUPT; }
    let lits_end = at + packed;
    if kind == 2 {
        let tree = read_huffman(src, at, lits_end);
        if tree < 0 { return tree; }
        at += tree;
    } else if !huf_known { return E_CORRUPT; }
    let err = huffman_streams(src, at, lits_end, literals[..n], form != 0);
    if err < 0 { return err; }
    return sequences(src, lits_end, end, dst, literals, n, w);
}

// --------------------------------------------------------------------------------------------------- frames

fn frame_header(src: const u8[:]) -> Frame {
    fn bad(e: i64) -> Frame { Frame { e, 0, 0, false, false } }
    if src.len < 5 { return bad(E_TRUNCATED); }
    if binary::u32le(src, 0) != MAGIC { return bad(E_MAGIC); }
    let d = src[4] as i64;
    if d & 8 != 0 { return bad(E_HEADER); }
    let single = d & 32 != 0;
    var at = 5;
    var window = 0;
    let dict = [0, 1, 2, 4][d & 3];
    let size = [if single { 1 } else { 0 }, 2, 4, 8][d >> 6];
    if src.len < 5 + (if single { 0 } else { 1 }) + dict + size { return bad(E_TRUNCATED); }
    if !single {
        let b = src[at] as i64;
        at += 1;
        let base = 1 << (10 + (b >> 3));
        window = base + (base >> 3) * (b & 7);
    }
    for k in dict { if src[at + k] != 0 { return bad(E_DICTIONARY); } }
    at += dict;
    var content: u64 = 0;
    for k in size { content |= src[at + k] as u64 << (8 * k); }
    if size == 2 { content += 256; }
    at += size;
    if content > 1 << 62 { return bad(E_HEADER); }
    if single { window = content as! i64; }
    return Frame { at, content as! i64, window, d & 4 != 0, size > 0 };
}

// Decompresses the frame that src starts with, to the start of dst. Gives the size it had, the size it now has.
fn frame(src: const u8[:], dst: u8[:]) -> i64, i64 {
    let f = frame_header(src);
    if f.header < 0 { return f.header, 0; }
    if f.known && f.content > dst.len { return E_SMALL, 0; }
    let out = if f.known { dst[..f.content] } else { dst };
    huf_known = false;
    ll_log = -1; ml_log = -1; of_log = -1;
    var w = Writer { 0, 0, 1, 4, 8 };
    var at = f.header;
    loop {
        if at + 3 > src.len { return E_TRUNCATED, 0; }
        let head = binary::u16le(src, at) | src[at + 2] as i64 << 16;
        at += 3;
        let size = head >> 3;
        let kind = (head >> 1) & 3;
        if size > BLOCK_MAX { return E_CORRUPT, 0; }
        if kind == 1 {
            if at + 1 > src.len { return E_TRUNCATED, 0; }
            if w.at + size > out.len { return E_SMALL, 0; }
            fill(out[w.at..w.at + size], src[at]);
            w.at += size;
            at += 1;
        } else {
            if at + size > src.len { return E_TRUNCATED, 0; }
            if kind == 0 {
                if w.at + size > out.len { return E_SMALL, 0; }
                out[w.at..w.at + size].move_from(src[at..at + size]);
                w.at += size;
            } else if kind == 2 {
                let before = w.at;
                let err = packed_block(src, at, at + size, out, w);
                if err < 0 { return err, 0; }
                if w.at - before > BLOCK_MAX { return E_CORRUPT, 0; }
            } else { return E_CORRUPT, 0; }
            at += size;
        }
        if head & 1 != 0 { break; }
    }
    if f.known && w.at != f.content { return E_CORRUPT, 0; }
    if f.checksum {
        if at + 4 > src.len { return E_TRUNCATED, 0; }
        if xxh64(out[..w.at]) as! u32 != binary::u32le(src, at) { return E_CHECKSUM, 0; }
        at += 4;
    }
    return at, w.at;
}

// ------------------------------------------------------------------------------------------------ for Rust

// Frames one after the other, and skippable ones between. Gives how much was written.
export fn decompress(src: const u8[:], dst: u8[:]) -> i64 {
    var at = 0;
    var out = 0;
    if src.len == 0 { return E_TRUNCATED; }
    while at < src.len {
        let rest = src[at..];
        if rest.len >= 8 && binary::u32le(rest, 0) & 0xFFFFFFF0 == 0x184D2A50 {
            at += 8 + binary::u32le(rest, 4) as i64;
            if at > src.len { return E_TRUNCATED; }
            continue;
        }
        let used, made = frame(rest, dst[out..]);
        if used < 0 { return used; }
        at += used;
        out += made;
    }
    return out;
}

// How much `decompress` may write: exactly, if the frames say so, or else at most. Reads no more than headers.
export fn decompressed_size(src: const u8[:]) -> i64 {
    var at = 0;
    var total = 0;
    if src.len == 0 { return E_TRUNCATED; }
    while at < src.len {
        let rest = src[at..];
        if rest.len >= 8 && binary::u32le(rest, 0) & 0xFFFFFFF0 == 0x184D2A50 {
            at += 8 + binary::u32le(rest, 4) as i64;
            if at > src.len { return E_TRUNCATED; }
            continue;
        }
        let f = frame_header(rest);
        if f.header < 0 { return f.header; }
        var most = 0;
        at += f.header;
        loop {
            if at + 3 > src.len { return E_TRUNCATED; }
            let head = binary::u16le(src, at) | src[at + 2] as i64 << 16;
            let kind = (head >> 1) & 3;
            at += 3 + (if kind == 1 { 1 } else { head >> 3 });
            if at > src.len { return E_TRUNCATED; }
            most += if kind == 2 { BLOCK_MAX } else { min(head >> 3, BLOCK_MAX) };
            if head & 1 != 0 { break; }
        }
        if f.checksum { at += 4; }
        if f.known {
            // It cannot be more, whatever it says.
            if f.content > most { return E_CORRUPT; }
            most = f.content;
        }
        total += most;
    }
    return total;
}
