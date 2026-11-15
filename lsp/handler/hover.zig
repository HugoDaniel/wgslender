//! Hover: build the markdown content shown when the cursor lingers
//! over a symbol, type, or expression.
//!
//! Both transports serve what `computeHover` returns as
//! `MarkupContent{kind: "markdown"}` (`lsp/wire/navigation.zig`,
//! `lsp/lspkit/navigation.zig`), so everything here goes through `fenced`.
//! See its doc comment for why WGSL cannot be handed to a markdown renderer
//! as prose.

const std = @import("std");
const wgslender = @import("wgslender");

const Handler = @import("../Handler.zig");
const PngineContext = @import("pngine_context.zig");
const NodeAtOffset = @import("node_at_offset.zig");
const Position = Handler.Position;
const Range = Handler.Range;
const Ast = wgslender.Ast;
const Builtins = wgslender.Builtins;
const DocComment = wgslender.DocComment;

pub const HoverResult = struct {
    contents: []const u8,
    /// The token range in the request's own document. `null` when the
    /// request doc is unknown (a part-addressed request) or when the AST
    /// range cannot be represented by one author range. An assembled range
    /// is never reported as an author range.
    range: ?Range = null,
};

pub const DocumentHighlight = struct {
    range: Range,
    kind: HighlightKind,
};

pub const HighlightKind = enum(u8) {
    text = 1,
    read = 2,
    write = 3,
};

/// Render WGSL `code` as a fenced block, optionally followed by `prose`.
///
/// Hover is markdown, and WGSL is not. Two things break outside a fence:
///
///   - `vec4<f32>` is parsed as an HTML tag, so the type parameter reaches
///     the client as an element and renders as nothing. `sin`'s constraint
///     showed as "T is f32, f16, vecN, or vecN" — present in the DOM,
///     invisible on screen.
///   - single newlines fold into a paragraph, which flattened the
///     struct-layout table into one line.
///
/// The `wgsl` info string also buys syntax highlighting from clients that do
/// it. `prose` is rendered as markdown, so its `&` and `<` are escaped: the
/// `step` builtin's description reads "Returns 0.0 if x < edge, otherwise
/// 1.0." and survives today only because that `<` happens to be followed by a
/// space. Escaping here means no future description has to be audited for it.
fn fenced(gpa: std.mem.Allocator, code: []const u8, prose: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "```wgsl\n");
    try out.appendSlice(gpa, code);
    try out.appendSlice(gpa, "\n```");
    if (prose.len > 0) {
        try out.appendSlice(gpa, "\n\n");
        for (prose) |c| switch (c) {
            '&' => try out.appendSlice(gpa, "&amp;"),
            '<' => try out.appendSlice(gpa, "&lt;"),
            else => try out.append(gpa, c),
        };
    }
    return out.toOwnedSlice(gpa);
}

/// Hover a position in `uri`. Every containing root is consulted; a text
/// that is identical across roots is returned once, and differing texts are
/// emitted as root-labelled sections rather than taking the first root.
pub fn computeHover(handler: *Handler, uri: []const u8, position: Position) !?HoverResult {
    const contexts = try Handler.contextsAt(handler, uri, position);
    defer Handler.freeContexts(handler, contexts);
    return hoverForContexts(handler, contexts);
}

/// Hover a position in a part-addressed document (an inline `:code` part).
/// There is no request URI, so a result can carry text but no range: a range
/// without a document to place it in would be a fabricated location.
pub fn computeHoverForPart(
    handler: *Handler,
    part: PngineContext.OriginKey,
    position: Position,
) !?HoverResult {
    const contexts = try Handler.contextsForPart(handler, part, position);
    defer Handler.freeContexts(handler, contexts);
    return hoverForContexts(handler, contexts);
}

const HoverVariant = struct {
    contents: []const u8,
    label: ?[]const u8,
};

fn hoverForContexts(handler: *Handler, contexts: []Handler.RequestContext) !?HoverResult {
    if (contexts.len == 0) return null;

    var variants: std.ArrayList(HoverVariant) = .empty;
    defer variants.deinit(handler.gpa);
    defer for (variants.items) |variant| handler.gpa.free(variant.contents);

    var successful: usize = 0;
    var range_seen = false;
    var ranges_agree = true;
    var common_range: ?Range = null;

    for (contexts) |*context| {
        var author = PngineContext.authorText(handler, context) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer author.deinit(handler.gpa);

        const analysis = PngineContext.analysisFor(handler, context) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        const module = analysis.module orelse continue;
        // All AST offsets are expressed in the assembled unit for a composed
        // context, and in the open document for a standalone one. The doc
        // extractor must read that same byte space.
        const module_text: []const u8 = PngineContext.assembledText(context) orelse author.text;

        const found = (try nodeHover(handler, analysis, module, module_text, NodeAtOffset.find(module, context.assembled_offset))) orelse
            continue;
        errdefer handler.gpa.free(found.contents);
        successful += 1;

        const range = hoverRange(context, author.text, found.loc, found.len);
        if (range) |value| {
            if (!range_seen) {
                common_range = value;
                range_seen = true;
            } else if (!std.meta.eql(common_range.?, value)) {
                ranges_agree = false;
            }
        } else {
            ranges_agree = false;
        }

        var duplicate = false;
        for (variants.items) |variant| {
            if (std.mem.eql(u8, variant.contents, found.contents)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            handler.gpa.free(found.contents);
            continue;
        }
        try variants.append(handler.gpa, .{
            .contents = found.contents,
            .label = PngineContext.contextLabel(context),
        });
    }

    if (variants.items.len == 0) return null;
    const final_range: ?Range = if (ranges_agree and range_seen) common_range else null;

    // All roots produced the same answer (or there is only one answer):
    // one unlabelled entry, exactly as the single-document shape.
    if (variants.items.len == 1 and successful == contexts.len) {
        const contents = variants.items[0].contents;
        variants.items[0].contents = "";
        return .{ .contents = contents, .range = final_range };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(handler.gpa);
    for (variants.items, 0..) |variant, index| {
        if (index > 0) try out.appendSlice(handler.gpa, "\n\n");
        try out.appendSlice(handler.gpa, "### ");
        try out.appendSlice(handler.gpa, variant.label orelse "");
        try out.appendSlice(handler.gpa, "\n\n");
        try out.appendSlice(handler.gpa, variant.contents);
    }
    return .{ .contents = try out.toOwnedSlice(handler.gpa), .range = final_range };
}

const NodeHover = struct {
    contents: []const u8,
    loc: u32,
    len: u32,
};

/// Build the markdown payload for one AST node. `loc`/`len` are in the
/// module's own (assembled or author) coordinate space; the caller maps them
/// back to the request document. `module_text` is the text those offsets are
/// expressed in — assembled for a composed context, the author's document
/// otherwise.
fn nodeHover(
    handler: *Handler,
    analysis: *const wgslender.Validator.AnalysisResult,
    module: *const Ast.Module,
    module_text: []const u8,
    node: NodeAtOffset.NodeAtPosition,
) !?NodeHover {
    const doc_text = try attachedDocForNode(handler.gpa, module, module_text, node);
    defer if (doc_text) |text| handler.gpa.free(text);
    const prose_buf: ?[]u8 = if (doc_text) |text| try hoverDocProse(handler.gpa, text) else null;
    defer if (prose_buf) |text| handler.gpa.free(text);
    const prose: []const u8 = prose_buf orelse "";

    var buf: [1024]u8 = undefined;
    switch (node) {
        .ident => |id| {
            if (!id.ref.isValid()) {
                // Check if this is a builtin function name
                if (Builtins.lookup(id.name)) |builtin| {
                    return .{
                        .contents = try formatBuiltinHover(handler, &buf, id.name, builtin),
                        .loc = id.loc,
                        .len = @intCast(id.name.len),
                    };
                }
                return null;
            }
            const sym = module.symbols.items[id.ref.index()];
            const kind_str = @tagName(sym.kind);
            const contents: []const u8 = blk: {
                if (analysis.symbol_types.get(id.ref.index())) |t| {
                    // For functions, show full signature
                    if (t == .function) {
                        if (formatFunctionSignature(&buf, module, id.ref, t.function)) |sig| {
                            break :blk try fenced(handler.gpa, sig, prose);
                        }
                    }
                    const type_str = t.string();
                    // For consts, show value if known
                    if (sym.kind == .@"const") {
                        if (analysis.const_values.get(id.ref.index())) |val| {
                            const len = (std.fmt.bufPrint(&buf, "({s}) {s}: {s} = {d}", .{ kind_str, id.name, type_str, val }) catch return null).len;
                            break :blk try fenced(handler.gpa, buf[0..len], prose);
                        }
                    }
                    const len = (std.fmt.bufPrint(&buf, "({s}) {s}: {s}", .{ kind_str, id.name, type_str }) catch return null).len;
                    break :blk try fenced(handler.gpa, buf[0..len], prose);
                }
                const len = (std.fmt.bufPrint(&buf, "({s}) {s}: unknown", .{ kind_str, id.name }) catch return null).len;
                break :blk try fenced(handler.gpa, buf[0..len], prose);
            };
            return .{
                .contents = contents,
                .loc = id.loc,
                .len = @intCast(id.name.len),
            };
        },
        .decl_name => |dn| {
            if (!dn.sym_idx.isValid()) return null;
            const sym = module.symbols.items[dn.sym_idx.index()];
            const kind_str = @tagName(sym.kind);
            const contents: []const u8 = blk: {
                if (analysis.symbol_types.get(dn.sym_idx.index())) |t| {
                    // For functions, show full signature
                    if (t == .function) {
                        if (formatFunctionSignature(&buf, module, dn.sym_idx, t.function)) |sig| {
                            break :blk try fenced(handler.gpa, sig, prose);
                        }
                    }
                    const type_str = t.string();
                    // For consts, show value if known
                    if (sym.kind == .@"const") {
                        if (analysis.const_values.get(dn.sym_idx.index())) |val| {
                            const len = (std.fmt.bufPrint(&buf, "({s}) {s}: {s} = {d}", .{ kind_str, sym.original_name, type_str, val }) catch return null).len;
                            break :blk try fenced(handler.gpa, buf[0..len], prose);
                        }
                    }
                    const len = (std.fmt.bufPrint(&buf, "({s}) {s}: {s}", .{ kind_str, sym.original_name, type_str }) catch return null).len;
                    break :blk try fenced(handler.gpa, buf[0..len], prose);
                }
                const len = (std.fmt.bufPrint(&buf, "({s}) {s}", .{ kind_str, sym.original_name }) catch return null).len;
                break :blk try fenced(handler.gpa, buf[0..len], prose);
            };
            return .{
                .contents = contents,
                .loc = dn.loc,
                .len = @intCast(sym.original_name.len),
            };
        },
        .type_ref => |tr| {
            if (analysis.struct_types.get(tr.name)) |st| {
                const layout = try formatStructLayout(handler.gpa, tr.name, st);
                defer handler.gpa.free(layout);
                return .{
                    .contents = try fenced(handler.gpa, layout, prose),
                    .loc = tr.loc,
                    .len = @intCast(tr.name.len),
                };
            }
            return null;
        },
        .member_access => |ma| {
            // Try to resolve the base expression's type and show field type
            const contents: []const u8 = blk: {
                const base_sym_idx = resolveExprSymbol(ma.base) orelse break :blk try fenced(handler.gpa, ma.member, prose);
                if (!base_sym_idx.isValid()) break :blk try fenced(handler.gpa, ma.member, prose);
                const base_type = analysis.symbol_types.get(base_sym_idx.index()) orelse break :blk try fenced(handler.gpa, ma.member, prose);
                // Dereference pointers/references to get the underlying type
                const resolved: wgslender.Types.Type = switch (base_type) {
                    .reference => |r| r.element,
                    .pointer => |p| p.element,
                    else => base_type,
                };
                switch (resolved) {
                    .@"struct" => |st| {
                        if (st.getField(ma.member)) |field| {
                            const len = (std.fmt.bufPrint(&buf, "(field) {s}: {s}", .{ ma.member, field.typ.string() }) catch break :blk try fenced(handler.gpa, ma.member, prose)).len;
                            break :blk try fenced(handler.gpa, buf[0..len], prose);
                        }
                    },
                    .vector => |v| {
                        if (ma.member.len == 1) {
                            const len = (std.fmt.bufPrint(&buf, "(swizzle) {s}: {s}", .{ ma.member, v.element.string() }) catch break :blk try fenced(handler.gpa, ma.member, prose)).len;
                            break :blk try fenced(handler.gpa, buf[0..len], prose);
                        }
                    },
                    else => {},
                }
                break :blk try fenced(handler.gpa, ma.member, prose);
            };
            return .{
                .contents = contents,
                .loc = ma.loc,
                .len = @intCast(ma.member.len),
            };
        },
        .binary_expr => |be| {
            // The expression's type (keyed on the operator's loc) and its
            // const-evaluated value, whichever of the two are known. Both are
            // WGSL, so both go in the fence — the type was `**bold**` before,
            // which lost `vec2<f32>` to the markdown renderer like the rest.
            const type_str: []const u8 = if (analysis.expr_types.get(be.loc)) |info| info.typ.string() else "";
            const value = Handler.resolveConstExpr(be.expr, &analysis.const_values);
            if (type_str.len == 0 and value == null) return null;

            var pos: usize = 0;
            if (type_str.len > 0) {
                const t = std.fmt.bufPrint(&buf, "{s}", .{type_str}) catch return null;
                pos = t.len;
            }
            if (value) |val| {
                const sep: []const u8 = if (pos > 0) "\n" else "";
                const v = std.fmt.bufPrint(buf[pos..], "{s}= {d}", .{ sep, val }) catch return null;
                pos += v.len;
            }
            return .{
                .contents = try fenced(handler.gpa, buf[0..pos], prose),
                .loc = be.loc,
                .len = be.op_len,
            };
        },
        .none => return null,
    }
}

/// The declaration a symbol names, if it is a module declaration. Locals and
/// parameters are deliberately not in `module.declarations`, so they never
/// resolve here.
fn declForSymbol(module: *const Ast.Module, sym: Ast.SymbolIndex) ?Ast.Decl {
    if (!sym.isValid()) return null;
    for (module.declarations.items) |decl| {
        if (decl.nameRef() == sym) return decl;
    }
    return null;
}

/// The struct member a symbol names, if it is one. Members are resolved by
/// symbol identity, never by the hovered token's spelling.
fn structMemberForSymbol(module: *const Ast.Module, sym: Ast.SymbolIndex) ?*const Ast.StructMember {
    if (!sym.isValid()) return null;
    for (module.declarations.items) |decl| {
        switch (decl) {
            .@"struct" => |s| {
                for (s.members.items) |*member| {
                    if (member.name == sym) return member;
                }
            },
            else => {},
        }
    }
    return null;
}

fn memberDocStart(module: *const Ast.Module, member: *const Ast.StructMember) u32 {
    if (member.attributes.items.len > 0) return member.attributes.items[0].loc;
    return module.symbols.items[member.name.index()].loc;
}

/// Start offset of the documentation anchor for a hovered node. Declarations
/// use their full syntactic span (which starts at the first `@` attribute);
/// struct members use their first attribute or their name.
fn docStartForNode(module: *const Ast.Module, node: NodeAtOffset.NodeAtPosition) ?u32 {
    switch (node) {
        .decl_name => |dn| return symbolDocStart(module, dn.sym_idx),
        .ident => |id| return symbolDocStart(module, id.ref),
        .type_ref => |tr| {
            const decl = declForSymbol(module, tr.ref) orelse return null;
            const start = decl.declSpan().start;
            return switch (decl) {
                .@"struct" => start,
                else => null,
            };
        },
        .member_access => |ma| {
            const member = structMemberForSymbol(module, ma.ref) orelse return null;
            return memberDocStart(module, member);
        },
        .binary_expr, .none => return null,
    }
}

fn symbolDocStart(module: *const Ast.Module, sym: Ast.SymbolIndex) ?u32 {
    if (declForSymbol(module, sym)) |decl| return decl.declSpan().start;
    if (structMemberForSymbol(module, sym)) |member| return memberDocStart(module, member);
    return null;
}

fn attachedDocForNode(
    gpa: std.mem.Allocator,
    module: *const Ast.Module,
    module_text: []const u8,
    node: NodeAtOffset.NodeAtPosition,
) !?[]u8 {
    const start = docStartForNode(module, node) orelse return null;
    return DocComment.attached(gpa, module_text, start);
}

/// Format extracted documentation as hover prose: normalise line endings,
/// turn a single newline between text lines into a markdown hard break, keep
/// blank lines as paragraph separators, and escape every backtick in a run of
/// three or more so a comment can never open a fence.
fn hoverDocProse(gpa: std.mem.Allocator, doc: []const u8) ![]u8 {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(gpa);
    var index: usize = 0;
    while (index < doc.len) : (index += 1) {
        if (doc[index] == '\r') {
            if (index + 1 < doc.len and doc[index + 1] == '\n') index += 1;
            try normalized.append(gpa, '\n');
        } else {
            try normalized.append(gpa, doc[index]);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < normalized.items.len) {
        if (normalized.items[i] == '`') {
            var end = i;
            while (end < normalized.items.len and normalized.items[end] == '`') end += 1;
            const run = end - i;
            if (run >= 3) {
                for (0..run) |_| try out.appendSlice(gpa, "\\`");
            } else {
                try out.appendSlice(gpa, normalized.items[i..end]);
            }
            i = end;
        } else if (normalized.items[i] == '\n') {
            var end = i;
            while (end < normalized.items.len and normalized.items[end] == '\n') end += 1;
            const run = end - i;
            if (run == 1 and i > 0 and end < normalized.items.len) {
                try out.appendSlice(gpa, "  \n");
            } else {
                try out.appendSlice(gpa, normalized.items[i..end]);
            }
            i = end;
        } else {
            try out.append(gpa, normalized.items[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(gpa);
}

/// Map one node's module-local range back to the request's document. A
/// part-addressed request has no document, and an unmappable range is
/// dropped instead of being reported in assembled coordinates.
fn hoverRange(context: *const Handler.RequestContext, author_source: []const u8, loc: u32, len: u32) ?Range {
    if (context.request_uri == null) return null;
    const mapped = PngineContext.toAuthorRange(context, loc, loc + len) orelse return null;
    return Handler.offsetRangeToLspRange(author_source, mapped.start, mapped.end);
}

/// Resolve an expression to its underlying SymbolIndex (walks through parens and member bases).
fn resolveExprSymbol(expr: Ast.Expr) ?Ast.SymbolIndex {
    return switch (expr) {
        .ident => |e| e.ref,
        .paren => |e| resolveExprSymbol(e.expr),
        .index => |e| resolveExprSymbol(e.base),
        else => null,
    };
}

/// Format a function signature with parameter names and resolved types.
///
/// Shared with `signature_help.zig`, which needs the same
/// validator-resolved rendering (raw `Ast.Type` can't spell out
/// pointers, textures, samplers or arrays). Returns only the label —
/// callers wanting per-parameter names collect those themselves.
pub fn formatFunctionSignature(buf: *[1024]u8, module: *const Ast.Module, sym_idx: Ast.SymbolIndex, fn_type: *const wgslender.Types.Function) ?[]const u8 {
    // Find the FunctionDecl matching this symbol
    const func_decl = for (module.declarations.items) |decl| {
        switch (decl) {
            .function => |f| {
                if (f.name == sym_idx) break f;
            },
            else => {},
        }
    } else return null;

    const sym = module.symbols.items[sym_idx.index()];
    var pos: usize = 0;
    const header = std.fmt.bufPrint(buf, "fn {s}(", .{sym.original_name}) catch return null;
    pos = header.len;

    for (func_decl.parameters.items, 0..) |param, pi| {
        if (pi > 0) {
            const sep = std.fmt.bufPrint(buf[pos..], ", ", .{}) catch return null;
            pos += sep.len;
        }
        // A parameter whose symbol failed to bind has an invalid index —
        // guard before indexing rather than reading out of bounds.
        const p_name = if (param.name.isValid()) module.symbols.items[param.name.index()].original_name else "_";
        const p_type_str = if (pi < fn_type.parameters.len) fn_type.parameters[pi].string() else "?";
        const p = std.fmt.bufPrint(buf[pos..], "{s}: {s}", .{ p_name, p_type_str }) catch return null;
        pos += p.len;
    }

    if (fn_type.return_type) |rt| {
        const ret = std.fmt.bufPrint(buf[pos..], ") -> {s}", .{rt.string()}) catch return null;
        pos += ret.len;
    } else {
        const tail = std.fmt.bufPrint(buf[pos..], ")", .{}) catch return null;
        pos += tail.len;
    }
    return buf[0..pos];
}

/// Format a hover tooltip for a builtin function, with spec documentation.
///
/// The spec signature and its type constraint are WGSL and go in the fence —
/// `sin`'s constraint is "T is f32, f16, vecN<f32>, or vecN<f16>", every
/// bracket of which a markdown renderer eats. The description and the
/// category/stage line are prose and stay outside it; the invariant that they
/// contain nothing needing a fence is pinned in `tests/hover_test.zig`.
fn formatBuiltinHover(handler: *Handler, buf: *[1024]u8, name: []const u8, builtin: Builtins.Builtin) ![]const u8 {
    var pos: usize = 0;
    var description: []const u8 = "";

    // Signature from doc table, or fallback to name
    if (Builtins.doc(name)) |d| {
        const sig = std.fmt.bufPrint(buf, "{s}", .{d.signature}) catch return try fenced(handler.gpa, name, "");
        pos = sig.len;

        // Type constraint
        if (d.type_constraint.len > 0) {
            const tc = std.fmt.bufPrint(buf[pos..], "\n  {s}", .{d.type_constraint}) catch return try fenced(handler.gpa, buf[0..pos], "");
            pos += tc.len;
        }

        description = d.description;
    } else {
        const header = std.fmt.bufPrint(buf, "(builtin) {s}", .{name}) catch return try fenced(handler.gpa, name, "");
        pos = header.len;
    }

    // Metadata line: category + evaluation stage, plus the uniformity warning
    const kind_str = @tagName(builtin.kind);
    const stage_str: []const u8 = switch (builtin.stage) {
        .const_eval => "const-evaluable",
        .runtime => "runtime",
        .override => "override-evaluable",
    };
    const uniformity: []const u8 = if (builtin.requiresUniform()) " | requires uniform control flow" else "";

    const prose = if (description.len > 0)
        try std.fmt.allocPrint(handler.gpa, "{s}\n\n({s}) {s}{s}", .{ description, kind_str, stage_str, uniformity })
    else
        try std.fmt.allocPrint(handler.gpa, "({s}) {s}{s}", .{ kind_str, stage_str, uniformity });
    defer handler.gpa.free(prose);

    return try fenced(handler.gpa, buf[0..pos], prose);
}

/// Format a struct type with per-field byte offsets, sizes, and padding gaps.
fn formatStructLayout(gpa: std.mem.Allocator, name: []const u8, st: *wgslender.Types.Struct) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var scratch: [256]u8 = undefined;

    // Header: struct Name (size: NB, align: MB)
    const header = std.fmt.bufPrint(&scratch, "struct {s} (size: {d}B, align: {d}B)", .{ name, st.size_bytes, st.align_bytes }) catch return try gpa.dupe(u8, name);
    try out.appendSlice(gpa, header);

    for (st.fields, 0..) |field, fi| {
        const field_size = field.typ.size();
        const field_align = field.typ.alignment();

        // Check for padding before this field
        if (fi > 0) {
            const prev = st.fields[fi - 1];
            const prev_end = prev.offset + prev.typ.size();
            if (field.offset > prev_end) {
                const padding = field.offset - prev_end;
                const pad_line = std.fmt.bufPrint(&scratch, "\n  @{d}  [{d}B padding]", .{ prev_end, padding }) catch continue;
                try out.appendSlice(gpa, pad_line);
            }
        }

        // Field line
        const fld_line = std.fmt.bufPrint(&scratch, "\n  @{d}  {s}: {s}  ({d}B, align {d})", .{ field.offset, field.name, field.typ.string(), field_size, field_align }) catch continue;
        try out.appendSlice(gpa, fld_line);
    }

    // Trailing padding
    if (st.fields.len > 0) {
        const last = st.fields[st.fields.len - 1];
        const last_end = last.offset + last.typ.size();
        if (st.size_bytes > last_end) {
            const trailing = st.size_bytes - last_end;
            const trail_line = std.fmt.bufPrint(&scratch, "\n  @{d}  [{d}B padding]", .{ last_end, trailing }) catch "";
            try out.appendSlice(gpa, trail_line);
        }
    }

    return try gpa.dupe(u8, out.items);
}
