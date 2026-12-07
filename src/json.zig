// A query result as one JSON object (Query.format = .json), so it can be sent
// to a client as is:
//
//   {"total":2,"generation":7,"partial":false,"text_ignored":false,
//    "results":[...],
//    "facets":[{"name":"category","parent":"","values":[
//      {"value":"tea","count":2,"has_children":true}]}]}
//
// results are the doc ids (raw id mode) or keys (mapped), or the payloads,
// copied in as they are (null for a document without one). facets are in the
// order of Query.facets: an array, not an object by name, since one name can
// be asked for twice with different parents.
//
// Keys and facet values are bytes, not necessarily UTF-8. Writing them never
// fails: invalid UTF-8 becomes U+FFFD.
//
// It's at most fdb.max_result_len (error.ResultTooLarge): a page of big
// payloads can be more.
const std = @import("std");
const fdb = @import("facetdb");
const Query = @import("Query.zig");

const Allocator = std.mem.Allocator;

pub fn write(allocator: Allocator, result: *const Query.Result, results: Query.Results, id_mode: fdb.IdMode) ![]const u8 {
    // What it takes at least: exactly what it takes without escapes (bar a
    // few bytes), so the list rarely grows (growing near the limit could
    // allocate half as much again), and so it's only refused if it can't fit.
    // Of the 88 bytes it always has: the results above count one comma too
    // many.
    var capacity: usize = 64;
    switch (results) {
        .payloads => for (result.payloads) |payload| {
            capacity += if (payload) |p| p.len + 1 else 5;
        },
        .ids => switch (id_mode) {
            .raw => for (result.docs) |doc| {
                capacity += digits(doc) + 1;
            },
            .mapped => for (result.keys) |key| {
                capacity += key.len + 3;
            },
        },
    }
    for (result.facets) |panel| {
        capacity += 34 + panel.name.len + panel.parent.len;
        for (panel.values) |value| {
            // {"value":"","count":,"has_children":true}, without the comma
            capacity += 41 + value.value.len + digits(value.count);
        }
    }
    if (capacity > fdb.max_result_len) {
        return error.ResultTooLarge;
    }
    var out: std.ArrayList(u8) = try .initCapacity(allocator, capacity);

    try out.print(allocator, "{{\"total\":{d},\"generation\":{d},\"partial\":{},\"text_ignored\":{},\"results\":[", .{
        result.total,
        result.generation,
        result.partial,
        result.text_ignored,
    });

    switch (results) {
        .payloads => for (result.payloads, 0..) |payload, i| {
            if (i != 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, payload orelse "null");
            try checkLen(&out);
        },
        .ids => switch (id_mode) {
            .raw => for (result.docs, 0..) |doc, i| {
                if (i != 0) try out.append(allocator, ',');
                try out.print(allocator, "{d}", .{doc});
            },
            .mapped => for (result.keys, 0..) |key, i| {
                if (i != 0) try out.append(allocator, ',');
                try writeString(allocator, &out, key);
                try checkLen(&out);
            },
        },
    }

    try out.appendSlice(allocator, "],\"facets\":[");
    for (result.facets, 0..) |panel, i| {
        if (i != 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"name\":");
        try writeString(allocator, &out, panel.name);
        try out.appendSlice(allocator, ",\"parent\":");
        try writeString(allocator, &out, panel.parent);
        try out.appendSlice(allocator, ",\"values\":[");
        for (panel.values, 0..) |value, j| {
            if (j != 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "{\"value\":");
            try writeString(allocator, &out, value.value);
            try out.print(allocator, ",\"count\":{d},\"has_children\":{}}}", .{ value.count, value.has_children });
            try checkLen(&out);
        }
        try out.appendSlice(allocator, "]}");
    }
    try out.appendSlice(allocator, "]}");
    try checkLen(&out);
    // the estimate can only refuse what wouldn't fit
    std.debug.assert(capacity <= out.items.len);
    return out.items;
}

fn digits(n: u32) usize {
    var len: usize = 1;
    var rest = n / 10;
    while (rest != 0) : (rest /= 10) len += 1;
    return len;
}

// Checked as it's written: escapes can make it longer than the estimate.
fn checkLen(out: *const std.ArrayList(u8)) !void {
    if (out.items.len > fdb.max_result_len) {
        return error.ResultTooLarge;
    }
}

// A JSON string of s. Invalid UTF-8 becomes U+FFFD, one per invalid byte.
pub fn writeString(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, s.len + 2);
    out.appendAssumeCapacity('"');
    var i: usize = 0;
    while (i < s.len) {
        // the run of bytes that are copied as they are
        const start = i;
        while (i < s.len and s[i] >= 0x20 and s[i] < 0x80 and s[i] != '"' and s[i] != '\\') : (i += 1) {}
        try out.appendSlice(allocator, s[start..i]);
        if (i == s.len) break;

        const b = s[i];
        if (b >= 0x80) {
            const len = utf8Len(s[i..]);
            if (len == 0) {
                try out.appendSlice(allocator, "\\ufffd");
                i += 1;
            } else {
                try out.appendSlice(allocator, s[i..][0..len]);
                i += len;
            }
            continue;
        }
        i += 1;
        switch (b) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.print(allocator, "\\u{x:0>4}", .{b}),
        }
    }
    try out.append(allocator, '"');
}

// The length of the valid UTF-8 sequence s starts with, 0 if it's invalid
// (overlong, a surrogate, past U+10FFFF or cut short).
fn utf8Len(s: []const u8) usize {
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return 0;
    if (s.len < len) return 0;
    _ = std.unicode.utf8Decode(s[0..len]) catch return 0;
    return len;
}

const testing = @import("testing.zig");

fn expectString(expected: []const u8, s: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try writeString(testing.allocator, &out, s);
    try testing.expectEqual(expected, out.items);
}

test "json: strings" {
    try expectString("\"\"", "");
    try expectString("\"tea/green\"", "tea/green");
    try expectString("\"a\\\"b\\\\c\"", "a\"b\\c");
    try expectString("\"\\n\\r\\t\\u0000\\u001f\"", "\n\r\t\x00\x1f");
    try expectString("\"Château 日本 🍵\"", "Château 日本 🍵");
    // invalid: a lone continuation byte, a cut-short sequence, an overlong
    // encoding and a surrogate
    try expectString("\"a\\ufffdb\"", "a\x80b");
    try expectString("\"a\\ufffd\"", "a\xc3");
    try expectString("\"\\ufffd\\ufffd\"", "\xc0\xaf");
    try expectString("\"\\ufffd\\ufffd\\ufffd\"", "\xed\xa0\x80");

    // whatever the bytes, it's valid JSON that decodes to a string
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var buf: [32]u8 = undefined;
    for (0..2000) |_| {
        const s = buf[0..random.uintLessThan(usize, buf.len)];
        random.bytes(s);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try writeString(testing.allocator, &out, s);
        const parsed = try std.json.parseFromSlice([]const u8, testing.allocator, out.items, .{});
        defer parsed.deinit();
        if (std.unicode.utf8ValidateSlice(s)) {
            try testing.expectEqual(s, parsed.value);
        }
    }
}
