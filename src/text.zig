// Full text search (Query.text).
//
// A document's text fields (Config.text_fields) are analyzed into words:
// folded (lowercase, accents removed), singularized, and negation-aware
// ("non-alcoholic", "alcohol free", "sans alcool" and "alkoholfrei" are a
// negated "alcohol", a different word from "alcohol"). The words are indexed
// twice:
//   - As trigrams. Each is a set in the hidden facet "" (an isolated facet:
//     it's never counted). A word is padded with a start marker, so a query
//     word's candidates, the AND of its trigrams, are documents with a word
//     that starts with it: "ice" doesn't find "rice".
//   - As the document's encoded words (Snapshot.texts), which candidates are
//     checked against and ranked with.
//
// The values of some facets are searched too, as labels
// (Config.text_categories and text_attributes): "category:alcohol/wine"
// answers to "alcohol" and to "wine". When a query word names a category,
// the category, not the title, decides whether a document is one: root beer
// isn't a beer. Only negated labels match negated words: "alcohol" doesn't
// find "category:beverages/alcohol-free".
//
// Results are ranked in tiers, never by a sum that lets a strong match on one
// word beat a match on all of them: every word matched, then documents that
// are what the last word (the "head": chicken *soup*) names, then a score.
const std = @import("std");

const Set = @import("Set.zig").Set;
const Snapshot = @import("Snapshot.zig");
const tuning = @import("tuning.zig");

const Schema = Snapshot.Schema;
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Encoded words
// ---------------------------------------------------------------------------

// A document's analyzed text:
//   u16 (little-endian): the length of its title, the first text field
//   for each field that has words: field_flag | field, followed by the words,
//   each: [neg_flag] | len, followed by len bytes
const field_flag: u8 = 0x80;
const neg_flag: u8 = 0x40;
pub const max_word_len = 0x3F;
// The field's index is the 7 bits after field_flag.
pub const max_fields = 0x7F;

pub const Word = struct {
    field: u8,
    text: []const u8,
    neg: bool,
};

pub const Words = struct {
    buf: []const u8,
    pos: usize = 2,
    field: u8 = 0,

    pub fn init(encoded: []const u8) Words {
        return .{ .buf = encoded, .pos = @min(2, encoded.len) };
    }

    pub fn next(self: *Words) ?Word {
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            self.pos += 1;
            if (b & field_flag != 0) {
                self.field = b & ~field_flag;
                continue;
            }
            const len = b & max_word_len;
            const text = self.buf[self.pos..][0..len];
            self.pos += len;
            return .{ .field = self.field, .text = text, .neg = b & neg_flag != 0 };
        }
        return null;
    }
};

pub fn titleLen(encoded: []const u8) u16 {
    if (encoded.len < 2) return 0;
    return std.mem.readInt(u16, encoded[0..2], .little);
}

// Encodes a document's text fields (one per Config.text_fields, "" for none).
// out is empty when there are no words.
pub fn encode(allocator: Allocator, analyzer: *Analyzer, fields: []const []const u8, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    var len: [2]u8 = undefined;
    std.mem.writeInt(u16, &len, @intCast(@min(std.math.maxInt(u16), if (fields.len == 0) 0 else fields[0].len)), .little);
    try out.appendSlice(allocator, &len);
    for (fields, 0..) |text, i| {
        try analyzer.field(allocator, out, @intCast(i), text);
    }
    if (out.items.len == 2) {
        out.clearRetainingCapacity();
    }
}

// ---------------------------------------------------------------------------
// Trigrams
// ---------------------------------------------------------------------------

// Before a word, so that its first trigrams only match words that start the
// same way. Never a byte that's in a word, or a hierarchy separator
// (Database.init checks it).
const word_start: u8 = 0x01;
const word_negated: u8 = 0x02;

// The hidden facet: its sets' keys are "\x00" and a trigram.
pub const facet = "";

pub fn validSeparator(sep: u8) bool {
    return sep == 0 or (sep > word_negated and sep < 0x80 and std.ascii.isAlphanumeric(sep) == false);
}

const Term = struct {
    buf: [2 + max_word_len]u8 = undefined,
    len: usize = 0,

    fn init(text: []const u8, neg: bool) Term {
        var self: Term = .{};
        self.buf[0] = word_start;
        self.len = 1;
        if (neg) {
            self.buf[1] = word_negated;
            self.len = 2;
        }
        const n = @min(text.len, max_word_len);
        @memcpy(self.buf[self.len..][0..n], text[0..n]);
        self.len += n;
        return self;
    }

    fn slice(self: *const Term) []const u8 {
        return self.buf[0..self.len];
    }
};

// The keys of the trigram sets of every word, 4 bytes each, appended to out.
pub fn trigramKeys(allocator: Allocator, encoded: []const u8, out: *std.ArrayList(u8)) !void {
    var words: Words = .init(encoded);
    while (words.next()) |w| {
        const term: Term = .init(w.text, w.neg);
        const t = term.slice();
        if (t.len < 3) continue;
        for (0..t.len - 2) |i| {
            try out.append(allocator, 0);
            try out.appendSlice(allocator, t[i..][0..3]);
        }
    }
}

// ---------------------------------------------------------------------------
// Analysis: fold, split, negate, singularize
// ---------------------------------------------------------------------------

pub const Analyzer = struct {
    // the current field's folded words, end to end
    chars: std.ArrayList(u8) = .empty,
    // where each word ends in chars
    ends: std.ArrayList(u32) = .empty,
    toks: std.ArrayList(Tok) = .empty,

    const Tok = struct {
        start: u32,
        len: u32,
        // singularized with a "y": "cherries" => "cherr" + "y"
        y: bool = false,
        neg: bool = false,
    };

    pub fn deinit(self: *Analyzer, allocator: Allocator) void {
        self.chars.deinit(allocator);
        self.ends.deinit(allocator);
        self.toks.deinit(allocator);
    }

    // Appends the words of text, as field `index`, to out (see Words).
    pub fn field(self: *Analyzer, allocator: Allocator, out: *std.ArrayList(u8), index: u8, text: []const u8) !void {
        try self.split(allocator, text);
        try self.negate(allocator);
        if (self.toks.items.len == 0) return;

        try out.append(allocator, field_flag | index);
        for (self.toks.items) |tok| {
            const w = self.chars.items[tok.start..][0..tok.len];
            const len = @min(max_word_len, w.len + @intFromBool(tok.y));
            try out.append(allocator, (if (tok.neg) neg_flag else 0) | @as(u8, @intCast(len)));
            const take = @min(w.len, len);
            try out.appendSlice(allocator, w[0..take]);
            if (len > take) try out.append(allocator, 'y');
        }
    }

    fn word(self: *const Analyzer, i: usize) []const u8 {
        return self.chars.items[self.start(i)..self.ends.items[i]];
    }

    fn start(self: *const Analyzer, i: usize) u32 {
        return if (i == 0) 0 else self.ends.items[i - 1];
    }

    fn negate(self: *Analyzer, allocator: Allocator) !void {
        self.toks.clearRetainingCapacity();
        const n = self.ends.items.len;
        var negate_next = false;
        for (0..n) |i| {
            const w = self.word(i);
            const s = self.start(i);
            if (negate_next) {
                if (isFiller(w) or isZero(w)) {
                    try self.toks.append(allocator, .{ .start = s, .len = @intCast(w.len) });
                    continue;
                }
                negate_next = false;
                if (isNumber(w)) {
                    // "0.5% alcohol" is alcohol
                    try self.toks.append(allocator, .{ .start = s, .len = @intCast(w.len) });
                    continue;
                }
                if (isNegator(w) == false) {
                    try self.toks.append(allocator, singular(s, w, true));
                    continue;
                }
            }

            const next: []const u8 = if (i + 1 < n) self.word(i + 1) else "";
            if (isPostfixNegator(w)) {
                // "gluten free" negates the word before, however it's
                // written: documents and queries have "grain free" and
                // "grain-free" alike. "Bread free of gluten" negates the word
                // after, unless the word before is something left out:
                // "alcohol free de-alcoholised wine". Neither in "buy one get
                // one free" or "free range".
                const prev: ?*Tok = if (self.toks.items.len == 0) null else &self.toks.items[self.toks.items.len - 1];
                if (isFiller(next) and (prev == null or self.negatableTok(prev.?.*) == false)) {
                    negate_next = true;
                } else if (prev) |p| {
                    const prev_text = self.chars.items[p.start..][0..p.len];
                    if (isFreeAs(next) == false and isFreeOf(prev_text)) {
                        p.neg = true;
                    }
                }
                try self.toks.append(allocator, .{ .start = s, .len = @intCast(w.len) });
                continue;
            }
            if (isZero(w) and i > 0 and isNumber(self.word(i - 1))) {
                // the decimals of "5.0% alcohol", or "1,000 calories"
                try self.toks.append(allocator, .{ .start = s, .len = @intCast(w.len) });
                continue;
            }
            if (isPrefixNegator(w) or isZero(w)) {
                // "zero", "no" and "0" are also names and quantities: "Coke
                // Zero Cherry", "No Name". They only negate what products
                // commonly leave out.
                if (isAmbiguousNegator(w) == false or self.negatableAfter(i)) {
                    negate_next = true;
                }
                try self.toks.append(allocator, .{ .start = s, .len = @intCast(w.len) });
                continue;
            }
            if (compoundNegation(w)) |stem| {
                // "alkoholfrei", "glutenfree", "sugarless", but not "carefree"
                const tok = singular(s, stem, true);
                if (self.negatableTok(tok)) {
                    try self.toks.append(allocator, tok);
                    continue;
                }
            }
            try self.toks.append(allocator, singular(s, w, false));
        }
    }

    // Is what word i would negate (past "added", "de", ...) something that's
    // left out of products?
    fn negatableAfter(self: *const Analyzer, i: usize) bool {
        var j = i + 1;
        while (j < self.ends.items.len) : (j += 1) {
            const w = self.word(j);
            if (isFiller(w) or isZero(w)) continue;
            return self.negatableTok(singular(self.start(j), w, false));
        }
        return false;
    }

    // Is the (singularized) token something products leave out?
    fn negatableTok(self: *const Analyzer, tok: Tok) bool {
        var buf: [max_word_len + 1]u8 = undefined;
        if (tok.len + 1 > buf.len) return false;
        @memcpy(buf[0..tok.len], self.chars.items[tok.start..][0..tok.len]);
        var len: usize = tok.len;
        if (tok.y) {
            buf[len] = 'y';
            len += 1;
        }
        return isNegatable(buf[0..len]);
    }

    // Folded words, into chars and ends.
    fn split(self: *Analyzer, allocator: Allocator, text: []const u8) !void {
        self.chars.clearRetainingCapacity();
        self.ends.clearRetainingCapacity();

        var in_word = false;

        var i: usize = 0;
        while (i < text.len) {
            const b = text[i];
            var folded: Folded = undefined;
            var cp: u21 = b;
            if (b < 0x80) {
                i += 1;
                folded = if (std.ascii.isAlphanumeric(b)) .keep else .separator;
            } else {
                // A byte that can't start a sequence (a continuation byte,
                // 0xF8 to 0xFF) is invalid, as is a truncated sequence:
                // utf8Decode takes 1 byte as it is.
                const len = std.unicode.utf8ByteSequenceLength(b) catch 0;
                const seq = text[i..@min(text.len, i + len)];
                if (len != 0 and seq.len == len) {
                    if (std.unicode.utf8Decode(seq)) |decoded| {
                        cp = decoded;
                        folded = fold(cp);
                        i += seq.len;
                    } else |_| {
                        folded = .invalid;
                    }
                } else {
                    folded = .invalid;
                }
                if (folded == .invalid) {
                    // Not UTF-8 (e.g. Latin-1): the byte is kept as it is.
                    // Only that byte: the next ones could be a separator,
                    // which must not end up in a word (or in a trigram, see
                    // validSeparator).
                    i += 1;
                }
            }

            switch (folded) {
                .skip => continue,
                .separator => {
                    if (in_word) {
                        try self.endWord(allocator);
                        in_word = false;
                    }
                    continue;
                },
                else => {},
            }
            in_word = true;
            switch (folded) {
                .text => |t| try self.chars.appendSlice(allocator, t),
                .invalid => try self.chars.append(allocator, b),
                .keep => if (cp < 0x80) {
                    try self.chars.append(allocator, std.ascii.toLower(b));
                } else {
                    // other scripts: lowercase (Greek, Cyrillic) or as they are
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(lower(cp), &buf) catch unreachable;
                    try self.chars.appendSlice(allocator, buf[0..n]);
                },
                .skip, .separator => unreachable,
            }
        }
        if (in_word) {
            try self.endWord(allocator);
        }
    }

    fn endWord(self: *Analyzer, allocator: Allocator) !void {
        try self.ends.append(allocator, @intCast(self.chars.items.len));
    }
};

const Folded = union(enum) {
    // what the character is in a word
    text: []const u8,
    // the character as it is (lowercased)
    keep,
    // between words: punctuation, symbols, spaces
    separator,
    // not a character: a combining accent ("e" followed by U+0300 is "è")
    skip,
    // not UTF-8
    invalid,
};

// Latin letters with accents to ASCII ("Škoda", "Łódź", "Phở"), and the
// separators and accents of every script.
fn fold(cp: u21) Folded {
    return switch (cp) {
        0x80...0xBF => .separator,
        0xC0...0xFF => letters(latin1[cp - 0xC0]),
        0x100...0x17F => letters(latin_extended_a[cp - 0x100]),
        0x1E00...0x1EFF => letters(latin_extended_additional[cp - 0x1E00]),
        // combining accents, as decomposed (NFD) text has: "e\u{0300}"
        0x300...0x36F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F => .skip,
        // variation selectors: how the character before is drawn
        0xFE00...0xFE0F => .skip,
        // general punctuation (’ – “ …), currency (€), letterlike symbols
        // (™ №), arrows, math, shapes and dingbats, CJK punctuation (、。「」),
        // emoji
        0x2000...0x206F, 0x20A0...0x20CF, 0x2100...0x214F, 0x2190...0x2BFF, 0x3000...0x303F, 0x1F000...0x1FAFF => .separator,
        // full-width ASCII: letters and digits are ASCII, the rest separates
        0xFF01...0xFF5E => blk: {
            const c: u8 = @intCast(cp - 0xFEE0);
            if (std.ascii.isAlphanumeric(c) == false) break :blk .separator;
            const lowered = std.ascii.toLower(c);
            const i = std.mem.indexOfScalar(u8, alphanumerics, lowered).?;
            break :blk .{ .text = alphanumerics[i..][0..1] };
        },
        0xFF5F...0xFF65 => .separator,
        else => .keep,
    };
}

const alphanumerics = "0123456789abcdefghijklmnopqrstuvwxyz";

// "" in a table is a separator (× ÷)
fn letters(t: []const u8) Folded {
    return if (t.len == 0) .separator else .{ .text = t };
}

const latin1 = [64][]const u8{
    "a", "a", "a", "a", "a", "a", "ae", "c", "e", "e", "e", "e", "i", "i", "i",  "i",
    "d", "n", "o", "o", "o", "o", "o",  "",  "o", "u", "u", "u", "u", "y", "th", "ss",
    "a", "a", "a", "a", "a", "a", "ae", "c", "e", "e", "e", "e", "i", "i", "i",  "i",
    "d", "n", "o", "o", "o", "o", "o",  "",  "o", "u", "u", "u", "u", "y", "th", "y",
};

// U+0100 to U+017F, upper and lower case mostly alternate: Ā ā Ă ă ...
const latin_extended_a: [128][]const u8 = runs(128, &.{
    .{ "a", 6 },  .{ "c", 8 },  .{ "d", 4 }, .{ "e", 10 }, .{ "g", 8 },  .{ "h", 4 },
    .{ "i", 10 }, .{ "ij", 2 }, .{ "j", 2 }, .{ "k", 3 },  .{ "l", 10 }, .{ "n", 9 },
    .{ "o", 6 },  .{ "oe", 2 }, .{ "r", 6 }, .{ "s", 8 },  .{ "t", 6 },  .{ "u", 12 },
    .{ "w", 2 },  .{ "y", 3 },  .{ "z", 6 }, .{ "s", 1 },
});

// U+1E00 to U+1EFF: letters with dots, rings and Vietnamese marks.
const latin_extended_additional: [256][]const u8 = runs(256, &.{
    .{ "a", 2 },  .{ "b", 6 },  .{ "c", 2 },  .{ "d", 10 }, .{ "e", 10 }, .{ "f", 2 },
    .{ "g", 2 },  .{ "h", 10 }, .{ "i", 4 },  .{ "k", 6 },  .{ "l", 8 },  .{ "m", 6 },
    .{ "n", 8 },  .{ "o", 8 },  .{ "p", 4 },  .{ "r", 8 },  .{ "s", 10 }, .{ "t", 8 },
    .{ "u", 10 }, .{ "v", 4 },  .{ "w", 10 }, .{ "x", 4 },  .{ "y", 2 },  .{ "z", 6 },
    .{ "h", 1 },  .{ "t", 1 },  .{ "w", 1 },  .{ "y", 1 },  .{ "a", 1 },  .{ "s", 3 },
    .{ "ss", 1 }, .{ "d", 1 },
    // Vietnamese
     .{ "a", 24 }, .{ "e", 16 }, .{ "i", 4 },  .{ "o", 24 },
    .{ "u", 14 }, .{ "y", 8 },  .{ "ll", 2 }, .{ "v", 2 },  .{ "y", 2 },
});

fn runs(comptime len: usize, comptime list: []const struct { []const u8, usize }) [len][]const u8 {
    var table: [len][]const u8 = undefined;
    var i: usize = 0;
    for (list) |run| {
        for (0..run[1]) |_| {
            table[i] = run[0];
            i += 1;
        }
    }
    if (i != len) @compileError("the runs don't add up");
    return table;
}

// Greek and Cyrillic lowercase. Others are left as they are.
fn lower(cp: u21) u21 {
    return switch (cp) {
        0x391...0x3A1, 0x3A3...0x3AB => cp + 0x20,
        0x386 => 0x3AC,
        0x388...0x38A => cp + 0x25,
        0x38C => 0x3CC,
        0x38E, 0x38F => cp + 0x3F,
        // final sigma
        0x3C2 => 0x3C3,
        0x400...0x40F => cp + 0x50,
        0x410...0x42F => cp + 0x20,
        else => cp,
    };
}

// A rough English singular. It only has to be consistent: documents and
// queries go through it. "cookies" and "cookie" are both "cooky".
fn singular(start: u32, w: []const u8, neg: bool) Analyzer.Tok {
    var tok: Analyzer.Tok = .{ .start = start, .len = @intCast(w.len), .neg = neg };
    if (w.len > 4 and std.mem.endsWith(u8, w, "ies")) {
        tok.len -= 3;
        tok.y = true;
    } else if (w.len > 4 and std.mem.endsWith(u8, w, "ie")) {
        tok.len -= 2;
        tok.y = true;
    } else if (w.len > 4 and (std.mem.endsWith(u8, w, "oes") or std.mem.endsWith(u8, w, "ches") or std.mem.endsWith(u8, w, "shes") or std.mem.endsWith(u8, w, "xes"))) {
        tok.len -= 2;
    } else if (w.len > 3 and w[w.len - 1] == 's') {
        const before = w[w.len - 2];
        if (before != 's' and before != 'u' and before != 'i') tok.len -= 1;
    }
    return tok;
}

fn oneOf(w: []const u8, list: []const []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, w, x)) return true;
    }
    return false;
}

// Negates the word that follows.
fn isPrefixNegator(w: []const u8) bool {
    return oneOf(w, &.{ "non", "no", "without", "sans", "sin", "senza", "ohne", "zero", "kein", "keine", "geen", "zonder", "sem", "libre" });
}

// Negates the word before.
fn isPostfixNegator(w: []const u8) bool {
    return oneOf(w, &.{ "free", "frei", "vrij" });
}

// "free range eggs": free as in free to roam, not free of something
fn isFreeAs(w: []const u8) bool {
    return oneOf(w, &.{ "range", "run", "roaming", "trade", "style", "standing" });
}

// Can "w free" mean without w? Not "buy one get one free", "feel free", "duty
// free", "100% free".
fn isFreeOf(w: []const u8) bool {
    if (isStopWord(w) or isNegator(w) or isNumber(w)) return false;
    return oneOf(w, &.{ "one", "get", "feel", "set", "duty", "toll", "fancy", "totally", "completely", "100" }) == false;
}

// Also a name or a quantity: they only negate what isNegatable.
fn isAmbiguousNegator(w: []const u8) bool {
    return isZero(w) or oneOf(w, &.{ "no", "zero", "sin", "libre" });
}

// What products commonly leave out: "zero sugar", "no pulp", "0% fat". Words
// as singular makes them.
fn isNegatable(w: []const u8) bool {
    return oneOf(w, &.{
        "sugar",    "sucre",    "zucker",       "azucar",     "azucare",      "zucchero",     "suiker",      "sweetener",   "edulcorant",
        "calory",   "kcal",     "alcohol",      "alcool",     "alkohol",      "alcol",        "fat",         "fett",        "grasa",
        "matiere",  "carb",     "carbohydrate", "glucide",    "caffeine",     "cafeine",      "koffein",     "gluten",      "glutine",
        "lactose",  "lactosa",  "lattosio",     "laktose",    "salt",         "sel",          "sal",         "sale",        "salz",
        "sodium",   "dairy",    "milk",         "lait",       "leche",        "meat",         "egg",         "nut",         "peanut",
        "soy",      "soja",     "gmo",          "ogm",        "preservative", "conservateur", "conservante", "additive",    "additif",
        "colorant", "coloring", "colouring",    "flavoring",  "flavouring",   "artificial",   "msg",         "cholesterol", "palm",
        "oil",      "aceite",   "huile",        "olio",       "pulp",         "seed",         "skin",        "bone",        "shell",
        "pit",      "nitrite",  "nitrate",      "antibiotic", "hormone",
    });
}

fn isNegator(w: []const u8) bool {
    return isPrefixNegator(w) or isPostfixNegator(w) or isZero(w);
}

// "0" or "00": "0% alcohol", "0.0% alcohol". With a unit too: "0g sugar".
fn isZero(w: []const u8) bool {
    const digits = std.mem.indexOfNone(u8, w, "0") orelse w.len;
    if (digits == 0) return false;
    return digits == w.len or oneOf(w[digits..], &.{ "g", "mg", "kg", "ml", "l", "cal", "kcal", "kj" });
}

fn isNumber(w: []const u8) bool {
    for (w) |b| {
        if (std.ascii.isDigit(b) == false) return false;
    }
    return w.len != 0;
}

// Between a negator and what it negates: "no added sugar", "free of gluten",
// "sans sucres ajoutés"
fn isFiller(w: []const u8) bool {
    return oneOf(w, &.{ "added", "ajoute", "ajoutes", "anadido", "de", "d", "of", "from", "any", "g", "mg", "di", "von", "van" });
}

fn isStopWord(w: []const u8) bool {
    return oneOf(w, &.{ "a", "an", "and", "or", "with", "of", "the", "in", "for", "de", "du", "des", "la", "le", "les", "au", "aux", "et", "en", "con", "y", "mit", "und", "d", "l", "s", "di", "e" });
}

fn compoundNegation(w: []const u8) ?[]const u8 {
    const suffixes = [_][]const u8{ "free", "frei", "freie", "freier", "freies", "freien", "vrij", "vrije", "less" };
    for (suffixes) |suffix| {
        const min_stem: usize = if (std.mem.eql(u8, suffix, "less")) 4 else 3;
        if (w.len >= suffix.len + min_stem and std.mem.endsWith(u8, w, suffix)) {
            return w[0 .. w.len - suffix.len];
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Labels
// ---------------------------------------------------------------------------

// The words of the values of the facets that text searches
// (Config.text_categories, text_attributes). Rebuilt for a generation whose
// values of those facets changed. A single allocation: the entries follow the
// header, then the words.
pub const Labels = extern struct {
    len: u32,
    bytes_len: u32,

    pub const Kind = enum(u8) { category, attribute };

    pub const Entry = extern struct {
        // the value's set (which has its descendants' documents too)
        slot: u32,
        start: u32,
        len: u8,
        neg: bool,
        kind: Kind,
        _pad: u8 = 0,
    };

    pub fn create(allocator: Allocator, list: []const Entry, words: []const u8) !*Labels {
        const buf = try allocator.alignedAlloc(u8, .of(Labels), size(list.len, words.len));
        const self: *Labels = @ptrCast(buf.ptr);
        self.* = .{ .len = @intCast(list.len), .bytes_len = @intCast(words.len) };
        @memcpy(@constCast(self.entries()), list);
        @memcpy(@constCast(self.bytes()), words);
        return self;
    }

    pub fn destroy(self: *const Labels, allocator: Allocator) void {
        const ptr: [*]align(@alignOf(Labels)) const u8 = @ptrCast(self);
        allocator.free(ptr[0..size(self.len, self.bytes_len)]);
    }

    pub fn entries(self: *const Labels) []const Entry {
        const ptr: [*]const u8 = @ptrCast(self);
        const list: [*]const Entry = @ptrCast(@alignCast(ptr + @sizeOf(Labels)));
        return list[0..self.len];
    }

    pub fn text(self: *const Labels, entry: Entry) []const u8 {
        return self.bytes()[entry.start..][0..entry.len];
    }

    fn bytes(self: *const Labels) []const u8 {
        const ptr: [*]const u8 = @ptrCast(self);
        return ptr[@sizeOf(Labels) + self.len * @sizeOf(Entry) ..][0..self.bytes_len];
    }

    fn size(len: usize, bytes_len: usize) usize {
        return @sizeOf(Labels) + len * @sizeOf(Entry) + bytes_len;
    }
};

// The labels of snapshot, which must be complete (but needn't be published).
// null when there are none.
pub fn buildLabels(allocator: Allocator, snapshot: *const Snapshot, schema: *const Schema) !?*Labels {
    var list: std.ArrayList(Labels.Entry) = .empty;
    defer list.deinit(allocator);

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);

    var analyzer: Analyzer = .{};
    defer analyzer.deinit(allocator);

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);

    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(allocator);

    const groups = [_]struct { []const []const u8, Labels.Kind }{
        .{ schema.text_categories, .category },
        .{ schema.text_attributes, .attribute },
    };
    for (groups) |group| {
        const names, const kind = group;
        for (names) |name| {
            const facet_id = snapshot.find(name) orelse continue;
            stack.clearRetainingCapacity();
            try stack.appendSlice(allocator, snapshot.children(facet_id));
            while (stack.pop()) |id| {
                try stack.appendSlice(allocator, snapshot.children(id));
                const value = snapshot.set(id).facetValue();
                // the last segment: a value's ancestors have their own entries
                const last = if (schema.hierarchy_sep == 0) value else if (std.mem.lastIndexOfScalar(u8, value, schema.hierarchy_sep)) |pos| value[pos + 1 ..] else value;

                encoded.clearRetainingCapacity();
                try encoded.appendSlice(allocator, &.{ 0, 0 });
                try analyzer.field(allocator, &encoded, 0, last);
                var words: Words = .init(encoded.items);
                while (words.next()) |w| {
                    if (isLabelWord(w.text) == false) {
                        continue;
                    }
                    try list.append(allocator, .{
                        .slot = id,
                        .start = @intCast(bytes.items.len),
                        .len = @intCast(w.text.len),
                        .neg = w.neg,
                        .kind = kind,
                    });
                    try bytes.appendSlice(allocator, w.text);
                }
            }
        }
    }
    if (list.items.len == 0) {
        return null;
    }
    return try Labels.create(allocator, list.items, bytes.items);
}

// A facet value's words that are labels: not "free" in "alcohol-free".
pub fn isLabelWord(w: []const u8) bool {
    return isNegator(w) == false and isStopWord(w) == false;
}

// ---------------------------------------------------------------------------
// Searching
// ---------------------------------------------------------------------------

pub const Hit = struct {
    doc: u32,
    // how many of the query's words it matches
    covered: u8,
    // it's what the query's last word names
    isa: bool,
    score: f32,

    // The tier: every word first, and then what the query names.
    pub fn tierOrder(a: Hit, b: Hit) std.math.Order {
        if (a.covered != b.covered) {
            return if (a.covered > b.covered) .lt else .gt;
        }
        if (a.isa != b.isa) {
            return if (a.isa) .lt else .gt;
        }
        return .eq;
    }
};

pub const Result = struct {
    // the documents that match (gpa-owned)
    matches: *Set,
    // no document matched every word, these match some
    partial: bool,
    // how many words were searched for
    words: usize,
};

pub const Options = struct {
    // Searcher.rank will be called, to rank the matches
    rank: bool = true,
    // Documents with any of the words, even when some have all of them: the
    // query's clauses can leave none of those.
    any: bool = false,
    // Only these documents can match: what the query's clauses leave of
    // every count (see Query's textWithin). It changes which documents are
    // looked at, not how one is judged: a document matches the same with or
    // without it, but "every word" and partial are about these documents.
    within: ?*const Set = null,
    judging: Judging = .auto,
};

// Which documents are judged when there's Options.within
pub const Judging = enum {
    auto,
    candidates, // the words' candidates in within
    within, // every document in within
};

// Judging a document costs about this many times more than adding one to a
// set: when Options.within is that much smaller than the words' candidates,
// its documents are judged rather than the candidates built.
const evaluate_cost = 16;

// Words that are this rare are checked for typos.
const rare = 50;
// A spelling has to be this many times more common to be used instead.
const more_common = 20;

const QueryWord = struct {
    text: []const u8,
    neg: bool,
    // likely spellings of a rare word ("chiken" => "chicken")
    alts: std.ArrayList([]const u8) = .empty,
    // the documents with the word (or one of alts) in their text, and some
    // that don't (trigrams are a superset)
    texts: std.ArrayList(*const Set) = .empty,
    // labels with the word's sense, and with the opposite one ("alcohol" vs
    // "alcohol-free")
    labels: std.ArrayList(Labels.Entry) = .empty,
    contra: std.ArrayList(Labels.Entry) = .empty,
    // Does a category have this name? Then it, not the text, decides
    // whether a document is one.
    category_word: bool = false,
    // The labels' sets merged by kind, so that judging a document is a lookup
    // per kind rather than per label: a common word names dozens of values.
    // Only when the candidates are built (see merge), which costs about as
    // much.
    merged: bool = false,
    category: ?*const Set = null,
    attribute: ?*const Set = null,
    contra_set: ?*const Set = null,
    // texts merged too: no other document has the word in its text
    text_set: ?*const Set = null,
    // No other document has the word negated in its text, which contradicts
    // it: "alcohol" in a "non-alcoholic" one. The trigrams of the negated
    // word find every document with one (and some without), as texts does
    // for the word itself. null for none.
    negated: ?*const Set = null,

    // What building its candidates costs, roughly: the sum of its sets.
    fn estimate(self: *const QueryWord, snapshot: *const Snapshot) u64 {
        var n: u64 = 0;
        for (self.texts.items) |set| {
            n += set.count;
        }
        for (self.labels.items) |label| {
            n += snapshot.set(label.slot).count;
        }
        return n;
    }
};

// What checking every document against the text finds, with none of search's
// shortcuts: search has to find exactly these, and rank them like this (tests
// use it). null when text has no words to search for. hits is allocated with
// scratch.
pub const Everything = struct {
    // in doc id order
    hits: []Hit,
    // the hits' documents (gpa-owned)
    matches: *Set,
    partial: bool,
    words: usize,
};

pub fn searchEverything(gpa: Allocator, scratch: Allocator, snapshot: *const Snapshot, schema: *const Schema, query: []const u8, options: Options) !?Everything {
    var searcher: Searcher = .init(gpa, scratch, snapshot, schema, options);
    defer searcher.deinit();
    if (try searcher.prepare(query) == false) {
        return null;
    }

    const docs = options.within orelse snapshot.all;
    var hits: std.ArrayList(Hit) = .empty;
    if (options.any == false or searcher.words.len == 1) {
        try searcher.evaluateAll(docs, @intCast(searcher.words.len), &hits);
    }
    var partial = false;
    if (hits.items.len == 0 and searcher.words.len > 1) {
        try searcher.evaluateAll(docs, 1, &hits);
        partial = true;
    }

    const ids = try scratch.alloc(u32, hits.items.len);
    for (ids, hits.items) |*id, hit| id.* = hit.doc;
    return .{
        .hits = hits.items,
        .matches = try Set.init(gpa, "", ids),
        .partial = partial and hits.items.len != 0,
        .words = searcher.words.len,
    };
}

// A text search: which documents match (search), then what ranks the ones
// that are left once the query's clauses are applied (rank). Those are two
// steps because the second is the expensive one, a pass over the document's
// words, and a page only needs it for the documents it's picked from.
pub const Searcher = struct {
    gpa: Allocator,
    scratch: Allocator,
    snapshot: *const Snapshot,
    schema: *const Schema,
    words: []QueryWord = &.{},
    // sets we created
    owned: std.ArrayList(*const Set) = .empty,
    // documents in a category (only if a word names one)
    categorized: ?*const Set = null,
    options: Options = .{},

    // scratch has to outlive the searcher: the words are allocated with it.
    pub fn init(gpa: Allocator, scratch: Allocator, snapshot: *const Snapshot, schema: *const Schema, options: Options) Searcher {
        return .{ .gpa = gpa, .scratch = scratch, .snapshot = snapshot, .schema = schema, .options = options };
    }

    pub fn deinit(self: *Searcher) void {
        for (self.owned.items) |set| set.destroy(self.gpa);
    }

    fn own(self: *Searcher, set: *Set) !*const Set {
        self.owned.append(self.scratch, set) catch |err| {
            set.destroy(self.gpa);
            return err;
        };
        return set;
    }

    fn empty(self: *Searcher) !*const Set {
        return self.own(try Set.initArray(self.gpa, "", &.{}));
    }

    // The query's words, and what each can be found by. false when there are
    // no words to search for.
    fn prepare(self: *Searcher, query: []const u8) !bool {
        const scratch = self.scratch;

        var analyzer: Analyzer = .{};
        defer analyzer.deinit(scratch);
        var encoded: std.ArrayList(u8) = .empty;
        try encoded.appendSlice(scratch, &.{ 0, 0 });
        try analyzer.field(scratch, &encoded, 0, query);

        const negated = isNegated(encoded.items);
        var words: std.ArrayList(QueryWord) = .empty;
        var it: Words = .init(encoded.items);
        while (it.next()) |w| {
            if (isSearched(w.text, negated) == false) {
                continue;
            }
            if (words.items.len == std.math.maxInt(u8)) {
                break;
            }
            try words.append(scratch, .{ .text = w.text, .neg = w.neg });
        }
        if (words.items.len == 0) {
            return false;
        }
        self.words = words.items;
        for (self.words) |*w| {
            try self.candidates(w);
        }

        if (self.options.rank) {
            for (self.words) |w| {
                if (w.category_word) {
                    self.categorized = try self.categorizedDocs();
                    break;
                }
            }
        }
        return true;
    }

    // The documents that match. null when text has no words to search for.
    pub fn search(self: *Searcher, query: []const u8) !?Result {
        if (try self.prepare(query) == false) {
            return null;
        }
        const scratch = self.scratch;
        const words = self.words;
        const count: u8 = @intCast(words.len);

        // When few documents can match, they're judged as they are: that's
        // cheaper than building the candidates to narrow them down.
        const within = self.options.within;
        var direct = false;
        if (within) |set| switch (self.options.judging) {
            .candidates => {},
            .within => direct = true,
            .auto => {
                var estimate: u64 = 0;
                for (words) |*w| {
                    estimate += w.estimate(self.snapshot);
                }
                if (@as(u64, set.count) * words.len * evaluate_cost <= estimate) {
                    direct = true;
                }
            },
        };

        // Each word's candidates, and those of them that have it for sure.
        const sets = try scratch.alloc(*const Set, words.len);
        const sures = try scratch.alloc(?*const Set, words.len);
        if (direct == false) {
            for (sets, sures, words) |*set, *sure, *w| {
                set.* = try self.merge(w);
                sure.* = try self.sureOf(w);
            }
        }

        // every word
        var matches: ?*Set = null;
        errdefer if (matches) |set| set.destroy(self.gpa);
        if (self.options.any == false or words.len == 1) {
            var all: *const Set = undefined;
            var sure: ?*const Set = null;
            if (direct) {
                all = within.?;
            } else {
                const sorted = try scratch.dupe(*const Set, sets);
                std.mem.sortUnstable(*const Set, sorted, {}, struct {
                    fn lessThan(_: void, a: *const Set, b: *const Set) bool {
                        return a.count < b.count;
                    }
                }.lessThan);
                all = within orelse sorted[0];
                for (sorted[(if (within == null) 1 else 0)..]) |set| {
                    if (all.count == 0) {
                        break;
                    }
                    all = try self.own(try Set.intersect(self.gpa, all, set));
                }

                // the candidates that every word is sure of
                sure = all;
                for (sures) |word_sure| {
                    const set = word_sure orelse {
                        sure = null;
                        break;
                    };
                    if (sure.?.count == 0) {
                        break;
                    }
                    sure = try self.own(try Set.intersect(self.gpa, sure.?, set));
                }
            }
            matches = try self.judge(all, sure, count);
        }

        // or, when none matches every word, any of them
        var partial = false;
        if ((if (matches) |set| set.count == 0 else true) and words.len > 1) {
            if (matches) |set| {
                set.destroy(self.gpa);
                matches = null;
            }
            var any: *const Set = undefined;
            var sure: ?*const Set = null;
            if (direct) {
                any = within.?;
            } else {
                any = try self.own(try Set.unionAll(self.gpa, sets));
                var known: std.ArrayList(*const Set) = .empty;
                for (sures) |word_sure| {
                    if (word_sure) |set| {
                        try known.append(scratch, set);
                    }
                }
                sure = try self.unionOf(known.items);
                if (within) |set| {
                    any = try self.own(try Set.intersect(self.gpa, any, set));
                    if (sure) |known_set| {
                        sure = try self.own(try Set.intersect(self.gpa, known_set, set));
                    }
                }
            }
            matches = try self.judge(any, sure, 1);
            partial = true;
        }

        return .{
            .matches = matches.?,
            .partial = partial and matches.?.count != 0,
            .words = words.len,
        };
    }

    // The documents of set with at least min_covered of the words: those of
    // sure (which are in set, and known to have them), and the others that
    // their text says so of. A new set, owned by the caller.
    fn judge(self: *Searcher, set: *const Set, sure: ?*const Set, min_covered: u8) !*Set {
        var unsure = set;
        if (sure) |known| {
            if (known.count == set.count) {
                return Set.unionAll(self.gpa, &.{known});
            }
            if (known.count != 0) {
                unsure = try self.own(try Set.difference(self.gpa, set, known));
            }
        }

        var ids: std.ArrayList(u32) = .empty;
        var buf: [512]u32 = undefined;
        var it = unsure.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) break;
            for (docs) |doc| {
                if (self.evaluate(doc, false, null).covered >= min_covered) {
                    try ids.append(self.scratch, doc);
                }
            }
        }
        const found = try Set.init(self.gpa, "", ids.items);
        const known = sure orelse return found;
        if (known.count == 0) {
            return found;
        }
        defer found.destroy(self.gpa);
        return Set.unionAll(self.gpa, &.{ found, known });
    }

    // What ranks each of docs, which are sorted and all match. Only with
    // Options.rank.
    pub fn rank(self: *const Searcher, docs: []const u32, hits: []Hit) !void {
        std.debug.assert(self.options.rank);
        std.debug.assert(docs.len == hits.len);
        if (docs.len == 0) {
            return;
        }
        const words = self.words;
        // Each is judged as it is when they're few (see search: the words'
        // sets aren't merged), or when there are so many, of a query with
        // that many words, that the marks would take too much memory.
        var one_by_one = docs.len * words.len > max_marks;
        for (words) |w| {
            one_by_one = one_by_one or w.merged == false;
        }
        if (one_by_one) {
            for (docs, hits) |doc, *hit| {
                hit.* = self.evaluate(doc, true, null);
            }
            return;
        }

        // What the words' sets say of each document, a byte per word, found
        // for all of docs at once: walking a set next to them costs far less
        // than looking each of them up in it.
        const marks = try self.scratch.alloc(u8, docs.len * words.len);
        @memset(marks, 0);
        for (words, 0..) |w, i| {
            const of_word = marks[i..];
            const sets = [_]struct { ?*const Set, u8 }{
                .{ w.category, Marks.category },
                .{ w.attribute, Marks.attribute },
                .{ w.contra_set, Marks.contra },
                .{ w.text_set, Marks.text },
                .{ w.negated, Marks.text },
            };
            for (sets) |entry| {
                const set, const bit = entry;
                if (set) |members| {
                    members.mark(docs, of_word, words.len, bit);
                }
            }
        }
        if (self.categorized) |set| {
            set.mark(docs, marks, words.len, Marks.categorized);
        }
        for (docs, hits, 0..) |doc, *hit, i| {
            hit.* = self.evaluate(doc, true, marks[i * words.len ..][0..words.len]);
        }
    }

    const max_marks = if (tuning.tiny) 48 else 1 << 24;

    // A document's byte for a word (see rank).
    const Marks = struct {
        // it's in one of the word's categories, attributes, or labels of the
        // opposite sense
        const category: u8 = 1;
        const attribute: u8 = 2;
        const contra: u8 = 4;
        // Its text can have the word, or the word negated. Without it, the
        // text has neither, and isn't read for this word: most documents
        // that "tea" finds are teas that aren't called one.
        const text: u8 = 8;
        // In the first word's byte, for the document: it's in a category
        // (Searcher.categorized).
        const categorized: u8 = 16;
    };

    // Every document of set with at least min_covered of the words, as its
    // text and labels say: what search's shortcuts have to agree with.
    fn evaluateAll(self: *Searcher, set: *const Set, min_covered: u8, hits: *std.ArrayList(Hit)) !void {
        var buf: [512]u32 = undefined;
        var it = set.iterator();
        while (true) {
            const docs = it.next(&buf);
            if (docs.len == 0) break;
            for (docs) |doc| {
                const hit = self.evaluate(doc, self.options.rank, null);
                if (hit.covered >= min_covered) {
                    try hits.append(self.scratch, hit);
                }
            }
        }
    }

    fn candidates(self: *Searcher, word: *QueryWord) !void {
        const text = try self.andTrigrams(.init(word.text[0..prefixLen(word.text.len)], word.neg));

        try word.texts.append(self.scratch, text);

        // facet values named like the word
        try self.addLabels(word);

        // A typo? A rare word one edit from a far more common one. Data has
        // its own typos, so "it finds nothing" isn't the test. A word nothing
        // has can only get better. A word that names a facet value isn't a
        // typo, however rare it is in text: "soil" (from "Soil Association").
        if (word.labels.items.len == 0 and word.text.len >= 4 and text.count < rare) {
            try self.spellings(word, if (text.count == 0) 1 else text.count * more_common);
            if (word.alts.items.len != 0) {
                // the facet values named like the other spellings: "chiken"
                // finds the ingredient chicken
                try self.addLabels(word);
            }
        }
    }

    // The word's candidates: the documents with it in their text or in one
    // of its labels. Merges its labels for evaluate too.
    fn merge(self: *Searcher, word: *QueryWord) !*const Set {
        const scratch = self.scratch;
        var category: std.ArrayList(*const Set) = .empty;
        var attribute: std.ArrayList(*const Set) = .empty;
        var contra: std.ArrayList(*const Set) = .empty;
        for (word.labels.items) |label| {
            const list = switch (label.kind) {
                .category => &category,
                .attribute => &attribute,
            };
            try list.append(scratch, self.snapshot.set(label.slot));
        }
        for (word.contra.items) |label| {
            try contra.append(scratch, self.snapshot.set(label.slot));
        }
        word.category = try self.unionOf(category.items);
        word.attribute = try self.unionOf(attribute.items);
        word.contra_set = try self.unionOf(contra.items);
        word.text_set = try self.unionOf(word.texts.items);
        if (word.neg == false) {
            // nothing contradicts a negated word (see evaluate)
            const negated = try self.andTrigrams(.init(word.text[0..prefixLen(word.text.len)], true));
            if (negated.count != 0) {
                word.negated = negated;
            }
        }
        word.merged = true;

        var found: std.ArrayList(*const Set) = .empty;
        try found.appendSlice(scratch, word.texts.items);
        if (word.category) |set| {
            try found.append(scratch, set);
        }
        if (word.attribute) |set| {
            try found.append(scratch, set);
        }
        // texts has the word's own trigrams' set, at least
        return (try self.unionOf(found.items)).?;
    }

    // null for no sets, the set itself for one
    fn unionOf(self: *Searcher, sets: []const *const Set) !?*const Set {
        return switch (sets.len) {
            0 => null,
            1 => sets[0],
            else => try self.own(try Set.unionAll(self.gpa, sets)),
        };
    }

    // The documents that have the word whatever their text says: those of
    // its labels (merge has them), but for the ones that could contradict
    // it, with a label of the opposite sense or the word negated in their
    // text. null for none.
    fn sureOf(self: *Searcher, word: *const QueryWord) !?*const Set {
        std.debug.assert(word.merged);
        var sets: [2]*const Set = undefined;
        var len: usize = 0;
        for ([_]?*const Set{ word.category, word.attribute }) |maybe| {
            if (maybe) |set| {
                sets[len] = set;
                len += 1;
            }
        }
        const labeled = try self.unionOf(sets[0..len]) orelse return null;

        len = 0;
        for ([_]?*const Set{ word.negated, word.contra_set }) |maybe| {
            if (maybe) |set| {
                sets[len] = set;
                len += 1;
            }
        }
        const contra = try self.unionOf(sets[0..len]) orelse return labeled;
        return try self.own(try Set.difference(self.gpa, labeled, contra));
    }

    // The labels the word names (with its alternative spellings), with the
    // same sense and the opposite one.
    fn addLabels(self: *Searcher, word: *QueryWord) !void {
        const labels = self.snapshot.labels orelse return;
        word.labels.clearRetainingCapacity();
        word.contra.clearRetainingCapacity();
        for (labels.entries()) |entry| {
            if (gradeWord(word, labels.text(entry)) < 2) {
                continue;
            }
            if (entry.neg == word.neg) {
                try word.labels.append(self.scratch, entry);
                if (entry.kind == .category) {
                    word.category_word = true;
                }
            } else if (word.neg == false) {
                try word.contra.append(self.scratch, entry);
            }
        }
    }

    fn trigramSet(self: *Searcher, tri: []const u8) ?*const Set {
        var key: [4]u8 = undefined;
        key[0] = 0;
        @memcpy(key[1..], tri);
        return self.snapshot.get(&key);
    }

    fn andTrigrams(self: *Searcher, term: Term) !*const Set {
        const t = term.slice();
        if (t.len < 3) return self.empty();

        const sets = try self.scratch.alloc(*const Set, t.len - 2);
        for (sets, 0..) |*s, i| {
            s.* = self.trigramSet(t[i..][0..3]) orelse return self.empty();
        }
        std.mem.sortUnstable(*const Set, sets, {}, struct {
            fn lessThan(_: void, a: *const Set, b: *const Set) bool {
                return a.count < b.count;
            }
        }.lessThan);
        var result = sets[0];
        for (sets[1..]) |set| {
            if (result.count == 0) break;
            result = try self.own(try Set.intersect(self.gpa, result, set));
        }
        return result;
    }

    // Every word one edit (deletion, transposition, substitution, insertion
    // of a-z) from word that at least `need` documents have.
    fn spellings(self: *Searcher, word: *QueryWord, need: u32) !void {
        const w = word.text;
        if (w.len >= max_word_len) return;
        var buf: [max_word_len + 1]u8 = undefined;

        const Variant = struct {
            fn check(s: *Searcher, qw: *QueryWord, v: []const u8, n: u32) !void {
                if (v.len < 4 or std.mem.eql(u8, v, qw.text)) return;
                for (qw.alts.items) |alt| {
                    if (std.mem.eql(u8, alt, v)) return;
                }
                const term: Term = .init(v, qw.neg);
                const t = term.slice();
                // the smallest trigram set is an upper bound, and cheap
                for (0..t.len - 2) |i| {
                    const set = s.trigramSet(t[i..][0..3]) orelse return;
                    if (set.count < n) return;
                }
                const set = try s.andTrigrams(term);
                if (set.count < n) return;
                try qw.alts.append(s.scratch, try s.scratch.dupe(u8, v));
                // what grade accepts for it: "chick" for "chicken" too
                try qw.texts.append(s.scratch, try s.andTrigrams(.init(v[0..prefixLen(v.len)], qw.neg)));
            }
        };

        // deletions
        for (0..w.len) |i| {
            @memcpy(buf[0..i], w[0..i]);
            @memcpy(buf[i .. w.len - 1], w[i + 1 ..]);
            try Variant.check(self, word, buf[0 .. w.len - 1], need);
        }
        // transpositions
        for (0..w.len - 1) |i| {
            @memcpy(buf[0..w.len], w);
            std.mem.swap(u8, &buf[i], &buf[i + 1]);
            try Variant.check(self, word, buf[0..w.len], need);
        }
        var c: u8 = 'a';
        while (c <= 'z') : (c += 1) {
            // substitutions
            for (0..w.len) |i| {
                if (w[i] == c) continue;
                @memcpy(buf[0..w.len], w);
                buf[i] = c;
                try Variant.check(self, word, buf[0..w.len], need);
            }
            // insertions
            for (0..w.len + 1) |i| {
                @memcpy(buf[0..i], w[0..i]);
                buf[i] = c;
                @memcpy(buf[i + 1 .. w.len + 1], w[i..]);
                try Variant.check(self, word, buf[0 .. w.len + 1], need);
            }
        }
    }

    // Every document in a category: the union of the top-level values.
    fn categorizedDocs(self: *Searcher) !*const Set {
        var sets: std.ArrayList(*const Set) = .empty;
        for (self.schema.text_categories) |name| {
            const id = self.snapshot.find(name) orelse continue;
            for (self.snapshot.children(id)) |child| {
                try sets.append(self.scratch, self.snapshot.set(child));
            }
        }
        if (sets.items.len == 0) return self.empty();
        return self.own(try Set.unionAll(self.gpa, sets.items));
    }

    // full: what ranks it too, not only how many words it has. marks: what
    // the words' sets say of it, already looked up (see rank).
    fn evaluate(self: *const Searcher, doc: u32, full: bool, marks: ?[]const u8) Hit {
        const encoded = self.snapshot.docText(doc);
        var hit: Hit = .{ .doc = doc, .covered = 0, .isa = false, .score = 0 };

        // did a word other than the head match the document's category?
        var other_category = false;
        var head_category = false;
        var head_title: u8 = 0;
        // is every word in the title?
        var titled = true;

        for (self.words, 0..) |*w, wi| {
            var title: u8 = 0;
            var other: u8 = 0;
            var contra = false;
            var it: Words = .init(encoded);
            if (marks) |m| {
                if (m[wi] & Marks.text == 0) {
                    // nothing to find
                    it.pos = encoded.len;
                }
            }
            while (it.next()) |t| {
                if (t.neg == w.neg) {
                    const g = gradeWord(w, t.text);
                    if (t.field == 0) title = @max(title, g) else other = @max(other, g);
                } else if (w.neg == false and grade(w.text, t.text) >= 3) {
                    // "alcohol" vs "non-alcoholic"
                    contra = true;
                }
            }

            titled = titled and title >= 2;

            var category = false;
            var attribute = false;
            if (marks) |m| {
                category = m[wi] & Marks.category != 0;
                attribute = m[wi] & Marks.attribute != 0;
                contra = contra or m[wi] & Marks.contra != 0;
            } else if (w.merged) {
                if (w.category) |set| {
                    category = set.contains(doc);
                }
                if (w.attribute) |set| {
                    attribute = set.contains(doc);
                }
                if (contra == false) {
                    if (w.contra_set) |set| {
                        contra = set.contains(doc);
                    }
                }
            } else {
                for (w.labels.items) |label| {
                    if (self.snapshot.set(label.slot).contains(doc) == false) {
                        continue;
                    }
                    switch (label.kind) {
                        .category => category = true,
                        .attribute => attribute = true,
                    }
                }
                if (contra == false) {
                    for (w.contra.items) |label| {
                        if (self.snapshot.set(label.slot).contains(doc)) {
                            contra = true;
                            break;
                        }
                    }
                }
            }

            const text_score = @max(@as(f32, @floatFromInt(title)), @as(f32, @floatFromInt(other)) / 2);
            if (contra or (text_score == 0 and category == false and attribute == false)) {
                continue;
            }
            hit.covered += 1;
            hit.score += text_score + @as(f32, if (category) 4 else 0) + @as(f32, if (attribute) 1 else 0);

            if (wi == self.words.len - 1) {
                head_category = category;
                head_title = title;
            } else if (category) {
                other_category = true;
            }
        }
        if (hit.covered == 0 or full == false) return hit;

        // The last word is what it is (chicken *soup*). When a category has
        // that name, the category decides: root beer isn't a beer. Unless
        // the query named its category another way: an "alcohol free beer"
        // can be filed under alcohol-free beverages.
        const head = &self.words[self.words.len - 1];
        const uncategorized = if (self.categorized) |set| blk: {
            if (marks) |m| {
                break :blk m[0] & Marks.categorized == 0;
            }
            break :blk set.contains(doc) == false;
        } else true;
        hit.isa = head_category or (head_title >= 2 and (head.category_word == false or other_category or uncategorized));

        // The words next to each other in the title, in order. Then it says
        // so outright: "root beer" is a root beer, whatever its category.
        // (Only looked for when each word is in the title, which is most of
        // what looking for it costs.)
        if (self.words.len > 1 and titled and self.inTitle(encoded)) {
            hit.score += 1;
            hit.isa = true;
        }

        // shorter titles are more about the query
        hit.score -= @as(f32, @floatFromInt(@min(titleLen(encoded), 100))) / 200;
        return hit;
    }

    // Are the query's words next to each other in the title, in order? The
    // title's words that the query would skip are skipped: "Mac and Cheese"
    // and "Sugar Free Gum" have the phrases "mac cheese" and "!sugar gum".
    fn inTitle(self: *const Searcher, encoded: []const u8) bool {
        var negated = false;
        var it: Words = .init(encoded);
        while (it.next()) |t| {
            if (t.field != 0) break;
            negated = negated or t.neg;
        }

        var title: [64]Word = undefined;
        var len: usize = 0;
        it = .init(encoded);
        while (it.next()) |t| {
            if (t.field != 0 or len == title.len) {
                break;
            }
            if (isSearched(t.text, negated) == false) {
                continue;
            }
            title[len] = t;
            len += 1;
        }
        var i: usize = 0;
        outer: while (i + self.words.len <= len) : (i += 1) {
            for (self.words, 0..) |*w, j| {
                const t = title[i + j];
                if (t.neg != w.neg or gradeWord(w, t.text) < 2) {
                    continue :outer;
                }
            }
            return true;
        }
        return false;
    }
};

fn isNegated(encoded: []const u8) bool {
    var it: Words = .init(encoded);
    while (it.next()) |w| {
        if (w.neg) return true;
    }
    return false;
}

// Is it a word to search for? Not "and", nor "free" and "from" in "free from
// sugar" or "added" in "no added sugar": they're how "sugar" is negated. But
// "zero" alone, or in "No Name", is.
fn isSearched(w: []const u8, negated: bool) bool {
    if (w.len < 2 or isStopWord(w)) return false;
    return negated == false or (isNegator(w) == false and isFiller(w) == false);
}

// A query word's candidates are the documents with a word that starts with
// this much of it (the AND of its trigrams): short enough that they include
// every word grade accepts, "alcohol" for "alcoholic" too.
fn prefixLen(len: usize) usize {
    return if (len <= 5) len else @max(5, len - 3);
}

// How well a query word matches a document's word. 0: not at all.
fn grade(q: []const u8, t: []const u8) u8 {
    // Every match below shares a first letter: most words end here.
    if (q.len != 0 and t.len != 0 and q[0] != t[0]) {
        return 0;
    }
    if (std.mem.eql(u8, q, t)) {
        return 4;
    }
    if (t.len > q.len and q.len >= 2 and std.mem.startsWith(u8, t, q)) {
        // "alcohol" => "alcoholic" is the same word, "tea" => "teapot" isn't
        return if (t.len - q.len <= inflection(q.len)) 3 else 1;
    }
    if (q.len > t.len and t.len >= 5 and q.len - t.len <= inflection(t.len) and std.mem.startsWith(u8, q, t)) {
        return 3;
    }
    return 0;
}

// How many letters an ending ("ic", "ed", "ing") can add to a word of len
// letters: short words don't have endings that long.
fn inflection(len: usize) usize {
    return @min(3, len / 2);
}

// grade, or 2 for one of the word's other spellings
fn gradeWord(w: *const QueryWord, t: []const u8) u8 {
    const g = grade(w.text, t);
    if (g >= 2) {
        return g;
    }
    for (w.alts.items) |alt| {
        if (grade(alt, t) >= 3) {
            return 2;
        }
    }
    return g;
}

const testing = @import("testing.zig");
test "text: analyze" {
    try expectAnalyzed("", "");
    try expectAnalyzed("", " -- ");
    try expectAnalyzed("herbal tea peppermint", "Herbal tea, peppermint");
    try expectAnalyzed("biere a la cerise", "Bière à la cerise");
    try expectAnalyzed("creme brulee oeuf", "CRÈME brûlée œufs");
    try expectAnalyzed("cooky cooky cherry chip glass hummus", "cookies cookie cherries chips glass hummus");
    try expectAnalyzed("l oreal", "L’Oréal");

    // negation
    try expectAnalyzed("non !alcoholic beer", "Non-Alcoholic Beer");
    try expectAnalyzed("!alcohol free beer", "alcohol-free beer");
    try expectAnalyzed("biere sans !alcool", "Bière sans alcool");
    try expectAnalyzed("0 0 !alcohol", "0.0% alcohol");
    try expectAnalyzed("0 5 alcohol", "0.5% alcohol");
    try expectAnalyzed("!alkohol", "alkoholfrei");
    try expectAnalyzed("no added !sugar", "No added sugar");
    try expectAnalyzed("free from !gluten", "free from gluten");
    try expectAnalyzed("free range egg", "Free range eggs");
    try expectAnalyzed("egg free run", "Eggs free run");
    try expectAnalyzed("bread free of !gluten", "Bread free of gluten");
    try expectAnalyzed("buy one get one free", "Buy one get one free");
    // a hyphen doesn't decide it: documents and queries write it both ways
    try expectAnalyzed("!grain free dog food", "Grain-Free Dog Food");
    try expectAnalyzed("!grain free granola", "Grain Free Granola");
    try expectAnalyzed("!cage free egg", "cage free eggs");
    try expectAnalyzed("!bpa free", "BPA-free");
    // "free of" negates what follows, unless what's before is left out
    try expectAnalyzed("!alcohol free de alcoholised wine", "Alcohol Free De-Alcoholised Wine");
    // symbols aren't letters
    try expectAnalyzed("oreo cooky", "Oreo™ Cookies");
    try expectAnalyzed("5 5", "№5 5€");
    try expectAnalyzed("tea", "🍵 tea");
    try expectAnalyzed("!gluten free bread", "Gluten Free Bread");
    try expectAnalyzed("carefree", "Carefree");
    try expectAnalyzed("regardless", "regardless");
    try expectAnalyzed("!seed grape", "Seedless grapes");
    try expectAnalyzed("cola zero !sugar", "Cola Zero Sugar");

    // decimals and thousands aren't zeros
    try expectAnalyzed("beer 5 0 alcohol", "Beer 5.0% alcohol");
    try expectAnalyzed("20 0 g protein", "20.0 g protein");
    try expectAnalyzed("1 000 calory", "1,000 calories");
    try expectAnalyzed("0 !fat", "0% fat");
    // zero with a unit: "0g sugar", "0mg sodium", "0kcal"
    try expectAnalyzed("0g !sugar", "0g sugar");
    try expectAnalyzed("0mg !sodium", "0mg sodium");
    try expectAnalyzed("10g sugar", "10g sugar");
    try expectAnalyzed("1 0g sugar", "1.0g sugar");
    try expectAnalyzed("0g protein", "0g protein");

    // "zero" and "no" are also names
    try expectAnalyzed("coke zero cherry", "Coke Zero Cherry");
    try expectAnalyzed("no name ketchup", "No Name Ketchup");
    try expectAnalyzed("no !pulp", "No pulp");
    try expectAnalyzed("cuba libre", "Cuba Libre");
    try expectAnalyzed("libre de !gluten", "Libre de gluten");
    // but not the unambiguous ones
    try expectAnalyzed("non !gmo", "Non-GMO");
    try expectAnalyzed("without !onion", "without onions");

    // other scripts
    try expectAnalyzed("skoda lodz", "ŠKODA Łódź");
    try expectAnalyzed("молоко молоко", "МОЛОКО молоко");
    try expectAnalyzed("ελαιολαδο ελαιολαδο", "ΕΛΑΙΟΛΑΔΟ ελαιολαδο");
    // capital and final sigmas are both σ
    try expectAnalyzed("οσοσ οσοσ", "ΟΣΟΣ οσος");
    try expectAnalyzed("中文", "中文");

    // decomposed (NFD) accents, as macOS writes them
    try expectAnalyzed("creme brulee", "cre\u{0300}me bru\u{0302}le\u{0301}e");
    // Vietnamese, full-width and CJK punctuation
    try expectAnalyzed("pho bo", "Phở Bò");
    try expectAnalyzed("abc 12", "ＡＢｃ，１２");
    try expectAnalyzed("中文 日本", "中文、日本。");

    // invalid UTF-8 doesn't swallow what follows
    try expectAnalyzed("caf\xe9 bar", "caf\xE9/bar");
    try expectAnalyzed("caf\xe9 au lait", "caf\xE9 au lait");
    try expectAnalyzed("\xe9", "\xE9");
    // nor is a byte that can't start a sequence read as Latin-1
    try expectAnalyzed("caf\xff", "caf\xFF");
    try expectAnalyzed("ab\x85cd", "ab\x85cd");
}

test "text: documents and queries agree on negation" {
    // however the document and the query write it
    const same = [_][2][]const u8{
        .{ "Grain-Free Dog Food", "grain free dog food" },
        .{ "Grain Free Granola", "grain-free granola" },
        .{ "Cage free eggs", "cage-free eggs" },
        .{ "Cage-Free Eggs", "cage free" },
        .{ "BPA-free bottle", "bpa free" },
        .{ "Non-Alcoholic Beer", "alcohol free beer" },
        .{ "Alcohol-free beer", "non-alcoholic beer" },
        .{ "Alcohol Free De-Alcoholised Wine", "alcohol free wine" },
        .{ "Bread free of gluten", "gluten free bread" },
        .{ "Gluten-free bread", "bread free from gluten" },
        .{ "Gluten free bread", "gluten-free" },
        .{ "Bière sans alcool", "sans alcool" },
        .{ "Alkoholfreies Bier", "alkohol frei" },
        .{ "0g sugar cola", "sugar free cola" },
        .{ "Zero Sugar Cola", "no sugar cola" },
        .{ "Cola, no added sugar", "sugar-free cola" },
        .{ "Sugar free cola", "cola no added sugar" },
        // and what isn't a negation stays a word
        .{ "Coke Zero Cherry", "cherry" },
        .{ "Coke Zero Cherry", "coke zero" },
        .{ "No Name Ketchup", "no name ketchup" },
        .{ "Buy one get one free cookies", "cookies" },
        .{ "Free range eggs", "free range eggs" },
        .{ "Duty free whisky", "whisky" },
        .{ "Beer 5.0% alcohol", "alcohol beer" },
        .{ "Cuba Libre", "cuba libre" },
    };
    for (same) |pair| {
        errdefer std.debug.print("\"{s}\" should be found by \"{s}\"\n", .{ pair[0], pair[1] });
        try testing.expectEqual(true, try agrees(pair[0], pair[1]));
    }

    const different = [_][2][]const u8{
        .{ "Non-Alcoholic Beer", "alcohol" },
        .{ "Alcohol Free De-Alcoholised Wine", "alcohol" },
        .{ "Alcohol Free De-Alcoholised Wine", "wine alcohol" },
        .{ "Grain-Free Dog Food", "grain dog food" },
        .{ "Grain Free Granola", "grain granola" },
        .{ "Sugar free gum", "sugar" },
        .{ "Bread free of gluten", "gluten bread" },
        .{ "0g sugar cola", "sugar" },
        .{ "Wine", "alcohol free" },
        .{ "Beer 5.0% alcohol", "alcohol free beer" },
    };
    for (different) |pair| {
        errdefer std.debug.print("\"{s}\" shouldn't be found by \"{s}\"\n", .{ pair[0], pair[1] });
        try testing.expectEqual(false, try agrees(pair[0], pair[1]));
    }
}

test "text: grade" {
    try testing.expectEqual(4, grade("beer", "beer"));
    try testing.expectEqual(3, grade("alcohol", "alcoholic"));
    try testing.expectEqual(3, grade("alcoholic", "alcohol"));
    try testing.expectEqual(1, grade("ham", "hamburger"));
    try testing.expectEqual(1, grade("tea", "teapot"));
    try testing.expectEqual(3, grade("tea", "teas"));
    try testing.expectEqual(3, grade("chicken", "chickens"));
    try testing.expectEqual(0, grade("ice", "rice"));
    try testing.expectEqual(0, grade("rice", "ice"));
}

test "text: trigram keys" {
    const allocator = testing.allocator;
    var analyzer: Analyzer = .{};
    defer analyzer.deinit(allocator);
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);
    try encode(allocator, &analyzer, &.{ "Ice", "no salt" }, &encoded);
    try testing.expectEqual(3, titleLen(encoded.items));

    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(allocator);
    try trigramKeys(allocator, encoded.items, &keys);
    try testing.expectEqual("\x00\x01ic\x00ice" ++ "\x00\x01no" ++ "\x00\x01\x02s\x00\x02sa\x00sal\x00alt", keys.items);
}

fn expectAnalyzed(expected: []const u8, text: []const u8) !void {
    const allocator = testing.allocator;
    var analyzer: Analyzer = .{};
    defer analyzer.deinit(allocator);
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);
    try encode(allocator, &analyzer, &.{text}, &encoded);

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);
    var it: Words = .init(encoded.items);
    while (it.next()) |w| {
        if (actual.items.len != 0) try actual.append(allocator, ' ');
        if (w.neg) try actual.append(allocator, '!');
        try actual.appendSlice(allocator, w.text);
    }
    try testing.expectEqual(expected, actual.items);
}

// Does the query find the document, as evaluate decides it? Every word to
// search for is in it with the same sense, and no word in it contradicts one:
// "alcohol" isn't in "non-alcoholic beer".
fn agrees(doc: []const u8, query: []const u8) !bool {
    const allocator = testing.allocator;
    var analyzer: Analyzer = .{};
    defer analyzer.deinit(allocator);
    var doc_words: std.ArrayList(u8) = .empty;
    defer doc_words.deinit(allocator);
    try encode(allocator, &analyzer, &.{doc}, &doc_words);
    var query_words: std.ArrayList(u8) = .empty;
    defer query_words.deinit(allocator);
    try encode(allocator, &analyzer, &.{query}, &query_words);

    const negated = isNegated(query_words.items);
    var qs: Words = .init(query_words.items);
    while (qs.next()) |q| {
        if (isSearched(q.text, negated) == false) continue;
        var found = false;
        var ds: Words = .init(doc_words.items);
        while (ds.next()) |d| {
            if (d.neg == q.neg) {
                found = found or grade(q.text, d.text) > 0;
            } else if (q.neg == false and grade(q.text, d.text) >= 3) {
                return false;
            }
        }
        if (found == false) return false;
    }
    return true;
}
