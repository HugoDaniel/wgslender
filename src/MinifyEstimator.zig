//! Fast byte-size estimator for minified WGSL output.
//!
//! Two paths:
//!   * Cheap (default, Phase 3): dry-run Printer + `LengthRenamer` that
//!     returns 'x'-filled slices whose lengths match what the real
//!     `MinifyRenamer` would have assigned. Since the Printer is the
//!     authority on minified output, `total_min` matches
//!     `Minifier.minify(...).code.len` exactly on well-formed shaders.
//!     `total_gz` uses the documented heuristic `total_min * 0.35`.
//!   * Full-minify (Phase 8, opt-in via `Options.use_full_minify`): runs
//!     the production `MinifyRenamer` end-to-end so the printed output
//!     contains real names, then gzip-encodes it for an exact `total_gz`.
//!     Slower in exchange for ground truth — the LSP exposes this as a
//!     workspace setting and per-document cache invalidates correctly
//!     because the heavy path participates in the same module-version
//!     cache key as the cheap path.
//!
//! Mutation policy: the estimator does NOT permanently mutate the
//! module's symbol table OR its `use_counts` / `liveness` side-tables.
//! Every estimator call allocates its own per-call `UseCounts`,
//! `Liveness`, and `RenamePolicy`, runs the analysis there, and
//! discards them. The cached LSP module survives untouched so
//! subsequent estimator calls see the same starting state.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Ast = @import("Ast.zig");
const Dce = @import("Dce.zig");
const Liveness = @import("Liveness.zig");
const Minifier = @import("Minifier.zig");
const Printer = @import("Printer.zig");
const Renamer = @import("Renamer.zig");
const RenamePolicy = @import("RenamePolicy.zig");
const UseCounts = @import("UseCounts.zig");

// =========================================================================
// Public API
// =========================================================================

pub const Options = struct {
    /// Rename `@group/@binding` vars. Mirrors `Minifier.Options.mangle_external_bindings`.
    mangle_external_bindings: bool = false,
    /// Sort module-level declarations by kind/size. Mirrors
    /// `Minifier.Options.sort_declarations`.
    sort_declarations: bool = false,
    /// Assign per-function canonical names to parameters and locals.
    /// Mirrors `Minifier.Options.scope_local_rename`.
    scope_local_rename: bool = false,
    /// Tree-shake unreachable declarations. Mirrors
    /// `Minifier.Options.tree_shaking`.
    tree_shaking: bool = true,
    /// Phase 8 — opt-in: replace the cheap length-only renamer with the
    /// production `MinifyRenamer` so output contains real names and
    /// `total_gz` reflects an actual gzip of the minified text instead
    /// of the `total_min * 0.35` heuristic. Slower; the LSP gates this
    /// behind `wgslender.minifyEstimator.useFullMinify`.
    use_full_minify: bool = false,
};

pub const PerFunction = struct {
    min: u32,
    gz: u32,
};

pub const PerDecl = struct {
    min: u32,
};

pub const EstimateResult = struct {
    total_min: u32,
    total_gz: u32,
    per_function: std.AutoHashMapUnmanaged(Ast.SymbolIndex, PerFunction),
    per_decl: std.AutoHashMapUnmanaged(Ast.SymbolIndex, PerDecl),
};

/// Gzip ratio heuristic. Replace with a BPE/histogram-based estimator when
/// the compile-pipeline integration lands; the public API stays the same.
const gz_ratio: f32 = 0.35;

/// Process-global counter of `estimate` calls. Bumped on every entry into
/// the estimator. Used by the LSP perf smoke test
/// (`tests/lsp_minify_perf_test.zig`) to prove that the per-document cache
/// in the Handler coalesces redundant estimator runs across inlay-hint /
/// code-lens / lint paths. Not thread-safe; tests are single-threaded.
pub var estimate_count: u64 = 0;

/// Estimate minified byte counts for `module` under the given options.
/// Allocations live in `arena`; the result becomes invalid when the arena
/// is deinit'd. Safe to call multiple times on the same module.
pub fn estimate(arena: Allocator, module: *Ast.Module, options: Options) !EstimateResult {
    estimate_count += 1;

    // Step 1: per-call Liveness — never mutates the cached
    // `module.liveness` so estimator runs are idempotent.
    var liveness = try Liveness.init(arena, module.symbols.items.len);
    if (options.tree_shaking) {
        _ = try Dce.mark(arena, module, &liveness);
    } else {
        liveness.markAllLive();
    }

    // Step 2: per-call UseCounts seeded from the module's canonical
    // counts. Pass-2 ident bumps live in `module.use_counts`;
    // `accumulateSymbolUseCounts` adds the post-pass call/decl bumps
    // into our local copy below — the cached module stays untouched.
    const use_counts_box = try arena.create(UseCounts);
    use_counts_box.* = try UseCounts.init(arena, module.symbols.items.len);
    const seed_n = @min(use_counts_box.counts.len, module.use_counts.counts.len);
    @memcpy(use_counts_box.counts[0..seed_n], module.use_counts.counts[0..seed_n]);

    // Step 3: per-call RenamePolicy. The estimator's hypothetical analysis
    // doesn't honor `keep_names` or `preserve_uniform_struct_types`
    // (preserved behavior — those are LSP-driven minify-mode estimations
    // that don't see those options today); only the kind / external-binding
    // marks apply, so pass `honor_user_pins = false`.
    const policy_box = try Minifier.buildRenamePolicy(arena, module, .{
        .mangle_external_bindings = options.mangle_external_bindings,
    }, false);

    // Step 4: usage counts. Shared helper with the real minifier so rank
    // ordering is byte-identical.
    var uses = try Minifier.computeSymbolUsage(arena, module);
    defer uses.deinit(arena);

    // Step 5: reserved name set. Language keywords + every non-renameable
    // symbol's original name — the latter mirrors MinifyRenamer's
    // `reserveUnrenamedSymbolNames`, so the estimator doesn't pick a
    // short name that would collide with an un-renamed symbol.
    var reserved = try Renamer.computeReservedNames(arena);
    for (module.symbols.items, 0..) |*sym, i| {
        // Tombstones never print, so their names must not enter the
        // reserved set. (They are "not renameable" in the active-module
        // sense, but treating them like an unrenamed live symbol here would
        // reserve a short name and inflate the estimate.)
        if (sym.flags.is_retired) continue;
        if (!isRenameable(@intCast(i), sym, policy_box, options)) {
            try reserved.put(arena, sym.original_name, {});
        }
    }

    // Step 6: build the renamer the Printer will route every identifier
    // through. The cheap path uses a `LengthRenamer` that emits
    // 'x'-filled slices of the right length, except for the module-scope
    // and pinned symbols whose real names the scope-local wrapper
    // reserves; the full-minify path uses the production `MinifyRenamer`
    // directly so the buffered output can be gzipped for an exact
    // `total_gz`.
    const base_renamer: *const Printer.Renamer = if (options.use_full_minify)
        try buildMinifyRenamer(arena, module, &uses, reserved, use_counts_box, policy_box)
    else
        try buildLengthRenamer(arena, module, &uses, reserved, use_counts_box, policy_box, options);

    // Optional scope-local wrapping. Mirrors Minifier.printWithRenamer.
    // ScopeLocalRenamer produces real canonical names for locals/params;
    // their lengths match what a real minify run produces, so byte
    // counts stay accurate on either path.
    var active_renamer: *const Printer.Renamer = base_renamer;
    if (options.scope_local_rename) {
        const scope = try Minifier.ScopeLocalRenamer.init(arena, module, base_renamer, policy_box, &reserved);
        active_renamer = &scope.ren;
    }

    // Step 5: Printer set up identically to the real minify's minimum
    // configuration (whitespace + identifier + syntax minification on,
    // tree-shaking from options). `sort_declarations` is handled by the
    // per-decl loop below.
    var printer = Printer.init(arena, .{
        .minify_whitespace = true,
        .minify_identifiers = true,
        .minify_syntax = true,
        .tree_shaking = if (options.sort_declarations) false else options.tree_shaking,
        .renamer = active_renamer,
    }, module.symbols.items);

    var result = EstimateResult{
        .total_min = 0,
        .total_gz = 0,
        .per_function = .empty,
        .per_decl = .empty,
    };

    // The full-minify path keeps every decl in the same buffer so the
    // accumulated bytes can be gzipped once at the end. The cheap path
    // clears the buffer between decls — its total is summed from the
    // per-decl sizes. Both produce identical per-decl byte counts; the
    // printer's `needs_space` flag is always false at decl boundaries
    // (each top-level decl ends with `;` or `}` which clears it), so
    // accumulation is byte-equivalent to the clear-and-print pattern.
    const accumulate = options.use_full_minify;

    // Directives first (enable/requires/diagnostic).
    for (module.directives.items) |dir| {
        const before: u32 = @intCast(printer.buf.items.len);
        if (!accumulate) printer.buf.clearRetainingCapacity();
        try printer.printDirective(dir);
        const after: u32 = @intCast(printer.buf.items.len);
        const size: u32 = if (accumulate) after - before else after;
        result.total_min += size;
    }

    // Declarations. When sort_declarations is on, use Minifier's sort
    // helper (already filters to live decls); otherwise iterate the module's
    // order, pre-filtering dead decls under tree_shaking — matches
    // Printer.printModule's behaviour. Pre-filtering (rather than skipping
    // inside the loop) lets `printDecls` own the clear/print/measure loop.
    const decl_list: []const Ast.Decl = if (options.sort_declarations)
        try Minifier.sortDeclarations(arena, module)
    else if (options.tree_shaking)
        try liveDecls(arena, module.declarations.items, liveness)
    else
        module.declarations.items;

    var sink_state = EstimateSink{ .arena = arena, .result = &result };
    try printer.printDecls(decl_list, .{
        .ctx = &sink_state,
        .onDecl = EstimateSink.onDecl,
        .accumulate = accumulate,
    });

    if (accumulate) {
        // Ground-truth gzip on the actual minified bytes. Falls back to
        // the heuristic on compress failure so callers keep a usable
        // figure even if the codec misbehaves.
        result.total_gz = gzipSize(arena, printer.buf.items) catch estimateGz(result.total_min);
    } else {
        result.total_gz = estimateGz(result.total_min);
    }
    return result;
}

// =========================================================================
// Internals
// =========================================================================

/// Filter `decls` to those whose declared symbol is live. Mirrors the inline
/// tree-shake skip the estimator's decl loop used to do (which matched
/// Printer.printModule's behaviour under tree_shaking), materialized into a
/// fresh slice so `Printer.printDecls` can walk a pre-filtered list.
fn liveDecls(arena: Allocator, decls: []const Ast.Decl, liveness: Liveness) ![]const Ast.Decl {
    var live: std.ArrayList(Ast.Decl) = .empty;
    for (decls) |decl| {
        if (Dce.isDeclarationLive(decl, liveness)) try live.append(arena, decl);
    }
    return live.items;
}

/// `Printer.PerDeclSink` implementation: accumulates per-decl and per-function
/// byte sizes into the `EstimateResult` as `printDecls` walks the (already
/// sorted/filtered) declaration list.
const EstimateSink = struct {
    arena: Allocator,
    result: *EstimateResult,

    fn onDecl(ctx: *anyopaque, decl: Ast.Decl, size: u32) Allocator.Error!void {
        const self: *EstimateSink = @ptrCast(@alignCast(ctx));
        self.result.total_min += size;

        const name_ref = decl.nameRef();
        if (name_ref.isValid()) {
            try self.result.per_decl.put(self.arena, name_ref, .{ .min = size });
            if (decl == .function) {
                try self.result.per_function.put(self.arena, name_ref, .{
                    .min = size,
                    .gz = estimateGz(size),
                });
            }
        }
    }
};

fn isRenameable(idx: u32, sym: *const Ast.Symbol, policy: *const RenamePolicy, options: Options) bool {
    // A retired tombstone is not in the active module: it must not be
    // ranked (a stale use count would consume a slot) or printed.
    if (sym.flags.is_retired) return false;
    if (policy.mustNotRename(@fromBackingInt(@intCast(idx)))) return false;
    if (sym.flags.is_entry_point) return false;
    if (sym.kind == .builtin or sym.kind == .override) return false;
    if (sym.flags.is_external_binding and !options.mangle_external_bindings) return false;
    return true;
}

fn estimateGz(min: u32) u32 {
    return @intFromFloat(@as(f32, @floatFromInt(min)) * gz_ratio);
}

const LengthRenamer = struct {
    /// Exact bytes for the symbols whose *names* matter, not just their
    /// lengths: module-scope declarations and pinned symbols, which are
    /// exactly what the scope-local wrapper reserves. Null for candidates
    /// — the wrapper overrides those before they print, so a shared
    /// placeholder of the right length is enough.
    sym_names: []const ?[]const u8,
    /// Byte length of the name the real renamer would assign (or of the
    /// original name, for symbols it leaves alone). Used for every symbol
    /// `sym_names` does not materialise.
    sym_lengths: []const u32,
    scratch: []const u8,
    ren: Printer.Renamer,
};

fn lengthRenamerNameFor(ptr: *const anyopaque, ref: Ast.SymbolIndex) []const u8 {
    const self: *const LengthRenamer = @ptrCast(@alignCast(ptr));
    if (!ref.isValid()) return "";
    const idx = ref.index();
    if (idx >= self.sym_lengths.len) return "";
    if (self.sym_names[idx]) |name| return name;
    const len = self.sym_lengths[idx];
    if (len == 0) return "";
    return self.scratch[0..len];
}

/// Build the cheap path's renamer: byte lengths for every symbol, plus the
/// materialised names of module-scope declarations and pinned symbols — the
/// names the scope-local wrapper reserves. Allocates rank/length/name
/// arrays in `arena` and returns a pointer suitable for plugging into
/// `Printer.Options.renamer`.
fn buildLengthRenamer(
    arena: Allocator,
    module: *Ast.Module,
    uses: *const std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32),
    reserved: std.StringHashMapUnmanaged(void),
    use_counts: *const UseCounts,
    policy: *const RenamePolicy,
    options: Options,
) !*const Printer.Renamer {
    // Rank renameable symbols by use_count DESC, breaking ties on
    // symbol index ASC. Same rule as MinifyRenamer.allocateSlots, with
    // the accumulate-use-counts step inlined: parser Pass 2 populated
    // the per-symbol entries in `use_counts.counts`, and
    // `computeSymbolUsage` adds references the parser didn't walk
    // (e.g., function-name call sites). Their sum is the quantity the
    // real renamer ranks against.
    const RankedSym = struct { idx: u32, count: u32 };
    var ranked: std.ArrayList(RankedSym) = .empty;
    for (module.symbols.items, 0..) |*sym, i| {
        if (!isRenameable(@intCast(i), sym, policy, options)) continue;
        const ref: Ast.SymbolIndex = @fromBackingInt(@intCast(@as(u32, @intCast(i))));
        const uses_delta = uses.get(ref) orelse 0;
        const pass2_count: u32 = if (i < use_counts.counts.len) use_counts.counts[i] else 0;
        const total_count = pass2_count + uses_delta;
        if (total_count == 0) continue;
        try ranked.append(arena, .{ .idx = @intCast(i), .count = total_count });
    }
    std.mem.sort(RankedSym, ranked.items, {}, struct {
        fn lessThan(_: void, a: RankedSym, b: RankedSym) bool {
            if (a.count != b.count) return a.count > b.count;
            return a.idx < b.idx;
        }
    }.lessThan);

    // Per-rank lengths via the shared helper. Same skip-reserved-word
    // policy as MinifyRenamer.assignNames.
    var reserved_local = reserved;
    const rank_lengths = try arena.alloc(u32, ranked.items.len);
    Renamer.estimateRenameLength(&reserved_local, rank_lengths);

    // Per-rank sequence indices through the same walk, so
    // `numberToMinifiedName(rank_indices[rank])` is the exact name the
    // real renamer assigns that rank.
    const rank_indices = try arena.alloc(u32, ranked.items.len);
    Renamer.estimateRenameIndices(&reserved_local, rank_indices);

    // Per-symbol byte lengths. Non-ranked symbols (unused, non-
    // renameable) print their original name, so use its byte length.
    const sym_lengths = try arena.alloc(u32, module.symbols.items.len);
    const sym_names = try arena.alloc(?[]const u8, module.symbols.items.len);
    @memset(sym_names, null);
    for (module.symbols.items, 0..) |*sym, i| {
        sym_lengths[i] = @intCast(sym.original_name.len);
    }
    for (ranked.items, 0..) |rs, rank| {
        sym_lengths[rs.idx] = rank_lengths[rank];
    }

    // Materialise the names the scope-local wrapper reserves: every
    // module-scope declaration (never a wrapper candidate) and every
    // pinned symbol. The wrapper skips those base names when it hands out
    // canonical names, so a placeholder that answers a different name
    // moves the canonical sequence and undercounts. Candidates (params
    // and body locals) are overridden before they print and keep the
    // placeholder.
    var globals: std.AutoHashMapUnmanaged(u32, void) = .{};
    for (module.declarations.items) |decl| {
        const ref = decl.nameRef();
        if (ref.isValid()) try globals.put(arena, ref.index(), {});
    }
    var rank_of: std.AutoHashMapUnmanaged(u32, u32) = .{};
    for (ranked.items, 0..) |rs, rank| {
        try rank_of.put(arena, rs.idx, @intCast(rank));
    }
    var name_buf: [16]u8 = undefined;
    for (module.symbols.items, 0..) |*sym, i| {
        const idx: u32 = @intCast(i);
        if (sym.flags.is_retired) continue;
        if (!globals.contains(idx) and isRenameable(idx, sym, policy, options)) continue;
        if (rank_of.get(idx)) |rank| {
            const name = Renamer.numberToMinifiedName(&name_buf, rank_indices[rank]);
            sym_names[i] = try arena.dupe(u8, name);
        } else {
            // Unranked: `MinifyRenamer` answers the original name.
            sym_names[i] = sym.original_name;
        }
    }

    // Scratch buffer the LengthRenamer slices into. Content is
    // irrelevant — Printer.emit just appends bytes and emitSpace
    // adjacency depends on token state, not identifier content.
    var max_len: u32 = 1;
    for (sym_lengths) |len| {
        if (len > max_len) max_len = len;
    }
    const scratch = try arena.alloc(u8, max_len);
    @memset(scratch, 'x');

    const length_renamer = try arena.create(LengthRenamer);
    length_renamer.* = .{
        .sym_names = sym_names,
        .sym_lengths = sym_lengths,
        .scratch = scratch,
        .ren = undefined,
    };
    length_renamer.ren = .{
        .ptr = @ptrCast(length_renamer),
        .nameForSymbolFn = &lengthRenamerNameFor,
    };
    return &length_renamer.ren;
}

/// Build the full-minify path's renamer — the production
/// `MinifyRenamer`, configured exactly like `Minifier.minify` does.
/// `use_counts` is the per-call seeded copy from `estimate`;
/// `rename_policy` is the per-call policy. Neither outlives the
/// estimator run, so the cached module stays pristine.
fn buildMinifyRenamer(
    arena: Allocator,
    module: *Ast.Module,
    uses: *const std.AutoHashMapUnmanaged(Ast.SymbolIndex, u32),
    reserved: std.StringHashMapUnmanaged(void),
    use_counts: *UseCounts,
    rename_policy: *const RenamePolicy,
) !*const Printer.Renamer {
    const r = try arena.create(Renamer.MinifyRenamer);
    r.* = Renamer.MinifyRenamer.init(arena, module.symbols.items, reserved);
    r.setSideTables(use_counts, rename_policy);
    r.accumulateSymbolUseCounts(uses);
    try r.allocateSlots();
    try r.reserveUnrenamedSymbolNames();
    try r.assignNames();
    r.renamer.ptr = @ptrCast(r);
    return &r.renamer;
}

/// gzip-encode `data` and return the compressed byte count. Used by the
/// full-minify path so `total_gz` reflects ground-truth compression of
/// the actual minified text instead of the cheap-path heuristic.
fn gzipSize(arena: Allocator, data: []const u8) !u32 {
    const flate = std.compress.flate;
    // Output capacity: gzip's worst case for incompressible data is
    // input + ~5 bytes per 64KB block + 18 bytes header/footer. A
    // generous `2 * len + 256` fits everything plus the empty-block
    // edge case.
    const out_capacity: usize = @max(data.len * 2 + 256, 256);
    const out_buf = try arena.alloc(u8, out_capacity);
    var out_w: std.Io.Writer = .fixed(out_buf);
    const deflate_buf = try arena.alloc(u8, flate.max_window_len);
    var deflate_w = try flate.Compress.init(&out_w, deflate_buf, .gzip, flate.Compress.Options.default);
    try deflate_w.writer.writeAll(data);
    try deflate_w.finish();
    return @intCast(out_w.end);
}

// =========================================================================
// Tests
// =========================================================================

test "estimate: empty module produces zero total" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Lexer = @import("Lexer.zig");
    const Parser = @import("Parser.zig");

    const source: [:0]const u8 = "";
    const tokens = try Lexer.tokenize(a, source);
    var parser = try Parser.init(a, source, tokens);
    const module = try parser.parse();

    const result = try estimate(a, module, .{});
    try std.testing.expectEqual(@as(u32, 0), result.total_min);
    try std.testing.expectEqual(@as(u32, 0), result.total_gz);
}

test "estimate: total_gz is 35% of total_min" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Lexer = @import("Lexer.zig");
    const Parser = @import("Parser.zig");

    const source: [:0]const u8 = "fn main() {}";
    const tokens = try Lexer.tokenize(a, source);
    var parser = try Parser.init(a, source, tokens);
    const module = try parser.parse();

    const result = try estimate(a, module, .{});
    const expected: u32 = @intFromFloat(@as(f32, @floatFromInt(result.total_min)) * gz_ratio);
    try std.testing.expectEqual(expected, result.total_gz);
}
