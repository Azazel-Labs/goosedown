// Writes Zstandard frames (RFC 8878).
//
// As in the reader, all state is in fixed arrays. A block goes through three steps: a finder splits it into literals
// and matches, the literals are packed with a Huffman code, and the lengths and offsets with FSE. All of it is made in
// `packed`, and if that did not get smaller the block is stored as it is.

import std;
import binary;
import common;

let E_SPACE = -1;

// ---------------------------------------------------------------------------------------------------- state

// Where four or five bytes, and where eight, were last seen.
var short_table: u32[65536] = [0; 65536];
var long_table: u32[131072] = [0; 131072];

// A literal run, a match behind it, and the offset as the format counts it: 1 to 3 are the last ones.
// `codes` is there once all are known: the offset's code, the match length's << 8 and the literal length's << 16.
struct Seq { ll: u32, ml: u32, of: u32, codes: u32 }
// Matches are four long at least, so a block has no more than this.
var seqs: Seq[32768] = [Seq { 0, 0, 0, 0 }; 32768];
var literals: u8[131072 + 64] = [0; 131072 + 64];
var packed: u8[262144] = [0; 262144];

// What a finder leaves: how many sequences, how many literals, and the last two offsets, 0 if not known.
struct Found { seqs: i64, lits: i64, r1: i64, r2: i64 }

// An FSE code to write with. In what there is for a symbol, bits 0 to 31 are what to add to a state s for n, how many of its
// lowest bits to write, to be in bits 16 to 21. It then goes on to states[(s >> n) + bits 32 to 40]. From bit 48 on it is how
// many extra bits a length has.
struct Coder { states: u16[512], symbols: u64[64], log: i64 }
inline fn symbol(bits: i64, find: i64) -> u64 { (bits & 0xffffffff | (find & 511) << 32) as! u64 }
var ll_coder: Coder = default<Coder>();
var ml_coder: Coder = default<Coder>();
var of_coder: Coder = default<Coder>();
var weight_coder: Coder = default<Coder>();

var spread: u8[512] = [0; 512];

// ----------------------------------------------------------------------------------------------------- bits

// Bits on their way to out[at..], the lowest first. Anything that does not fit is dropped, but counted.
struct Put { acc: u64, n: i64, at: i64 }

inline fn add(w: Put&, v: u64, n: i64) {
    w.acc |= v << (w.n & 63);
    w.n += n;
}
inline fn flush(out: u8[:], w: Put&) {
    if w.at >= 0 && w.at <= out.len - 8 { put64(out, w.at, w.acc); }
    w.at += w.n >> 3;
    w.acc >>= w.n & 56;
    w.n &= 7;
}
// Ends a stream that is read backwards: a one bit, and zeros to the end of the byte.
fn close(out: u8[:], w: Put&) {
    add(w, 1, 1);
    w.n += 7;
    flush(out, w);
    w.acc = 0;
    w.n = 0;
}
inline fn low(v: u64, n: i64) -> u64 { v & (((1 as u64) << (n & 63)) - 1) }

// Puts the lowest n bytes of v at out[at..].
fn put_bytes(out: u8[:], at: i64, v: u64, n: i64) {
    for k in n { if at + k >= 0 && at + k < out.len { out[at + k] = ((v >> (8 * k)) & 255) as! u8; } }
}

// ------------------------------------------------------------------------------------------ finding matches

inline fn word32(src: const u8[:], at: i64) -> u32 {
    let b = src[at..at + 4];
    b[0] | b[1] as u32 << 8 | b[2] as u32 << 16 | b[3] as u32 << 24
}

// How many bytes from `a` on are as those from `b` on, which is further.
inline fn same_bytes(src: const u8[:], a: i64, b: i64) -> i64 {
    var x = a;
    var y = b;
    while x >= 0 && x <= y && y <= src.len - 8 {
        let diff = word(src, x) ^ word(src, y);
        if diff != 0 { return y - b + (ctz(diff) >> 3); }
        x += 8;
        y += 8;
    }
    while x >= 0 && x <= y && y < src.len && src[x] == src[y] { x += 1; y += 1; }
    y - b
}

// Notes src[from..from + ll] as literals, and a match behind it.
inline fn note(seqs: Seq[32768]&, lits: u8[:], src: const u8[:], from: i64, ll: i64, ml: i64, of: i64, n: i64&, lit: i64&) {
    let end = from + ll;
    if from >= 0 && end >= from && end <= src.len - 16 && lit >= 0 && lit + ll >= lit && lit + ll <= lits.len - 16 {
        copy16(lits, lit, src, from);
        if ll > 16 {
            var to = lit + 16;
            var fr = from + 16;
            while fr < end && to < lit + ll { copy16(lits, to, src, fr); to += 16; fr += 16; }
        }
    } else { lits[lit..lit + ll].move_from(src[from..end]); }
    seqs[n & 32767] = Seq { ll as! u32, ml as! u32, of as! u32, 0 };
    n += 1;
    lit += ll;
}

// Of the lowest 5, 7 and 8 bytes. The factors have the zeros that shift the others out: shifting v itself would have
// LLVM load it in pieces.
inline fn hash5(v: u64, log: i64) -> i64 { ((v * 14923729446438436864) >> (64 - log)) as! i64 }
inline fn hash7(v: u64, log: i64) -> i64 { ((v * 14923729446516384512) >> (64 - log)) as! i64 }
inline fn hash8(v: u64, log: i64) -> i64 { ((v * 0xCF1BBCDCB7A56463) >> (64 - log)) as! i64 }

// Both finders look at a place in steps, each of which waits for memory: its bytes, their hash, where they were last,
// and what is there. So they are always a place or two ahead with the first ones.
//
// Places are 32-bit numbers, as a frame's part is at most 1 GiB. So the compiler knows that they and sums of them are not
// negative, and leaves out most checks. An offset that is not known is FAR, which is further back than any place is.
let FAR: u32 = 0x80000000;
inline fn known(r: i64) -> u32 { if r > 0 { r as! u32 } else { FAR } }
inline fn unknown(r: u32) -> i64 { if r == FAR { 0 } else { r as i64 } }

// Whether c is in front of p, by no more than the window: one comparison.
inline fn near(c: i64, p: i64, window: i64) -> bool { ((p - c - 1) & 0xffffffff) < window }
// Whether at c are the four or eight bytes v, and it is not too far in front of p.
inline fn four_at(src: const u8[:], c: i64, p: i64, v: u64, window: i64) -> bool {
    c <= src.len - 16 && word32(src, c) == v as! u32 && near(c, p, window)
}
inline fn eight_at(src: const u8[:], c: i64, p: i64, v: u64, window: i64) -> bool {
    c <= src.len - 16 && word(src, c) == v && near(c, p, window)
}

// One table. The longer nothing is found, the more places it leaves out, but of the rest it takes two at a time.
simd fn find_fast(table: u32[65536]&, seqs: Seq[32768]&, lits: u8[:], whole: const u8[:], from: i64, end: i64, log: i64, window: i64, f: Found&) {
    // Nothing here looks further than the block.
    let src = whole[..end];
    let limit = src.len - 16;
    var r1 = known(f.r1);
    var r2 = known(f.r2);
    var n = 0;
    var lit = 0;
    var anchor = from;
    var at = if from == 0 { 1 } else { from };
    while at >= 0 && at + 3 <= limit {
        var step: u32 = 2;
        // Looked at are a and b, and a2, which is as far behind a as b's own next one is behind b.
        var a = at as! u32;
        var b = a + 1;
        var a2 = a + 2;
        var next_step = a + 128;
        var va = word(src, a as i64);
        var vb = word(src, b as i64);
        var ha = hash7(va, log) & 65535;
        var hb = hash7(vb, log) & 65535;
        var c = table[ha] as i64;
        var of = 0;
        while a2 as i64 < limit {
            let p2 = a2 as i64;
            let v2 = word(src, p2);
            table[ha] = a;
            let back = p2 - r1;
            if back >= 0 && back <= p2 && word32(src, back) == v2 as! u32 {
                table[hb] = b;
                at = p2;
                c = back;
                of = 1;
                break;
            }
            if four_at(src, c, a as i64, va, window) {
                table[hb] = b;
                at = a as i64;
                of = 2;
                break;
            }
            c = table[hb] as i64;
            table[hb] = b;
            let h2 = hash7(v2, log) & 65535;
            if four_at(src, c, b as i64, vb, window) {
                if step <= 4 { table[h2] = a2; }
                at = b as i64;
                of = 2;
                break;
            }
            c = table[h2] as i64;
            a = a2;
            va = v2;
            ha = h2;
            b = a2 + 1;
            vb = word(src, p2 + 1);
            hb = hash7(vb, log) & 65535;
            a2 += step;
            if a2 >= next_step { step += 1; next_step += 128; }
        }
        if of == 0 { break; }
        let seen = at;
        let ahead = same_bytes(src, c + 4, at + 4) + 4;
        while at > anchor && c > 0 && src[at - 1] == src[c - 1] { at -= 1; c -= 1; }
        let ml = ahead + (seen - at);
        // Without literals in front of it, the last offset is not to be had as that.
        if of == 2 || at == anchor {
            r2 = r1;
            r1 = (at - c) as! u32;
            of = (at - c) + 3;
        }
        note(seqs, lits, src, anchor, at - anchor, ml, of, n, lit);
        at += ml;
        anchor = at;
        if at > limit || seen < 0 || seen + 2 > src.len - 8 { break; }
        table[hash7(word(src, seen + 2), log) & 65535] = (seen + 2) as! u32;
        if at < 2 { break; }
        table[hash7(word(src, at - 2), log) & 65535] = (at - 2) as! u32;
        // The offset before the last one is common right behind a match.
        while at >= r2 && at <= limit && word32(src, at) == word32(src, at - r2) {
            let len = 4 + same_bytes(src, at - r2 + 4, at + 4);
            let t = r1; r1 = r2; r2 = t;
            table[hash7(word(src, at), log) & 65535] = at as! u32;
            note(seqs, lits, src, at, 0, len, 1, n, lit);
            at += len;
            anchor = at;
        }
    }
    let rest = end - anchor;
    lits[lit..lit + rest].move_from(src[anchor..end]);
    f.seqs = n;
    f.lits = lit + rest;
    f.r1 = unknown(r1);
    f.r2 = unknown(r2);
}

// Two tables: a match of eight bytes is worth more than one of five.
simd fn find_double(short: u32[65536]&, long: u32[131072]&, seqs: Seq[32768]&, lits: u8[:], whole: const u8[:], from: i64, end: i64, log: i64, window: i64, f: Found&) {
    // Nothing here looks further than the block.
    let src = whole[..end];
    let limit = src.len - 16;
    var r1 = known(f.r1);
    var r2 = known(f.r2);
    var n = 0;
    var lit = 0;
    var anchor = from;
    var at = if from == 0 { 1 } else { from };
    let long_log = log + 1;
    while at >= 0 && at < limit {
        var step: u32 = 1;
        var a = at as! u32;
        // The place after this one.
        var b = a + 1;
        var next_step = a + 256;
        var v = word(src, at);
        var hl = hash8(v, long_log) & 131071;
        var cl = long[hl] as i64;
        var m = 0;
        var len = 0;
        var of = 0;
        while b as i64 <= limit {
            let p = a as i64;
            let pb = b as i64;
            let hs = hash5(v, log) & 65535;
            let cs = short[hs] as i64;
            short[hs] = a;
            long[hl] = a;
            let vb = word(src, pb);
            let back = p + 1 - r1;
            if back >= 0 && back <= p + 1 && p < limit && word32(src, back) == (v >> 8) as! u32 {
                at = p + 1;
                len = 4 + same_bytes(src, back + 4, at + 4);
                of = 1;
                break;
            }
            let hb = hash8(vb, long_log) & 131071;
            if eight_at(src, cl, p, v, window) {
                if step < 4 { long[hb] = b; }
                at = p;
                m = cl;
                len = 8 + same_bytes(src, cl + 8, at + 8);
                of = 2;
                break;
            }
            let cb = long[hb] as i64;
            if four_at(src, cs, p, v, window) {
                if step < 4 { long[hb] = b; }
                at = p;
                m = cs;
                len = 4 + same_bytes(src, cs + 4, at + 4);
                of = 2;
                // There may be a longer one further on.
                if eight_at(src, cb, pb, vb, window) {
                    let other = 8 + same_bytes(src, cb + 8, pb + 8);
                    if other > len { at = pb; m = cb; len = other; }
                }
                break;
            }
            a = b;
            if b >= next_step { step += 1; next_step += 256; }
            b += step;
            v = vb;
            hl = hb;
            cl = cb;
        }
        if of == 0 { break; }
        if of == 2 {
            while at > anchor && m > 0 && src[at - 1] == src[m - 1] { at -= 1; m -= 1; len += 1; }
            r2 = r1;
            r1 = (at - m) as! u32;
            of = (at - m) + 3;
        }
        note(seqs, lits, src, anchor, at - anchor, len, of, n, lit);
        // The last place that was looked at from the start of the loop is a.
        let inside = a as i64 + 2;
        at += len;
        anchor = at;
        if at > limit || inside > src.len - 8 { break; }
        let vi = word(src, inside);
        short[hash5(vi, log) & 65535] = inside as! u32;
        long[hash8(vi, long_log) & 131071] = inside as! u32;
        if at < 2 { break; }
        long[hash8(word(src, at - 2), long_log) & 131071] = (at - 2) as! u32;
        short[hash5(word(src, at - 1), log) & 65535] = (at - 1) as! u32;
        while at >= r2 && at <= limit && word32(src, at) == word32(src, at - r2) {
            let more = 4 + same_bytes(src, at - r2 + 4, at + 4);
            let t = r1; r1 = r2; r2 = t;
            let w = word(src, at);
            short[hash5(w, log) & 65535] = at as! u32;
            long[hash8(w, long_log) & 131071] = at as! u32;
            note(seqs, lits, src, at, 0, more, 1, n, lit);
            at += more;
            anchor = at;
        }
    }
    let rest = end - anchor;
    lits[lit..lit + rest].move_from(src[anchor..end]);
    f.seqs = n;
    f.lits = lit + rest;
    f.r1 = unknown(r1);
    f.r2 = unknown(r2);
}

// ------------------------------------------------------------------------------------------------ FSE codes

// log2 of x in 256ths, and a little off.
fn log2_256(x: i64) -> i64 {
    let k = ilog2(x);
    k * 256 + ((x << 8) >> k) - 256
}

// Shares out 1 << log states over symbols by how often they are, one at least for each that there is.
fn normalize(count: const i64[:], total: i64, log: i64, norm: i64[:]) {
    let size = 1 << log;
    var left = size;
    for c, s in count {
        var p = 0;
        if c > 0 {
            p = max((c * size + (total >> 1)) / max(total, 1), 1);
            left -= p;
        }
        if s < norm.len { norm[s] = p; }
    }
    // What rounding left over goes to the most common, or comes off them.
    while left != 0 {
        var most = 0;
        for p, s in norm { if p > norm[most] { most = s; } }
        if left > 0 { norm[most] += left; left = 0; }
        else {
            let off = min(-left, max(norm[most] >> 2, 1));
            norm[most] -= off;
            left += off;
        }
    }
}

// Makes c for these shares. -1 is one state, at the end of the table.
fn make_coder(c: Coder&, norm: const i64[:], log: i64) {
    let size = 1 << log;
    var from: i64[65] = [0; 65];
    var high = size - 1;
    var sum = 0;
    for p, s in norm {
        from[s & 63] = sum;
        if p < 0 { spread[high & 511] = s as! u8; high -= 1; sum += 1; }
        else { sum += p; }
    }
    let step = (size >> 1) + (size >> 3) + 3;
    var at = 0;
    for p, s in norm {
        for k in max(p, 0) {
            spread[at & 511] = s as! u8;
            at = (at + step) & (size - 1);
            while at > high { at = (at + step) & (size - 1); }
        }
    }
    for i in size {
        let s = spread[i & 511] & 63;
        c.states[from[s] & 511] = (size + i) as! u16;
        from[s] += 1;
    }
    sum = 0;
    for p, s in norm {
        let n = abs(p);
        if n == 1 {
            c.symbols[s & 63] = symbol((log << 16) - size, sum - 1);
        } else if n > 1 {
            let most = log - ilog2(n - 1);
            c.symbols[s & 63] = symbol((most << 16) - (n << most), sum - n);
        }
        sum += n;
    }
    c.log = log;
}

// The state that writing backwards starts in, for the last symbol.
inline fn start(c: const Coder&, s: i64) -> u64 {
    if c.log == 0 { return 0; }
    let e = c.symbols[s & 63];
    let b = (e & 0xffffffff) as! i64;
    let n = (b + 32768) >> 16;
    c.states[((((n << 16) - b) >> n) + ((e >> 32) & 511) as! i64) & 511]
}
inline fn step(c: const Coder&, state: u64&, s: i64, w: Put&) {
    let e = c.symbols[s & 63];
    let n = ((state + e) >> 16) & 63;
    add(w, low(state, n as! i64), n as! i64);
    state = c.states[(((state >> n) + (e >> 32)) & 511) as! i64];
}

// Writes the shares at out[at..], and gives where that ends.
fn put_norm(out: u8[:], at: i64, norm: const i64[:], log: i64) -> i64 {
    var w = Put { (log - 5) as! u64, 4, at };
    var left = (1 << log) + 1;
    var s = 0;
    while left > 1 && s < norm.len {
        let bits = ilog2(left) + 1;
        let low_end = (1 << bits) - 1 - left;
        let half = 1 << (bits - 1);
        let p = norm[s];
        s += 1;
        let v = p + 1;
        if v < low_end { add(w, v as! u64, bits - 1); }
        else { add(w, (if v >= half { v + low_end } else { v }) as! u64, bits); }
        flush(out, w);
        left -= abs(p);
        if p == 0 {
            var zeros = 0;
            while s < norm.len && norm[s] == 0 { zeros += 1; s += 1; }
            while zeros >= 3 { add(w, 3, 2); flush(out, w); zeros -= 3; }
            add(w, zeros as! u64, 2);
            flush(out, w);
        }
    }
    w.n += 7;
    flush(out, w);
    w.at
}

// How many bits these counts take with these shares, in 256ths, or a great many if they do not fit.
fn cost(count: const i64[:], norm: const i64[:], log: i64) -> i64 {
    var sum = 0;
    for c, s in count {
        if c == 0 { continue; }
        if s >= norm.len || norm[s] == 0 { return 1 << 60; }
        sum += c * (log * 256 - log2_256(abs(norm[s])));
    }
    sum
}

// Picks a table for one of the three codes, makes c of it and writes it at out[at..]. Gives the mode and the new `at`.
fn put_table(c: Coder&, count: const i64[:], total: i64, preset: const i8[:], preset_log: i64, max_log: i64, out: u8[:], at: i64) -> i64, i64 {
    var norm: i64[64] = [0; 64];
    var symbols = 0;
    var kinds = 0;
    for n, s in count { if n > 0 { symbols = s + 1; kinds += 1; } }
    let used = count[..symbols];
    for p, s in preset { norm[s & 63] = p; }
    let preset_cost = cost(used, norm[..preset.len], preset_log);
    if kinds == 1 {
        if preset_cost > 8 * 256 {
            c.states[0] = 0;
            c.symbols[(symbols - 1) & 63] = 0;
            c.log = 0;
            put_bytes(out, at, (symbols - 1) as! u64, 1);
            return 1, at + 1;
        }
    } else if total > 16 {
        // No more states than there is something to tell apart, and enough for all symbols.
        let log = min(max(min(ilog2(total - 1) - 2, max_log), max(ilog2(symbols) + 1, 5)), max_log);
        var ours: i64[64] = [0; 64];
        normalize(used, total, log, ours[..symbols]);
        let end = put_norm(out, at, ours[..symbols], log);
        if cost(used, ours[..symbols], log) + (end - at) * 2048 < preset_cost {
            make_coder(c, ours[..symbols], log);
            return 2, end;
        }
    }
    make_coder(c, norm[..preset.len], preset_log);
    return 0, at;
}

// ------------------------------------------------------------------------------------------------- Huffman

// The code of a byte, and how long it is: code << 8 | length.
// Each byte's code, at the top, and at the bottom how many bits it has.
var codes: u64[256] = [0; 256];

simd fn count_bytes(src: const u8[:], count: i64[256]&) {
    // Four tables, as the same byte again would have to wait for itself.
    var a: u32[256] = [0; 256];
    var b: u32[256] = [0; 256];
    var c: u32[256] = [0; 256];
    var d: u32[256] = [0; 256];
    var i = 0;
    while i <= src.len - 8 {
        let w = word(src, i);
        a[(w & 255) as! u8] += 1;
        b[((w >> 8) & 255) as! u8] += 1;
        c[((w >> 16) & 255) as! u8] += 1;
        d[((w >> 24) & 255) as! u8] += 1;
        a[((w >> 32) & 255) as! u8] += 1;
        b[((w >> 40) & 255) as! u8] += 1;
        c[((w >> 48) & 255) as! u8] += 1;
        d[(w >> 56) as! u8] += 1;
        i += 8;
    }
    while i < src.len { a[src[i]] += 1; i += 1; }
    for k in 256 { count[k] = a[k] as i64 + b[k] + c[k] + d[k]; }
}

// Lengths of at most 11 for the n symbols there are, two or more. Gives the longest.
fn code_lengths(count: const i64[256]&, lengths: u8[256]&) -> i64 {
    // Sorted from rare to common, by nine bits of the count and then nine more.
    var one: u32[256] = [0; 256];
    var two: u32[256] = [0; 256];
    var n = 0;
    for c, s in count { lengths[s] = 0; if c > 0 { one[n & 255] = (c << 8 | s) as! u32; n += 1; } }
    for pass in 2 {
        var at: i64[513] = [0; 513];
        for i in n { at[(((if pass == 0 { one } else { two })[i & 255] >> (8 + 9 * pass)) & 511) as! i64 + 1] += 1; }
        for i in 512 { at[i + 1] += at[i]; }
        for i in n {
            let e = (if pass == 0 { one } else { two })[i & 255];
            let k = ((e >> (8 + 9 * pass)) & 511) as! i64;
            if pass == 0 { two[at[k] & 255] = e; } else { one[at[k] & 255] = e; }
            at[k] += 1;
        }
    }
    // The two rarest join again and again. Joined ones come out in order, so two queues do.
    var weight: i64[512] = [0; 512];
    var parent: i64[512] = [0; 512];
    for i in n { weight[i & 511] = one[i & 255] >> 8; }
    var leaf = 0;
    var node = n;
    for i in n - 1 {
        let made = n + i;
        var sum = 0;
        for k in 2 {
            var pick = node;
            if leaf < n && (node >= made || weight[leaf & 511] <= weight[node & 511]) { pick = leaf; leaf += 1; }
            else { node += 1; }
            sum += weight[pick & 511];
            parent[pick & 511] = made;
        }
        weight[made & 511] = sum;
    }
    // From the root down: how deep each is, and how many leaves are at each depth.
    let root = 2 * n - 2;
    var depth: i64[512] = [0; 512];
    var many: i64[12] = [0; 12];
    var i = root - 1;
    while i >= 0 {
        depth[i & 511] = depth[parent[i & 511] & 511] + 1;
        if i < n { many[min(depth[i & 511], 11) % 12] += 1; }
        i -= 1;
    }
    // Codes that were cut short take too much room: make others longer until it fits.
    var room = 0;
    for m, d in many { if d > 0 { room += m << (11 - d); } }
    while room > 2048 {
        many[11] -= 1;
        var d = 10;
        while d > 1 && many[d % 12] == 0 { d -= 1; }
        many[d % 12] -= 1;
        many[(d + 1) % 12] += 2;
        room -= 1;
    }
    var longest = 0;
    var s = 0;
    for d in 1..12 {
        let len = 12 - d;
        if many[len] > 0 && longest == 0 { longest = len; }
        for k in many[len] { lengths[(one[s & 255] & 255) as! i64] = len as! u8; s += 1; }
    }
    return longest;
}

// Writes the code as weights at out[at..], for symbols up to `last`. Gives where that ends, or 0 if it cannot be.
fn put_weights(lengths: const u8[256]&, last: i64, longest: i64, out: u8[:], at: i64) -> i64 {
    // The last weight is not written, as it follows from the others.
    var weights: u8[256] = [0; 256];
    var count: i64[12] = [0; 12];
    for s in last {
        let len = lengths[s & 255] as i64;
        let w = if len == 0 { 0 } else { longest + 1 - len };
        weights[s & 255] = w as! u8;
        count[w % 12] += 1;
    }
    var end = 0;
    var symbols = 0;
    var kinds = 0;
    var most = 0;
    for n, w in count { if n > 0 { symbols = w + 1; kinds += 1; most = max(most, n); } }
    if last > 2 && kinds > 1 && most > 1 {
        let log = min(max(ilog2(last - 1) - 2, max(ilog2(symbols) + 1, 5)), 6);
        var norm: i64[12] = [0; 12];
        normalize(count[..symbols], last, log, norm[..symbols]);
        let body = put_norm(out, at + 1, norm[..symbols], log);
        make_coder(weight_coder, norm[..symbols], log);
        // Two states in turn, from the last weight to the first.
        var w = Put { 0, 0, body };
        var even: u64 = 0;
        var odd: u64 = 0;
        var i = last - 1;
        while i >= 0 {
            let v = weights[i & 255] as i64;
            if i >= last - 2 { if i & 1 == 0 { even = start(weight_coder, v); } else { odd = start(weight_coder, v); } }
            else if i & 1 == 0 { step(weight_coder, even, v, w); }
            else { step(weight_coder, odd, v, w); }
            flush(out, w);
            i -= 1;
        }
        add(w, low(odd, log), log);
        add(w, low(even, log), log);
        close(out, w);
        let size = w.at - at - 1;
        if size < 128 { put_bytes(out, at, size as! u64, 1); end = w.at; }
    }
    let plain = at + 1 + ((last + 1) >> 1);
    if last <= 128 && (end == 0 || plain <= end) {
        put_bytes(out, at, (127 + last) as! u64, 1);
        for k in (last + 1) >> 1 {
            let two = weights[(2 * k) & 255] << 4 | weights[(2 * k + 1) & 255];
            put_bytes(out, at + 1 + k, two, 1);
        }
        end = plain;
    }
    return end;
}

// One stream of literals at out[at..], from the last to the first. Gives where it ends.
simd fn put_stream(codes: const u64[256]&, lits: const u8[:], out: u8[:], from: i64) -> i64 {
    // The newest bits are at the top of acc, n of them. What n and acc have besides is from the counts in `codes`, which
    // are not worth taking out each time.
    var acc: u64 = 0;
    var n: u64 = 0;
    var at = from;
    var i = lits.len;
    inline fn put(b: u8) {
        let e = codes[b];
        acc = acc >> (e & 63) | e;
        n += e;
    }
    inline fn flush() {
        n &= 63;
        if at >= 0 && at <= out.len - 8 { put64(out, at, acc >> ((0 - n) & 63)); }
        at += (n >> 3) as! i64;
        n &= 7;
    }
    while i & 3 != 0 && i > 0 {
        i -= 1;
        put(lits[i]);
    }
    if i < lits.len { flush(); }
    // Four codes of eleven bits, and seven bits that were left, fit.
    while i >= 4 && i <= lits.len {
        let b = lits[i - 4..i];
        // First two and two together, so that only the last step waits for those before.
        let e3 = codes[b[3]];
        let e2 = codes[b[2]];
        let e1 = codes[b[1]];
        let e0 = codes[b[0]];
        let late = e1 + e0;
        let four = ((e3 >> (e2 & 63) | e2) >> (late & 63)) | (e1 >> (e0 & 63) | e0);
        let bits = e3 + e2 + late;
        acc = acc >> (bits & 63) | four;
        n += bits;
        flush();
        i -= 4;
    }
    // Whole bytes, with a one bit behind the last code.
    let rest = if n == 0 { 0 as u64 } else { acc >> ((0 - n) & 63) };
    put_bytes(out, at, rest | (1 as u64) << (n & 63), 1);
    return at + 1;
}

// The literals section at out[0..]. Gives its size.
fn put_literals(lits: const u8[:], out: u8[:]) -> i64 {
    let n = lits.len;
    inline fn plain(kind: i64) -> i64 {
        // Sizes of 5, 12 or 20 bits.
        let size = if n < 32 { 1 } else if n < 4096 { 2 } else { 3 };
        let head = if n < 32 { kind | n << 3 } else if n < 4096 { kind | 4 | n << 4 } else { kind | 12 | n << 4 };
        put_bytes(out, 0, head as! u64, size);
        if kind == 1 { out[size] = lits[0]; return size + 1; }
        out[size..size + n].move_from(lits);
        size + n
    }
    if n < 64 { return plain(0); }
    var count: i64[256] = [0; 256];
    count_bytes(lits, count);
    var last = 0;
    var most = 0;
    for c, s in count { if c > 0 { last = s; most = max(most, c); } }
    if most == n { return plain(1); }
    // Nearly even: not worth it.
    if most <= (n >> 7) + 4 { return plain(0); }
    var lengths: u8[256] = [0; 256];
    let longest = code_lengths(count, lengths);
    // Codes count up from the longest, and among the same length by symbol.
    var next: i64[13] = [0; 13];
    var many: i64[13] = [0; 13];
    var bits = 0;
    for len, s in lengths { many[len % 13] += 1; bits += count[s] * len; }
    var code = 0;
    var len = longest;
    while len > 0 {
        next[len % 13] = code;
        code = (code + many[len % 13]) >> 1;
        len -= 1;
    }
    for l, s in lengths { if l > 0 { codes[s] = (next[l % 13] as! u64) << (64 - l) | l; next[l % 13] += 1; } else { codes[s] = 0; } }

    let one = n < 256;
    let head = if n < 1024 { 3 } else if n < 16384 { 4 } else { 5 };
    var at = put_weights(lengths, last, longest, out, head);
    if at == 0 || at - head + (bits >> 3) + 10 >= n - (n >> 6) { return plain(0); }
    if one { at = put_stream(codes, lits, out, at); }
    else {
        let seg = (n + 3) >> 2;
        let jump = at;
        at += 6;
        for k in 3 {
            let end = put_stream(codes, lits[k * seg..(k + 1) * seg], out, at);
            put_bytes(out, jump + 2 * k, (end - at) as! u64, 2);
            at = end;
        }
        at = put_stream(codes, lits[3 * seg..], out, at);
    }
    let size = at - head;
    if at + 8 > out.len || size >= n { return plain(0); }
    let form = if one { 0 } else { head - 2 };
    let width = if head == 3 { 10 } else if head == 4 { 14 } else { 18 };
    put_bytes(out, 0, (2 | form << 2 | n << 4 | size << (4 + width)) as! u64, head);
    return at;
}

// ----------------------------------------------------------------------------------------------- sequences

// Finds the codes of the first n of `seqs`, and how often each is.
simd fn count_codes(seqs: Seq[32768]&, n: i64, lls: i64[64]&, mls: i64[64]&, ofs: i64[64]&) {
    // Every other one apart, as the same code again would have to wait for itself.
    var all: u32[384] = [0; 384];
    for i in n {
        let k = i & 32767;
        let s = seqs[k];
        let l = if s.ll < 64 { LL_CODE[s.ll & 63] as i64 } else { ilog2(s.ll) + 19 };
        let b = s.ml - 3;
        let m = if b < 128 { ML_CODE[b & 127] as i64 } else { ilog2(b) + 36 };
        let o = ilog2(s.of) & 31;
        seqs[k].codes = (o | m << 8 | l << 16) as! u32;
        let half = (i & 1) << 6;
        all[half + (l & 63)] += 1;
        all[half + (m & 63) + 128] += 1;
        all[half + o + 256] += 1;
    }
    for k in 64 {
        lls[k] = all[k] as i64 + all[k + 64];
        mls[k] = all[k + 128] as i64 + all[k + 192];
        ofs[k] = all[k + 256] as i64 + all[k + 320];
    }
}

// LL_BITS and ML_BITS, with zeros up to 64.
let LL_EXTRA: u8[64] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11,
    12, 13, 14, 15, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
let ML_EXTRA: u8[64] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

// Puts how many extra bits each code has in what there is for it.
fn put_extra(c: Coder&, extra: const u8[64]&) { for &e, i in c.symbols { e = e & 0xffffffffffff | extra[i] as u64 << 48; } }

// The bits of the sequences at out[at..], from the last to the first. Gives where they end.
simd fn put_bits(seqs: const Seq[32768]&, lls: const Coder&, mls: const Coder&, ofs: const Coder&, n: i64, out: u8[:], from: i64) -> i64 {
    var acc: u64 = 0;
    var have: u64 = 0;
    var at = from;
    inline fn put(v: u64, n: u64) {
        acc |= (v & (((1 as u64) << (n & 63)) - 1)) << (have & 63);
        have += n;
    }
    inline fn flush() {
        if at >= 0 && at <= out.len - 8 { put64(out, at, acc); }
        at += (have >> 3) as! i64;
        acc >>= have & 56;
        have &= 7;
    }
    inline fn go(c: const Coder&, state: u64&, e: u64) {
        let n = ((state + e) >> 16) & 63;
        put(state, n);
        state = c.states[(((state >> n) + (e >> 32)) & 511) as! i64];
    }
    // The lengths, and the offset.
    inline fn extra(s: Seq, el: u64, em: u64) {
        let lb = el >> 48;
        let mb = em >> 48;
        let ob = (s.codes & 31) as u64;
        // There are up to 7 bits left over and 26 of the states.
        if lb + mb + ob > 31 {
            flush();
            put(s.ll, lb);
            put(s.ml - 3, mb);
            flush();
        } else {
            put(s.ll, lb);
            put(s.ml - 3, mb);
        }
        put(s.of, ob);
        flush();
    }
    var i = n - 1;
    let last = seqs[i & 32767];
    var l = start(lls, (last.codes >> 16) & 63);
    var m = start(mls, (last.codes >> 8) & 63);
    var o = start(ofs, last.codes & 63);
    extra(last, lls.symbols[(last.codes >> 16) & 63], mls.symbols[(last.codes >> 8) & 63]);
    while i > 0 {
        i -= 1;
        let s = seqs[i & 32767];
        let el = lls.symbols[(s.codes >> 16) & 63];
        let em = mls.symbols[(s.codes >> 8) & 63];
        go(ofs, o, ofs.symbols[s.codes & 63]);
        go(mls, m, em);
        go(lls, l, el);
        extra(s, el, em);
    }
    put(m, mls.log as! u64);
    put(o, ofs.log as! u64);
    put(l, lls.log as! u64);
    // A one bit, and zeros to the end of the byte.
    put(1, 1);
    have += 7;
    flush();
    return at;
}

// The sequences section at out[from..]. Gives where it ends.
fn put_sequences(n: i64, out: u8[:], from: i64) -> i64 {
    var at = from;
    if n < 128 { put_bytes(out, at, n as! u64, 1); at += 1; }
    else if n < 0x7F00 { put_bytes(out, at, ((n >> 8) + 128 | (n & 255) << 8) as! u64, 2); at += 2; }
    else { put_bytes(out, at, (255 | (n - 0x7F00) << 8) as! u64, 3); at += 3; }
    if n == 0 { return at; }
    var lls: i64[64] = [0; 64];
    var mls: i64[64] = [0; 64];
    var ofs: i64[64] = [0; 64];
    count_codes(seqs, n, lls, mls, ofs);
    let modes = at;
    let a, a_end = put_table(ll_coder, lls[..36], n, LL_NORM, 6, 9, out, at + 1);
    let b, b_end = put_table(of_coder, ofs[..32], n, OF_NORM, 5, 8, out, a_end);
    let c, c_end = put_table(ml_coder, mls[..53], n, ML_NORM, 6, 9, out, b_end);
    put_bytes(out, modes, (a << 6 | b << 4 | c << 2) as! u64, 1);
    put_extra(ll_coder, LL_EXTRA);
    put_extra(ml_coder, ML_EXTRA);
    return put_bits(seqs, ll_coder, ml_coder, of_coder, n, out, c_end);
}

// ------------------------------------------------------------------------------------------------ for Rust

// How far back matches may be, as a power of two.
fn window_log(level: i64) -> i64 { if level <= 1 { 19 } else { 21 } }

// The start of a frame for n bytes, at the start of dst, which has 18 bytes or more. Gives its size.
export fn frame_start(n: i64, level: i64, checksum: bool, dst: u8[:]) -> i64 {
    let log = window_log(level);
    let single = n <= 1 << log;
    let size = if n < 256 { 0 } else if n < 65792 { 1 } else if n < 0xFFFFFFFF { 2 } else { 3 };
    put_bytes(dst, 0, MAGIC, 4);
    put_bytes(dst, 4, (size << 6 | (if single { 32 } else { 0 }) | (if checksum { 4 } else { 0 })) as! u64, 1);
    var at = 5;
    if !single { put_bytes(dst, at, ((log - 10) << 3) as! u64, 1); at += 1; }
    let bytes = [if single { 1 } else { 0 }, 2, 4, 8][size];
    put_bytes(dst, at, (if size == 1 { n - 256 } else { n }) as! u64, bytes);
    return at + bytes;
}

// The blocks of src, which is at most 1 GiB: a frame's data or a part of it. `first` and `last` say which part. Matches
// stay inside it. Gives how much of dst it took.
export fn blocks(src: const u8[:], level: i64, first: bool, last: bool, dst: u8[:]) -> i64 {
    // Tables no larger than there is something to put in.
    let most = if level <= 1 { 14 } else { 16 };
    let log = min(most, max(ilog2(max(src.len, 1)) + 1, 8));
    fill(short_table[..1 << log], 0);
    if level > 1 { fill(long_table[..2 << log], 0); }
    let window = 1 << window_log(level);
    var f = if first { Found { 0, 0, 1, 4 } } else { Found { 0, 0, 0, 0 } };
    var from = 0;
    var at = 0;
    loop {
        let end = min(from + BLOCK_MAX, src.len);
        let n = end - from;
        let final = end == src.len;
        var kind = 0;
        var size = n;
        let before = f;
        if n > 24 {
            if level <= 1 { find_fast(short_table, seqs, literals, src, from, end, log, window, f); }
            else { find_double(short_table, long_table, seqs, literals, src, from, end, log, window, f); }
            let got = put_sequences(f.seqs, packed, put_literals(literals[..f.lits], packed));
            if got < n - (n >> 7) { kind = 2; size = got; }
            // The offsets of a block that is not written do not count.
            else { f.r1 = before.r1; f.r2 = before.r2; }
        }
        if at + 3 + size > dst.len { return E_SPACE; }
        put_bytes(dst, at, ((if final && last { 1 } else { 0 }) | kind << 1 | size << 3) as! u64, 3);
        at += 3;
        if kind == 2 { dst[at..at + size].move_from(packed[..size]); }
        else { dst[at..at + size].move_from(src[from..end]); }
        at += size;
        from = end;
        if final { return at; }
    }
    return at;
}

export fn checksum(src: const u8[:]) -> u64 { xxh64(src) }
