//! WGSL code printer.
//!
//! Walks the AST and emits WGSL text. Supports minified and pretty output.
//! The needs_space flag prevents token merging (e.g., > and = → >=).

const std = @import("std");
const Ast = @import("Ast.zig");
const Dce = @import("Dce.zig");
const SourceMap = @import("SourceMap.zig");

const Printer = @This();

pub const Options = struct {
    /// Strip inter-token whitespace and indentation. Pretty-print when false.
    minify_whitespace: bool = false,
    /// Emit renamed identifiers via `renamer`. Ignored when `renamer` is null.
    minify_identifiers: bool = false,
    /// Apply syntactic simplifications (e.g. drop redundant parens).
    minify_syntax: bool = false,
    /// Emit only declarations reachable from entry points. Upstream Dce must
    /// have populated `Module.liveness` before this flag takes effect.
    tree_shaking: bool = false,
    /// Custom renaming policy. When null, identifiers print their source name
    /// regardless of `minify_identifiers`.
    renamer: ?*const Renamer = null,
    /// Source-map emitter. When non-null, every token print appends a segment
    /// to the generator's mappings. Only meaningful alongside `minify_whitespace`
    /// — pretty-printed output drifts from source positions unpredictably.
    source_map_gen: ?*SourceMap.Generator = null,
    /// `loc`s of unsuffixed float literals that are converted straight to f32
    /// (`Validator.AnalysisResult.f32_literal_locs`). Under `minify_syntax`
    /// these print with their shortest f32 round-trip digits, like `f` literals.
    f32_literal_locs: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
};

pub const Renamer = struct {
    ptr: *const anyopaque,
    nameForSymbolFn: *const fn (*const anyopaque, Ast.SymbolIndex) []const u8,

    pub fn nameForSymbol(self: *const Renamer, ref: Ast.SymbolIndex) []const u8 {
        return self.nameForSymbolFn(self.ptr, ref);
    }
};

options: Options,
symbols: []const Ast.Symbol,
arena: std.mem.Allocator,
buf: std.ArrayList(u8) = .empty,
indent: u32 = 0,
needs_space: bool = false,
output_line: u32 = 0,
output_col: u32 = 0,

/// Creates a printer with the given options and symbol table.
pub fn init(arena: std.mem.Allocator, options: Options, symbols: []const Ast.Symbol) Printer {
    return .{
        .options = options,
        .symbols = symbols,
        .arena = arena,
    };
}

/// Frees the output buffer.
pub fn deinit(self: *Printer) void {
    self.buf.deinit(self.arena);
}

/// Prints the entire module and returns the generated WGSL text.
pub fn print(self: *Printer, module: *const Ast.Module) ![]const u8 {
    // Pre-conditions: symbols table must match printer's reference
    std.debug.assert(self.symbols.ptr == module.symbols.items.ptr);
    std.debug.assert(self.indent == 0);

    self.buf.clearRetainingCapacity();
    try self.printModule(module);

    // Post: indent must have unwound. A non-zero value means a printer
    // path forgot to close a block — reusing this Printer would emit
    // every subsequent module pre-indented.
    std.debug.assert(self.indent == 0);
    // Post: source-map line/col stay within sane bounds. Output can't
    // have more lines than source bytes (every newline is one source byte).
    std.debug.assert(self.output_line <= module.source.len);
    return self.buf.items;
}

/// Optional per-declaration measurement hook for `printDecls`. `onDecl` fires
/// after each decl is printed with that decl's printed byte count. When
/// `accumulate` is true the output buffer grows across decls and `size` is the
/// delta (after − before); when false the buffer is cleared before each decl
/// and `size` is the full buffer length (the decl in isolation). Callers that
/// only want the concatenated bytes pass `null` to `printDecls`.
pub const PerDeclSink = struct {
    ctx: *anyopaque,
    onDecl: *const fn (ctx: *anyopaque, decl: Ast.Decl, size: u32) std.mem.Allocator.Error!void,
    accumulate: bool = true,
};

/// Print each declaration in `decls` into `buf`, optionally measuring per-decl
/// sizes through `sink`. This is the shared clear/print loop behind the sorted
/// minify print (Pipeline, Compiler — `sink == null`, buffer accumulates) and
/// the size estimator (`sink != null`). Callers own `buf`'s initial state:
/// the accumulating paths clear it once before calling; a cleared-per-decl
/// sink resets it each iteration. `decls` is printed verbatim — any
/// tree-shake/sort filtering is the caller's responsibility.
pub fn printDecls(self: *Printer, decls: []const Ast.Decl, sink: ?PerDeclSink) std.mem.Allocator.Error!void {
    const accumulate = if (sink) |s| s.accumulate else true;
    for (decls) |decl| {
        const before: u32 = @intCast(self.buf.items.len);
        if (!accumulate) self.buf.clearRetainingCapacity();
        try self.printDecl(decl);
        if (sink) |s| {
            const after: u32 = @intCast(self.buf.items.len);
            const size: u32 = if (accumulate) after - before else after;
            try s.onDecl(s.ctx, decl, size);
        }
    }
}

// =========================================================================
// Output helpers
// =========================================================================

fn emit(self: *Printer, s: []const u8) !void {
    try self.buf.appendSlice(self.arena, s);
    self.updatePosition(s);
    self.needs_space = false;
}

fn emitByte(self: *Printer, c: u8) !void {
    try self.buf.append(self.arena, c);
    if (c == '\n') {
        self.output_line += 1;
        self.output_col = 0;
    } else {
        self.output_col += 1;
    }
    self.needs_space = false;
}

fn emitSpace(self: *Printer) !void {
    if (!self.options.minify_whitespace) {
        try self.buf.append(self.arena, ' ');
        self.output_col += 1;
    } else if (self.needs_space) {
        try self.buf.append(self.arena, ' ');
        self.output_col += 1;
    }
    self.needs_space = false;
}

fn emitNewline(self: *Printer) !void {
    if (!self.options.minify_whitespace) {
        try self.buf.append(self.arena, '\n');
        self.output_line += 1;
        self.output_col = 0;
        var i: u32 = 0;
        while (i < self.indent) : (i += 1) {
            try self.buf.appendSlice(self.arena, "    ");
            self.output_col += 4;
        }
    }
    self.needs_space = false;
}

fn emitSemicolon(self: *Printer) !void {
    try self.emit(";");
    try self.emitNewline();
}

fn emitName(self: *Printer, ref: Ast.SymbolIndex) !void {
    if (!ref.isValid()) return;
    const idx = ref.index();
    std.debug.assert(idx < self.symbols.len); // valid ref must be in-bounds
    const sym = &self.symbols[idx];

    // Record source map mapping before printing
    if (self.options.source_map_gen) |gen| {
        var original_name: []const u8 = "";
        if (self.options.minify_identifiers) {
            if (self.options.renamer) |ren| {
                const renamed = ren.nameForSymbol(ref);
                if (!std.mem.eql(u8, renamed, sym.original_name)) {
                    original_name = sym.original_name;
                }
            }
        }
        try gen.addMapping(self.output_line, self.output_col, sym.loc, original_name);
    }

    if (self.options.minify_identifiers) {
        if (self.options.renamer) |ren| {
            try self.emit(ren.nameForSymbol(ref));
            return;
        }
    }
    try self.emit(sym.original_name);
}

fn updatePosition(self: *Printer, s: []const u8) void {
    for (s) |c| {
        if (c == '\n') {
            self.output_line += 1;
            self.output_col = 0;
        } else {
            self.output_col += 1;
        }
    }
}

// =========================================================================
// Module
// =========================================================================

fn printModule(self: *Printer, m: *const Ast.Module) !void {
    try self.printDirectives(m);

    // Filter live declarations
    for (m.declarations.items) |decl| {
        if (!self.options.tree_shaking or Dce.isDeclarationLive(decl, m.liveness)) {
            try self.printDecl(decl);
        }
    }

    // Post-condition: indent must return to zero after printing a full module.
    std.debug.assert(self.indent == 0);
}

/// Print the module's directives, which WGSL requires ahead of every
/// declaration. A caller that prints its own declaration list through
/// `printDecls` calls this first; `printModule` does so itself.
pub fn printDirectives(self: *Printer, m: *const Ast.Module) std.mem.Allocator.Error!void {
    for (m.directives.items) |dir| {
        try self.printDirective(dir);
    }
    if (m.directives.items.len > 0 and m.declarations.items.len > 0) {
        try self.emitNewline();
    }
}

pub fn printDirective(self: *Printer, d: Ast.Directive) !void {
    switch (d) {
        .enable => |dir| {
            try self.emit("enable ");
            for (dir.features.items, 0..) |feat, i| {
                if (i > 0) {
                    try self.emit(",");
                    try self.emitSpace();
                }
                try self.emit(feat);
            }
            try self.emitSemicolon();
        },
        .requires => |dir| {
            try self.emit("requires ");
            for (dir.features.items, 0..) |feat, i| {
                if (i > 0) {
                    try self.emit(",");
                    try self.emitSpace();
                }
                try self.emit(feat);
            }
            try self.emitSemicolon();
        },
        .diagnostic => |dir| {
            try self.emit("diagnostic(");
            try self.emit(dir.severity);
            try self.emit(",");
            try self.emitSpace();
            try self.emit(dir.rule);
            try self.emit(")");
            try self.emitSemicolon();
        },
    }
}

// =========================================================================
// Declarations
// =========================================================================

/// Prints a single top-level declaration.
pub fn printDecl(self: *Printer, d: Ast.Decl) !void {
    switch (d) {
        .@"const" => |decl| try self.printConstDecl(decl),
        .override => |decl| try self.printOverrideDecl(decl),
        .@"var" => |decl| try self.printVarDecl(decl),
        .let => |decl| try self.printLetDecl(decl),
        .function => |decl| try self.printFunctionDecl(decl),
        .@"struct" => |decl| try self.printStructDecl(decl),
        .alias => |decl| try self.printAliasDecl(decl),
        .const_assert => |decl| try self.printConstAssertDecl(decl),
    }
}

fn printConstDecl(self: *Printer, decl: anytype) !void {
    try self.emit("const ");
    try self.emitName(decl.name);
    if (decl.typ) |t| {
        try self.emit(":");
        try self.emitSpace();
        try self.printType(t);
    }
    try self.emitSpace();
    try self.emit("=");
    try self.emitSpace();
    if (decl.initializer) |init_expr| try self.printExpr(init_expr);
    try self.emitSemicolon();
}

fn printOverrideDecl(self: *Printer, decl: anytype) !void {
    try self.printAttributes(decl.attributes.items);
    try self.emit("override ");
    try self.emitName(decl.name);
    if (decl.typ) |t| {
        try self.emit(":");
        try self.emitSpace();
        try self.printType(t);
    }
    if (decl.initializer) |init_expr| {
        try self.emitSpace();
        try self.emit("=");
        try self.emitSpace();
        try self.printExpr(init_expr);
    }
    try self.emitSemicolon();
}

fn printVarDecl(self: *Printer, decl: anytype) !void {
    try self.printAttributes(decl.attributes.items);
    try self.emit("var");
    if (decl.address_space != .none) {
        try self.emit("<");
        try self.emit(decl.address_space.string());
        if (decl.access_mode != .none) {
            try self.emit(",");
            try self.emitSpace();
            try self.emit(decl.access_mode.string());
        }
        try self.emit(">");
    }
    try self.emit(" ");
    try self.emitName(decl.name);
    if (decl.typ) |t| {
        try self.emit(":");
        try self.emitSpace();
        try self.printType(t);
    }
    if (decl.initializer) |init_expr| {
        try self.emitSpace();
        try self.emit("=");
        try self.emitSpace();
        try self.printExpr(init_expr);
    }
    try self.emitSemicolon();
}

fn printLetDecl(self: *Printer, decl: anytype) !void {
    try self.emit("let ");
    try self.emitName(decl.name);
    if (decl.typ) |t| {
        try self.emit(":");
        try self.emitSpace();
        try self.printType(t);
    }
    try self.emitSpace();
    try self.emit("=");
    try self.emitSpace();
    if (decl.initializer) |init_expr| try self.printExpr(init_expr);
    try self.emitSemicolon();
}

fn printFunctionDecl(self: *Printer, decl: anytype) !void {
    try self.printAttributes(decl.attributes.items);
    try self.emit("fn ");
    try self.emitName(decl.name);
    try self.emit("(");
    for (decl.parameters.items, 0..) |param, i| {
        if (i > 0) {
            try self.emit(",");
            try self.emitSpace();
        }
        try self.printAttributes(param.attributes.items);
        try self.emitName(param.name);
        try self.emit(":");
        try self.emitSpace();
        try self.printType(param.typ);
    }
    try self.emit(")");
    if (decl.return_type) |rt| {
        try self.emitSpace();
        try self.emit("->");
        try self.emitSpace();
        try self.printAttributes(decl.return_attr.items);
        try self.printType(rt);
    }
    try self.emitSpace();
    if (decl.body) |body| try self.printCompoundStmt(body);
    try self.emitNewline();
}

fn printStructDecl(self: *Printer, decl: anytype) !void {
    try self.emit("struct ");
    try self.emitName(decl.name);
    try self.emitSpace();
    try self.emit("{");
    self.indent += 1;
    for (decl.members.items, 0..) |member, i| {
        try self.emitNewline();
        try self.printAttributes(member.attributes.items);
        try self.emitName(member.name);
        try self.emit(":");
        try self.emitSpace();
        try self.printType(member.typ);
        if (i < decl.members.items.len - 1) try self.emit(",");
    }
    std.debug.assert(self.indent > 0);
    self.indent -= 1;
    try self.emitNewline();
    try self.emit("}");
    try self.emitNewline();
}

fn printAliasDecl(self: *Printer, decl: anytype) !void {
    try self.emit("alias ");
    try self.emitName(decl.name);
    try self.emitSpace();
    try self.emit("=");
    try self.emitSpace();
    try self.printType(decl.typ);
    try self.emitSemicolon();
}

fn printConstAssertDecl(self: *Printer, decl: anytype) !void {
    try self.emit("const_assert ");
    try self.printExpr(decl.expr);
    try self.emitSemicolon();
}

fn printAttributes(self: *Printer, attrs: []const Ast.Attribute) !void {
    for (attrs) |attr| {
        try self.emit("@");
        try self.emit(attr.name);
        if (attr.args.items.len > 0) {
            try self.emit("(");
            for (attr.args.items, 0..) |arg, i| {
                if (i > 0) {
                    try self.emit(",");
                    try self.emitSpace();
                }
                try self.printExpr(arg);
            }
            try self.emit(")");
        }
        self.needs_space = true;
        try self.emitSpace();
    }
}

// =========================================================================
// Types
// =========================================================================

const TypeCloseEntry = struct { suffix: []const u8, needs_space: bool, access: ?[]const u8 };

/// Iteratively prints a type, following single-child chains with a close-stack.
fn printType(self: *Printer, t: Ast.Type) error{OutOfMemory}!void {
    // 16 levels handles worst-case WGSL type nesting (e.g., ptr<storage, array<vec4<f32>>, read>).
    var close_stack: [16]TypeCloseEntry = undefined;
    var close_top: u8 = 0;
    var current = t;

    for (0..32) |_| {
        switch (current) {
            .ident => |typ| {
                if (typ.ref.isValid()) {
                    try self.emitName(typ.ref);
                } else {
                    try self.emit(typ.name);
                }
                break;
            },
            .vec => |typ| {
                if (try self.openVecType(typ, &close_stack, &close_top)) |next| {
                    current = next;
                } else break;
            },
            .mat => |typ| {
                if (try self.openMatType(typ, &close_stack, &close_top)) |next| {
                    current = next;
                } else break;
            },
            .array => |typ| {
                try self.printArrayType(typ);
                break;
            },
            .ptr => |typ| {
                try self.openPtrType(typ, &close_stack, &close_top);
                current = typ.elem_type;
            },
            .atomic => |typ| {
                try self.openAtomicType(&close_stack, &close_top);
                current = typ.elem_type;
            },
            .sampler => |typ| {
                try self.emit(if (typ.comparison) "sampler_comparison" else "sampler");
                break;
            },
            .texture => |typ| {
                try self.printTextureType(typ);
                break;
            },
        }
    } else unreachable;
    try self.flushTypeCloseStack(&close_stack, close_top);
}

fn openVecType(self: *Printer, typ: anytype, close_stack: *[16]TypeCloseEntry, close_top: *u8) error{OutOfMemory}!?Ast.Type {
    if (typ.shorthand.len > 0) {
        try self.emit(typ.shorthand);
        return null;
    }
    try self.emit("vec");
    try self.emitByte('0' + typ.size);
    try self.emit("<");
    if (close_top.* < close_stack.len) {
        close_stack[close_top.*] = .{ .suffix = ">", .needs_space = true, .access = null };
        close_top.* += 1;
    }
    return typ.elem_type;
}

fn openMatType(self: *Printer, typ: anytype, close_stack: *[16]TypeCloseEntry, close_top: *u8) error{OutOfMemory}!?Ast.Type {
    if (typ.shorthand.len > 0) {
        try self.emit(typ.shorthand);
        return null;
    }
    try self.emit("mat");
    try self.emitByte('0' + typ.cols);
    try self.emit("x");
    try self.emitByte('0' + typ.rows);
    try self.emit("<");
    if (close_top.* < close_stack.len) {
        close_stack[close_top.*] = .{ .suffix = ">", .needs_space = true, .access = null };
        close_top.* += 1;
    }
    return typ.elem_type;
}

fn printArrayType(self: *Printer, typ: anytype) error{OutOfMemory}!void {
    try self.emit("array<");
    if (typ.elem_type) |et| {
        // Handle array size after element type. Bounded: types max 3-4 deep.
        try self.printType(et);
    }
    if (typ.size) |s| {
        try self.emit(",");
        try self.emitSpace();
        try self.printExpr(s);
    }
    try self.emit(">");
    self.needs_space = true;
}

fn openPtrType(self: *Printer, typ: anytype, close_stack: *[16]TypeCloseEntry, close_top: *u8) error{OutOfMemory}!void {
    try self.emit("ptr<");
    try self.emit(typ.address_space.string());
    try self.emit(",");
    try self.emitSpace();
    if (close_top.* < close_stack.len) {
        const access = if (typ.access_mode != .none) typ.access_mode.string() else null;
        close_stack[close_top.*] = .{ .suffix = ">", .needs_space = true, .access = access };
        close_top.* += 1;
    }
}

fn openAtomicType(self: *Printer, close_stack: *[16]TypeCloseEntry, close_top: *u8) error{OutOfMemory}!void {
    try self.emit("atomic<");
    if (close_top.* < close_stack.len) {
        close_stack[close_top.*] = .{ .suffix = ">", .needs_space = true, .access = null };
        close_top.* += 1;
    }
}

fn flushTypeCloseStack(self: *Printer, close_stack: *[16]TypeCloseEntry, close_top_in: u8) error{OutOfMemory}!void {
    var close_top = close_top_in;
    while (close_top > 0) {
        close_top -= 1;
        const entry = close_stack[close_top];
        if (entry.access) |acc| {
            try self.emit(",");
            try self.emitSpace();
            try self.emit(acc);
        }
        try self.emit(entry.suffix);
        if (entry.needs_space) self.needs_space = true;
    }
}

fn printTextureType(self: *Printer, t: *const Ast.TextureType) !void {
    const prefix: []const u8 = switch (t.kind) {
        .sampled => "texture_",
        .multisampled => "texture_multisampled_",
        .storage => "texture_storage_",
        .depth => "texture_depth_",
        .depth_multisampled => "texture_depth_multisampled_",
        .external => {
            try self.emit("texture_external");
            return;
        },
    };
    try self.emit(prefix);
    try self.emit(switch (t.dimension) {
        .@"1d" => "1d",
        .@"2d" => "2d",
        .@"2d_array" => "2d_array",
        .@"3d" => "3d",
        .cube => "cube",
        .cube_array => "cube_array",
    });

    if (t.sampled_type) |st| {
        try self.emit("<");
        try self.printType(st);
        try self.emit(">");
        self.needs_space = true;
    } else if (t.texel_format.len > 0) {
        try self.emit("<");
        try self.emit(t.texel_format);
        try self.emit(",");
        try self.emitSpace();
        try self.emit(t.access_mode.string());
        try self.emit(">");
        self.needs_space = true;
    }
}

// =========================================================================
// Numeric Literal Optimization
// =========================================================================

/// Shorten numeric literals without changing their value.
///
/// Transformations applied (float only):
///   "0.5"       → ".5"       (strip leading zero before decimal)
///   "1.0"       → "1."       (strip trailing zero after decimal)
///   "1.50"      → "1.5"      (strip trailing zeros)
///   "1000000.0" → "1e6"      (scientific notation when shorter)
///   "1500.0"    → "1500."    (only use sci when it saves bytes)
///
/// Hex literals and forms already using an exponent are returned as-is.
/// `f` literals and validator-approved AbstractFloat literals are first
/// rewritten to their shortest f32 round-trip decimal.
// Reason: 72-line unified float optimizer; sequential validate → suffix
// → sci → strip-trailing-zero → strip-leading-zero → emit pipeline reads
// straight through. Splitting into helpers would obscure the linear flow
// and cost readability for no encapsulation gain.
fn optimizeNumericLiteral(
    value: []const u8,
    buf: *[64]u8,
    is_f32: bool,
) []const u8 {
    if (value.len == 0 or value.len > 60) return value;

    // Skip hex literals (0x...) — no decimal optimization applies.
    if (value.len >= 2 and value[0] == '0' and
        (value[1] == 'x' or value[1] == 'X'))
    {
        return value;
    }

    // Skip literals that already have an exponent.
    for (value) |c| {
        if (c == 'e' or c == 'E') return value;
    }

    // Detect and strip type suffix (f, h, i, u).
    const suffix = classifySuffix(value);
    // f32 literals: shortest digits that round-trip to the same f32
    // (0.2777273272234177f → .27772734f). Unsuffixed (AbstractFloat) literals
    // only when `is_f32` — the validator saw them converted straight to f32;
    // otherwise they may be folded in f64 or become f16/integers.
    var f32_buf: [64]u8 = undefined;
    const raw_body = value[0 .. value.len - suffix.len];
    const round = std.mem.eql(u8, suffix, "f") or (suffix.len == 0 and is_f32);
    const body = if (round) shortestF32(raw_body, &f32_buf) else raw_body;

    // Only optimize floats (must contain '.').
    const dot_pos = std.mem.indexOfScalar(u8, body, '.') orelse
        return value;

    // Split into integer and fractional parts.
    const int_part = body[0..dot_pos];
    const frac_part = body[dot_pos + 1 ..];

    // Try scientific notation: only use if result is shorter.
    if (trySciNotation(int_part, frac_part, suffix, buf)) |sci| {
        if (sci.len < value.len) return sci;
    }

    // Strip trailing zeros from fractional part: "1.50" → "1.5"
    var frac_end = frac_part.len;
    while (frac_end > 0 and frac_part[frac_end - 1] == '0') {
        frac_end -= 1;
    }

    // Strip leading zero: "0.5" → ".5" (but not "0." → ".")
    const skip_leading = int_part.len == 1 and
        int_part[0] == '0' and frac_end > 0;

    // All-zero literal with no integer part: ".00" → "0.", never a bare "."
    // (invalid WGSL). ".0" stays ".0" via the length check below.
    const int_out = if (skip_leading) "" else if (int_part.len == 0 and frac_end == 0) "0" else int_part;
    const frac_out = frac_part[0..frac_end];

    // Check if optimized form is actually shorter.
    const opt_len = int_out.len + 1 + frac_out.len + suffix.len;
    if (opt_len >= value.len) return value;

    // Build result: int_out + "." + frac_out + suffix
    var pos: usize = 0;
    @memcpy(buf[pos..][0..int_out.len], int_out);
    pos += int_out.len;
    buf[pos] = '.';
    pos += 1;
    @memcpy(buf[pos..][0..frac_out.len], frac_out);
    pos += frac_out.len;
    @memcpy(buf[pos..][0..suffix.len], suffix);
    pos += suffix.len;

    return buf[0..pos];
}

fn shortestF32(body: []const u8, buf: *[64]u8) []const u8 {
    if (std.mem.indexOfScalar(u8, body, '.') == null) return body;
    const v = std.fmt.parseFloat(f32, body) catch return body;
    if (!std.math.isFinite(v)) return body;
    const s = std.fmt.bufPrint(buf[0..63], "{d}", .{v}) catch return body;
    if (s.len >= body.len) return body;
    if (std.mem.indexOfScalar(u8, s, '.') != null) return s;
    buf[s.len] = '.';
    return buf[0 .. s.len + 1];
}

/// Classify trailing type suffix (f, h, i, u) or empty.
fn classifySuffix(value: []const u8) []const u8 {
    if (value.len == 0) return "";
    const last = value[value.len - 1];
    if (last == 'f' or last == 'h' or last == 'i' or last == 'u') {
        return value[value.len - 1 ..];
    }
    return "";
}

/// Try to express int_part.frac_part as scientific notation.
/// Returns null if no valid scientific form exists.
fn trySciNotation(
    int_part: []const u8,
    frac_part: []const u8,
    suffix: []const u8,
    buf: *[64]u8,
) ?[]const u8 {
    // Count trailing zeros in the combined significand.
    // E.g., "1000" + "000" = significand "1000000", exponent = 6.
    //
    // Only handle cases where frac is all zeros (or empty).
    for (frac_part) |c| {
        if (c != '0') return null;
    }

    // Count trailing zeros in integer part.
    if (int_part.len == 0) return null;
    var sig_end = int_part.len;
    while (sig_end > 1 and int_part[sig_end - 1] == '0') {
        sig_end -= 1;
    }
    // Exponent = trailing zeros in integer part only.
    // Frac zeros don't add magnitude (100.00 = 1e2, not 1e4).
    const trailing = int_part.len - sig_end;
    if (trailing == 0) return null;

    // Build: significand + "e" + exponent + suffix
    const sig = int_part[0..sig_end];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..sig.len], sig);
    pos += sig.len;
    buf[pos] = 'e';
    pos += 1;
    const exp_s = std.fmt.bufPrint(
        buf[pos..],
        "{d}",
        .{trailing},
    ) catch return null;
    pos += exp_s.len;
    @memcpy(buf[pos..][0..suffix.len], suffix);
    pos += suffix.len;

    return buf[0..pos];
}

// =========================================================================
// Expressions
// =========================================================================

/// Iteratively prints an expression tree using a reverse-push work item stack.
/// Items are pushed in reverse execution order so LIFO processing yields
/// correct left-to-right output.
const PrintWork = union(enum) {
    expr: Ast.Expr,
    literal: []const u8,
    space,
    print_type: Ast.Type,
};

fn printExpr(self: *Printer, e: Ast.Expr) !void {
    var stack: std.ArrayList(PrintWork) = .empty;
    defer stack.deinit(self.arena);
    try stack.append(self.arena, .{ .expr = e });

    // Bounded worklist avoids unbounded recursion. 65536 handles any
    // realistic expression tree (each node pushes at most a few items).
    for (0..65536) |_| {
        const work = stack.pop() orelse break;
        switch (work) {
            .literal => |s| try self.emit(s),
            .space => try self.emitSpace(),
            .print_type => |t| try self.printType(t),
            .expr => |ex| try self.dispatchExpr(ex, &stack),
        }
    } else unreachable;
}

/// Per-Ast.Expr dispatch from the printExpr worklist. Emits leaf text
/// and/or pushes follow-up PrintWork items onto `stack`.
fn dispatchExpr(self: *Printer, ex: Ast.Expr, stack: *std.ArrayList(PrintWork)) error{OutOfMemory}!void {
    switch (ex) {
        .ident => |expr| {
            if (expr.ref.isValid()) {
                try self.emitName(expr.ref);
            } else {
                try self.emit(expr.name);
            }
        },
        .literal => |expr| {
            if (self.options.minify_syntax and
                (expr.kind == .float_literal or expr.kind == .int_literal))
            {
                var buf: [64]u8 = undefined;
                const is_f32 = if (self.options.f32_literal_locs) |locs| locs.contains(expr.loc) else false;
                const opt = optimizeNumericLiteral(expr.value, &buf, is_f32);
                try self.emit(opt);
            } else {
                try self.emit(expr.value);
            }
        },
        .binary => |expr| {
            // Execution order: left, space, op, space, right
            try stack.append(self.arena, .{ .expr = expr.right });
            try stack.append(self.arena, .space);
            try stack.append(self.arena, .{ .literal = expr.op.string() });
            try stack.append(self.arena, .space);
            try stack.append(self.arena, .{ .expr = expr.left });
        },
        .unary => |expr| {
            // Execution order: op, operand
            try stack.append(self.arena, .{ .expr = expr.operand });
            try stack.append(self.arena, .{ .literal = expr.op.string() });
        },
        .call => |expr| try self.pushCallExpr(expr, stack),
        .index => |expr| {
            // Execution order: base "[" idx "]"
            try stack.append(self.arena, .{ .literal = "]" });
            try stack.append(self.arena, .{ .expr = expr.idx });
            try stack.append(self.arena, .{ .literal = "[" });
            try stack.append(self.arena, .{ .expr = expr.base });
        },
        .member => |expr| {
            // Execution order: base "." member_name
            try stack.append(self.arena, .{ .literal = expr.member_name });
            try stack.append(self.arena, .{ .literal = "." });
            try stack.append(self.arena, .{ .expr = expr.base });
        },
        .paren => |expr| {
            // Execution order: "(" expr ")"
            try stack.append(self.arena, .{ .literal = ")" });
            try stack.append(self.arena, .{ .expr = expr.expr });
            try stack.append(self.arena, .{ .literal = "(" });
        },
    }
}

fn pushCallExpr(self: *Printer, expr: anytype, stack: *std.ArrayList(PrintWork)) error{OutOfMemory}!void {
    // Execution order: func/type "(" arg0 "," arg1 ... ")"
    try stack.append(self.arena, .{ .literal = ")" });
    var i = expr.args.items.len;
    while (i > 0) {
        i -= 1;
        try stack.append(self.arena, .{ .expr = expr.args.items[i] });
        if (i > 0) {
            try stack.append(self.arena, .space);
            try stack.append(self.arena, .{ .literal = "," });
        }
    }
    try stack.append(self.arena, .{ .literal = "(" });
    if (expr.template_type) |tt| {
        if (expr.func) |f| {
            // Both func and template_type: e.g. bitcast<T>(...)
            try stack.append(self.arena, .{ .literal = ">" });
            try stack.append(self.arena, .{ .print_type = tt });
            try stack.append(self.arena, .{ .literal = "<" });
            try stack.append(self.arena, .{ .expr = f });
        } else {
            try stack.append(self.arena, .{ .print_type = tt });
        }
    } else if (expr.func) |f| {
        try stack.append(self.arena, .{ .expr = f });
    }
}

// =========================================================================
// Statements
// =========================================================================

fn printCompoundStmt(self: *Printer, stmt: *const Ast.CompoundStmt) !void {
    try self.emit("{");
    self.indent += 1;
    for (stmt.stmts.items) |s| {
        try self.emitNewline();
        try self.printStmt(s);
    }
    std.debug.assert(self.indent > 0);
    self.indent -= 1;
    try self.emitNewline();
    try self.emit("}");
}

/// Work item for the iterative statement printer.
const StmtWork = union(enum) {
    stmt: Ast.Stmt,
    compound: *const Ast.CompoundStmt,
    literal: []const u8,
    space,
    newline,
    indent_inc,
    indent_dec,
    else_chain: Ast.Stmt,
    switch_case: *const Ast.SwitchCase,
    for_stmt: *const Ast.ForStmt,
    continuing: *const Ast.CompoundStmt,
};

/// Iteratively prints a statement tree. Expression printing (printExpr)
/// and else-if chains are already iterative.
fn printStmt(self: *Printer, root: Ast.Stmt) error{OutOfMemory}!void {
    var stack: std.ArrayList(StmtWork) = .empty;
    defer stack.deinit(self.arena);
    try stack.append(self.arena, .{ .stmt = root });

    // Bounded worklist — same rationale as printExpr.
    for (0..65536) |_| {
        const work = stack.pop() orelse break;
        switch (work) {
            .literal => |s| try self.emit(s),
            .space => try self.emitSpace(),
            .newline => try self.emitNewline(),
            .indent_inc => {
                self.indent += 1;
            },
            .indent_dec => {
                std.debug.assert(self.indent > 0);
                self.indent -= 1;
            },
            .compound => |body| try self.pushCompound(body, &stack),
            .else_chain => |ec| try self.pushElseChain(ec, &stack),
            .switch_case => |c| try self.pushSwitchCase(c, &stack),
            .for_stmt => |stmt| try self.pushForStmt(stmt, &stack),
            .continuing => |c| {
                try self.emit("continuing");
                try self.emitSpace();
                try stack.append(self.arena, .{ .compound = c });
            },
            .stmt => |s| try self.dispatchStmt(s, &stack),
        }
    } else unreachable;
}

fn pushCompound(self: *Printer, body: anytype, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    // Execution order: "{" indent++ (newline stmt)* indent-- newline "}"
    // Push in reverse:
    try stack.append(self.arena, .{ .literal = "}" });
    try stack.append(self.arena, .newline);
    try stack.append(self.arena, .indent_dec);
    var i = body.stmts.items.len;
    while (i > 0) {
        i -= 1;
        try stack.append(self.arena, .{ .stmt = body.stmts.items[i] });
        try stack.append(self.arena, .newline);
    }
    try stack.append(self.arena, .indent_inc);
    try stack.append(self.arena, .{ .literal = "{" });
}

fn pushElseChain(self: *Printer, ec: Ast.Stmt, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    if (ec == .@"if") {
        const if_stmt = ec.@"if";
        try self.emit(" else if ");
        try self.printExpr(if_stmt.condition);
        try self.emitSpace();
        if (if_stmt.else_branch) |eb| try stack.append(self.arena, .{ .else_chain = eb });
        try stack.append(self.arena, .{ .compound = if_stmt.body });
    } else {
        try self.emit(" else");
        try self.emitSpace();
        try stack.append(self.arena, .{ .stmt = ec });
    }
}

fn pushSwitchCase(self: *Printer, c: anytype, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    try self.emitNewline();
    if (c.selectors.items.len == 0) {
        // Bare `default:` or `case default:` — both canonicalise to `default`.
        try self.emit("default");
    } else {
        try self.emit("case ");
        for (c.selectors.items, 0..) |sel, i| {
            if (i > 0) {
                try self.emit(",");
                try self.emitSpace();
            }
            try self.printExpr(sel);
        }
        if (c.has_default) {
            // `case 1, default:` — a default mixed with expression selectors.
            try self.emit(",");
            try self.emitSpace();
            try self.emit("default");
        }
    }
    try self.emit(":");
    try self.emitSpace();
    try stack.append(self.arena, .{ .compound = c.body });
}

fn pushForStmt(self: *Printer, stmt: anytype, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    try self.emit("for");
    try self.emitSpace();
    try self.emit("(");
    if (stmt.init_stmt) |is| try self.printForInit(is);
    try self.emit(";");
    try self.emitSpace();
    if (stmt.condition) |c| try self.printExpr(c);
    try self.emit(";");
    try self.emitSpace();
    if (stmt.update) |u| try self.printForUpdate(u);
    try self.emit(")");
    try self.emitSpace();
    try stack.append(self.arena, .{ .compound = stmt.body });
}

/// Per-Ast.Stmt dispatch from the printStmt worklist. Emits the leaf text
/// and/or pushes follow-up StmtWork items onto `stack` for nested bodies.
fn dispatchStmt(self: *Printer, s: Ast.Stmt, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    switch (s) {
        .compound => |stmt| try stack.append(self.arena, .{ .compound = stmt }),
        .@"return" => |stmt| {
            try self.emit("return");
            if (stmt.value) |v| {
                try self.emit(" ");
                try self.printExpr(v);
            }
            try self.emit(";");
        },
        .@"if" => |stmt| {
            try self.emit("if ");
            try self.printExpr(stmt.condition);
            try self.emitSpace();
            if (stmt.else_branch) |eb| try stack.append(self.arena, .{ .else_chain = eb });
            try stack.append(self.arena, .{ .compound = stmt.body });
        },
        .@"switch" => |stmt| try self.pushSwitchStmt(stmt, stack),
        .@"for" => |stmt| try stack.append(self.arena, .{ .for_stmt = stmt }),
        .@"while" => |stmt| {
            try self.emit("while ");
            try self.printExpr(stmt.condition);
            try self.emitSpace();
            try stack.append(self.arena, .{ .compound = stmt.body });
        },
        .loop => |stmt| try self.pushLoopStmt(stmt, stack),
        .@"break" => try self.emit("break;"),
        .break_if => |stmt| {
            try self.emit("break if ");
            try self.printExpr(stmt.condition);
            try self.emit(";");
        },
        .@"continue" => try self.emit("continue;"),
        .discard => try self.emit("discard;"),
        .phony => |stmt| {
            try self.printPhonyBody(stmt);
            try self.emit(";");
        },
        .assign => |stmt| {
            try self.printExpr(stmt.left);
            try self.emitSpace();
            try self.emit(stmt.op.string());
            try self.emitSpace();
            try self.printExpr(stmt.right);
            try self.emit(";");
        },
        .incr_decr => |stmt| {
            try self.printExpr(stmt.expr);
            if (stmt.increment) try self.emit("++") else try self.emit("--");
            try self.emit(";");
        },
        .call => |stmt| {
            try self.printExpr(.{ .call = stmt.call });
            try self.emit(";");
        },
        .decl => |stmt| try self.printDeclStmt(stmt.decl),
    }
}

fn pushSwitchStmt(self: *Printer, stmt: anytype, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    try self.emit("switch ");
    try self.printExpr(stmt.expr);
    try self.emitSpace();
    // Execution order: "{" indent++ (newline case)* indent-- newline "}"
    try stack.append(self.arena, .{ .literal = "}" });
    try stack.append(self.arena, .newline);
    try stack.append(self.arena, .indent_dec);
    var i = stmt.cases.items.len;
    while (i > 0) {
        i -= 1;
        try stack.append(self.arena, .{ .switch_case = &stmt.cases.items[i] });
    }
    try stack.append(self.arena, .indent_inc);
    try stack.append(self.arena, .{ .literal = "{" });
}

fn pushLoopStmt(self: *Printer, stmt: anytype, stack: *std.ArrayList(StmtWork)) error{OutOfMemory}!void {
    try self.emit("loop");
    try self.emitSpace();
    // WGSL §8.8: `continuing` is the final statement inside the loop
    // body's braces — emit the body manually so
    // `{ stmts... continuing { ... } }` prints in one brace pair.
    // (The legacy `loop { body } continuing { cont }` form splits the
    // scope and makes body-declared vars invisible to the continuing
    // block, which tripped downstream validators.)
    try stack.append(self.arena, .{ .literal = "}" });
    try stack.append(self.arena, .newline);
    try stack.append(self.arena, .indent_dec);
    if (stmt.continuing) |c| {
        try stack.append(self.arena, .{ .continuing = c });
        try stack.append(self.arena, .newline);
    }
    var i = stmt.body.stmts.items.len;
    while (i > 0) {
        i -= 1;
        try stack.append(self.arena, .{ .stmt = stmt.body.stmts.items[i] });
        try stack.append(self.arena, .newline);
    }
    try stack.append(self.arena, .indent_inc);
    try stack.append(self.arena, .{ .literal = "{" });
}

fn printForInit(self: *Printer, s: Ast.Stmt) !void {
    switch (s) {
        .decl => |ds| {
            switch (ds.decl) {
                .@"var" => |decl| {
                    try self.emit("var ");
                    try self.emitName(decl.name);
                    if (decl.typ) |t| {
                        try self.emit(":");
                        try self.emitSpace();
                        try self.printType(t);
                    }
                    if (decl.initializer) |init_expr| {
                        try self.emitSpace();
                        try self.emit("=");
                        try self.emitSpace();
                        try self.printExpr(init_expr);
                    }
                },
                .let => |decl| {
                    try self.emit("let ");
                    try self.emitName(decl.name);
                    if (decl.typ) |t| {
                        try self.emit(":");
                        try self.emitSpace();
                        try self.printType(t);
                    }
                    try self.emitSpace();
                    try self.emit("=");
                    try self.emitSpace();
                    if (decl.initializer) |init_expr| try self.printExpr(init_expr);
                },
                else => {},
            }
        },
        .assign => |stmt| {
            try self.printExpr(stmt.left);
            try self.emitSpace();
            try self.emit(stmt.op.string());
            try self.emitSpace();
            try self.printExpr(stmt.right);
        },
        .phony => |stmt| try self.printPhonyBody(stmt),
        else => {},
    }
}

/// `_ = expr` without a terminator — shared by the statement, for-init and
/// for-update forms, which differ only in what follows.
fn printPhonyBody(self: *Printer, stmt: *Ast.PhonyStmt) !void {
    try self.emit("_");
    try self.emitSpace();
    try self.emit("=");
    try self.emitSpace();
    try self.printExpr(stmt.expr);
}

fn printForUpdate(self: *Printer, s: Ast.Stmt) !void {
    switch (s) {
        .incr_decr => |stmt| {
            try self.printExpr(stmt.expr);
            if (stmt.increment) try self.emit("++") else try self.emit("--");
        },
        .assign => |stmt| {
            try self.printExpr(stmt.left);
            try self.emitSpace();
            try self.emit(stmt.op.string());
            try self.emitSpace();
            try self.printExpr(stmt.right);
        },
        .phony => |stmt| try self.printPhonyBody(stmt),
        .call => |stmt| try self.printExpr(.{ .call = stmt.call }),
        else => {},
    }
}

fn printDeclStmt(self: *Printer, d: Ast.Decl) !void {
    switch (d) {
        .@"const" => |decl| {
            try self.emit("const ");
            try self.emitName(decl.name);
            if (decl.typ) |t| {
                try self.emit(":");
                try self.emitSpace();
                try self.printType(t);
            }
            try self.emitSpace();
            try self.emit("=");
            try self.emitSpace();
            if (decl.initializer) |init_expr| try self.printExpr(init_expr);
            try self.emit(";");
        },
        .let => |decl| {
            try self.emit("let ");
            try self.emitName(decl.name);
            if (decl.typ) |t| {
                try self.emit(":");
                try self.emitSpace();
                try self.printType(t);
            }
            try self.emitSpace();
            try self.emit("=");
            try self.emitSpace();
            if (decl.initializer) |init_expr| try self.printExpr(init_expr);
            try self.emit(";");
        },
        .@"var" => |decl| {
            try self.printAttributes(decl.attributes.items);
            try self.emit("var");
            if (decl.address_space != .none) {
                try self.emit("<");
                try self.emit(decl.address_space.string());
                if (decl.access_mode != .none) {
                    try self.emit(",");
                    try self.emitSpace();
                    try self.emit(decl.access_mode.string());
                }
                try self.emit(">");
            }
            try self.emit(" ");
            try self.emitName(decl.name);
            if (decl.typ) |t| {
                try self.emit(":");
                try self.emitSpace();
                try self.printType(t);
            }
            if (decl.initializer) |init_expr| {
                try self.emitSpace();
                try self.emit("=");
                try self.emitSpace();
                try self.printExpr(init_expr);
            }
            try self.emit(";");
        },
        else => try self.printDecl(d),
    }
}

// =========================================================================
// Tests
// =========================================================================

const Lexer = @import("Lexer.zig");
const Parser = @import("Parser.zig");

fn expectPrinted(input: [:0]const u8, expected: []const u8) !void {
    var tokens = try Lexer.tokenize(std.testing.allocator, input);
    defer tokens.deinit(std.testing.allocator);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, input, tokens);
    const module = try parser.parse();

    var printer = Printer.init(alloc, .{}, module.symbols.items);
    defer printer.deinit();
    const actual = try printer.print(module);
    try std.testing.expectEqualStrings(expected, actual);
}

fn expectPrintedMinify(input: [:0]const u8, expected: []const u8) !void {
    var tokens = try Lexer.tokenize(std.testing.allocator, input);
    defer tokens.deinit(std.testing.allocator);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, input, tokens);
    const module = try parser.parse();

    var printer = Printer.init(alloc, .{ .minify_whitespace = true }, module.symbols.items);
    defer printer.deinit();
    const actual = try printer.print(module);
    try std.testing.expectEqualStrings(expected, actual);
}

fn expectPrintedMangle(input: [:0]const u8, expected: []const u8) !void {
    var tokens = try Lexer.tokenize(std.testing.allocator, input);
    defer tokens.deinit(std.testing.allocator);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, input, tokens);
    const module = try parser.parse();

    var printer = Printer.init(alloc, .{ .minify_syntax = true }, module.symbols.items);
    defer printer.deinit();
    const actual = try printer.print(module);
    try std.testing.expectEqualStrings(expected, actual);
}

// -------------------------------------------------------------------------
// Whitespace minification
// -------------------------------------------------------------------------

test "printer: minify whitespace basic" {
    try expectPrintedMinify("const x = 1;", "const x=1;");
    try expectPrintedMinify("const x = 1 + 2;", "const x=1+2;");
    try expectPrintedMinify("const x = a * b;", "const x=a*b;");
}

test "printer: minify whitespace function" {
    try expectPrintedMinify("fn foo() { return; }", "fn foo(){return;}");
    try expectPrintedMinify("fn foo() -> i32 { return 1; }", "fn foo()->i32{return 1;}");
}

test "printer: minify whitespace struct" {
    try expectPrintedMinify("struct Foo { x: i32, y: f32, }", "struct Foo{x:i32,y:f32}");
}

test "printer: minify whitespace attributes" {
    try expectPrintedMinify(
        "@group(0) @binding(1) var<uniform> u: U;",
        "@group(0) @binding(1) var<uniform> u:U;",
    );
}

// -------------------------------------------------------------------------
// Number formatting
// -------------------------------------------------------------------------

test "printer: number formatting" {
    try expectPrinted("const x = 0;", "const x = 0;\n");
    try expectPrinted("const x = 1;", "const x = 1;\n");
    try expectPrinted("const x = 42;", "const x = 42;\n");
    try expectPrinted("const x = 0.0;", "const x = 0.0;\n");
    try expectPrinted("const x = 1.0;", "const x = 1.0;\n");
    try expectPrinted("const x = 3.14159;", "const x = 3.14159;\n");
}

test "printer: number suffixes" {
    try expectPrinted("const x = 1i;", "const x = 1i;\n");
    try expectPrinted("const x = 1u;", "const x = 1u;\n");
    try expectPrinted("const x = 1.0f;", "const x = 1.0f;\n");
    try expectPrinted("const x = 1.0h;", "const x = 1.0h;\n");
}

test "printer: hex numbers" {
    try expectPrinted("const x = 0xFF;", "const x = 0xFF;\n");
    try expectPrinted("const x = 0xABCDEF;", "const x = 0xABCDEF;\n");
}

// -------------------------------------------------------------------------
// Binary operators
// -------------------------------------------------------------------------

test "printer: binary operators arithmetic" {
    try expectPrinted("const x = a + b;", "const x = a + b;\n");
    try expectPrinted("const x = a - b;", "const x = a - b;\n");
    try expectPrinted("const x = a * b;", "const x = a * b;\n");
    try expectPrinted("const x = a / b;", "const x = a / b;\n");
    try expectPrinted("const x = a % b;", "const x = a % b;\n");
}

test "printer: binary operators comparison" {
    try expectPrinted("const x = a == b;", "const x = a == b;\n");
    try expectPrinted("const x = a != b;", "const x = a != b;\n");
    try expectPrinted("const x = a < b;", "const x = a < b;\n");
    try expectPrinted("const x = a <= b;", "const x = a <= b;\n");
    try expectPrinted("const x = a > b;", "const x = a > b;\n");
    try expectPrinted("const x = a >= b;", "const x = a >= b;\n");
}

test "printer: binary operators logical" {
    try expectPrinted("const x = a && b;", "const x = a && b;\n");
    try expectPrinted("const x = a || b;", "const x = a || b;\n");
}

test "printer: binary operators bitwise" {
    try expectPrinted("const x = a & b;", "const x = a & b;\n");
    try expectPrinted("const x = a | b;", "const x = a | b;\n");
    try expectPrinted("const x = a ^ b;", "const x = a ^ b;\n");
    try expectPrinted("const x = a << b;", "const x = a << b;\n");
    try expectPrinted("const x = a >> b;", "const x = a >> b;\n");
}

test "printer: all binary operators numeric" {
    // Arithmetic
    try expectPrinted("const x = 1 + 2;", "const x = 1 + 2;\n");
    try expectPrinted("const x = 1 - 2;", "const x = 1 - 2;\n");
    try expectPrinted("const x = 1 * 2;", "const x = 1 * 2;\n");
    try expectPrinted("const x = 1 / 2;", "const x = 1 / 2;\n");
    try expectPrinted("const x = 1 % 2;", "const x = 1 % 2;\n");
    // Bitwise
    try expectPrinted("const x = 1 & 2;", "const x = 1 & 2;\n");
    try expectPrinted("const x = 1 | 2;", "const x = 1 | 2;\n");
    try expectPrinted("const x = 1 ^ 2;", "const x = 1 ^ 2;\n");
    try expectPrinted("const x = 1 << 2;", "const x = 1 << 2;\n");
    try expectPrinted("const x = 1 >> 2;", "const x = 1 >> 2;\n");
    // Logical
    try expectPrinted("const x = true && false;", "const x = true && false;\n");
    try expectPrinted("const x = true || false;", "const x = true || false;\n");
    // Comparison
    try expectPrinted("const x = 1 == 2;", "const x = 1 == 2;\n");
    try expectPrinted("const x = 1 != 2;", "const x = 1 != 2;\n");
    try expectPrinted("const x = 1 < 2;", "const x = 1 < 2;\n");
    try expectPrinted("const x = 1 <= 2;", "const x = 1 <= 2;\n");
    try expectPrinted("const x = 1 > 2;", "const x = 1 > 2;\n");
    try expectPrinted("const x = 1 >= 2;", "const x = 1 >= 2;\n");
}

// -------------------------------------------------------------------------
// Unary operators
// -------------------------------------------------------------------------

test "printer: unary operators" {
    try expectPrinted("const x = -a;", "const x = -a;\n");
    try expectPrinted("const x = !a;", "const x = !a;\n");
    try expectPrinted("const x = ~a;", "const x = ~a;\n");
    try expectPrinted("const x = -1;", "const x = -1;\n");
    try expectPrinted("const x = !true;", "const x = !true;\n");
    try expectPrinted("const x = ~1;", "const x = ~1;\n");
}

// -------------------------------------------------------------------------
// Assignment operators
// -------------------------------------------------------------------------

test "printer: assignment operators" {
    try expectPrinted("fn f() { x = 1; }", "fn f() {\n    x = 1;\n}\n");
    try expectPrinted("fn f() { x += 1; }", "fn f() {\n    x += 1;\n}\n");
    try expectPrinted("fn f() { x -= 1; }", "fn f() {\n    x -= 1;\n}\n");
    try expectPrinted("fn f() { x *= 2; }", "fn f() {\n    x *= 2;\n}\n");
    try expectPrinted("fn f() { x /= 2; }", "fn f() {\n    x /= 2;\n}\n");
    try expectPrinted("fn f() { x %= 2; }", "fn f() {\n    x %= 2;\n}\n");
    try expectPrinted("fn f() { x &= 1; }", "fn f() {\n    x &= 1;\n}\n");
    try expectPrinted("fn f() { x |= 1; }", "fn f() {\n    x |= 1;\n}\n");
    try expectPrinted("fn f() { x ^= 1; }", "fn f() {\n    x ^= 1;\n}\n");
    try expectPrinted("fn f() { x <<= 1; }", "fn f() {\n    x <<= 1;\n}\n");
    try expectPrinted("fn f() { x >>= 1; }", "fn f() {\n    x >>= 1;\n}\n");
}

test "printer: compound assignment operators with var" {
    try expectPrinted("fn f() { var x: i32; x += 1; }", "fn f() {\n    var x: i32;\n    x += 1;\n}\n");
    try expectPrinted("fn f() { var x: i32; x -= 1; }", "fn f() {\n    var x: i32;\n    x -= 1;\n}\n");
    try expectPrinted("fn f() { var x: i32; x *= 2; }", "fn f() {\n    var x: i32;\n    x *= 2;\n}\n");
    try expectPrinted("fn f() { var x: i32; x /= 2; }", "fn f() {\n    var x: i32;\n    x /= 2;\n}\n");
    try expectPrinted("fn f() { var x: i32; x %= 3; }", "fn f() {\n    var x: i32;\n    x %= 3;\n}\n");
    try expectPrinted("fn f() { var x: i32; x &= 1; }", "fn f() {\n    var x: i32;\n    x &= 1;\n}\n");
    try expectPrinted("fn f() { var x: i32; x |= 1; }", "fn f() {\n    var x: i32;\n    x |= 1;\n}\n");
    try expectPrinted("fn f() { var x: i32; x ^= 1; }", "fn f() {\n    var x: i32;\n    x ^= 1;\n}\n");
    try expectPrinted("fn f() { var x: i32; x <<= 1; }", "fn f() {\n    var x: i32;\n    x <<= 1;\n}\n");
    try expectPrinted("fn f() { var x: i32; x >>= 1; }", "fn f() {\n    var x: i32;\n    x >>= 1;\n}\n");
}

// -------------------------------------------------------------------------
// If / while / loop / switch statements
// -------------------------------------------------------------------------

test "printer: if formatting" {
    try expectPrinted(
        "fn f() { if x { return; } }",
        "fn f() {\n    if x {\n        return;\n    }\n}\n",
    );
    try expectPrinted(
        "fn f() { if x { return; } else { return; } }",
        "fn f() {\n    if x {\n        return;\n    } else {\n        return;\n    }\n}\n",
    );
}

test "printer: while formatting" {
    try expectPrinted(
        "fn f() { while x { break; } }",
        "fn f() {\n    while x {\n        break;\n    }\n}\n",
    );
}

test "printer: while with condition and body" {
    try expectPrinted(
        "fn f() { var x: i32 = 0; while x < 10 { x += 1; } }",
        "fn f() {\n    var x: i32 = 0;\n    while x < 10 {\n        x += 1;\n    }\n}\n",
    );
}

test "printer: loop formatting" {
    try expectPrinted(
        "fn f() { loop { break; } }",
        "fn f() {\n    loop {\n        break;\n    }\n}\n",
    );
}

test "printer: switch formatting" {
    try expectPrinted(
        "fn f() { switch x { case 1: { } default: { } } }",
        "fn f() {\n    switch x {\n        case 1: {\n        }\n        default: {\n        }\n    }\n}\n",
    );
}

test "printer: switch with multiple cases" {
    try expectPrinted(
        "fn f() { switch x { case 1: { return; } case 2, 3: { return; } default: { return; } } }",
        "fn f() {\n    switch x {\n        case 1: {\n            return;\n        }\n        case 2, 3: {\n            return;\n        }\n        default: {\n            return;\n        }\n    }\n}\n",
    );
}

test "printer: switch with var and multiple cases" {
    try expectPrinted(
        "fn f() { var x: i32; switch x { case 1: { break; } case 2, 3: { break; } default: { break; } } }",
        "fn f() {\n    var x: i32;\n    switch x {\n        case 1: {\n            break;\n        }\n        case 2, 3: {\n            break;\n        }\n        default: {\n            break;\n        }\n    }\n}\n",
    );
}

test "printer: switch minified" {
    try expectPrintedMinify(
        "fn f() { switch x { case 1: { return; } default: { return; } } }",
        "fn f(){switch x{case 1:{return;}default:{return;}}}",
    );
}

// -------------------------------------------------------------------------
// If-else chains
// -------------------------------------------------------------------------

test "printer: if-else-if chain" {
    try expectPrinted(
        "fn f() { if a { return; } else if b { return; } else { return; } }",
        "fn f() {\n    if a {\n        return;\n    } else if b {\n        return;\n    } else {\n        return;\n    }\n}\n",
    );
}

test "printer: if-else-if minified" {
    try expectPrintedMinify(
        "fn f() { if a { return; } else if b { return; } }",
        "fn f(){if a{return;} else if b{return;}}",
    );
}

test "printer: if-else with compound block" {
    try expectPrinted(
        "fn f() { if a { return; } else { break; } }",
        "fn f() {\n    if a {\n        return;\n    } else {\n        break;\n    }\n}\n",
    );
}

test "printer: deep if-else chain" {
    try expectPrinted(
        "fn f() { if a { return; } else if b { return; } else if c { return; } else { return; } }",
        "fn f() {\n    if a {\n        return;\n    } else if b {\n        return;\n    } else if c {\n        return;\n    } else {\n        return;\n    }\n}\n",
    );
}

// -------------------------------------------------------------------------
// Type formatting
// -------------------------------------------------------------------------

test "printer: vector types" {
    try expectPrinted("var x: vec2<f32>;", "var x: vec2<f32>;\n");
    try expectPrinted("var x: vec3<f32>;", "var x: vec3<f32>;\n");
    try expectPrinted("var x: vec4<f32>;", "var x: vec4<f32>;\n");
    try expectPrinted("var x: vec2f;", "var x: vec2f;\n");
    try expectPrinted("var x: vec3f;", "var x: vec3f;\n");
    try expectPrinted("var x: vec4f;", "var x: vec4f;\n");
}

test "printer: vec shorthand types in params" {
    try expectPrinted("fn f(v: vec2f) {}", "fn f(v: vec2f) {\n}\n");
    try expectPrinted("fn f(v: vec3f) {}", "fn f(v: vec3f) {\n}\n");
    try expectPrinted("fn f(v: vec4f) {}", "fn f(v: vec4f) {\n}\n");
    try expectPrinted("fn f(v: vec2i) {}", "fn f(v: vec2i) {\n}\n");
    try expectPrinted("fn f(v: vec2u) {}", "fn f(v: vec2u) {\n}\n");
}

test "printer: vec generic types in params" {
    try expectPrinted("fn f(v: vec4<f32>) {}", "fn f(v: vec4<f32>) {\n}\n");
    try expectPrinted("fn f(v: vec3<i32>) {}", "fn f(v: vec3<i32>) {\n}\n");
    try expectPrinted("fn f(v: vec2<u32>) {}", "fn f(v: vec2<u32>) {\n}\n");
}

test "printer: matrix type shorthand" {
    try expectPrinted("var x: mat4x4f;", "var x: mat4x4f;\n");
    try expectPrinted("fn f(m: mat2x2f) {}", "fn f(m: mat2x2f) {\n}\n");
    try expectPrinted("fn f(m: mat3x3f) {}", "fn f(m: mat3x3f) {\n}\n");
    try expectPrinted("fn f(m: mat4x4f) {}", "fn f(m: mat4x4f) {\n}\n");
}

test "printer: matrix type generic" {
    try expectPrinted("fn f(m: mat2x2<f32>) {}", "fn f(m: mat2x2<f32>) {\n}\n");
    try expectPrinted("fn f(m: mat3x4<f16>) {}", "fn f(m: mat3x4<f16>) {\n}\n");
}

test "printer: array types" {
    try expectPrinted("var x: array<f32>;", "var x: array<f32>;\n");
    try expectPrinted("var<storage> data: array<f32>;", "var<storage> data: array<f32>;\n");
}

test "printer: pointer types" {
    try expectPrinted("var x: ptr<function, f32>;", "var x: ptr<function, f32>;\n");
    try expectPrinted("var x: ptr<storage, f32, read_write>;", "var x: ptr<storage, f32, read_write>;\n");
    try expectPrinted("fn f(p: ptr<function, i32>) {}", "fn f(p: ptr<function, i32>) {\n}\n");
    try expectPrinted("fn f(p: ptr<storage, i32, read_write>) {}", "fn f(p: ptr<storage, i32, read_write>) {\n}\n");
    try expectPrinted("fn f(p: ptr<storage, f32, read>) {}", "fn f(p: ptr<storage, f32, read>) {\n}\n");
}

test "printer: atomic types" {
    try expectPrinted("var<workgroup> counter: atomic<u32>;", "var<workgroup> counter: atomic<u32>;\n");
    try expectPrinted("var<workgroup> a: atomic<u32>;", "var<workgroup> a: atomic<u32>;\n");
    try expectPrinted("var<workgroup> a: atomic<i32>;", "var<workgroup> a: atomic<i32>;\n");
}

test "printer: sampler types" {
    try expectPrinted(
        "@group(0) @binding(0) var s: sampler;",
        "@group(0) @binding(0) var s: sampler;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var s: sampler_comparison;",
        "@group(0) @binding(0) var s: sampler_comparison;\n",
    );
}

test "printer: texture sampled types" {
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_2d<f32>;",
        "@group(0) @binding(0) var t: texture_2d<f32>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_3d<f32>;",
        "@group(0) @binding(0) var t: texture_3d<f32>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_cube<f32>;",
        "@group(0) @binding(0) var t: texture_cube<f32>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_1d<f32>;",
        "@group(0) @binding(0) var t: texture_1d<f32>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_2d_array<f32>;",
        "@group(0) @binding(0) var t: texture_2d_array<f32>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_cube_array<f32>;",
        "@group(0) @binding(0) var t: texture_cube_array<f32>;\n",
    );
}

test "printer: texture multisampled types" {
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_multisampled_2d<f32>;",
        "@group(0) @binding(0) var t: texture_multisampled_2d<f32>;\n",
    );
}

test "printer: texture storage types" {
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_storage_2d<rgba8unorm, write>;",
        "@group(0) @binding(0) var t: texture_storage_2d<rgba8unorm, write>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_storage_2d<rgba8unorm, read_write>;",
        "@group(0) @binding(0) var t: texture_storage_2d<rgba8unorm, read_write>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_storage_3d<rgba8unorm, write>;",
        "@group(0) @binding(0) var t: texture_storage_3d<rgba8unorm, write>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_storage_1d<rgba8unorm, write>;",
        "@group(0) @binding(0) var t: texture_storage_1d<rgba8unorm, write>;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_storage_2d_array<rgba8unorm, write>;",
        "@group(0) @binding(0) var t: texture_storage_2d_array<rgba8unorm, write>;\n",
    );
}

test "printer: texture depth types" {
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_depth_2d;",
        "@group(0) @binding(0) var t: texture_depth_2d;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_depth_cube;",
        "@group(0) @binding(0) var t: texture_depth_cube;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_depth_2d_array;",
        "@group(0) @binding(0) var t: texture_depth_2d_array;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_depth_cube_array;",
        "@group(0) @binding(0) var t: texture_depth_cube_array;\n",
    );
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_depth_multisampled_2d;",
        "@group(0) @binding(0) var t: texture_depth_multisampled_2d;\n",
    );
}

test "printer: texture external" {
    try expectPrinted(
        "@group(0) @binding(0) var t: texture_external;",
        "@group(0) @binding(0) var t: texture_external;\n",
    );
}

// -------------------------------------------------------------------------
// Attribute formatting
// -------------------------------------------------------------------------

test "printer: function attributes" {
    try expectPrinted("@vertex fn main() {}", "@vertex fn main() {\n}\n");
    try expectPrinted("@fragment fn main() {}", "@fragment fn main() {\n}\n");
    try expectPrinted(
        "@compute @workgroup_size(64) fn main() {}",
        "@compute @workgroup_size(64) fn main() {\n}\n",
    );
}

test "printer: binding attributes" {
    try expectPrinted(
        "@group(0) @binding(0) var<uniform> u: U;",
        "@group(0) @binding(0) var<uniform> u: U;\n",
    );
    try expectPrinted(
        "@group(0) @binding(1) var<uniform> u: U;",
        "@group(0) @binding(1) var<uniform> u: U;\n",
    );
}

test "printer: builtin attribute on struct member" {
    try expectPrinted(
        "struct V { @builtin(position) p: vec4f, }",
        "struct V {\n    @builtin(position) p: vec4f\n}\n",
    );
}

test "printer: location attribute on struct member" {
    try expectPrinted(
        "struct V { @location(0) uv: vec2f, }",
        "struct V {\n    @location(0) uv: vec2f\n}\n",
    );
}

test "printer: workgroup_size with multiple args" {
    try expectPrinted(
        "@workgroup_size(8, 8, 1) @compute fn main() {}",
        "@workgroup_size(8, 8, 1) @compute fn main() {\n}\n",
    );
}

test "printer: function with return attribute" {
    try expectPrinted(
        "@vertex fn main() -> @builtin(position) vec4<f32> { return vec4<f32>(0.0); }",
        "@vertex fn main() -> @builtin(position) vec4<f32> {\n    return vec4<f32>(0.0);\n}\n",
    );
}

test "printer: function with parameter attribute" {
    try expectPrinted(
        "@fragment fn main(@location(0) color: vec4<f32>) -> @location(0) vec4<f32> { return color; }",
        "@fragment fn main(@location(0) color: vec4<f32>) -> @location(0) vec4<f32> {\n    return color;\n}\n",
    );
}

// -------------------------------------------------------------------------
// Directive formatting
// -------------------------------------------------------------------------

test "printer: enable directive" {
    try expectPrinted("enable f16;", "enable f16;\n");
    try expectPrinted("enable f16, clip_distances;", "enable f16, clip_distances;\n");
}

test "printer: requires directive" {
    try expectPrinted("requires foo;", "requires foo;\n");
    try expectPrinted("requires my_feature;", "requires my_feature;\n");
    try expectPrinted("requires feature1, feature2;", "requires feature1, feature2;\n");
}

test "printer: diagnostic directive" {
    try expectPrinted("diagnostic(off, bar);", "diagnostic(off, bar);\n");
    try expectPrinted("diagnostic(warning, my_category);", "diagnostic(warning, my_category);\n");
}

test "printer: @diagnostic function attribute round-trips" {
    try expectPrinted(
        "@diagnostic(off, derivative_uniformity) fn f() {}",
        "@diagnostic(off, derivative_uniformity) fn f() {\n}\n",
    );
}

test "printer: directives followed by declarations" {
    // The Zig printer emits an extra newline between directives and declarations.
    try expectPrinted("enable f16; const x = 1;", "enable f16;\n\nconst x = 1;\n");
}

// -------------------------------------------------------------------------
// Complex expressions
// -------------------------------------------------------------------------

test "printer: complex expressions" {
    try expectPrinted("const x = a + b * c;", "const x = a + b * c;\n");
    try expectPrinted("const x = (a + b) * c;", "const x = (a + b) * c;\n");
    try expectPrinted("const x = a.b.c;", "const x = a.b.c;\n");
    try expectPrinted("const x = a[0].b;", "const x = a[0].b;\n");
    try expectPrinted("const x = foo(a, b).c;", "const x = foo(a, b).c;\n");
}

test "printer: call expressions" {
    try expectPrinted("const x = foo();", "const x = foo();\n");
    try expectPrinted("const x = foo(1);", "const x = foo(1);\n");
    try expectPrinted("const x = foo(1, 2, 3);", "const x = foo(1, 2, 3);\n");
    try expectPrinted("const x = vec3f(1.0, 2.0, 3.0);", "const x = vec3f(1.0, 2.0, 3.0);\n");
}

test "printer: vec constructor with template type" {
    try expectPrinted("const x = vec3<f32>(1.0, 2.0, 3.0);", "const x = vec3<f32>(1.0, 2.0, 3.0);\n");
    try expectPrinted("const x = vec2<i32>(1, 2);", "const x = vec2<i32>(1, 2);\n");
}

test "printer: array constructor" {
    try expectPrinted("const x = array<i32, 3>(1, 2, 3);", "const x = array<i32, 3>(1, 2, 3);\n");
}

// -------------------------------------------------------------------------
// Roundtrip
// -------------------------------------------------------------------------

test "printer: roundtrip" {
    const inputs: []const [:0]const u8 = &.{
        "const x = 1;",
        "var x: i32;",
        "fn foo() {}",
        "fn foo() -> i32 { return 1; }",
        "struct Foo { x: i32, }",
        "@vertex fn main() {}",
    };

    for (inputs) |input| {
        // First pass
        var tokens1 = try Lexer.tokenize(std.testing.allocator, input);
        defer tokens1.deinit(std.testing.allocator);
        var arena1 = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena1.deinit();
        const alloc1 = arena1.allocator();
        var parser1 = try Parser.init(alloc1, input, tokens1);
        const module1 = try parser1.parse();
        var printer1 = Printer.init(alloc1, .{}, module1.symbols.items);
        defer printer1.deinit();
        const output1 = try printer1.print(module1);
        const owned1 = try std.testing.allocator.dupe(u8, output1);
        defer std.testing.allocator.free(owned1);

        // Second pass using output of first
        const sentinel1 = try std.testing.allocator.dupeSentinel(u8, owned1, 0);
        defer std.testing.allocator.free(sentinel1);
        var tokens2 = try Lexer.tokenize(std.testing.allocator, sentinel1);
        defer tokens2.deinit(std.testing.allocator);
        var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena2.deinit();
        const alloc2 = arena2.allocator();
        var parser2 = try Parser.init(alloc2, sentinel1, tokens2);
        const module2 = try parser2.parse();
        var printer2 = Printer.init(alloc2, .{}, module2.symbols.items);
        defer printer2.deinit();
        const output2 = try printer2.print(module2);

        try std.testing.expectEqualStrings(owned1, output2);
    }
}

// -------------------------------------------------------------------------
// For loop variants
// -------------------------------------------------------------------------

test "printer: for loop basic" {
    try expectPrinted(
        "fn f() { for (var i = 0; i < 10; i++) { break; } }",
        "fn f() {\n    for (var i = 0; i < 10; i++) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop minified" {
    try expectPrintedMinify(
        "fn f() { for (var i = 0; i < 10; i++) { break; } }",
        "fn f(){for(var i=0;i<10;i++){break;}}",
    );
}

test "printer: for loop with let init" {
    try expectPrinted(
        "fn f() { for (let i = 0; i < 10; i++) { break; } }",
        "fn f() {\n    for (let i = 0; i < 10; i++) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop with assign update" {
    try expectPrinted(
        "fn f() { for (var i = 0; i < 10; i += 2) { break; } }",
        "fn f() {\n    for (var i = 0; i < 10; i += 2) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop decrement" {
    try expectPrinted(
        "fn f() { for (var i = 10; i > 0; i--) { break; } }",
        "fn f() {\n    for (var i = 10; i > 0; i--) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop with typed var init" {
    try expectPrinted(
        "fn f() { for (var i: u32 = 0; i < 10; i++) { break; } }",
        "fn f() {\n    for (var i: u32 = 0; i < 10; i++) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop with typed let init" {
    try expectPrinted(
        "fn f() { for (let i: u32 = 0; i < 10; i++) { break; } }",
        "fn f() {\n    for (let i: u32 = 0; i < 10; i++) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop with assign init" {
    try expectPrinted(
        "fn f() { var i: i32; for (i = 0; i < 10; i++) { break; } }",
        "fn f() {\n    var i: i32;\n    for (i = 0; i < 10; i++) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop with simple assign update" {
    try expectPrinted(
        "fn f() { for (var i = 0; i < 10; i = i + 2) { break; } }",
        "fn f() {\n    for (var i = 0; i < 10; i = i + 2) {\n        break;\n    }\n}\n",
    );
}

test "printer: for loop with call update" {
    // Two functions: no blank line between them in Zig printer (unlike Go).
    try expectPrinted(
        "fn update() {} fn f() { for (var i = 0; i < 10; update()) { break; } }",
        "fn update() {\n}\nfn f() {\n    for (var i = 0; i < 10; update()) {\n        break;\n    }\n}\n",
    );
}

// -------------------------------------------------------------------------
// Override, alias, const_assert
// -------------------------------------------------------------------------

test "printer: override declaration" {
    try expectPrinted("@id(1) override x: f32 = 1.0;", "@id(1) override x: f32 = 1.0;\n");
    try expectPrinted("override y: u32;", "override y: u32;\n");
    try expectPrinted("@id(0) override x: f32;", "@id(0) override x: f32;\n");
    try expectPrinted("override x = 1.0;", "override x = 1.0;\n");
    try expectPrinted("@id(0) override x: f32 = 1.0;", "@id(0) override x: f32 = 1.0;\n");
    try expectPrinted("@id(0) override scale: f32 = 1.0;", "@id(0) override scale: f32 = 1.0;\n");
}

test "printer: alias declaration" {
    try expectPrinted("alias Float = f32;", "alias Float = f32;\n");
    try expectPrinted("alias MyFloat = f32;", "alias MyFloat = f32;\n");
    try expectPrinted("alias MyVec = vec3<f32>;", "alias MyVec = vec3<f32>;\n");
}

test "printer: const_assert" {
    try expectPrinted("const_assert true;", "const_assert true;\n");
    try expectPrinted("const_assert 1 == 1;", "const_assert 1 == 1;\n");
}

// -------------------------------------------------------------------------
// Bool literals
// -------------------------------------------------------------------------

test "printer: bool literals" {
    try expectPrinted("const x = true;", "const x = true;\n");
    try expectPrinted("const x = false;", "const x = false;\n");
}

// -------------------------------------------------------------------------
// Address-of and deref
// -------------------------------------------------------------------------

test "printer: address-of and deref" {
    try expectPrinted("fn f() { let x = &y; }", "fn f() {\n    let x = &y;\n}\n");
    try expectPrinted("fn f() { let x = *y; }", "fn f() {\n    let x = *y;\n}\n");
}

// -------------------------------------------------------------------------
// Variable declarations
// -------------------------------------------------------------------------

test "printer: var declaration global" {
    try expectPrinted("var x: i32;", "var x: i32;\n");
    try expectPrinted("var<private> x: i32;", "var<private> x: i32;\n");
    try expectPrinted("var<storage, read> data: array<f32>;", "var<storage, read> data: array<f32>;\n");
}

test "printer: var declaration in function" {
    try expectPrinted("fn f() { var x: i32; }", "fn f() {\n    var x: i32;\n}\n");
    try expectPrinted("fn f() { var x: i32 = 5; }", "fn f() {\n    var x: i32 = 5;\n}\n");
    try expectPrinted("fn f() { var<private> x: i32; }", "fn f() {\n    var<private> x: i32;\n}\n");
    try expectPrinted("fn f() { var<storage, read_write> x: i32; }", "fn f() {\n    var<storage, read_write> x: i32;\n}\n");
}

test "printer: let declaration in function" {
    try expectPrinted("fn f() { let x = 1; }", "fn f() {\n    let x = 1;\n}\n");
    try expectPrinted("fn f() { let x: f32 = 1.0; }", "fn f() {\n    let x: f32 = 1.0;\n}\n");
    try expectPrinted("fn f() { let x: i32 = 5; }", "fn f() {\n    let x: i32 = 5;\n}\n");
}

test "printer: const declaration with type" {
    try expectPrinted("const x: i32 = 1;", "const x: i32 = 1;\n");
    try expectPrinted("fn f() { const x: i32 = 1; }", "fn f() {\n    const x: i32 = 1;\n}\n");
    try expectPrinted("fn f() { const x: i32 = 1; }", "fn f() {\n    const x: i32 = 1;\n}\n");
    try expectPrinted("fn f() { let x: f32 = 1.0; }", "fn f() {\n    let x: f32 = 1.0;\n}\n");
}

// -------------------------------------------------------------------------
// Statements: continue, discard, call, incr/decr, break-if
// -------------------------------------------------------------------------

test "printer: continue statement" {
    try expectPrinted(
        "fn f() { loop { continue; } }",
        "fn f() {\n    loop {\n        continue;\n    }\n}\n",
    );
}

test "printer: discard statement" {
    try expectPrinted(
        "@fragment fn f() { discard; }",
        "@fragment fn f() {\n    discard;\n}\n",
    );
}

test "printer: call statement" {
    try expectPrinted(
        "fn f() { foo(); }",
        "fn f() {\n    foo();\n}\n",
    );
    try expectPrinted(
        "fn f() { bar(1, 2, 3); }",
        "fn f() {\n    bar(1, 2, 3);\n}\n",
    );
}

test "printer: increment and decrement statements" {
    try expectPrinted("fn f() { i++; }", "fn f() {\n    i++;\n}\n");
    try expectPrinted("fn f() { i--; }", "fn f() {\n    i--;\n}\n");
    try expectPrinted(
        "fn f() { var x: i32 = 0; x++; }",
        "fn f() {\n    var x: i32 = 0;\n    x++;\n}\n",
    );
    try expectPrinted(
        "fn f() { var x: i32 = 10; x--; }",
        "fn f() {\n    var x: i32 = 10;\n    x--;\n}\n",
    );
}

test "printer: break-if statement" {
    try expectPrinted(
        "fn f() { loop { break if x; } }",
        "fn f() {\n    loop {\n        break if x;\n    }\n}\n",
    );
}

test "printer: return without value" {
    try expectPrinted("fn f() { return; }", "fn f() {\n    return;\n}\n");
}

// -------------------------------------------------------------------------
// Nested compound statement
// -------------------------------------------------------------------------

test "printer: nested compound statement" {
    try expectPrinted(
        "fn f() { { let x = 1; } }",
        "fn f() {\n    {\n        let x = 1;\n    }\n}\n",
    );
}

// -------------------------------------------------------------------------
// Struct formatting
// -------------------------------------------------------------------------

test "printer: struct multiple members" {
    try expectPrinted(
        "struct Foo { x: i32, y: f32, z: u32 }",
        "struct Foo {\n    x: i32,\n    y: f32,\n    z: u32\n}\n",
    );
}

// -------------------------------------------------------------------------
// Function formatting
// -------------------------------------------------------------------------

test "printer: function with multiple params" {
    try expectPrinted(
        "fn add(a: i32, b: i32) -> i32 { return a + b; }",
        "fn add(a: i32, b: i32) -> i32 {\n    return a + b;\n}\n",
    );
}

// -------------------------------------------------------------------------
// MinifySyntax (mangle)
// -------------------------------------------------------------------------

test "printer: minify syntax leading zero" {
    // Strip leading zero before decimal point.
    try expectPrintedMangle("const x = 0.5;", "const x = .5;\n");
    try expectPrintedMangle("const x = 0.25;", "const x = .25;\n");
    try expectPrintedMangle("const x = 0.123;", "const x = .123;\n");
}

test "printer: minify syntax trailing zero" {
    // Strip trailing zeros after decimal point.
    try expectPrintedMangle("const x = 1.0;", "const x = 1.;\n");
    try expectPrintedMangle("const x = 2.50;", "const x = 2.5;\n");
    try expectPrintedMangle("const x = 3.100;", "const x = 3.1;\n");
}

test "printer: minify syntax scientific notation" {
    // Use scientific notation when shorter.
    try expectPrintedMangle("const x = 1000000.0;", "const x = 1e6;\n");
    try expectPrintedMangle("const x = 10000.0;", "const x = 1e4;\n");
    try expectPrintedMangle("const x = 200.0;", "const x = 2e2;\n");
}

test "printer: minify syntax no change when not shorter" {
    // Don't apply when result would be same length or longer.
    try expectPrintedMangle("const x = 1.5;", "const x = 1.5;\n");
    try expectPrintedMangle("const x = 100;", "const x = 100;\n");
    try expectPrintedMangle("const x = 12.3;", "const x = 12.3;\n");
}

test "printer: minify syntax preserves hex and suffixed" {
    // Hex literals left as-is.
    try expectPrintedMangle("const x = 0xFF;", "const x = 0xFF;\n");
    // Suffixed literals preserve suffix.
    try expectPrintedMangle("const x = 0.5f;", "const x = .5f;\n");
    try expectPrintedMangle("const x = 1.0f;", "const x = 1.f;\n");
    try expectPrintedMangle("const x = 1.0h;", "const x = 1.h;\n");
}

test "printer: minify syntax preserves scientific input" {
    // Already scientific — don't double-process.
    try expectPrintedMangle("const x = 1e6;", "const x = 1e6;\n");
    try expectPrintedMangle("const x = 2.5e3;", "const x = 2.5e3;\n");
}

test "printer: minify syntax edge cases" {
    // "0.0" → "0." (can't strip both leading and trailing).
    try expectPrintedMangle("const x = 0.0;", "const x = 0.;\n");
    // Single digit — no change.
    try expectPrintedMangle("const x = 0;", "const x = 0;\n");
    try expectPrintedMangle("const x = 1;", "const x = 1;\n");
}

test "printer: bare dot float literal must not be produced" {
    // ".00" must NOT become "." (invalid WGSL); it becomes "0." instead.
    // This triggered a shader compilation failure when unary minus
    // produced `-.` from `-.00` in minified output.
    try expectPrintedMangle("const x = .00;", "const x = 0.;\n");
    try expectPrintedMangle("const x = .000;", "const x = 0.;\n");
    try expectPrintedMangle("const x = .000f;", "const x = 0.f;\n");
    // ".0" is already minimal — no change.
    try expectPrintedMangle("const x = .0;", "const x = .0;\n");
    // ".10" → ".1" is fine (non-zero fractional digit remains).
    try expectPrintedMangle("const x = .10;", "const x = .1;\n");
    // "0.00" → "0." is valid (has integer part).
    try expectPrintedMangle("const x = 0.00;", "const x = 0.;\n");
    // Negative context: unary minus + .00 in an expression.
    try expectPrintedMangle(
        "fn f() -> vec3f { return vec3f(-.00, .47, .58); }",
        "fn f() -> vec3f {\n    return vec3f(-0., .47, .58);\n}\n",
    );
}

test "printer: f32 literals shortened to round-trip digits, abstract floats untouched" {
    try expectPrintedMangle("const x = 0.2777273272234177f;", "const x = .27772734f;\n");
    try expectPrintedMangle("const x = 16777217.0f;", "const x = 16777216.f;\n");
    // AbstractFloat may be folded in f64 or become f16/integer — keep its digits.
    try expectPrintedMangle("const x = 0.2777273272234177;", "const x = .2777273272234177;\n");
    try expectPrintedMangle("const x = 0.99999999;", "const x = .99999999;\n");
    try expectPrintedMangle("const x = 0.2777273272234177h;", "const x = .2777273272234177h;\n");
}

test "printer: f32 optimization round-trips edge and random bit patterns" {
    try expectPrintedMangle("const x = -0.0f;", "const x = -0.f;\n");
    try expectPrintedMangle("const x = 1.00048828125f;", "const x = 1.0004883f;\n");
    try expectPrintedMangle(
        "const x = 340282350000000000000000000000000000000.0f;",
        "const x = 34028235e31f;\n",
    );

    const edge_bits = [_]u32{
        0x0000_0000,
        0x0000_0001,
        0x0000_0002,
        0x007f_ffff,
        0x0080_0000,
        0x0080_0001,
        0x3f7f_ffff,
        0x3f80_0000,
        0x3f80_0001,
        0x3f80_8000,
        0x4b80_0000,
        0x4b80_0001,
        0x4cbe_b220,
        0x7f7f_ffff,
    };
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    for (0..4096) |i| {
        const bits = if (i < edge_bits.len) edge_bits[i] else prng.random().int(u32) & 0x7fff_ffff;
        if (bits >= 0x7f80_0000) continue;
        const value: f32 = @bitCast(bits);

        var decimal_buf: [128]u8 = undefined;
        const decimal = try std.fmt.bufPrint(&decimal_buf, "{d}", .{value});
        var literal_buf: [128]u8 = undefined;
        const literal = if (std.mem.indexOfScalar(u8, decimal, '.') != null)
            try std.fmt.bufPrint(&literal_buf, "{s}f", .{decimal})
        else
            try std.fmt.bufPrint(&literal_buf, "{s}.0f", .{decimal});

        var optimized_buf: [64]u8 = undefined;
        const optimized = optimizeNumericLiteral(literal, &optimized_buf, false);
        try std.testing.expect(optimized.len <= literal.len);
        const parsed = try std.fmt.parseFloat(f32, optimized[0 .. optimized.len - 1]);
        try std.testing.expectEqual(bits, @as(u32, @bitCast(parsed)));

        var second_buf: [64]u8 = undefined;
        const second = optimizeNumericLiteral(optimized, &second_buf, false);
        try std.testing.expectEqualStrings(optimized, second);

        if (value >= 0.000001 and value <= 1000000) {
            var long_buf: [128]u8 = undefined;
            const long_literal = try std.fmt.bufPrint(&long_buf, "{d:.20}f", .{value});
            var shortened_buf: [64]u8 = undefined;
            const shortened = optimizeNumericLiteral(long_literal, &shortened_buf, false);
            try std.testing.expect(shortened.len < long_literal.len);
            const reparsed = try std.fmt.parseFloat(f32, shortened[0 .. shortened.len - 1]);
            try std.testing.expectEqual(bits, @as(u32, @bitCast(reparsed)));
        }
    }
}

// -------------------------------------------------------------------------
// Builtin identifier (no Ref)
// -------------------------------------------------------------------------

test "printer: builtin identifier" {
    try expectPrinted("fn f() { let x = abs(-1); }", "fn f() {\n    let x = abs(-1);\n}\n");
}

// -------------------------------------------------------------------------
// Multiple declarations — Zig printer does NOT insert blank lines between
// top-level declarations (unlike Go's printer).
// -------------------------------------------------------------------------

test "printer: multiple declarations no blank line" {
    try expectPrinted(
        "const a = 1; const b = 2; const c = 3;",
        "const a = 1;\nconst b = 2;\nconst c = 3;\n",
    );
}

test "printer: two functions no blank line" {
    // Zig printer: no blank line between top-level declarations.
    try expectPrinted(
        "fn helper() {} fn f() { helper(); }",
        "fn helper() {\n}\nfn f() {\n    helper();\n}\n",
    );
}
