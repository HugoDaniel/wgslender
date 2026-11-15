# Documentation comments in LSP hover and completion — design

Date: 2026-11-15
Status: approved in conversation (owner made the four scope decisions below)

## Intent

A shader author who annotates a function with a comment block expects `K`
(hover) in their editor to show that annotation, the way every other language
server does. Today `wgslender-lsp` shows only a fenced signature:
`fn scale(v: f32) -> f32`. The comments the author already wrote are invisible
to the server — nothing in the tree reads them.

Two surfaces consume the same text: hover (the whole point) and completion
(the same description in the popup, as decided).

## Scope

- Hover for **every top-level declaration** — function, struct, const, override,
  var, alias — and for **struct fields**.
- Completion items for **functions** carry the same text as documentation.
- Both transports (native `lsp-kit` and WASM manual-JSON) must emit it, and the
  existing byte-parity tests must stay green.

## Non-goals

- No markdown/Doxygen interpretation: `@param`, `@return` and friends reach the
  client as text (markdown-styled, not parsed into fields).
- No documentation for parameters, locals, or builtins beyond what exists today.
- No `//!` module documents: an inner module comment is not a declaration's doc.
- No change to the const/keyword highlighting work — that is a client grammar
  problem, documented separately (see "Const highlighting" below).

## Decisions taken by the owner

1. **Which declarations**: all top-level declarations plus struct fields.
2. **Attachment**: strict adjacency — only a single newline may separate the
   comment block from the declaration. A blank line breaks the attachment.
3. **Completion**: yes, the same text on function completion items.
4. **Const highlighting** (item 1 of the original request) is **not** an LSP
   change: it lands as local Helix configuration, no repo edits.

## What the comment block is

Attached comment text is the run of comments immediately above the declaration's
first token, where "immediately" means: between the end of the comment block and
the declaration's first token there is whitespace containing **at most one
newline**. Trailing spaces/tabs are allowed on either side of that newline.

Recognised comment shapes:

| Source | Text contributed |
|---|---|
| `// text` | `text` |
| `/// text` | `text` |
| `/** ... */` | block body, per-line `*` prefixes removed |
| `/* ... */` | block body, per-line `*` prefixes removed when present |

`//! ...` is a module-inner comment: a run containing one stops there and does
not contribute.

Stripping rules:

- A line comment contributes its text after the slashes and one optional space.
- A block comment contributes its body between `/*` and `*/`; on each body line
  leading whitespace, a single `*`, and one optional space are removed; leading
  and trailing blank lines are dropped.
- The result is joined with `\n`. A block that strips to whitespace only is not
  documentation.

## Why this lives in `src/`, not `lsp/`

The extractor is a pure function over source bytes — the same shape as
`src/StableId.zig`, `src/Edits.zig` and `src/SourceMap.zig`, which the LSP tree
consumes through `@import("wgslender")`. Keeping it in `src/` means unit tests
run in the core tier, and a future CLI/reflect surface can reuse it without
reaching into the LSP tree.

## Interfaces

```zig
// src/DocComment.zig
/// The comment block attached to a declaration whose first token begins at
/// `decl_start`, with comment markers stripped. Null when nothing is attached.
pub fn attached(gpa: std.mem.Allocator, source: []const u8, decl_start: u32) !?[]u8
```

Callers own the returned buffer.

- `lsp/handler/hover.zig` calls it against the text in which the module's byte
  offsets are expressed: `PngineContext.assembledText(context) orelse author.text`.
  The declaration is found by symbol: `.decl_name`/`.ident` → the declaration
  whose `name` is that symbol; `.type_ref` → the struct declaration of that name;
  `.member_access` → the enclosing struct declaration's member symbol.
- `lsp/handler/completion.zig` calls it for function items only, against the same
  module-space text, in both the standalone and composed paths.

`Handler.CompletionItem` gains `documentation: []const u8 = ""` (markdown), and
both encoders emit it: `lsp/wire/editing.zig` (`appendCompletionItem`) and
`lsp/lspkit/editing.zig` (`toLspKitCompletionItems`).

## Rendering rule in hover markdown

Ruled by the architect (Kimi K3.1 Pro, 2026-11-15): **preserve the author's line
breaks.**

- Signature fence first, then a blank line, then the documentation (the VS
  Code / TypeScript convention, and what `fenced` already produces).
- Line endings normalise to `\n`. Blank lines in the doc text stay paragraph
  separators; a single newline between two text lines becomes a markdown hard
  break (`  \n`) so a wrapped doc comment keeps its shape instead of folding.
  The hard-break conversion is hover formatting only — the stripped text itself
  is unchanged.
- `@param` and friends stay literal text; no Doxygen interpretation.
- Backticks are a hazard: a run of three or more in a comment would open or close
  a fence in the middle of the prose. Such runs are escaped (each backtick
  prefixed with `\`) so the payload still satisfies `expectRenderableMarkdown`.
- Everything else goes through the existing `fenced` prose path, inheriting its
  `&` / `<` escaping.


## Const highlighting (recorded for the report, no repo change)

Measured on Helix 25.07.1: the client has no LSP semantic-token support at all
(`semanticTokens/full` appears nowhere in the `hx` binary), so `const` can only be
coloured by tree-sitter — where the `wgsl` language's pinned grammar paints
`const` as `variable`. The server already emits `const` as a `keyword` semantic
token, verified against a built binary at the tip of this branch.

Verified local fix (no rebuild, no repo edit): open `.wgsl` files as the `wesl`
language, whose grammar is the same upstream repo at a newer revision and whose
query contains `const`; and add `["const_assert" "alias"] @keyword` to that query
to fix `const_assert`, which is red even under `wesl`.

```toml
# ~/.config/helix/languages.toml
[[language]]
name = "wgsl"
file-types = []

[[language]]
name = "wesl"
file-types = ["wgsl", "wesl"]
```

```scheme
; ~/.config/helix/runtime/queries/wesl/highlights.scm — the shipped query plus:
["const_assert" "alias"] @keyword
```
