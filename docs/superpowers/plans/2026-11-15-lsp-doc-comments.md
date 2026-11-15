# Documentation comments in hover and completion — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `wgslender-lsp` show the comment block written above a declaration as hover prose and as completion documentation.

**Architecture:** A pure extractor in `src/DocComment.zig` returns the attached comment block with its markers stripped, given the source text and the declaration's first-token offset. `lsp/handler/hover.zig` feeds it the text that the analysed module's offsets are expressed in and appends the result to the existing fenced payload; `lsp/handler/completion.zig` attaches the same text to function items, carried to clients through both transports.

**Tech Stack:** Zig 0.16, `std.testing`, the repo's `zig build test` harness; LSP payloads go through `lsp/wire/editing.zig` (manual JSON, WASM) and `lsp/lspkit/editing.zig` (lsp-kit, native).

**Spec:** `docs/superpowers/specs/2026-11-15-lsp-doc-comments-design.md`

## Global Constraints

- Zig 0.16.0 — `zig build` only on obs-dev (`obs sh -c 'cd <worktree> && zig build test'`); prefix every obs shell with `ulimit -c 0`.
- `u32` for shader-bounded byte offsets (the codebase convention); `usize` only for slice indexing.
- Attached means: between the comment block's end and the declaration's first token there is whitespace with **at most one newline**. A blank line breaks attachment.
- Recognised: `//`, `///`, `/* */`, `/** */` (nesting aware). `//!` is module-inner and never attaches.
- Hover prose must satisfy `expectRenderableMarkdown` (`tests/hover_test.zig`): no `<` outside a fence, every fence closed.
- Both completion encoders must stay byte-compatible; their tests assert the JSON shape.
- Never hand-edit versions; never `git add -A`; commit at each task boundary in the repo's conventional style.

## Review Focus

- A comment block that ends on the same line as other code (`fn a() {} // note` then `fn b()`) must not attach to the next declaration — the extractor only walks whole lines above the declaration.
- A blank line between the comment and the declaration detaches it (owner's rule), and that must hold for `/** */` blocks, not only `//` runs.
- A `//!` line inside the run must stop the walk rather than being emitted as documentation.
- Hover for a symbol with no attached comment must be byte-identical to today's payload, so existing snapshot-style expectations keep passing.
- A composed (pngine) document must read the docs out of the *assembled* text, not the author's fragment, or offsets land on the wrong bytes.

---

### Task 1: `src/DocComment.zig` — the extractor

**Files:**
- Create: `src/DocComment.zig`
- Create: `tests/doc_comment_test.zig`
- Modify: `src/root.zig:56-74` (export) and `src/root.zig:520-545` (`_ = DocComment;`)
- Modify: `build.zig` — register `tests/doc_comment_test.zig` next to the other core tests

**Interfaces:**
- Produces: `pub fn attached(gpa: std.mem.Allocator, source: []const u8, decl_start: u32) !?[]u8` — the stripped comment text, caller owns the buffer; `null` when nothing is attached.

- [ ] **Step 1: Write the failing tests** in `tests/doc_comment_test.zig`

```zig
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

test "triple slash is stripped like a line comment" { /* "/// Text.\nfn f() {}" -> "Text." */ }

test "a blank line detaches the comment" { /* "// note\n\nfn f() {}" -> null */ }

test "doc block loses its star gutter" {
    const src = "/**\n * Multiplies a value.\n *\n *   @param v  the value\n */\nfn f() {}\n";
    // -> "Multiplies a value.\n\n  @param v  the value"
}

test "block comment with trailing spaces before the newline still attaches" {
    /* "/** doc */   \nfn f() {}" -> "doc" */
}

test "a comment on a line with code above does not attach" {
    /* "fn a() {} // trailing note\nfn b() {}" -> null at fn b */
}

test "a comment on the declaration's own line does not attach" {
    /* "/** doc */ fn f() {}" -> null */
}

test "module-inner comment stops the walk" {
    /* "//! module docs\n// real\nfn f() {}" -> null; and "// real\n//! inner\nfn f() {}" -> null */
}

test "nested block comment is consumed whole, not truncated" {
    /* "/* a /* b */ c */\nfn f() {}" -> non-null, contains "a" and "c" */
}

test "CRLF endings are stripped from the contributed lines" {
    /* "// doc\r\nfn f() {}" -> "doc" */
}

test "a comment that strips to nothing is not documentation" {
    /* "//\nfn f() {}" -> null ; "fn f() {}" at offset 0 with no comment -> null */
}

test "a // run above a block comment is one block, source order kept" {
    /* "// Header.\n/** Body. */\nfn f() {}" -> "Header.\nBody." */
}

test "a blank line inside a mixed run ends the block" {
    /* "// Header.\n\n/** Body. */\nfn f() {}" -> "Body." */
}
```

- [ ] **Step 2: Run them and see them fail** — `obs sh -c 'cd <worktree> && ulimit -c 0 && zig build test 2>&1 | tail -40'`; expect a compile error naming the missing module, or an assertion failure per case.

- [ ] **Step 3: Implement `src/DocComment.zig`.** `attached` walks backwards from `decl_start`:

  1. Skip spaces/tabs; require exactly one `\n` (accepting a preceding `\r`) and no second newline in the gap before it — otherwise `null`.
  2. Walk whole lines upwards: a line whose first non-space characters are `//` contributes (and `//!` stops the walk, contributing nothing); a line ending in `*/` (after trailing-space skip) opens a nested-aware backwards scan to its `/*` and contributes the block, after which the walk continues with the same adjacency rule.
  3. Strip as the spec's table says, join with `\n`, and return `null` when the result is whitespace-only.

  Split the marker-stripping into its own non-public helper so the body stays readable.

- [ ] **Step 4: Run the tests and see them pass** — same command; expect `N/M steps succeeded; N/N tests passed`.

- [ ] **Step 5: Commit**

```bash
git add src/DocComment.zig tests/doc_comment_test.zig src/root.zig build.zig
git commit -m "feat(lsp): extract the comment block attached to a declaration"
```

### Task 2: hover shows the attached documentation

**Files:**
- Modify: `lsp/handler/hover.zig` — `hoverForContexts` (text selection), `nodeHover` (per-node doc), new `declForSymbol`
- Test: `tests/hover_test.zig`

**Interfaces:**
- Consumes: `DocComment.attached` (Task 1); `PngineContext.assembledText(context) ?[]const u8` (`lsp/handler/pngine_context.zig:346`).
- Produces: `fn declForSymbol(module: *const Ast.Module, sym: Ast.SymbolIndex) ?Ast.Decl` and, inside `nodeHover`, doc text appended through `fenced(gpa, code, prose)`.

- [ ] **Step 1: Write the failing tests** in `tests/hover_test.zig`

```zig
test "hover: a function shows its // documentation" {
    const source: [:0]const u8 = "// Doubles the value.\nfn scale(v: f32) -> f32 { return v * 2.0; }";
    // hover on "scale": contents contain "```wgsl", "fn scale(", and "Doubles the value."
}

test "hover: a /** */ block shows its body without the star gutter" {
    const source: [:0]const u8 =
        "/**\n * Multiplies a value by two.\n *\n *   @param v  the value\n */\nfn scale(v: f32) -> f32 { return v * 2.0; }";
    // contents contain "Multiplies a value by two." and "@param v" and no line consisting only of "*"
}

test "hover: a blank line above the declaration means no documentation" { /* "// note\n\nfn f() {}" -> no "note" */ }

test "hover: struct, const and struct field show documentation" {
    // struct: "// A material.\nstruct M { x: f32 };" -> hover on the type ref M
    // const:  "// The limit.\nconst LIMIT: f32 = 4.0;" -> hover on LIMIT
    // field:  "struct M {\n  // Red channel.\n  r: f32,\n}" -> hover on `r` in `m.r`
}

test "hover: an undocumented declaration is unchanged" {
    // existing payload equality is covered by the current tests; add one that asserts
    // the contents equal the fence alone (no trailing blank line)
}
```

Every one of these also calls `expectRenderableMarkdown`.

- [ ] **Step 2: Run and see them fail** — the new tests must fail on the missing text, not on a compile error.

- [ ] **Step 3: Implement.** In `hoverForContexts`, compute `const module_text: []const u8 = PngineContext.assembledText(context) orelse author.text;` and pass it into `nodeHover`. In `nodeHover`, for `.ident`/`.decl_name` with a valid symbol, for `.type_ref`, and for `.member_access`, resolve the owning declaration **by symbol identity** (`declForSymbol`: the declaration whose `name` is that symbol; for a field, the enclosing struct declaration's member), never by hovered-token offset or name-only lookup, and only for module declarations and struct members — never locals or parameters.

  The start offset is `decl.declSpan().start` for a declaration; for a struct member it is the member's first attribute `@` offset when it has attributes, otherwise its name symbol's `loc`.

  The doc text becomes the `prose` argument of `fenced`, after the hover-only formatting the spec fixes: `\n` line endings, single newlines between text lines converted to markdown hard breaks (`  \n`), blank lines kept as paragraph separators, and any run of three or more backticks escaped so it cannot open a fence. `hoverForContexts` already frees `found.contents`.


- [ ] **Step 4: Run the hover tests and the full suite** — `zig build test`; expect all green.

- [ ] **Step 5: Commit**

```bash
git add lsp/handler/hover.zig tests/hover_test.zig
git commit -m "feat(lsp): show attached documentation comments on hover"
```

### Task 3: completion items carry the documentation

**Files:**
- Modify: `lsp/handler/completion.zig:19` (`CompletionItem.documentation`), the standalone and composed function-item builders, and add `freeCompletionItems`
- Modify: `lsp/native/editing.zig:25` and `lsp/wasm/editing.zig:22` — call the new free helper instead of `gpa.free(items)`
- Modify: `lsp/wire/editing.zig:42` (`appendCompletionItem`) and its test at `:288`
- Modify: `lsp/lspkit/editing.zig:37` (`toLspKitCompletionItems`) and its test at `:257`
- Test: `tests/completion_test.zig` (and any test that frees a completion slice)

**Interfaces:**
- Consumes: `DocComment.attached` (Task 1), `PngineContext.assembledText`.
- Produces: `Handler.CompletionItem` with `documentation: []const u8 = ""`; `pub fn freeCompletionItems(gpa: std.mem.Allocator, items: []CompletionItem) void` which frees each non-empty `documentation` then the slice; JSON `documentation` as `{"kind":"markdown","value":…}` emitted only when non-empty, so undocumented items stay byte-identical.

- [ ] **Step 1: Write the failing tests** — a documented function's completion item has non-empty `documentation` containing the doc text; an undocumented function's is `""`; `appendCompletionItems` emits the markdown object only for the documented item; `toLspKitCompletionItems` produces the same JSON through lsp-kit.

- [ ] **Step 2: Run and see them fail.**

- [ ] **Step 3: Implement** — add the field, populate it for `.function` items in both the standalone and composed paths from the module-space text. Ownership is explicit because both transports free only the item slice today: allocate the text, and free it through `freeCompletionItems`, which every caller and every test must use. In the composed merge, identical documentation merges normally and conflicting documentation is **omitted** rather than taking the first root's text.

- [ ] **Step 4: Run the suite** — `zig build test`.

- [ ] **Step 5: Commit**

```bash
git add lsp/handler/completion.zig lsp/native/editing.zig lsp/wasm/editing.zig lsp/wire/editing.zig lsp/lspkit/editing.zig tests/completion_test.zig
git commit -m "feat(lsp): carry documentation comments on function completion items"
```


### Task 4: accept it on the real server

**Files:** none in the repo (probe files live outside it, under the worktree's parent `probe/`).

- [ ] **Step 1: rebuild** — `obs sh -c 'cd <worktree> && ulimit -c 0 && zig build lsp'`.
- [ ] **Step 2: drive a session** — over framed JSON-RPC, open a shader whose function carries a `/** */` block, then:
  - `textDocument/hover` on the function name, on a struct type ref, on a struct field, and on a const: each `contents.value` must contain both the fence and the comment text, and no `*` gutter line.
  - `textDocument/hover` on a function whose comment is separated by a blank line: unchanged payload.
  - `textDocument/completion` at a global position: the documented function's item carries `documentation`.
- [ ] **Step 3: pngine composition** — repeat hover in a project with a `.sjon`-driven fragment whose function is documented in the assembled unit; the text must come from the assembled source (a comment that exists only in the fragment shows for the fragment's function).
- [ ] **Step 4: report** — paste the actual payloads into the run's report; no claim without the JSON.

## Self-review notes

- Spec coverage: extractor (T1), hover for all declarations and struct fields (T2), completion documentation through both transports (T3), acceptance on the built binary including composed projects (T4). Non-goals are not implemented anywhere.
- Types are consistent: `attached` returns `!?[]u8` and every caller frees it; `CompletionItem.documentation` is `[]const u8 = ""` and both encoders skip empty.
- The const/keyword item is out of scope by the design doc's own section; it needs no task.
