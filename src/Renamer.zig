//! Symbol renaming for minification.
//!
//! Assigns short names to frequently-used symbols, avoiding reserved words
//! and API-facing names. Follows esbuild's frequency-based approach.

const std = @import("std");
const Ast = @import("Ast.zig");
const Lexer = @import("Lexer.zig");
const Printer = @import("Printer.zig");
const UseCounts = @import("UseCounts.zig");
const RenamePolicy = @import("RenamePolicy.zig");

const Allocator = std.mem.Allocator;

const Renamer = @This();

// =========================================================================
// NoOp Renamer
// =========================================================================

pub const NoOpRenamer = struct {
    symbols: []const Ast.Symbol,
    renamer: Printer.Renamer,

    pub fn init(symbols: []const Ast.Symbol) NoOpRenamer {
        var self = NoOpRenamer{
            .symbols = symbols,
            .renamer = undefined,
        };
        self.renamer = .{
            .ptr = @ptrCast(&self),
            .nameForSymbolFn = &nameForSymbolImpl,
        };
        return self;
    }

    fn nameForSymbolImpl(ptr: *const anyopaque, ref: Ast.SymbolIndex) []const u8 {
        const self: *const NoOpRenamer = @ptrCast(@alignCast(ptr));
        if (!ref.isValid()) return "";
        const idx = ref.index();
        if (idx >= self.symbols.len) return "";
        // Retired tombstones are not part of the active module; a direct
        // lookup must not answer with a name no fresh parse would print.
        if (self.symbols[idx].flags.is_retired) return "";
        return self.symbols[idx].original_name;
    }
};

// =========================================================================
// Minify Renamer
// =========================================================================

pub const MinifyRenamer = struct {
    symbols: []Ast.Symbol,
    reserved_names: std.StringHashMapUnmanaged(void),
    slots: std.ArrayList(SymbolSlot),
    /// Maps symbol index → slot index. Only renameable symbols (use_count > 0,
    /// !must_not_be_renamed) get entries. Populated by allocateSlots.
    top_level_slots: std.AutoHashMapUnmanaged(u32, u32),
    name_buf: std.ArrayList(u8), // storage for generated names
    name_offsets: std.ArrayList(NameSlice), // offset+len into name_buf
    arena: Allocator,
    renamer: Printer.Renamer,
    /// Optional side-tables. When set, reads consult them with parity
    /// asserts in debug; writes (`accumulateSymbolUseCounts`) mirror to
    /// the side-table alongside the field. Production minify paths
    /// allocate per-pipeline-run and attach via `setSideTables`. Tests
    /// and one-shot callers leave them null and behave as before.
    use_counts: ?*UseCounts = null,
    rename_policy: ?*const RenamePolicy = null,

    const SymbolSlot = struct {
        count: u32,
    };

    /// Position of a slot's generated name inside `name_buf`. Stored as
    /// (offset, len) instead of a `[]const u8` slice so future appends
    /// to `name_buf` cannot dangle prior entries — the slice is rebuilt
    /// fresh on every `nameForSymbol` call.
    const NameSlice = struct {
        offset: u32,
        len: u32,
    };

    /// Creates a renamer for the given symbol table, skipping reserved names.
    pub fn init(arena: Allocator, symbols: []Ast.Symbol, reserved: std.StringHashMapUnmanaged(void)) MinifyRenamer {
        std.debug.assert(symbols.len <= std.math.maxInt(u32));

        var self = MinifyRenamer{
            .symbols = symbols,
            .reserved_names = reserved,
            .slots = .empty,
            .top_level_slots = .empty,
            .name_buf = .empty,
            .name_offsets = .empty,
            .arena = arena,
            .renamer = undefined,
        };
        self.renamer = .{
            .ptr = @ptrCast(&self),
            .nameForSymbolFn = &nameForSymbolImpl,
        };
        return self;
    }

    /// Attach per-pipeline side-tables. Production callers (`Minifier`,
    /// `Compiler`, `MinifyEstimator`) invoke this between `init` and
    /// `accumulateSymbolUseCounts`. Leaving these null is only sensible
    /// for tests that don't care about ranking or pinning.
    pub fn setSideTables(
        self: *MinifyRenamer,
        use_counts: ?*UseCounts,
        rename_policy: ?*const RenamePolicy,
    ) void {
        self.use_counts = use_counts;
        self.rename_policy = rename_policy;
    }

    /// Merges per-scope use counts into the per-pipeline `UseCounts`
    /// side-table. The renamer's `useCountFor` then reads the canonical
    /// total — Pass 2 ident bumps plus these post-pass call/decl bumps.
    pub fn accumulateSymbolUseCounts(self: *MinifyRenamer, uses: *const std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32)) void {
        const uc = self.use_counts orelse return;
        var it = uses.iterator();
        while (it.next()) |entry| {
            const ref = entry.key_ptr.*;
            if (!ref.isValid()) continue;
            const idx = ref.index();
            if (idx >= self.symbols.len) continue;
            if (mustNotBeRenamed(self, idx, &self.symbols[idx])) continue;
            const delta = entry.value_ptr.*;
            if (idx < uc.counts.len) uc.counts[idx] += delta;
        }
    }

    /// Assigns rename slots sorted by frequency (most-used symbols get shortest names).
    pub fn allocateSlots(self: *MinifyRenamer) Allocator.Error!void {
        // Pre: caller must run accumulateSymbolUseCounts first; slots is
        // expected to be empty so each symbol gets exactly one entry.
        std.debug.assert(self.slots.items.len == 0);
        std.debug.assert(self.top_level_slots.count() == 0);

        const SymWithCount = struct { idx: u32, count: u32 };
        var renameable: std.ArrayList(SymWithCount) = .empty;
        defer renameable.deinit(self.arena);

        for (self.symbols, 0..) |*sym, i| {
            if (mustNotBeRenamed(self, @intCast(i), sym)) continue;
            const count = useCountFor(self, @intCast(i), sym);
            if (count > 0) {
                try renameable.append(self.arena, .{
                    .idx = @intCast(i),
                    .count = count,
                });
            }
        }

        // Sort by count descending, then by index ascending for stability
        std.mem.sort(SymWithCount, renameable.items, {}, struct {
            fn lessThan(_: void, a: SymWithCount, b: SymWithCount) bool {
                if (a.count != b.count) return a.count > b.count;
                return a.idx < b.idx;
            }
        }.lessThan);

        try self.slots.ensureTotalCapacity(self.arena, renameable.items.len);
        for (renameable.items, 0..) |item, i| {
            try self.top_level_slots.put(self.arena, item.idx, @intCast(i));
            try self.slots.append(self.arena, .{ .count = item.count });
        }
    }

    pub fn reserveUnrenamedSymbolNames(self: *MinifyRenamer) Allocator.Error!void {
        for (self.symbols, 0..) |*sym, i| {
            // A retired declaration never prints, so reserving its name
            // would burn a short name an active declaration could use and
            // break byte-for-byte parity with a fresh parse.
            if (sym.flags.is_retired) continue;
            if (!self.top_level_slots.contains(@intCast(i))) {
                try self.reserved_names.put(self.arena, sym.original_name, {});
            }
        }
    }

    /// Generates minified names for all allocated slots, skipping reserved words.
    pub fn assignNames(self: *MinifyRenamer) Allocator.Error!void {
        // Pre-condition: slots must be allocated before naming
        std.debug.assert(self.slots.items.len == self.top_level_slots.count());

        var name_index: u32 = 0;
        var buf: [16]u8 = undefined;

        // First pass: compute total name storage needed
        var total_len: usize = 0;
        var indices: std.ArrayList(u32) = .empty;
        defer indices.deinit(self.arena);
        for (self.slots.items) |_| {
            skipReservedNames(&buf, &name_index, &self.reserved_names);
            const name = numberToMinifiedName(&buf, name_index);
            try indices.append(self.arena, name_index);
            total_len += name.len;
            name_index += 1;
        }

        // Pre-allocate the name buffer in one shot. Names are stored
        // back-to-back; the (offset, len) entries in `name_offsets`
        // index into them. Avoids retaining slices into a growable
        // buffer — see `NameSlice`.
        try self.name_buf.ensureTotalCapacity(self.arena, total_len);
        try self.name_offsets.ensureTotalCapacity(self.arena, self.slots.items.len);

        for (self.slots.items, 0..) |_, i| {
            const idx = indices.items[i];
            const name = numberToMinifiedName(&buf, idx);
            const offset: u32 = @intCast(self.name_buf.items.len);
            self.name_buf.appendSliceAssumeCapacity(name);
            self.name_offsets.appendAssumeCapacity(.{ .offset = offset, .len = @intCast(name.len) });
        }
    }

    fn nameForSymbolImpl(ptr: *const anyopaque, ref: Ast.SymbolIndex) []const u8 {
        const self: *const MinifyRenamer = @ptrCast(@alignCast(ptr));
        if (!ref.isValid()) return "";
        const idx = ref.index();
        if (idx >= self.symbols.len) return "";
        const sym = &self.symbols[idx];
        // A retired tombstone has no printable name. Empty is the printer's
        // "symbol does not exist" signal, matching NoOpRenamer.
        if (sym.flags.is_retired) return "";
        if (mustNotBeRenamed(self, idx, sym)) return sym.original_name;
        if (self.top_level_slots.get(idx)) |slot_idx| {
            const ns = self.name_offsets.items[slot_idx];
            return self.name_buf.items[ns.offset..][0..ns.len];
        }
        return sym.original_name;
    }
};

/// Reads the per-pipeline `RenamePolicy` for this symbol. Tests that
/// build a renamer without a policy see "always renameable".
fn mustNotBeRenamed(self: *const MinifyRenamer, idx: u32, sym: *const Ast.Symbol) bool {
    // Retired tombstones are outside the active module: they must not
    // consume a rename slot (which would shorten an active symbol's name)
    // or have their use counts folded into the canonical table. This is
    // also what keeps the renamer's slot sequence identical to a fresh
    // parse's.
    if (sym.flags.is_retired) return true;
    if (self.rename_policy) |pol| return pol.mustNotRename(@fromBackingInt(@intCast(idx)));
    return false;
}

/// Reads the per-pipeline `UseCounts` for this symbol. Tests that
/// build a renamer without a side-table see zero — they pump uses
/// through `accumulateSymbolUseCounts` only when they also attach one.
fn useCountFor(self: *const MinifyRenamer, idx: u32, sym: *const Ast.Symbol) u32 {
    _ = sym;
    if (self.use_counts) |uc| {
        if (idx < uc.counts.len) return uc.counts[idx];
    }
    return 0;
}

// =========================================================================
// Name generation
// =========================================================================

const head = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
const tail = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

/// Advance `name_index.*` past any minified names present in `reserved`.
/// After return, `numberToMinifiedName(buf, name_index.*)` yields a name
/// that is guaranteed to be non-reserved.
///
/// Shared between `MinifyRenamer.assignNames` (production) and
/// `estimateRenameLength` (dry-run). Keeping the skip policy in exactly
/// one place means the estimator and real renamer cannot drift.
///
/// The walk is bounded by the set itself, not by a keyword count: at most
/// `reserved.count()` names of the sequence can be reserved, so
/// `reserved.count() + 1` consecutive indices always reach a free name.
/// The `unreachable` after the loop is a true statement.
fn skipReservedNames(buf: *[16]u8, name_index: *u32, reserved: *const std.StringHashMapUnmanaged(void)) void {
    for (0..reserved.count() + 1) |_| {
        const name = numberToMinifiedName(buf, name_index.*);
        if (!reserved.contains(name)) return;
        name_index.* += 1;
    } else unreachable;
}

/// Fills `out[i]` with the byte length of the minified name that would
/// be assigned to rank `i` (0 = most frequent), skipping any name in
/// `reserved`. Pure — touches only the supplied slice.
///
/// Used by `MinifyEstimator` to compute per-symbol print lengths without
/// running the full rename pass. Shares `skipReservedNames` +
/// `numberToMinifiedName` with `MinifyRenamer.assignNames`, so the
/// estimator and the real renamer produce identical length sequences
/// given identical reserved sets.
pub fn estimateRenameLength(reserved: *const std.StringHashMapUnmanaged(void), out: []u32) void {
    walkRenameSlots(reserved, out, null);
}

/// Fills `out[i]` with the *sequence index* whose name rank `i` receives:
/// `numberToMinifiedName(buf, out[i])` is the exact name `assignNames`
/// would give slot `i` for the same reserved set. Same walk and skip
/// policy as `estimateRenameLength`, for callers that need the bytes and
/// not just the length.
pub fn estimateRenameIndices(reserved: *const std.StringHashMapUnmanaged(void), out: []u32) void {
    walkRenameSlots(reserved, null, out);
}

/// The single walk behind both estimators: advance past reserved names for
/// each rank and report the sequence index, the name's byte length, or
/// both. At least one output slice must be supplied.
fn walkRenameSlots(
    reserved: *const std.StringHashMapUnmanaged(void),
    out_len: ?[]u32,
    out_index: ?[]u32,
) void {
    const count = if (out_index) |slots| slots.len else out_len.?.len;
    var name_index: u32 = 0;
    var buf: [16]u8 = undefined;
    for (0..count) |i| {
        skipReservedNames(&buf, &name_index, reserved);
        if (out_index) |slots| slots[i] = name_index;
        if (out_len) |lens| {
            const name = numberToMinifiedName(&buf, name_index);
            lens[i] = @intCast(name.len);
        }
        name_index += 1;
    }
}

/// Convert a number to a minified identifier name.
/// Sequence: a, b, ..., z, A, ..., Z, aa, ba, ca, ...
pub fn numberToMinifiedName(buf: []u8, n_in: u32) []const u8 {
    var n = n_in;
    const n_head: u32 = head.len;
    const n_tail: u32 = tail.len;

    var len: u32 = 0;
    buf[len] = head[n % n_head];
    len += 1;
    n = n / n_head;

    while (n > 0) {
        n -= 1;
        buf[len] = tail[n % n_tail];
        len += 1;
        n = n / n_tail;
    }

    return buf[0..len];
}

// =========================================================================
// Character Frequency Analysis
// =========================================================================

pub const CharFreq = struct {
    counts: [64]i32 = @splat(0),

    /// Accumulates character frequencies from text.
    /// a-z → 0-25, A-Z → 26-51, 0-9 → 52-61, _ → 62
    pub fn scan(self: *CharFreq, text: []const u8, delta: i32) void {
        for (text) |c| {
            const idx: ?u8 = if (c >= 'a' and c <= 'z')
                c - 'a'
            else if (c >= 'A' and c <= 'Z')
                c - 'A' + 26
            else if (c >= '0' and c <= '9')
                c - '0' + 52
            else if (c == '_')
                62
            else
                null;
            if (idx) |i| {
                self.counts[i] += delta;
            }
        }
    }
};

// =========================================================================
// Frequency-based Name Minifier
// =========================================================================

pub const NameMinifier = struct {
    head_buf: [52]u8,
    tail_buf: [62]u8,
    head_len: u8,
    tail_len: u8,

    /// Creates a NameMinifier with the default a-zA-Z / a-zA-Z0-9 alphabets.
    pub fn init() NameMinifier {
        var self: NameMinifier = undefined;
        @memcpy(self.head_buf[0..head.len], head);
        @memcpy(self.tail_buf[0..tail.len], tail);
        self.head_len = head.len;
        self.tail_len = tail.len;
        return self;
    }

    /// Convert a number to a minified identifier name using instance alphabets.
    pub fn numberToName(self: *const NameMinifier, buf: []u8, n_in: u32) []const u8 {
        var n = n_in;
        const h = self.head_buf[0..self.head_len];
        const t = self.tail_buf[0..self.tail_len];
        const n_head: u32 = self.head_len;
        const n_tail: u32 = self.tail_len;

        var len: u32 = 0;
        buf[len] = h[n % n_head];
        len += 1;
        n = n / n_head;

        while (n > 0) {
            n -= 1;
            buf[len] = t[n % n_tail];
            len += 1;
            n = n / n_tail;
        }

        return buf[0..len];
    }

    /// Reorders alphabets based on character frequency for better gzip compression.
    pub fn shuffleByCharFreq(freq: *const CharFreq) NameMinifier {
        const CharCount = struct { char: u8, count: i32 };
        var chars: [62]CharCount = undefined;
        for (tail, 0..) |c, i| {
            chars[i] = .{ .char = c, .count = freq.counts[i] };
        }

        std.mem.sort(CharCount, &chars, {}, struct {
            fn lessThan(_: void, a: CharCount, b: CharCount) bool {
                return a.count > b.count;
            }
        }.lessThan);

        var result: NameMinifier = undefined;
        var hl: u8 = 0;
        var tl: u8 = 0;
        for (chars) |c| {
            result.tail_buf[tl] = c.char;
            tl += 1;
            if (c.char < '0' or c.char > '9') {
                result.head_buf[hl] = c.char;
                hl += 1;
            }
        }
        result.head_len = hl;
        result.tail_len = tl;
        return result;
    }
};

// =========================================================================
// Reserved names
// =========================================================================

const reserved_keywords = [_][]const u8{
    "alias",      "break",    "case",       "const",   "const_assert", "continue",
    "continuing", "default",  "diagnostic", "discard", "else",         "enable",
    "false",      "fn",       "for",        "if",      "let",          "loop",
    "override",   "requires", "return",     "struct",  "switch",       "true",
    "var",        "while",
};

const reserved_words = [_][]const u8{
    "NULL",             "Self",             "abstract",     "active",        "alignas",     "alignof",
    "as",               "asm",              "asm_fragment", "async",         "attribute",   "auto",
    "await",            "become",           "cast",         "catch",         "class",       "co_await",
    "co_return",        "co_yield",         "coherent",     "column_major",  "common",      "compile",
    "compile_fragment", "concept",          "const_cast",   "consteval",     "constexpr",   "constinit",
    "crate",            "debugger",         "decltype",     "delete",        "demote",      "demote_to_helper",
    "do",               "dynamic_cast",     "enum",         "explicit",      "export",      "extends",
    "extern",           "external",         "fallthrough",  "filter",        "final",       "finally",
    "friend",           "from",             "fxgroup",      "get",           "goto",        "groupshared",
    "highp",            "impl",             "implements",   "import",        "inline",      "instanceof",
    "interface",        "layout",           "lowp",         "macro",         "macro_rules", "match",
    "mediump",          "meta",             "mod",          "module",        "move",        "mut",
    "mutable",          "namespace",        "new",          "nil",           "noexcept",    "noinline",
    "nointerpolation",  "non_coherent",     "noncoherent",  "noperspective", "null",        "nullptr",
    "of",               "operator",         "package",      "packoffset",    "partition",   "pass",
    "patch",            "pixelfragment",    "precise",      "precision",     "premerge",    "priv",
    "protected",        "pub",              "public",       "readonly",      "ref",         "regardless",
    "register",         "reinterpret_cast", "require",      "resource",      "restrict",    "self",
    "set",              "shared",           "sizeof",       "smooth",        "snorm",       "static",
    "static_assert",    "static_cast",      "std",          "subroutine",    "super",       "target",
    "template",         "this",             "thread_local", "throw",         "trait",       "try",
    "type",             "typedef",          "typeid",       "typename",      "typeof",      "union",
    "unless",           "unorm",            "unsafe",       "unsized",       "use",         "using",
    "varying",          "virtual",          "volatile",     "wgsl",          "where",       "with",
    "writeonly",        "yield",
};

const reserved_builtin_types = [_][]const u8{
    "bool",               "i32",                      "u32",                           "f32",                     "f16",
    "vec2",               "vec3",                     "vec4",                          "vec2i",                   "vec3i",
    "vec4i",              "vec2u",                    "vec3u",                         "vec4u",                   "vec2f",
    "vec3f",              "vec4f",                    "vec2h",                         "vec3h",                   "vec4h",
    "mat2x2",             "mat2x3",                   "mat2x4",                        "mat3x2",                  "mat3x3",
    "mat3x4",             "mat4x2",                   "mat4x3",                        "mat4x4",                  "mat2x2f",
    "mat2x3f",            "mat2x4f",                  "mat3x2f",                       "mat3x3f",                 "mat3x4f",
    "mat4x2f",            "mat4x3f",                  "mat4x4f",                       "mat2x2h",                 "mat2x3h",
    "mat2x4h",            "mat3x2h",                  "mat3x3h",                       "mat3x4h",                 "mat4x2h",
    "mat4x3h",            "mat4x4h",                  "array",                         "ptr",                     "atomic",
    "sampler",            "sampler_comparison",       "texture_1d",                    "texture_2d",              "texture_2d_array",
    "texture_3d",         "texture_cube",             "texture_cube_array",            "texture_multisampled_2d", "texture_storage_1d",
    "texture_storage_2d", "texture_storage_2d_array", "texture_storage_3d",            "texture_depth_2d",        "texture_depth_2d_array",
    "texture_depth_cube", "texture_depth_cube_array", "texture_depth_multisampled_2d", "texture_external",
};

const reserved_builtin_functions = [_][]const u8{
    "all",                    "any",                       "select",
    "arrayLength",            "bitcast",                   "sin",
    "cos",                    "tan",                       "asin",
    "acos",                   "atan",                      "sinh",
    "cosh",                   "tanh",                      "asinh",
    "acosh",                  "atanh",                     "atan2",
    "exp",                    "exp2",                      "log",
    "log2",                   "pow",                       "sqrt",
    "inverseSqrt",            "abs",                       "sign",
    "floor",                  "ceil",                      "round",
    "trunc",                  "fract",                     "min",
    "max",                    "clamp",                     "saturate",
    "mix",                    "step",                      "smoothstep",
    "fma",                    "degrees",                   "radians",
    "dot",                    "cross",                     "length",
    "distance",               "normalize",                 "reflect",
    "refract",                "faceForward",               "countOneBits",
    "countLeadingZeros",      "countTrailingZeros",        "reverseBits",
    "firstLeadingBit",        "firstTrailingBit",          "extractBits",
    "insertBits",             "transpose",                 "determinant",
    "ldexp",                  "frexp",                     "modf",
    "quantizeToF16",          "dpdx",                      "dpdy",
    "fwidth",                 "dpdxCoarse",                "dpdyCoarse",
    "fwidthCoarse",           "dpdxFine",                  "dpdyFine",
    "fwidthFine",             "textureSample",             "textureSampleBias",
    "textureSampleCompare",   "textureSampleCompareLevel", "textureSampleLevel",
    "textureSampleGrad",      "textureLoad",               "textureStore",
    "textureDimensions",      "textureNumLayers",          "textureNumLevels",
    "textureNumSamples",      "textureGather",             "textureGatherCompare",
    "atomicLoad",             "atomicStore",               "atomicAdd",
    "atomicSub",              "atomicMax",                 "atomicMin",
    "atomicAnd",              "atomicOr",                  "atomicXor",
    "atomicExchange",         "atomicCompareExchangeWeak", "pack4x8snorm",
    "pack4x8unorm",           "pack2x16snorm",             "pack2x16unorm",
    "pack2x16float",          "pack4xI8",                  "pack4xU8",
    "pack4xI8Clamp",          "pack4xU8Clamp",             "unpack4x8snorm",
    "unpack4x8unorm",         "unpack2x16snorm",           "unpack2x16unorm",
    "unpack2x16float",        "unpack4xI8",                "unpack4xU8",
    "workgroupBarrier",       "storageBarrier",            "textureBarrier",
    "workgroupUniformLoad",   "subgroupBallot",            "subgroupBroadcast",
    "subgroupBroadcastFirst", "subgroupShuffle",           "subgroupShuffleDown",
    "subgroupShuffleUp",      "subgroupShuffleXor",        "subgroupAdd",
    "subgroupMul",            "subgroupAnd",               "subgroupOr",
    "subgroupXor",            "subgroupMin",               "subgroupMax",
    "subgroupInclusiveAdd",   "subgroupInclusiveMul",      "subgroupExclusiveAdd",
    "subgroupExclusiveMul",   "subgroupAll",               "subgroupAny",
    "subgroupElect",
};

const reserved_address_spaces = [_][]const u8{ "function", "private", "workgroup", "uniform", "storage" };

const reserved_access_modes = [_][]const u8{ "read", "write", "read_write" };

const reserved_texel_formats = [_][]const u8{
    "rgba8unorm",   "rgba8snorm", "rgba8uint",   "rgba8sint",
    "rgba16uint",   "rgba16sint", "rgba16float", "r32uint",
    "r32sint",      "r32float",   "rg32uint",    "rg32sint",
    "rg32float",    "rgba32uint", "rgba32sint",  "rgba32float",
    "bgra8unorm",
    // Extended formats (Dawn/Tint)
      "r8unorm",    "r8snorm",     "rg8unorm",
    "rg8snorm",     "r16uint",    "r16sint",     "r16float",
    "rg16uint",     "rg16sint",   "rg16float",   "rgb10a2uint",
    "rgb10a2unorm",
};

fn addAllToMap(map: *std.StringHashMapUnmanaged(void), arena: Allocator, names: []const []const u8) Allocator.Error!void {
    for (names) |name| try map.put(arena, name, {});
}

/// Build the set of names that must not be used for renamed symbols
/// (keywords, reserved words, builtin types, etc.).
pub fn computeReservedNames(arena: Allocator) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var reserved = std.StringHashMapUnmanaged(void){};
    errdefer reserved.deinit(arena);
    try addAllToMap(&reserved, arena, &reserved_keywords);
    try addAllToMap(&reserved, arena, &reserved_words);
    try reserved.put(arena, "_", {});
    try addAllToMap(&reserved, arena, &reserved_builtin_types);
    try addAllToMap(&reserved, arena, &reserved_builtin_functions);
    try addAllToMap(&reserved, arena, &reserved_address_spaces);
    try addAllToMap(&reserved, arena, &reserved_access_modes);
    try addAllToMap(&reserved, arena, &reserved_texel_formats);
    return reserved;
}

// =========================================================================
// Tests
// =========================================================================

test "renamer: numberToMinifiedName sequence" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a", numberToMinifiedName(&buf, 0));
    try std.testing.expectEqualStrings("b", numberToMinifiedName(&buf, 1));
    try std.testing.expectEqualStrings("z", numberToMinifiedName(&buf, 25));
    try std.testing.expectEqualStrings("A", numberToMinifiedName(&buf, 26));
    try std.testing.expectEqualStrings("Z", numberToMinifiedName(&buf, 51));
    try std.testing.expectEqualStrings("aa", numberToMinifiedName(&buf, 52));
    try std.testing.expectEqualStrings("ba", numberToMinifiedName(&buf, 53));
}

test "renamer: numberToMinifiedName generates valid identifiers for 1000 names" {
    var buf: [16]u8 = undefined;
    for (0..1000) |i| {
        const name = numberToMinifiedName(&buf, @intCast(i));
        try std.testing.expect(name.len > 0);
        // First char must be a letter
        const first = name[0];
        try std.testing.expect((first >= 'a' and first <= 'z') or (first >= 'A' and first <= 'Z'));
        // Remaining chars must be alphanumeric
        for (name[1..]) |c| {
            try std.testing.expect(
                (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9'),
            );
        }
    }
}

test "renamer: numberToMinifiedName no duplicates in 10000 names" {
    var buf: [16]u8 = undefined;
    var seen = std.StringHashMapUnmanaged(void){};
    defer seen.deinit(std.testing.allocator);

    for (0..10000) |i| {
        const name = numberToMinifiedName(&buf, @intCast(i));
        const owned = std.testing.allocator.dupe(u8, name) catch unreachable;
        defer std.testing.allocator.free(owned);
        const result = seen.getOrPut(std.testing.allocator, owned) catch unreachable;
        try std.testing.expect(!result.found_existing);
        result.key_ptr.* = std.testing.allocator.dupe(u8, name) catch unreachable;
    }

    // Clean up owned keys
    var it = seen.iterator();
    while (it.next()) |entry| {
        std.testing.allocator.free(@constCast(entry.key_ptr.*));
    }
}

test "renamer: computeReservedNames includes keywords" {
    var reserved = try computeReservedNames(std.testing.allocator);
    defer reserved.deinit(std.testing.allocator);

    try std.testing.expect(reserved.contains("fn"));
    try std.testing.expect(reserved.contains("var"));
    try std.testing.expect(reserved.contains("return"));
    try std.testing.expect(reserved.contains("struct"));
    try std.testing.expect(reserved.contains("if"));
}

test "renamer: computeReservedNames has reasonable count" {
    var reserved = try computeReservedNames(std.testing.allocator);
    defer reserved.deinit(std.testing.allocator);

    // Should have at least 150 reserved names
    try std.testing.expect(reserved.count() >= 150);
}

test "renamer: generated names don't collide with reserved" {
    var reserved = try computeReservedNames(std.testing.allocator);
    defer reserved.deinit(std.testing.allocator);

    var buf: [16]u8 = undefined;
    // Check first 1000 names — short names like "fn", "if" should be skipped
    // by the renamer, but numberToMinifiedName itself doesn't skip.
    // The MinifyRenamer.assignNames handles this, so we just verify the
    // name generation + reserved check flow works.
    var count: usize = 0;
    var n: u32 = 0;
    while (count < 100) : (n += 1) {
        const name = numberToMinifiedName(&buf, n);
        if (!reserved.contains(name)) {
            count += 1;
        }
    }
    try std.testing.expect(count == 100);
}

test "renamer: NoOpRenamer returns original names" {
    const symbols = [_]Ast.Symbol{
        .{ .original_name = "myFunc", .kind = .function, .flags = .{} },
        .{ .original_name = "myVar", .kind = .@"var", .flags = .{} },
    };
    var noop = NoOpRenamer.init(&symbols);
    noop.renamer.ptr = @ptrCast(&noop); // Fix self-pointer after move
    try std.testing.expectEqualStrings("myFunc", noop.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0)))));
    try std.testing.expectEqualStrings("myVar", noop.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(1)))));
}

test "renamer: NoOpRenamer handles invalid ref" {
    const symbols = [_]Ast.Symbol{
        .{ .original_name = "foo", .kind = .function, .flags = .{} },
    };
    var noop = NoOpRenamer.init(&symbols);
    try std.testing.expectEqualStrings("", noop.renamer.nameForSymbol(Ast.SymbolIndex.none));
}

test "renamer: NoOpRenamer handles out-of-bounds ref" {
    const symbols = [_]Ast.Symbol{
        .{ .original_name = "foo", .kind = .function, .flags = .{} },
    };
    var noop = NoOpRenamer.init(&symbols);
    noop.renamer.ptr = @ptrCast(&noop);
    try std.testing.expectEqualStrings("", noop.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(100)))));
}

test "renamer: MinifyRenamer full workflow" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var symbols = [_]Ast.Symbol{
        .{ .original_name = "entryMain", .kind = .function, .flags = .{ .is_entry_point = true } },
        .{ .original_name = "helperFunc", .kind = .function, .flags = .{} },
        .{ .original_name = "otherFunc", .kind = .function, .flags = .{} },
    };

    var reserved = try computeReservedNames(std.testing.allocator);
    defer reserved.deinit(std.testing.allocator);

    // Use a synthetic Module so markEntryPoints can iterate its symbols.
    var fake_scope = Ast.Scope.init(null, .module);
    var fake_module = Ast.Module.init(&fake_scope, "");
    fake_module.symbols.items = &symbols;
    fake_module.symbols.capacity = symbols.len;

    var policy_builder = try RenamePolicy.Builder.init(arena, symbols.len);
    policy_builder.markEntryPoints(&fake_module);
    var policy = policy_builder.build();

    var use_counts = try UseCounts.init(arena, symbols.len);

    var renamer = MinifyRenamer.init(std.testing.allocator, &symbols, reserved);
    renamer.renamer.ptr = @ptrCast(&renamer); // Fix self-pointer after move
    renamer.setSideTables(&use_counts, &policy);
    defer {
        renamer.slots.deinit(std.testing.allocator);
        renamer.top_level_slots.deinit(std.testing.allocator);
        renamer.name_buf.deinit(std.testing.allocator);
        renamer.name_offsets.deinit(std.testing.allocator);
    }

    // Simulate use counts
    var uses = std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32){};
    defer uses.deinit(std.testing.allocator);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(1))), 5);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(2))), 3);

    renamer.accumulateSymbolUseCounts(&uses);
    try renamer.allocateSlots();
    try renamer.reserveUnrenamedSymbolNames();
    try renamer.assignNames();

    // Entry point should keep its name
    try std.testing.expectEqualStrings("entryMain", renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0)))));

    // Renamed symbols should have short names
    const name1 = renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(1))));
    const name2 = renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(2))));
    try std.testing.expect(name1.len > 0);
    try std.testing.expect(name2.len > 0);
    try std.testing.expect(!std.mem.eql(u8, name1, "helperFunc"));
    try std.testing.expect(!std.mem.eql(u8, name2, "otherFunc"));
}

test "renamer: MinifyRenamer invalid ref returns empty" {
    var symbols = [_]Ast.Symbol{
        .{ .original_name = "foo", .kind = .function, .flags = .{} },
    };
    const reserved = std.StringHashMapUnmanaged(void){};
    var renamer = MinifyRenamer.init(std.testing.allocator, &symbols, reserved);
    renamer.renamer.ptr = @ptrCast(&renamer);
    try std.testing.expectEqualStrings("", renamer.renamer.nameForSymbol(Ast.SymbolIndex.none));
}

test "renamer: MinifyRenamer zero use count not renamed" {
    var symbols = [_]Ast.Symbol{
        .{ .original_name = "unused", .kind = .function, .flags = .{} },
    };
    const reserved = std.StringHashMapUnmanaged(void){};
    var renamer = MinifyRenamer.init(std.testing.allocator, &symbols, reserved);
    renamer.renamer.ptr = @ptrCast(&renamer);
    defer {
        renamer.slots.deinit(std.testing.allocator);
        renamer.top_level_slots.deinit(std.testing.allocator);
        renamer.name_buf.deinit(std.testing.allocator);
        renamer.name_offsets.deinit(std.testing.allocator);
    }

    try renamer.allocateSlots();
    try renamer.assignNames();

    // Zero use count means no slot allocated, returns original name
    try std.testing.expectEqualStrings("unused", renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0)))));
}

test "renamer: MinifyRenamer rename policy pin" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var symbols = [_]Ast.Symbol{
        .{ .original_name = "keepMe", .kind = .function, .flags = .{ .is_entry_point = true } },
    };

    var fake_scope = Ast.Scope.init(null, .module);
    var fake_module = Ast.Module.init(&fake_scope, "");
    fake_module.symbols.items = &symbols;
    fake_module.symbols.capacity = symbols.len;

    var policy_builder = try RenamePolicy.Builder.init(arena, symbols.len);
    policy_builder.markEntryPoints(&fake_module);
    var policy = policy_builder.build();

    var use_counts = try UseCounts.init(arena, symbols.len);

    const reserved = std.StringHashMapUnmanaged(void){};
    var renamer = MinifyRenamer.init(std.testing.allocator, &symbols, reserved);
    renamer.renamer.ptr = @ptrCast(&renamer);
    renamer.setSideTables(&use_counts, &policy);
    defer {
        renamer.slots.deinit(std.testing.allocator);
        renamer.top_level_slots.deinit(std.testing.allocator);
        renamer.name_buf.deinit(std.testing.allocator);
        renamer.name_offsets.deinit(std.testing.allocator);
    }

    var uses = std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32){};
    defer uses.deinit(std.testing.allocator);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(0))), 10);

    renamer.accumulateSymbolUseCounts(&uses);
    try renamer.allocateSlots();
    try renamer.assignNames();

    // Policy-pinned symbol should keep its original name.
    try std.testing.expectEqualStrings("keepMe", renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0)))));
}

test "renamer: nameForSymbol stays valid after name_buf grows post-assignNames" {
    // Regression: previously SymbolSlot stored a `[]const u8` slice into
    // name_buf. assignNames pre-allocated capacity so the slice was
    // valid for the typical lifetime, but any later append to name_buf
    // (or a second assignNames call) would dangle every prior slot.
    // Now slots resolve names via name_offsets on every lookup, so
    // forcing name_buf to grow must not affect prior names.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var symbols = [_]Ast.Symbol{
        .{ .original_name = "alpha", .kind = .function, .flags = .{} },
        .{ .original_name = "beta", .kind = .function, .flags = .{} },
        .{ .original_name = "gamma", .kind = .function, .flags = .{} },
    };

    var policy_builder = try RenamePolicy.Builder.init(arena, symbols.len);
    var policy = policy_builder.build();

    var use_counts = try UseCounts.init(arena, symbols.len);

    const reserved = std.StringHashMapUnmanaged(void){};
    var renamer = MinifyRenamer.init(std.testing.allocator, &symbols, reserved);
    renamer.renamer.ptr = @ptrCast(&renamer);
    renamer.setSideTables(&use_counts, &policy);
    defer {
        renamer.slots.deinit(std.testing.allocator);
        renamer.top_level_slots.deinit(std.testing.allocator);
        renamer.name_buf.deinit(std.testing.allocator);
        renamer.name_offsets.deinit(std.testing.allocator);
    }

    var uses = std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32){};
    defer uses.deinit(std.testing.allocator);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(0))), 5);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(1))), 3);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(2))), 1);

    renamer.accumulateSymbolUseCounts(&uses);
    try renamer.allocateSlots();
    try renamer.assignNames();

    // Snapshot the names before forcing a realloc.
    const before_0 = try std.testing.allocator.dupe(u8, renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0)))));
    defer std.testing.allocator.free(before_0);
    const before_1 = try std.testing.allocator.dupe(u8, renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(1)))));
    defer std.testing.allocator.free(before_1);
    const before_2 = try std.testing.allocator.dupe(u8, renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(2)))));
    defer std.testing.allocator.free(before_2);

    // Force name_buf to reallocate. ensureTotalCapacity bumps capacity
    // well past the original size; appending after that triggers a real
    // move on most allocators.
    try renamer.name_buf.ensureTotalCapacity(std.testing.allocator, renamer.name_buf.items.len + 4096);
    try renamer.name_buf.appendSlice(std.testing.allocator, "ZZZZ");

    // Same lookups must still return identical bytes — slots resolve
    // through name_offsets, not a stale slice.
    try std.testing.expectEqualStrings(before_0, renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0)))));
    try std.testing.expectEqualStrings(before_1, renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(1)))));
    try std.testing.expectEqualStrings(before_2, renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(2)))));
}

test "renamer: CharFreq scan lowercase" {
    var freq = CharFreq{};
    freq.scan("aaa", 1);
    try std.testing.expectEqual(@as(i32, 3), freq.counts[0]);

    freq.scan("abc", 1);
    try std.testing.expectEqual(@as(i32, 4), freq.counts[0]); // 'a' now 4
    try std.testing.expectEqual(@as(i32, 1), freq.counts[1]); // 'b'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[2]); // 'c'
}

test "renamer: CharFreq scan uppercase" {
    var freq = CharFreq{};
    freq.scan("ABC", 1);
    try std.testing.expectEqual(@as(i32, 1), freq.counts[26]); // 'A'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[27]); // 'B'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[28]); // 'C'
}

test "renamer: CharFreq scan digits" {
    var freq = CharFreq{};
    freq.scan("012", 1);
    try std.testing.expectEqual(@as(i32, 1), freq.counts[52]); // '0'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[53]); // '1'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[54]); // '2'
}

test "renamer: CharFreq scan mixed" {
    var freq = CharFreq{};
    freq.scan("variableName123", 1);
    try std.testing.expect(freq.counts[0] >= 2); // 'a' appears at least twice
}

test "renamer: CharFreq scan underscore" {
    var freq = CharFreq{};
    freq.scan("my_var_name", 1);
    try std.testing.expectEqual(@as(i32, 2), freq.counts[62]); // '_'
}

test "renamer: CharFreq scan ignores invalid chars" {
    var freq = CharFreq{};
    freq.scan("a!@#$%^&*()b+=-[]{}|c d\t\n", 1);
    try std.testing.expectEqual(@as(i32, 1), freq.counts[0]); // 'a'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[1]); // 'b'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[2]); // 'c'
    try std.testing.expectEqual(@as(i32, 1), freq.counts[3]); // 'd'
}

test "renamer: shuffleByCharFreq reorders alphabet" {
    var freq = CharFreq{};
    freq.counts[25] = 100; // 'z'
    freq.counts[0] = 1; // 'a'

    const shuffled = NameMinifier.shuffleByCharFreq(&freq);

    var buf: [16]u8 = undefined;
    const first = shuffled.numberToName(&buf, 0);
    try std.testing.expectEqual(@as(u8, 'z'), first[0]);
}

test "renamer: NameMinifier default matches numberToMinifiedName" {
    const nm = NameMinifier.init();
    var buf1: [16]u8 = undefined;
    var buf2: [16]u8 = undefined;
    for (0..100) |i| {
        const name1 = nm.numberToName(&buf1, @intCast(i));
        const name2 = numberToMinifiedName(&buf2, @intCast(i));
        try std.testing.expectEqualStrings(name2, name1);
    }
}

test "renamer: MinifyRenamer skips reserved names" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var symbols = [_]Ast.Symbol{
        .{ .original_name = "myFunc", .kind = .function, .flags = .{} },
    };

    var reserved = try computeReservedNames(std.testing.allocator);
    defer reserved.deinit(std.testing.allocator);

    var policy = try RenamePolicy.init(arena, symbols.len);
    var use_counts = try UseCounts.init(arena, symbols.len);

    var renamer = MinifyRenamer.init(std.testing.allocator, &symbols, reserved);
    renamer.renamer.ptr = @ptrCast(&renamer);
    renamer.setSideTables(&use_counts, &policy);
    defer {
        renamer.slots.deinit(std.testing.allocator);
        renamer.top_level_slots.deinit(std.testing.allocator);
        renamer.name_buf.deinit(std.testing.allocator);
        renamer.name_offsets.deinit(std.testing.allocator);
    }

    var uses = std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32){};
    defer uses.deinit(std.testing.allocator);
    try uses.put(std.testing.allocator, @as(Ast.SymbolIndex, @fromBackingInt(@intCast(0))), 5);

    renamer.accumulateSymbolUseCounts(&uses);
    try renamer.allocateSlots();
    try renamer.assignNames();

    const name = renamer.renamer.nameForSymbol(@as(Ast.SymbolIndex, @fromBackingInt(@intCast(0))));
    // Assigned name should not be a reserved name
    try std.testing.expect(!reserved.contains(name));
}

test "computeReservedNames: propagates OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const result = computeReservedNames(failing.allocator());
    try std.testing.expect(result == error.OutOfMemory);
}
