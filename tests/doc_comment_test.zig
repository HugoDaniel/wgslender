//! Library-level tests for `DocComment.attached`.

const std = @import("std");
const DocComment = @import("wgslender").DocComment;

fn docOf(src: []const u8, decl: []const u8) !?[]u8 {
    const at = std.mem.indexOf(u8, src, decl) orelse return error.TestUnexpectedResult;
    return DocComment.attached(std.testing.allocator, src, @intCast(at));
}

test "line comment run attaches and loses its slashes" {
    const src = "// Adds one to a value.\n// Second line.\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("Adds one to a value.\nSecond line.", doc.?);
}

test "triple slash is stripped like a line comment" {
    const src = "/// Text.\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("Text.", doc.?);
}

test "a blank line detaches the comment" {
    const src = "// note\n\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), doc);
}

test "doc block loses its star gutter" {
    const src = "/**\n * Multiplies a value.\n *\n *   @param v  the value\n */\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("Multiplies a value.\n\n  @param v  the value", doc.?);
}

test "block comment with trailing spaces before the newline still attaches" {
    const src = "/** doc */   \nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("doc", doc.?);
}

test "a comment on a line with code above does not attach" {
    const src = "fn a() {} // trailing note\nfn b() {}\n";
    const doc = try docOf(src, "fn b");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), doc);
}

test "a comment on the declaration's own line does not attach" {
    const src = "/** doc */ fn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), doc);
}

test "module-inner comment stops the walk" {
    const first = "//! module docs\n// real\nfn f() {}\n";
    const first_doc = try docOf(first, "fn f");
    defer if (first_doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), first_doc);

    const second = "// real\n//! inner\nfn f() {}\n";
    const second_doc = try docOf(second, "fn f");
    defer if (second_doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), second_doc);
}

test "nested block comment is consumed whole, not truncated" {
    const src = "/* a /* b */ c */\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expect(doc != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.?, "a") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.?, "c") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.?, "b") != null);
}

test "CRLF endings are stripped from the contributed lines" {
    const src = "// doc\r\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("doc", doc.?);
}

test "bare CR inside a block comment body becomes a newline" {
    const src = "/* first\rsecond */\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("first\nsecond", doc.?);
}

test "bare CR inside a line comment body becomes a newline" {
    const src = "// first\rsecond\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("first\nsecond", doc.?);
    try std.testing.expect(std.mem.indexOfScalar(u8, doc.?, '\r') == null);
}

test "a comment that strips to nothing is not documentation" {
    const empty_line = "//\nfn f() {}\n";
    const empty_doc = try docOf(empty_line, "fn f");
    defer if (empty_doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), empty_doc);

    const no_comment = "fn f() {}\n";
    const no_comment_doc = try DocComment.attached(std.testing.allocator, no_comment, 0);
    defer if (no_comment_doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(@as(?[]u8, null), no_comment_doc);
}

test "a // run above a block comment is one block, source order kept" {
    const src = "// Header.\n/** Body. */\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("Header.\nBody.", doc.?);
}

test "a blank line inside a mixed run ends the block" {
    const src = "// Header.\n\n/** Body. */\nfn f() {}\n";
    const doc = try docOf(src, "fn f");
    defer if (doc) |d| std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("Body.", doc.?);
}
