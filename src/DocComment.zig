//! Documentation-comment extraction.
//!
//! A shader author's comment block immediately above a declaration is its
//! documentation. This module is the pure, transport-independent reader for
//! that block: no AST, no LSP types, just source bytes and the byte offset of
//! the declaration's first token. Callers own the returned buffer.
//!
//! Attachment is strict: exactly one line ending may separate the block from
//! the declaration (a blank line detaches it, and a comment on the
//! declaration's own line does not attach either). Line and block comments can
//! mix in one contiguous run, and WGSL's nested `/* */` comments are consumed
//! whole. `//!` is a module-inner comment, never a declaration's documentation.
//!
//! The attachment walk recognises `\n` line endings (`\r\n` is accepted as one
//! line ending); a file whose only line ending is a bare `\r` will not attach
//! documentation.

const std = @import("std");

/// The comment block attached to the declaration whose first token begins at
/// `decl_start`, with comment markers stripped. Null when nothing is attached.
///
/// The returned text uses `\n` line endings and is owned by the caller.
pub fn attached(gpa: std.mem.Allocator, source: []const u8, decl_start: u32) !?[]u8 {
    const start: usize = decl_start;
    if (start > source.len) return null;

    // The comment block ends on the line above the declaration. Consume the
    // horizontal whitespace before the declaration and require exactly one
    // line ending: zero means the comment is on the declaration's own line,
    // two means a blank line detached it.
    var line_end = start;
    while (line_end > 0 and isHorizontalSpace(source[line_end - 1])) line_end -= 1;
    if (line_end == 0 or source[line_end - 1] != '\n') return null;
    line_end -= 1;
    if (line_end > 0 and source[line_end - 1] == '\r') line_end -= 1;

    var chunks: std.ArrayList([]const u8) = .empty;
    defer {
        for (chunks.items) |chunk| gpa.free(chunk);
        chunks.deinit(gpa);
    }

    while (true) {
        var line_start = line_end;
        while (line_start > 0 and source[line_start - 1] != '\n') line_start -= 1;

        var content_end = line_end;
        while (content_end > line_start and isTrailingSpace(source[content_end - 1])) content_end -= 1;

        var first = line_start;
        while (first < content_end and isHorizontalSpace(source[first])) first += 1;

        // A blank line is the end of the attached run.
        if (first == content_end) break;

        const line = source[first..content_end];
        var attach_line_start = line_start;

        if (std.mem.startsWith(u8, line, "//")) {
            // A module-inner comment is not documentation, and it stops the
            // walk without contributing anything from the run.
            if (std.mem.startsWith(u8, line, "//!")) return null;

            const text = try stripLineComment(gpa, line);
            chunks.append(gpa, text) catch |err| {
                gpa.free(text);
                return err;
            };
        } else if (std.mem.endsWith(u8, line, "*/")) {
            const open = findBlockStart(source, content_end) orelse break;

            // Only whole-line block comments attach. A `/* ... */` preceded
            // by code on its opening line is not the declaration's doc.
            var open_line_start = open;
            while (open_line_start > 0 and source[open_line_start - 1] != '\n') open_line_start -= 1;
            var prefix = open_line_start;
            while (prefix < open and isHorizontalSpace(source[prefix])) prefix += 1;
            if (prefix != open) break;

            const text = try stripBlockComment(gpa, source[open + 2 .. content_end - 2]);
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
                gpa.free(text);
            } else {
                chunks.append(gpa, text) catch |err| {
                    gpa.free(text);
                    return err;
                };
            }
            attach_line_start = open_line_start;
        } else break;

        if (attach_line_start == 0) break;
        line_end = attach_line_start - 1;
        if (line_end > 0 and source[line_end - 1] == '\r') line_end -= 1;
    }

    if (chunks.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var index = chunks.items.len;
    while (index > 0) {
        index -= 1;
        if (index + 1 != chunks.items.len) try out.append(gpa, '\n');
        try out.appendSlice(gpa, chunks.items[index]);
    }

    if (std.mem.trim(u8, out.items, " \t\r\n").len == 0) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

/// Strip `//` (or `///`) and one optional space from a line comment. Trailing
/// horizontal whitespace and a CRLF carriage return are not part of the text.
/// A bare `\r` or `\r\n` inside the text is normalised to `\n`, so the result
/// never contains a carriage return.
fn stripLineComment(gpa: std.mem.Allocator, line: []const u8) ![]u8 {
    var first: usize = 0;
    while (first < line.len and isHorizontalSpace(line[first])) first += 1;
    while (first < line.len and line[first] == '/') first += 1;
    if (first < line.len and line[first] == ' ') first += 1;

    var end = line.len;
    while (end > first and isTrailingSpace(line[end - 1])) end -= 1;

    const text = line[first..end];
    if (std.mem.indexOfScalar(u8, text, '\r') == null) return gpa.dupe(u8, text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\r') {
            try out.append(gpa, '\n');
            index += 1;
            // CRLF is one line ending.
            if (index < text.len and text[index] == '\n') index += 1;
        } else {
            try out.append(gpa, text[index]);
            index += 1;
        }
    }
    return try out.toOwnedSlice(gpa);
}

/// Strip a block comment body: per line, remove leading whitespace, one `*`
/// gutter marker, and one optional space after it; drop leading and trailing
/// blank lines. Interior blank lines are preserved.
///
/// Lines may end in `\n`, `\r\n` or a bare `\r`; all three are normalised to
/// `\n` in the result, so the returned text never contains a carriage return.
fn stripBlockComment(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);

    var line_start: usize = 0;
    while (line_start <= body.len) {
        var line_end = line_start;
        while (line_end < body.len and body[line_end] != '\n' and body[line_end] != '\r') line_end += 1;

        var line = body[line_start..line_end];
        var first: usize = 0;
        while (first < line.len and isHorizontalSpace(line[first])) first += 1;
        line = line[first..];

        if (line.len > 0 and line[0] == '*') {
            line = line[1..];
            if (line.len > 0 and line[0] == ' ') line = line[1..];
        }

        var end = line.len;
        while (end > 0 and isTrailingSpace(line[end - 1])) end -= 1;
        try lines.append(gpa, line[0..end]);

        if (line_end == body.len) break;
        // CRLF is one line ending; a lone CR or LF is one too.
        line_start = line_end + 1;
        if (body[line_end] == '\r' and line_start < body.len and body[line_start] == '\n') line_start += 1;
    }

    var first_line: usize = 0;
    while (first_line < lines.items.len and lines.items[first_line].len == 0) first_line += 1;
    var last_line = lines.items.len;
    while (last_line > first_line and lines.items[last_line - 1].len == 0) last_line -= 1;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines.items[first_line..last_line], 0..) |line, index| {
        if (index > 0) try out.append(gpa, '\n');
        try out.appendSlice(gpa, line);
    }
    return try out.toOwnedSlice(gpa);
}

/// Find the `/*` matching the `*/` that ends at `close_end`, respecting WGSL's
/// nested block comments.
fn findBlockStart(source: []const u8, close_end: usize) ?usize {
    var index = close_end;
    var depth: usize = 0;
    while (index >= 2) {
        if (source[index - 2] == '*' and source[index - 1] == '/') {
            depth += 1;
            index -= 2;
        } else if (source[index - 2] == '/' and source[index - 1] == '*') {
            if (depth == 0) return null;
            depth -= 1;
            index -= 2;
            if (depth == 0) return index;
        } else {
            index -= 1;
        }
    }
    return null;
}

fn isHorizontalSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isTrailingSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}
