# Changelog

All notable changes to wgslender are recorded here. The project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- **Sorted output keeps the module's directives.** `sortDeclarations` and
  `compile` print a sorted declaration list, and `enable`, `requires` and
  `diagnostic` are not declarations, so they were dropped: a shader that
  uses `f16` came out without `enable f16;` and no longer compiled. Both
  now print the directives first, as the unsorted output does. **Sorted and
  compiled output changes** for shaders that carry directives. Tested in
  `tests/regression_test.zig` and `tests/compile_text_test.zig`.

## [1.7.0] — 2026-12-21

The Zig 0.17.1 line. Building from source now requires Zig 0.17.1
(`zigup 0.17.1`); the tree carries no 0.16 spellings and no deprecated
0.17 aliases. The full suite passes with the same counts as on 0.16.0
(387/387 steps, 5121/5121 tests), every build lane is green, and a
warm-cache `zig build test` provably executes its tests rather than
reusing an earlier run.

### Changed

- **Zig 0.16.0 → 0.17.1.** The whole codebase moves to the 0.17 APIs:
  `@fromBackingInt`/`@backingInt`, `Allocator.print`/`printSentinel`,
  `SafeAllocator`, `dupeSentinel`, `resolveAlloc`,
  `std.bit_set.Dynamic`, `std.lang.Optimize`, parallel-slice
  `@typeInfo` reflection, and the 0.17 build system
  (`addPassthruArgs`, `b.root`, `dependencyLazy`, `addFileArg2`,
  `addOptionPathUntracked`). `build.zig.zon` declares
  `minimum_zig_version = "0.17.1"` and `build.zig` asserts it at
  compile time. Test runs, the three source-tree generators and the
  CLI run step set `has_side_effects`, because 0.17 reuses an earlier
  run when nothing changed and `zig build test` could otherwise
  succeed without executing anything.
- **sjon is re-pinned from 1.8.0 to 1.9.0** (commit `c76fd388`), the
  Zig 0.17.1 line release. Zig 0.17 configures every declared
  dependency's `build.zig` — even lazy ones, even under `-Dlsp=false`
  — so the pin is load-bearing: no lane configures against a 0.16
  sjon.
- **lsp-kit is re-pinned from `ec325a3` (0.16 line) to upstream main
  `ec93c34e`**, which tracks 0.17 and LSP Specification 3.18. The
  bridge adapts: `Diagnostic.message` is now `string | MarkupContent`;
  wgslender publishes plain strings (wire-identical to before) and
  flattens incoming markup to its value. The exhaustive test tier
  submodule moves with the migration.

### Fixed

- **The validator's recursion walk no longer aborts the compiler on ordinary
  code.** `checkRecursiveFunctions` keys one call-graph entry per
  *reference*, so a function may carry any number of edges to one callee,
  and its walk takes one step per edge it consumes and one per frame it
  pops. The walk was bounded by `num_syms * (num_syms + 1)` and ended in
  `unreachable` — a bound taken from the symbol table that says nothing
  about either count. Two symbols give a bound of six, so seven steps were
  enough. A debug or ReleaseSafe build (`zig build`, every test root, the
  CLI built from source) aborted with `panic: reached unreachable code` in
  `dfsFunctionCycle`, exit 134, and printed no diagnostic: for
  `fn f(x: u32) -> u32 { return f(x)+f(x)+f(x)+f(x)+f(x)+f(x); }` (one to
  five calls answered `function 'f' is recursive`), for a mutual recursion
  whose closing call sits behind enough other calls, for the module a
  failed parse leaves behind when a parameter is named with a digit, and
  for `fn g() -> f32 { return 1.0; } fn f() -> f32 { return
  g()+g()+g()+g()+g(); }`, which is valid and not recursive. The last one
  reached minify as well: with `shorten_floats` and `minify_syntax` both on
  the pipeline runs the analyzer, so `--shorten-floats` died on that shader
  before printing anything. A ReleaseFast build left the `unreachable`
  undefined and did not abort; on every input tried it finished the walk.
  The bound is now the graph's own size, its edge count plus one frame per
  symbol, which the walk never exhausts in any build mode. **Behaviour
  changes** for exactly the inputs that aborted: they now return a result,
  `E0103` where there is a cycle and `valid` where there is none. Tested in
  `tests/validation_test.zig` and `tests/regression_test.zig`.

- **A parse error is reported before what the validator made of the
  recovery.** The validator runs on the module a failed parse leaves
  behind, and the parse errors were appended after its diagnostics. For a
  parameter named with a digit the recovered function swallows every
  declaration after it and comes out "recursive", so `function 'hash' is
  recursive` was the first diagnostic, ahead of `expected ')'` on the
  parameter: an author with a typo in a parameter name was told the
  function is recursive, and a caller that prints the first error printed
  that. `Parser.mergeErrorsInto`, the one merge behind every entry point
  (the CLI, the native and WASM LSP, `validate`, `analyze`, the pngine
  analysis), now puts the parse errors first. **Diagnostic order changes**
  for any source with both a parse error and a validator diagnostic: the
  parse errors lead, in the order the parser reported them, and the
  validator's follow in emission order. The order is deliberately not
  positional — that "recursive" diagnostic sits on the function's name,
  five bytes before the parameter — so a validator diagnostic that precedes
  a parse error in the file now follows it. The set of diagnostics is
  unchanged. Tested in `tests/validation_test.zig` and
  `tests/lsp_publish_diagnostics_test.zig`.

## [1.6.1] — 2026-11-21

A dependency refresh. The SJON parser is re-pinned from 1.7.0 to 1.8.0
(commit `88bb29b9`), and no other change ships: the `sjon.parse`,
`Ast`, `Parser`, `Lexer`, and `Binary` sources are byte-identical
between the two tags, so pngine project documents parse exactly as
before and every CLI, LSP, and library surface keeps its behaviour.
1.8.0's new host surface (`preload` schema handles, `validateAgainst`,
`HostResult.identities`) is not adopted.

### Changed

- **SJON pinned to 1.8.0.** The dependency now points at commit
  `88bb29b985d6efb486fb456db81381194936d0c5` through a commit archive URL,
  because tags are mutable and the commit is not. `.lazy = true` and
  `plugin-exec=false` are unchanged, so `-Dlsp=false` lanes still resolve
  neither `lsp_kit` nor SJON.

## [1.6.0] — 2026-11-15

The native CLI and the native LSP learn about shader projects: a pngine
program's WGSL lives in many files, and wgslender can now discover, assemble,
diagnose and edit those files as one module. The WASM surface gains two
experimental query APIs — `callShape` and `format` — and minify gains opt-in
float shortening. Every wire change in this release is additive; the
single-source package APIs keep their shape.

### Added

- **pngine projects: multi-file WGSL programs in the native CLI and native
  LSP.** A pngine project is an SJON document naming a program's shader
  modules and their parts. `--project` selects one document (a file, never a
  directory), `--root` picks one root inside it, and `--no-project` forces the
  old single-source reading. The CLI discovers the fragment graph, assembles
  it in dependency order with the project's directive hoisting mirrored, and
  the artifact commands (`minify`, `compile`, `reflect`) work on the selected
  root while `validate` and `lint` check every shader-module root the document
  contains, merging the composed diagnostics — a fragment lint is judged on
  the assembled module, not the fragment text. Diagnostics and source maps
  point back at the author's files, not the assembled text: minified output
  maps to author origins through the assembly and through minification. In
  the LSP, navigation, rename, completion and hover work across file parts,
  inline parts open as virtual documents, each file keeps its own editing
  view, and buffers overlay the project graph with assembled roots cached by
  content; the `pngine.enabled` setting (default true) turns project context
  off. Project support is compiled out of the WASM surfaces by design —
  `wasm`, `lib` and `lsp-wasm` never resolve SJON, and a build without the
  pngine dependency reports `--project` as unavailable instead of misreading
  a single file. `--project`, `--root` and `--no-project` are CLI-only flags
  that can never become config-file keys, so a config file cannot change
  project identity. The experimental Zig API (`wgslender.Pngine`: `Store`,
  `Program`, `Assembled`, `assembleRoot`, `mapDiagnostics`, `remapSourceMap`)
  exposes discovery, assembly and mapping to library consumers; it is
  documented in `docs/pngine-api.md` and gated on the inercia corpus.

- **`callShape` — every call expression per function, with spans.**
  Reflection records which functions a body calls, deliberately without
  per-call offsets. Consumers that need to know which generated call an edit
  landed in, and what bytes each argument occupies, get a dedicated query:
  `callShapeToJson` on the native API and `wgslender_call_shape_json` on the
  WASM exports, wrapped as `callShape(source, { function })` in every npm
  package variant. Each call carries a `kind` (`user`, `builtin` or
  `constructor`), the callee's name and span, the whole-call span and each
  argument expression's span — nested calls included, all UTF-8 byte
  offsets. **Stability class: experimental** — the JSON shape may shift
  between versions. The parse-error discipline: functions the recovery
  parser kept are always answered, with `error` carrying
  `"parse errors: N"`; a total parse failure returns
  `{"functions":[],"error":"parse error"}`. The Go package pins both new
  guest exports in its ABI test.

- **`format` — the LSP's printer, everywhere.** `formatToJson` on the native
  API and the `wgslender_format_json` WASM export run the same
  content-preserving printer the language server uses for Format Document:
  whitespace and layout are normalized, nothing is tree-shaken, renamed or
  respelled, and the options factory behind it is shared with the minifier's
  formatting path. The npm wrapper is `format(source)` on every package
  variant; a malformed document comes back as `code === input` with `error`
  set, never an exception.

- **Minify gains `--shorten-floats` (from PR
  [#3](https://github.com/HugoDaniel/wgslender/pull/3), by 0xAozora).** Float
  literals that type analysis proves are used as f32 are respelled to their
  shortest round-trip digits. The option is opt-in and off by default, and it
  reached every ecosystem in one release: the CLI flag, the `shorten_floats`
  config key, npm's `configs.js`/`configs.d.ts`, Rust's `wgslender-core`
  options (with the `wgslender-macros` parser), and Go's `Options`.
  **Output bytes change** only for users who turn it on.

### Changed

- **Typing a comment or whitespace no longer re-lowers the enclosing block.**
  The incremental driver now gates on an edit confined to one inter-token
  trivia gap with an unchanged real-token stream: such an edit keeps the
  previous module, CST and symbol table, retokenizes only the edited gap,
  shifts spans behind a preflight pass and splices parse errors into a fresh
  list. Any gate mismatch cascades to the anchor path and then a full parse,
  so the shortcut is only ever taken when it is exact — the gate itself adds
  no extra lexing. A 200-keystroke comment burst measures two lexer calls per
  edit.

### Fixed

- **An edit inside a function body no longer reports the locals it replaced
  as unused.** The splice path is append-only: re-lowering a statement left
  the detached declarations in `module.symbols` with a use count of zero, and
  the reporting predicates only tested the use count — so every non-zero-delta
  edit inside a body flagged one W0001 per local, per keystroke, growing. The
  replaced declarations are now marked retired, and every reader that
  enumerates or looks up symbols filters the tombstones: the validator's
  unused and entry-point scans, DCE liveness, the lint rules that scan
  `module.symbols` directly, the minifier's slot allocation and name
  reservation (a tombstone could otherwise consume a rename slot or reserve a
  short name a live declaration needs), the rename estimator, stable ids,
  find-references and rename edits, and the LSP's completion, semantic
  tokens, inlay hints, code lens and call hierarchy. Tested in
  `tests/incremental_retire_test.zig` and extensions to the incremental,
  unused-warning and lint suites.

## [1.5.1] — 2026-09-29

### Fixed

- **The scope-local renamer reserves every name that can bypass it (issue
  #2).** With `scopeLocalRename` on, the wrapper never looked at a `for`
  loop's initialiser declaration, so the counter kept the name the ordinary
  renamer had given it and that name was never checked against the
  per-function `a, b, c` sequence; the reporter's shader printed
  `fn e(a:i32)->i32{let b=a*2;var c=0;for(var b=0;b<4;b++){c=c+b+b;}return c;}`,
  where the loop body reads the counter twice. Three more shapes shared the
  same missing reservation: a `let` initialiser (and nested loops, which
  multiply the collisions), a local pinned by `keep_names` that could land
  on a renamed parameter, and a function with 321 or more parameters and
  locals, whose 321st canonical name is `if`. The compiler's non-minify
  mode (`compile --no-mangle`) aliased a fallen-through local with a
  canonical name for the same reason. The wrapper now reserves every name
  that can bypass it — module-scope declarations, pinned symbols, and any
  declaration position its walk misses — before handing out any canonical
  name. Two fixed ceilings went with it: `allocCanonicalName` and the base
  renamer's `skipReservedNames` stopped after 256 consecutive reserved
  names, so 300 used module-scope constants panicked the wrapper and 260
  pinned names panicked the base renamer (and the LSP's
  `estimateRenameLength`, which shares the helper); both now walk the
  reserved set's own size, and the LSP's cheap size estimate materialises
  the names the wrapper really reserves instead of placeholders, moving its
  numbers toward the full mode's. **Output bytes change** for every
  scope-local or `compile` output whose functions contain a `for`
  initialiser — the counter takes a canonical name, and every later name in
  that function shifts by one — and for `--keep-names` with a pinned local.
  The reporter's shader is now part of `tests/collision_test.zig`, which
  compares the binding structure of source and output. Reported by sagacity
  ([#2](https://github.com/HugoDaniel/wgslender/issues/2)).

## [1.5.0] — 2026-09-11

Every change in this release is in reflection. Two of them change what
reflection writes in JSON schema v1 as well as v2, so a consumer that switches
on `kind` or byte-compares v1 output should read the entries marked ⚠.

### Added

- **Reflection reports each function's parameters and return type.** In JSON
  v2 every `functions[]` entry now carries `params`, an array of `{name,
  type}` objects with a `typeInfo` wherever reflection can describe the type
  (the array is empty for a function with no parameters), and `returnType`,
  which is `null` when the function has no `-> T` clause and otherwise comes
  with a `returnTypeInfo`. `nameMapped`, `typeMapped` and `returnTypeMapped`
  appear only when a renamer changed the text. Types are spelled as the source
  wrote them (`vec2f`, not `vec2<f32>`), because reflection does not run the
  validator. The signature is filled in whether or not the function is
  reachable from an entry point, so a shader fragment with no entry point
  still describes its functions. v1 output does not gain these keys. The npm
  types gain `ParamInfo`, the Go package gains `Param`, and the Rust crates
  pass the new keys through in the JSON they already return.

### Changed

- **A type name that reflection cannot resolve is reported as
  `{"kind":"unresolved","name":…}` (⚠ wire change, v1 and v2).** A name that
  matches no builtin type, no texture or sampler spelling and no struct in
  the module used to come back as `{"kind":"scalar","name":"Missing","size":0}`,
  which a consumer switching on `kind` could not tell apart from a real
  scalar. The new kind carries only the name, because no size or alignment
  was ever computed for it. A misspelling and a type declared in another file
  both land here, since reflection does not run the validator. Bindings are
  affected as well as the new function parameters. npm gains a `{ kind:
  "unresolved"; name: string }` member and Go gains `KindUnresolved`. In Rust,
  `wgslender-core`'s `TypeInfo` already maps an unfamiliar tag to
  `TypeInfo::Unknown`, so a shader carrying an unresolvable name still
  reflects without an error.

### Fixed

- **A function's `stableId` and `nameMapped` are filled in (⚠ wire change,
  v1 and v2).** A stable id is the name reflection gives a declaration that
  survives a reparse, which `nameOffset` and `declSpan` do not. Both fields
  existed on `FunctionInfo` and were never written, so a function that is not
  an entry point had no durable name at all. `functions[]` entries therefore
  gain a `stableId` key in v1 output too: it is additive, v1 already emitted
  `stableId` for bindings, struct fields and entry points, and the Go and
  TypeScript types already declared it optional on functions. `nameMapped` is
  omitted when it equals `name`, which is what the npm types always stated
  ("absent when no renamer was applied").
- **A pointer type keeps its explicit access mode when reflection spells it.**
  `ptr<storage, array<f32>, read_write>` came back as `ptr<storage,
  array<f32>>`, which is a different type (an omitted access mode defaults to
  `read`) and which contradicted the `access` field in the same type's
  `typeInfo`. The third argument is now written exactly when the source wrote
  one. This reaches type alias spellings as well as parameter types.

## [1.4.1] — 2026-08-26

### Fixed

- **The Rust crates build on Linux.** `wgslender-macros` is a proc-macro
  crate, which rustc links as a shared object, and `wgslender-sys` links the
  Zig-built `libwgslender.a` into it — but Zig's default for a static library
  is not position-independent code. On x86_64 that link died with `relocation
  R_X86_64_32 cannot be used against local symbol; recompile with -fPIC`
  ([#1](https://github.com/HugoDaniel/wgslender/issues/1)); on aarch64 GNU ld
  let it through with `DT_TEXTREL` stamped on the result, and lld refused it
  the same way. Every published version through 1.4.0 is affected, and
  nothing on macOS could show it, since Mach-O code is PIC whatever is asked
  for. The archive is now built with `-fPIC`, `zig build lib-pic-check`
  cross-builds it for both Linux targets and links it whole into a shared
  object with the lld rustc uses, and `cargo xtask check` runs that step. A
  prebuilt archive handed to `WGSLENDER_LIB_DIR` needs the same property.

## [1.4.0] — 2026-08-19

The first release since 1.2.2 for every package except the VS Code extension,
which shipped 1.2.3 and 1.3.0 on its own. npm, crates.io and the Go module
proxy therefore also pick up the two entries below this one — most notably
1.3.0's opt-in type-annotation inlay hints.

Four of the fixes below came in from outside: two from `pngine`'s corpus
mutation sweep (both were validator aborts on a one-byte corruption), one from
a `miniray` report, and one from a build pipeline that fed a shader path the
wrong bytes and was told they minified fine.

### Changed

- **Stray tokens at module scope are reported instead of silently skipped
  (⚠ behavior).** The module-scope loop consumed any token that could start
  neither a directive nor a declaration and said nothing about it. Consuming
  it is required — the CST is lossless, so every byte has to land in the tree
  — but staying silent meant arbitrary non-WGSL parsed clean: `export default
  "…"` (what Vite hands a plugin for a `?raw` import), an HTML page, or plain
  prose all produced zero diagnostics, an empty `code`, and a success exit
  code. A build pipeline fed the wrong bytes shipped an empty shader and was
  told it worked. The first token of each contiguous stray run is now an
  E0001 — per-run, because `export default "…"` is eight stray tokens and
  eight cascading errors bury the only useful position. A bare `;` is exempt:
  the grammar admits an empty global declaration, and `struct S { … };` puts
  one at module scope in a great many real shaders. Consequences: `validate`
  rejects inputs it used to accept, and `minify` returns the original source
  with an error where it used to return `""` with none — the same path parse
  errors already took. A differential sweep over all 12,275 corpus shaders
  found no shader whose valid/invalid verdict moved.

### Fixed

- **`--` in expression position parses as two minus signs.** WGSL has no
  prefix or infix decrement; `--` is a token only because the statement form
  `i--;` exists (§9.4). Everywhere else the lexer's maximal munch has to be
  undone — `two--one` is `two - (-one)`, and `two----one` is `two` minus three
  nested negations — and we were parsing neither. The `--` ended the enclosing
  expression early, so a shader whose `const` initializers contained one lost
  them, and every `const_assert` reading those consts then failed against a
  value we had invented. The token is now split in place at all three
  consumption sites (the unary chain, the additive binary level, and the
  template-argument unary leaf), with the same retag-and-bump discipline that
  already breaks a `>>` into two template closures — so the CST's raw token
  stream still sees one `--` and the byte-exact round trip holds. Statement-
  tail position (`--` followed by `;` or `)`) declines to split, because
  `i--;` and `for (…; …; i--)` reach that token through a full expression
  parse. Three false-positive diagnostics leave the corpus goldens (E0001,
  E0300, E0807); the differential sweep moves exactly two shaders, both
  invalid → valid.
- **A constructor with more than 256 arguments reports its culprit instead of
  trapping.** The overload engine attributed a whole-list unification failure
  to the last argument through a `u8` index, and an argument list is bounded
  only by the source. One flipped `)` in a large `array<vec3i, N>(…)` table
  literal merges hundreds of arguments into a single `vec3i(…)` call, which
  trapped the validator instead of reporting `requires 3 components, got
  1497`. The index is `u32` end to end now.
- **A member access applied like a function is `not_callable` instead of
  aborting the validator.** `s.v(1.0)` — one flipped byte in an otherwise
  valid shader — resolved the callee name to `""` and carried it into a type
  lookup that asserts a non-empty name. WGSL has no method calls, so the
  callee is as non-callable as any other non-identifier expression and now
  takes that arm; the type lookup also refuses an empty name outright.

### Documentation

- **`no-magic-numbers`' allowlist is documented as implemented.** The module
  doc claimed negation was allowed only for magnitude 1, and named an
  attribute-argument allowlist that nothing ever called — attribute arguments
  are exempt because the walk never descends into them, not because their
  names are checked. Both are replaced by the spelling table the rule actually
  consults. Behavior-neutral: diagnostics are byte-identical over a probe
  covering every allowlisted spelling, both signs, and each exempt context.

## [1.3.0] — 2026-08-09

Publishes the VS Code extension alone. The other packages are unchanged in
behavior apart from the LSP default below and stay where they are on their
registries; the version line moves everywhere because that is the rule this
repository keeps.

### Changed

- **Type-annotation inlay hints are now opt-in (⚠ behavior).** The LSP
  previously rendered inferred-type hints (`: f32` after untyped `let`s,
  result types on binary ops / calls / member and index expressions)
  whenever inlay hints were enabled — visual noise most users didn't ask
  for. The lane is now off by default and gated by the new
  `lsp.inlayHints.typeAnnotations` setting (`wgslender.json` and the
  VS Code extension both accept it). Const-value hints (computed array
  sizes) and the minify-size lane are unaffected — the latter keeps its
  own `lsp.minifyMode` gate. `lsp.inlayHints.enabled` remains the master
  switch over all lanes.

## [1.2.3] — 2026-08-09

Only the VS Code extension is published from this release; every other
package is byte-identical to 1.2.2 and stays there. The version moves
everywhere because one version line is the rule, not because the code did.

### Added

- **The VS Code extension has an icon.** The project wordmark, on a white
  rounded tile. The tile is what makes one file work in two places: on the
  marketplace's light listing it blends into the page and leaves the logo as
  drawn, and in VS Code's dark sidebar it appears and carries the mark, which
  a black-on-transparent logo could not.

## [1.2.2] — 2026-08-09

### Fixed

- **`wgslender-lsp` works from Node ESM and from browser bundlers.** The ESM
  entry resolved its default `.wasm` beside itself — a `file:` URL — and gave
  it to `fetch`, which refuses those under Node, so `initialize()` with no
  arguments threw instead of starting a language server. The CJS entry beside
  it had always read the file. Loading now follows the URL: read from disk for
  `file:`, fetched otherwise. The `node:` specifiers are assembled from parts
  rather than written literally, because esbuild targeting the browser fails
  the whole build on a literal `import('node:fs/promises')` — including this
  repository's own VS Code web extension, which bundles that file. Affects
  `wgslender-lsp` 1.2.1, its first published version; a browser never reaches
  the disk-reading branch.
- **The VS Code extension no longer ships its web-host smoke harness.**
  `scripts/**` is now in `.vscodeignore`, taking 13 KB of development gate out
  of every install, and the CC0 text is packaged so the marketplace has a
  licence to show.

## [1.2.1] — 2026-08-09

### Fixed

- **`docs.rs/wgslender` builds.** The 1.2.0 facade failed to document with
  `can't find crate for wgslender_macros`, while the other three crates were
  fine. Documenting a library needs only its dependencies' metadata, so
  nothing in this workspace linked on docs.rs and `wgslender-sys`'s build
  script emitted nothing there — correct until the facade re-exported a **proc
  macro**. Rustc *loads* a proc-macro dylib rather than reading its metadata,
  so that dylib links for real, and every symbol `wgslender-core` references
  has to resolve. Under `DOCS_RS` the build script now compiles a stub
  `libwgslender.a` whose symbols all `abort()`; documenting code does not run
  it, and the symbol list is read out of `wgslender-sys/src/lib.rs` so it
  cannot drift from what needs to resolve. No change to a real build: the stub
  exists only when `DOCS_RS` is set.

## [1.2.0] — 2026-08-09

### Added

- **Lint autofixes as editor quickfixes.** Fixable lint rules
  (`no-redundant-casts`, `no-useless-return`, `prefer-mix`, `no-self-assign`,
  `prefer-let-over-var`, `no-f16-without-extension`) previously showed a
  squiggle with no 💡 — their `Entry.fix` rewrite was only reachable through
  `lint --fix`. The LSP diagnostics bridge now converts the fix into a
  `lintFix` data payload (LSP coordinates), both transports round-trip it,
  and the code-action engine offers an `Apply autofix (CODE)` quickfix
  carrying the exact edit the CLI fixer applies. Wire note: diagnostics for
  fixable rules now include a `data` object with `kind: "lintFix"` — clients
  that ignore unknown `data` shapes are unaffected.

- **npm `minifyAndReflect(source, options?)`.** Wires the existing
  `wgslender_minify_and_reflect` WASM export (previously reachable only from
  Zig/C-ABI) into `_core.cjs` and all four JS entry shims. Returns
  `{ minify: MinifyResult, reflect: ReflectResult }` from a single WASM call
  that shares one parsed module and renamer, so `reflect`'s names are
  guaranteed consistent with `minify`'s output without a second parse. No
  WASM rebuild — the export already existed.
- **`wgslender/constInventory` LSP request + `Reflect.constInventory`.** A new
  WASM-LSP custom request (and the `Reflect.constInventory(arena, module) →
  []ConstInfo` façade behind it) surfaces every module-scope `const` with its
  name, scalar type, initializer text, declaration span, and a `liftable`
  flag. `liftable` is `false` when the const is referenced from a
  const-required position — an array element count, `@workgroup_size`,
  `const_assert`, a symbol-bearing attribute argument, an `override`
  initializer, or (transitively) another const whose value is itself
  const-required — so a consumer can tell which compile-time constants can be
  promoted to runtime uniforms without invalidating the module. Result shape:
  `{ uri, consts: [{ name, typ, value, liftable, span: { start, end } }] }`.
  Function-body positions are not scanned yet (v1). No WASM export or reflect
  wire change — the request rides the existing wasm LSP transport.
- **npm CLI `lint` and `compile` subcommands.** `npx wgslender lint [file]`
  and `npx wgslender compile -o out.wasm [file]` now work — previously both
  fell through to `minify` (`compile` even wrote minified WGSL text to the
  `-o` path instead of a `.wasm` binary). `lint` mirrors the native config/CLI
  merge (`--extends` / `--rule` / `--no-recommended` / `--fix`, `@wgslender/
  recommended` by default) and exits non-zero only on errors; `compile`
  reports syntax errors to stderr and exits 1 without writing output. No WASM
  rebuild — both call the existing `wgslender_lint` / `wgslender_compile`
  exports.
- **Generated npm config mirrors.** `packages/js-npm/configs.{js,d.ts}` are now
  generated from the Zig source of truth by `zig build gen-npm` (pack tables
  from `src/lint/configs.zig`, `lspSettingsSchema` minifier knobs from
  `src/options.zig`), and a freshness test (`tests/npm_generated_test.zig`)
  byte-compares the committed files against the generator so they can no
  longer drift silently. Fixing that drift, `wgslender/configs` now exports
  the advisory `@wgslender/minify` pack (its rules use `hint` severity), which
  was previously missing from the hand-maintained mirror.

- **One version line across every package, and a release script.**
  `zig build gen-version` stamps `src/root.zig`'s `pub const version` into
  every manifest (`build.zig.zon`, three `package.json`, and all four
  occurrences in `packages/rust/Cargo.toml`), with
  `tests/version_sync_test.zig` failing on drift.
  `zig build release-assets` (was `vscode-assets`, kept as an alias) writes
  both WASM modules into all five in-tree destinations from a single build.
  `./scripts/release.sh` runs the whole thing — stamp, rebuild, the Zig, Go,
  Rust and npm suites, a dependency-drift report — and ends with
  `git diff --exit-code`: because both WASM builds are byte-reproducible, a
  tree that moved means what was committed was stale.

### Changed

- **Go module path moved to GitHub (⚠ breaking for Go consumers).** The module
  was `git.hugodaniel.com/hugo/wgslender/packages/go`, which only resolved
  against the self-hosted remote. It is now
  `github.com/HugoDaniel/wgslender/packages/go`, so
  `go get github.com/HugoDaniel/wgslender/packages/go/wgslender` works against
  the public mirror. Existing importers must update their import paths; the
  package API itself is unchanged. Code emitted by `wgslgen` imports only the
  standard library and is unaffected.
- **`npm/wgslender-lsp` ships 137 commits of accumulated LSP work (⚠ behavior).**
  Its committed `wgslender-lsp.wasm` had gone stale since 2026-05-06: nothing
  in `build.zig` wrote to that directory and the package had no build script,
  so every LSP change since then was absent from the published package.
  Wire-visible among them: the new `wgslender/constInventory` request,
  semantic-token lengths corrected to UTF-16 code units, semantic tokens
  resolved via `NodeAtOffset` instead of whole-module name match, signature
  help backed by real builtin/function signatures, diagnostics carrying every
  configured lint pack rather than `@wgslender/minify` alone, the per-file
  lint result object, control bytes escaped in diagnostic JSON, and the new
  `E0700`–`E0703` uniformity codes. `zig build release-assets` now writes this
  copy, so it cannot recur.
- **`packages/rust` 0.1.0 → 1.1.0 (⚠ behavior).** The four crates join the
  shared version line. A `1.x` number is a semver promise of API stability;
  the crates are unpublished, so nothing breaks today, but breaking changes
  after the first publish will require `2.0.0`.
- **`npm/wgslender-vscode` 0.1.0 → 1.1.0 (⚠ behavior).** The extension's
  marketplace version joins the shared line and moves with core releases
  whether or not the extension itself changed.
- **LSP `serverInfo.version` is derived, not hardcoded.** Both transports read
  `wgslender.version` instead of a hand-edited literal. No observable change —
  both literals already read `1.1.0` — but the LSP can no longer misreport
  which build it is.
- **npm package moved to `packages/js-npm/`** (was `npm/wgslender/`). Published
  package name (`wgslender`) and public API are unchanged; only the in-repo
  path moved, so this affects local dev commands (`cd packages/js-npm && npm
  test`) and the `wgslender-vscode` extension's local `file:` dependency, not
  npm consumers.
- **Lint JSON schema (⚠ behavior):** the WASM/C-ABI `lint` / `lintAndFix`
  JSON payload changed from a bare diagnostics array `[...]` to a canonical
  per-file result object
  `{"diagnostics":[...],"errorCount":N,"warningCount":N,"fixableCount":N}`.
  The `WgslenderLintResult`/`WgslenderLintFixResult` C extern structs are
  unchanged (their `error_count`/`warning_count` u32s stay authoritative);
  `fixableCount` is new and rides only in the JSON. The npm `LintResult` /
  `LintFixResult` now expose `fixableCount`. The `wgslender lint --format
  json` CLI output is **unchanged** — its ESLint-style
  `{"results":[{"filePath",...}],...}` envelope now wraps the same shared
  object. The npm shipped wasm was rebuilt to match.
- **Compile diagnostics (⚠ behavior):** the `compile` artifact now surfaces
  syntax errors as real diagnostics instead of masking them. Previously a
  malformed shader made `Compiler.compile` return `error.OutOfMemory` (a CLI
  crash) and the JSON surface (WASM/C-ABI `compile`) collapsed every failure
  to `[{"message":"compile failed"}]`. Now `CompileResult` carries an
  `errors` list (mirroring `Minifier.Result`); the JSON `errors` array holds
  positioned diagnostic entries (`severity`/`message`/`code`/`line`/`column`),
  the same shape as validation; and `wgslender compile` prints those
  diagnostics to stderr and exits 1 **without writing an output file**. A real
  OOM still propagates. The npm `CompileResult.errors` type widens from
  `{ message }[]` to `DiagnosticInfo[]`.

### Infrastructure

- **`wgslender-sys` can be published.** Its build script reached three
  directories up for the Zig sources — a path that exists in this repository
  and in no `.crate` tarball — so a published crate would have failed its
  first build, and `cargo package` could only ever run with `--no-verify`.
  The sources are now vendored into the crate by `cargo xtask package` for the
  length of one packaging run and removed afterwards, and `build.rs` prefers a
  vendored tree over the repository when it finds one. The vendored set is four
  paths (`build.zig`, `build.zig.zon`, `src/`, `include/`) — 2.4 MB, 525 KB
  compressed — and verification now runs, which is the only thing that can
  prove the set is complete. **Consumers of the Rust crates need Zig 0.16.0 on
  `PATH`**; `WGSLENDER_LIB_DIR` still links a library you built yourself.
- **`zig build` takes `-Dlsp=false`.** It returns before declaring anything
  that needs `lsp_kit`, leaving `run`, `wasm` and `lib`. This exists because
  `b.lazyDependency` registers a lazy dependency and *then* returns null, so
  `zig build lib` fetched lsp-kit over the network and unpacked it into
  `zig-pkg/` beside the sources even though nothing in the library graph used
  it. `wgslender-sys` passes the flag, so building the static library needs no
  network and writes nothing next to the sources.

- **`external/` is no longer a set of git submodules.** Eight reference
  checkouts (gpuweb, eslint, vscode-extension-samples, naga, wgsl-analyzer,
  wgsl_reflect, lsp-client, lsp-kit) were tracked as submodules, so a
  `git clone --recursive` pulled several hundred MB of unrelated projects to
  build a WGSL minifier. They are kept for reading, not building, and are now
  gitignored — clone whatever you want to read into `external/`. The one
  script that consumed a checkout, `tests/cross_check.sh`, is manual, already
  exits 2 when it is absent, and now prints the clone command.

### Fixed

- **`zig build lsp` works from a release tarball.** lsp-kit was a `.path`
  dependency on a git submodule, and `git archive` — the basis of every
  GitHub source tarball — emits submodules as empty directories. Anyone
  building the LSP from a released archive got a missing-file error. It is
  now fetched by `.url` + `.hash`, pinned to the same upstream commit the
  submodule tracked. The submodule additionally carried a local one-line
  patch raising `@setEvalBranchQuota` inside lsp-kit's `MessageType`; that
  quota is a property of the comptime evaluation, so it now lives at our
  own instantiation site in `lsp/main.zig` and lsp-kit is unmodified
  upstream.
- **Format Document is content-preserving.** The LSP formatter ran the
  minifier pipeline with only whitespace/identifier minification disabled, so
  tree shaking silently *deleted* any declaration not yet reachable from an
  entry point, and syntax minification respelled literals (`1.0` → `1.`).
  Both are now off in the formatting path; formatting can never change what a
  document contains.
- **Settings changes refresh pull diagnostics (both LSP transports).** The
  server republished on the push channel after a `workspace/configuration`
  response, but VS Code consumes the pull model — stale pull results lingered
  until the next edit, so turning a lint rule off (`rules`), disabling
  diagnostics, or toggling `lsp.minifyMode` looked like it did nothing. Both
  transports now send `workspace/diagnostic/refresh`,
  `workspace/inlayHint/refresh`, and `workspace/codeLens/refresh` after
  applying a configuration response.
- **VS Code reflection sidebar rendered an error for every shader.** The
  provider `JSON.parse`d the `wgslender/reflect` payload, but both transports
  put it on the wire as a structured object — the parse threw and the view
  showed `Errors (1)` unconditionally. Same trap the reflect palette command
  already documents; the sidebar predated that fix.
- **VS Code minify status bar reacted to a settings section that doesn't
  exist** (`wgslender.minify`), so toggling `wgslender.lsp.minifyMode` never
  showed/hid the item until an editor switch. It now watches the whole
  `wgslender` section and computes the size with the user's configured minify
  options, so the number always matches what *Save Minified As* writes.
- **VS Code compile command ran without `sortDeclarations` /
  `scopeLocalRename`.** `cfg.get(key, true)` can never return `true` when
  `package.json` declares the key `default: false` — the manifest default
  wins over the code fallback — so the command silently diverged from the CLI
  `compile` subcommand (which always applies both before BPE). The
  compile-only defaults now resolve through `inspect()` and only an explicit
  user setting overrides them.
- **A lone surrogate no longer kills document sync in the VS Code
  extension.** `JSON.stringify` escapes an unpaired surrogate as `\ud800`,
  the Zig `std.json` parser inside the LSP wasm rejects the message, and the
  drop was silent — from then on every answer came from stale text. Both the
  in-process transport and the web Worker now replace lone-surrogate escapes
  with U+FFFD (same UTF-16 length, so incremental edit ranges stay aligned).
- **The three declared-but-inert VS Code settings now work.**
  `wgslender.lint.fixOnSave` applies the engine's `lintAndFix` as a save
  participant (the CLI's `lint --fix`); `wgslender.format.enable: false`
  actually disables formatting (client middleware); `wgslender.validate.strict`
  escalates warning diagnostics to errors on both the push and pull channels
  (the CLI's `validate --strict`). All three were advertised in the manifest
  and README but consumed nowhere.

- **Out-of-memory honesty (validator):** the type-resolution and
  constructor-inference paths no longer swallow allocation failures.
  `resolveType` / `lookupType`, the `resolve*Type` helpers, the vector/matrix
  shorthand parsers, and the bare-constructor element inference
  (`inferGenericCtorElement` / `inferArrayCtorType` / `ctorViaEngine`)
  previously returned `null` on OOM — indistinguishable from a genuine "type
  not found" — so under memory pressure a *valid* shader could be reported
  invalid with a fabricated diagnostic. These paths now surface
  `error.OutOfMemory`, which the validator propagates. Diagnostic *emission*
  stays best-effort by documented contract (`fmtError` degrades to the raw
  format string; `Diagnostic.add` drops the entry on OOM) but is verdict-safe:
  a dropped error still marks the result invalid, so OOM can never flip an
  invalid shader to valid. JSON / C-ABI / WASM surfaces are unaffected.
- **Bitwise operators** (`&` `|` `^`): invalid integer operand pairs that the
  validator previously accepted *silently* — mixed-sign (`1i & 1u`),
  width-mismatched (`vec3<i32> & vec2<i32>`), and scalar↔vector combinations —
  now report `E0201` instead of producing a typeless result with no diagnostic.
  Every valid pair keeps its exact result type. Part of routing operator
  type-checking through the shared overload engine.
- **Equality operators** (`==` `!=`): matrix operands (`m == m`) that the
  validator previously accepted *silently* — returning `bool` even though WGSL
  defines equality only on scalars and vectors — now report `E0201`
  ("requires scalar or vector operands"). Scalar/vector equality, including
  `bool` and `vecN<bool>` operands, is unchanged, as is the "requires
  compatible types" wording for mismatched scalar/vector pairs. Part of
  routing operator type-checking through the shared overload engine.
- **Additive operators** (`+` `-`): routed through the shared overload engine,
  fixing two latent bugs in the old checker. (1) `bool` operands
  (`true + true`, `vecN<bool> + vecN<bool>`, and `bool` scalar-broadcast),
  previously accepted *silently* with a `bool` result, now report `E0201` —
  `bool` is not a numeric type. (2) An abstract-integer literal added to a
  float or unsigned vector (`1 + vec2<f32>`, `1 + vec2<u32>`, and the reverse)
  was previously **rejected**: the checker concretized the literal to `i32`
  before broadcasting, so `i32`-into-`f32`/`u32` failed. It now converts the
  literal to the vector's element type per WGSL §8.7, matching other WGSL
  implementations. Valid scalar / vector / same-shape-matrix additions keep
  their exact result types. (The compound form `+=` / `-=` still uses the
  legacy path and is unified in a later change.)
- **Division operator** (`/`): routed through the shared overload engine,
  fixing three latent bugs in the old `commonType`-based checker. (1) `bool`
  operands (`true / true`, `vecN<bool> / vecN<bool>`, and `bool`
  scalar-broadcast), previously accepted *silently* with a `bool` result, now
  report `E0201` — `bool` is not a numeric type. (2) Same-shape matrix division
  (`matCxR / matCxR`), previously accepted *silently* and returning a matrix,
  now reports `E0201` — WGSL defines no matrix division. (3) An abstract-integer
  literal divided with a float or unsigned vector (`1 / vec2<f32>`,
  `1 / vec2<u32>`, and the reverse) was previously **rejected**: the checker
  concretized the literal to `i32` before broadcasting, so `i32`-into-`f32` /
  `u32` failed. It now converts the literal to the vector's element type per
  WGSL §8.7. Valid scalar / vector / scalar-broadcast divisions keep their exact
  result types, and the const division-by-zero diagnostic is unchanged. (The
  compound form `/=` still uses the legacy path and is unified in a later
  change.)
- **Modulo operator** (`%`): routed through the shared overload engine (WGSL
  `%` is the remainder for both integers and floats). The old checker took the
  `commonType` of its operands, so it silently failed — typeless, no
  diagnostic — on every numeric-but-incompatible pair. (1) Mixed-sign
  (`1i % 1u`), int-vs-float, and width- or element-mismatched pairs now report
  `E0201` ("requires compatible types") instead of producing a typeless result.
  (2) Scalar/vector broadcasts, which the old `commonType`-only path never
  handled — `vec3<f32> % 1.0`, and an abstract-integer literal against a float
  or unsigned vector — now resolve per WGSL section 8.7. `bool` and matrix
  operands stay rejected with the unchanged "requires numeric operands"
  wording, and the const modulo-by-zero diagnostic is unchanged. Valid scalar /
  vector / scalar-broadcast moduli keep their exact result types. (The compound
  form `%=` still uses the legacy path and is unified in a later change.)
- **Multiplication operator** (`*`): routed through the shared overload engine —
  completing the binary-operator migration, so every WGSL binary operator now
  resolves its operand shapes through one engine. Multiplication is the richest
  arithmetic operator (scalar, vector, matrix·scalar, matrix·vector,
  vector·matrix, matrix·matrix), and the old `commonType`-based checker had
  several latent bugs, all now fixed. (1) `bool` operands (`true * true`,
  `vecN<bool> * vecN<bool>`, and `bool` scalar-broadcast), previously accepted
  *silently* with a `bool` result, now report `E0201` — `bool` is not numeric.
  (2) An abstract-integer literal multiplied with a float or unsigned **vector**
  (`2 * vec2<f32>`, `2 * vec2<u32>`, and the reverse) was previously
  **rejected**: the checker concretized the literal to `i32` before
  broadcasting. It now converts the literal to the operand's element type per
  WGSL §8.7. (3) The same premature concretization rejected an abstract-integer
  literal times a **matrix** (`2 * mat2x2<f32>` and the reverse); these now
  resolve to the matrix type. (4) **Matrix·matrix** was wrong in *two*
  directions: the checker had no general `matKxR * matCxK -> matCxR` arm, so it
  **rejected** the six valid non-square products (`mat2x3 * mat3x2` …), while
  its same-type fast path **accepted** the undefined non-square same-type
  products (`mat2x3 * mat2x3`, `mat3x2 * mat3x2`), returning a nonsense matrix.
  Both are fixed: the inner-dimension conformance rule (`A.cols == B.rows`) is
  now enforced and the result is `mat(B.cols)x(A.rows)`. Across the real tint
  corpus this eliminates five false-positive `E0201` diagnostics (valid shaders
  previously rejected) with no new false positives and no missed errors. Valid
  scalar / vector / matrix·scalar / matrix·vector / conformant matrix·matrix
  products keep their exact result types. (The compound form `*=` still uses the
  legacy path and is unified in a later change.)
- **Compound assignment** (`+=` `-=` `*=` `/=` `%=` `&=` `|=` `^=` `<<=` `>>=`):
  `v op= e` is defined as `v = v op e`, so its operand shapes now resolve
  through the same shared overload engine (`Operators.binarySigs`) as the binary
  operator `op`, completing Block 2.1 — the compound forms no longer diverge from
  the binary forms migrated above. The old path computed the result with the
  legacy `commonType`-based `Types.*ResultType` helpers and so carried the same
  latent bugs those helpers had, in both directions. Wrongly **accepted**, now
  `E0201`: bool arithmetic (`v += true`), matrix division (`m /= m`), mixed-sign
  bitwise (`i32 &= 1u`), and the undefined non-conformant same-type matrix
  products (`mat2x3 *= mat2x3`). Wrongly **rejected**, now accepted: abstract-
  integer literals broadcast into a float/uint vector or matrix (`vec2f += 1`,
  `mat2x2f *= 2`, `vec3f %= 1.0`, per §8.7) and conformant non-square matrix
  products whose result stores back (`mat2x3 *= mat2x2` → mat2x3). A conformant
  product whose result cannot store back into the target (`mat2x3 *= mat3x2`
  yields mat3x3) now reports the more precise assignability error (`E0200`,
  "result type … is not assignable") rather than a flat operand error (`E0201`):
  the multiplication is well-defined, it is the assignment that fails. Every
  compound assignment on matching concrete scalars/vectors keeps its exact
  behavior. On the tint corpus this eliminates 4 false-positive `E0201`
  diagnostics — valid shaders whose compound-assignment operands (abstract-int
  broadcasts and conformant non-square products) the legacy path wrongly
  rejected — with no true-positive change. The value-dependent post-checks the
  binary `/` `%` `<<` `>>` shells apply (div/mod-by-zero, shift bit width) gate
  const-expression contexts a mutable assignment target is not, so they remain
  unapplied to the compound forms, exactly as before.
- **Unary operators** (`-` `!` `~`): the three unary *value* operators now
  resolve their operand shape through the same shared overload engine
  (`Operators.unarySigs`) as the binary and compound-assignment forms,
  completing Block 2.1 — every WGSL value operator, unary and binary, now
  shares one resolver. `!` (logical not — `bool` scalar / vector) and `~`
  (bitwise not — integer scalar / vector) were already spec-correct and are
  behavior-preserving. Unary minus `-` had one latent bug: the old checker
  gated on `isNumeric`, which admits `u32`, so `-1u` and `-vecN<u32>` were
  wrongly **accepted**, returning the unsigned type — but WGSL §8.6 defines no
  negation for unsigned integers. They now report `E0201`. The neg failure
  message is reworded from "requires numeric type" to "requires a signed
  numeric type": the old phrasing was self-contradictory on the newly-rejected
  `u32` operand (`u32` *is* numeric; it is not *signed*), and the new wording
  is accurate for every neg failure (unsigned, bool, and matrix operands
  alike). `!` and `~` keep their exact wording (pinned by
  `validation_range_test`). No tint-corpus diagnostics change from this
  migration. `*` (deref) and `&` (address-of) manipulate pointers / references,
  are not overloads over value types, and keep their hand-rolled checks.

## [1.1.0] — 2026-05-06

This release synchronizes versions across all artifacts (`build.zig.zon`,
`npm/wgslender`, `npm/wgslender-lsp`) and consolidates the LSP, linter,
and npm wrapper work that landed since 1.0.0.

### Added

- **Linter** (`wgslender lint`): rule-based, ESLint-inspired linter with
  shareable config packs (`@wgslender/recommended`, `/style`,
  `/performance`, `/portability`, `/strict`), per-rule severity overrides,
  autofixes (`--fix`), and `wgslender-disable` comment directives. See
  `src/lint/`.
- **LSP server**: native (stdio) and WASM builds with full coverage of
  hover, definition, references, completion, signature help, call
  hierarchy, rename, code actions, diagnostics, formatting, folding,
  semantic tokens, document symbols, and inlay hints. Multi-threaded
  parsing with debounced incremental reparse.
- **Binary shader compiler** (`wgslender compile`): emits a tiny WASM
  module that decodes a BPE-compressed minified shader at runtime.
- **Reflection** (`wgslender reflect`): bind-group / binding metadata and
  WGSL memory layout computation for use from JS.
- **NPM wrapper**: parameterised test harness covering CJS, ESM, and
  browser-shim entry points; refactored shared `_core.cjs` factory.

### Changed

- **⚠ Zig API:** `Validator.Result.deinit` and `Validator.AnalysisResult.deinit`
  no longer take an allocator argument (`result.deinit(gpa)` → `result.deinit()`).
  The parameter was vestigial — both results own an internal arena and ignored
  it. The `validate` / `analyze` family may now also return `error.OutOfMemory`
  where a memory-starved run previously "succeeded" with a corrupted verdict
  (see the resolveType OOM-honesty fix). JSON / C-ABI / WASM surfaces are
  unaffected.
- Validator split into per-phase modules under `src/Validator/`
  (Declarations, Statements, Expressions, Uniformity).
- LSP codecs lifted into shared `lspkit` + per-feature wire trees, with
  native and WASM adapter directories under `lsp/native/` and `lsp/wasm/`.
- Diagnostic-message parsing replaced with structured `QuickFixHint`
  payload between linter and LSP code actions.

### Infrastructure

- CI builds all four artifacts (CLI, WASM, LSP, LSP-WASM) and runs the
  npm wrapper test suite.
- CI pinned to Zig 0.16.0; tests run on Linux, macOS, and Windows.
- `prepublishOnly` script in `npm/wgslender` rebuilds the CLI and WASM
  before publish to prevent stale bytes shipping.

### Fixed

- **lint W0206 (`require-entry-point-attrs`)**: diagnostic range now
  points at the actual `@compute` attribute instead of
  `attributes.items[0]`. Affects the multi-attribute case where another
  attribute (e.g. `@diagnostic(...)`) precedes `@compute`. **Behavior
  change**: range shifts in that case — surfaces through `validate
  --format json`, lint JSON output, and LSP
  `textDocument/publishDiagnostics`.
- **Linter `fixable_count`**: tally moved below the
  `wgslender-disable*` filter. Diagnostics silenced by an active
  directive no longer inflate the count returned to the npm wrapper,
  the LSP `applyAllFixes` summary, and the CLI. **Behavior change**:
  `fixable_count` shrinks for sources with active disable directives.
- **CLI**: `-o` / `--output` and `--config` now exit with code 1 and a
  clear `error: <flag> requires a value` message when invoked without a
  value. Previously the value silently became `null`, the minifier ran
  with default behavior, and the user's intent was lost. **Behavior
  change**: missing-value invocations now fail loudly.
- **LSP `Position`**: `line` / `character` from inbound JSON are
  bounds-checked against `u32` range. Negative or `> maxInt(u32)`
  values now reject cleanly via `std.math.cast` instead of panicking
  in debug or silently wrapping in release.
- **WASM API**: pack envelope helpers (`wgslender_validate`,
  `wgslender_compile`, `wgslender_lint`, `wgslender_lint_fix`,
  `wgslender_minify_*`) route slice lengths through
  `std.math.cast(u32, ...)` with checked addition. Oversized payloads
  now return `null` (the existing OOM signal) instead of silently
  truncating the header length while `@memcpy` walked the full slice.
- **AST `Decl.interior_pending`**: widened from `i32` to `i64` and
  switched to saturating add. A pathological sequence of incremental
  edits could previously wrap the bias and corrupt every interior span
  on the next absorb. Internal field — no FFI / wire / JSON change.
- **`MinifyRenamer`**: `SymbolSlot` no longer holds a `[]const u8`
  slice into `name_buf`. Names resolve through `name_offsets` on every
  lookup, so any future append to `name_buf` after `assignNames`
  cannot dangle prior names. Pure internal refactor.

## [1.0.0] — initial release

- WGSL minifier (lexer, parser, printer, renamer, DCE).
- Validator with type checking and uniformity analysis.
- CLI (`wgslender`) and NPM package (`wgslender`) with WASM build.
- C static library and FFI header.
- Source map v3 generation.
