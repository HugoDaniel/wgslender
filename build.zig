//! Zig build script for wgslender.
//!
//! Produces native CLI, WASM binary, C static library, and LSP server.
//! Requires Zig 0.17.x.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    const minimum = std.SemanticVersion.parse("0.17.1") catch unreachable;
    if (builtin.zig_version.order(minimum) == .lt) {
        @panic("wgslender requires Zig 0.17.1 or newer");
    }
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Read the `lsp` switch before any module declaration: it decides
    // which module graph gets wired (the sjon block right below) and
    // where the early return for `-Dlsp=false` cuts the build in two
    // (after the release-assets step).
    const want_lsp = b.option(
        bool,
        "lsp",
        "Declare the steps that need the lsp_kit and sjon dependencies — " ++
            "the LSP, the tests and the generators. False leaves only " ++
            "run/wasm/lib/lib-pic-check/lsp-wasm/release-assets and " ++
            "fetches nothing (default: true)",
    ) orelse true;

    // pngine project support (pngine-shaders phase 01): SJON, pinned by
    // URL+hash in build.zig.zon, resolved lazily, native graphs only.
    // The call itself is the fetch trigger — merely asking for a lazy
    // dependency makes the build runner download it — so it is guarded
    // by `want_lsp`; a `-Dlsp=false` build never reaches it and stays
    // offline. `plugin-exec=false` keeps the dependency
    // declarative-only: no libwasmtime link (the same resolution pngine
    // itself makes, ../pngine/build.zig). Until the first fetch
    // completes this returns null and the runner re-runs build(); on
    // that pass the native graph is configured without project support,
    // exactly like `-Dlsp=false`.
    const sjon_dep = if (want_lsp) try b.dependencyLazy("sjon", .{
        .target = target,
        .optimize = optimize,
        .@"plugin-exec" = false,
    }) else null;
    const sjon_mod = if (sjon_dep) |dep| dep.module("sjon") else null;

    // Generated `pngine_support` build option, threaded into every graph
    // that compiles src/root.zig:
    //   * native — true exactly when SJON resolved above, and paired
    //     with the `sjon` module import, so src/pngine/* compiles only
    //     where the dependency was resolved;
    //   * core — false, for the wasm/lib/lsp-wasm graphs, which never
    //     see the sjon import. root.zig compiles the pngine exports out
    //     wherever the flag is false: no runtime "maybe SJON exists"
    //     mode exists anywhere.
    const native_options = b.addOptions();
    native_options.addOption(bool, "pngine_support", sjon_mod != null);
    const native_options_mod = native_options.createModule();
    const core_options = b.addOptions();
    core_options.addOption(bool, "pngine_support", false);
    const core_options_mod = core_options.createModule();

    // Pure URI/path identity for the pngine project store (phase 01,
    // Task 2). It has no dependency on SJON or on the LSP, so the native
    // `wgslender` graph (through `Pngine.Store`), the standalone
    // `lsp/uri.zig` test, and the native server can all share the one
    // implementation instead of each keeping a POSIX-only copy. Declared
    // before `wgslender_mod` so the store can import it by name.
    const pngine_path_mod = b.addModule("pngine_path", .{
        .root_source_file = b.path("src/pngine/Path.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Pure fragment assembler (pngine-shaders phase 02, Tasks 1–2). No
    // SJON, no `build_options`, no Store, so the module is also what
    // pngine's own test process compiles in Task 5. Declared here so the
    // standalone assembly suite and the native `wgslender` graph share it.
    const pngine_assemble_mod = b.addModule("pngine_assemble", .{
        .root_source_file = b.path("src/pngine/Assemble.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Core library module
    const wgslender_mod = b.addModule("wgslender", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = if (sjon_mod) |m| &.{
            .{ .name = "build_options", .module = native_options_mod },
            .{ .name = "sjon", .module = m },
            .{ .name = "pngine_path", .module = pngine_path_mod },
        } else &.{
            .{ .name = "build_options", .module = native_options_mod },
            .{ .name = "pngine_path", .module = pngine_path_mod },
        },
    });

    // pngine CLI selection (phase 05, Task 1). The selection module lives
    // beside the native CLI; the exe and its focused tests both import it by
    // module name so the file belongs to exactly one module.
    const pngine_selection_mod = b.addModule("PngineSelection", .{
        .root_source_file = b.path("cli/PngineSelection.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "build_options", .module = native_options_mod },
        },
    });

    // Composed CLI validate/lint output (phase 05, Task 2). Shares the
    // projector/analysis engine through `wgslender.Pngine`.
    const pngine_output_mod = b.addModule("PngineOutput", .{
        .root_source_file = b.path("cli/PngineOutput.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "build_options", .module = native_options_mod },
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
        },
    });

    // Artifact commands over one selected pngine root (phase 05, Task 3).
    // Feeds `Assembled.text` through the existing reflect/minify/compile
    // pipelines; imported by the native CLI and its focused tests only.
    const pngine_artifacts_mod = b.addModule("PngineArtifacts", .{
        .root_source_file = b.path("cli/PngineArtifacts.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
        },
    });

    // Native CLI
    const exe = b.addExecutable(.{
        .name = "wgslender",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "wgslender", .module = wgslender_mod },
                .{ .name = "build_options", .module = native_options_mod },
                .{ .name = "PngineSelection", .module = pngine_selection_mod },
                .{ .name = "PngineOutput", .module = pngine_output_mod },
                .{ .name = "PngineArtifacts", .module = pngine_artifacts_mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    // The CLI is a side-effecting step: it writes files and reads stdin,
    // neither of which the run cache can see (mapping row B14).
    run_cmd.has_side_effects = true;
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the wgslender CLI");
    run_step.dependOn(&run_cmd.step);

    // Native pngine API compile check (pngine-shaders phase 05, Task 5).
    // Compiles the exact `wgslender` module the native CLI links — and,
    // through the `lsp_step` dependency further down, the same module
    // instance the native LSP graph compiles — and asserts the surface
    // the phase-05 ruling settled: with SJON resolved every facade
    // declaration exists with the documented signatures and the removed
    // proof-of-life exports (`enabled`, `hasFormHead`) stay gone; with
    // `-Dlsp=false` the same module compiles `Pngine` out to `void`.
    // Source-only entry points must keep compiling unchanged in both
    // graphs (tests/pngine_api_surface.zig). Wired into the default
    // install step so plain `zig build` and `zig build -Dlsp=false`
    // each prove their own graph. On a lazy-dependency null pass (SJON
    // not yet fetched) the disabled branch holds and the runner re-runs
    // build() after the fetch, exactly like the test registrations.
    const native_api_check = b.addObject(.{
        .name = "pngine-native-api-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/pngine_native_api_check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = native_options_mod },
                .{ .name = "wgslender", .module = wgslender_mod },
            },
        }),
    });
    b.getInstallStep().dependOn(&native_api_check.step);

    // WASM build
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    // src/wasm.zig reaches src/root.zig by relative import, so the
    // build_options import (the pngine gating root.zig reads) must ride
    // this module too — project-free, hence the core (false) options.
    const wasm = b.addExecutable(.{
        .name = "wgslender",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "build_options", .module = core_options_mod },
            },
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;

    const install_wasm = b.addInstallArtifact(wasm, .{});
    const wasm_step = b.step("wasm", "Build WASM binary");
    wasm_step.dependOn(&install_wasm.step);

    // C static library
    const lib = staticLibrary(b, target, optimize, core_options_mod);
    const install_lib = b.addInstallArtifact(lib, .{});
    const install_header = b.addInstallFile(b.path("include/wgslender.h"), "include/wgslender.h");
    const lib_step = b.step("lib", "Build C static library (libwgslender.a)");
    lib_step.dependOn(&install_lib.step);
    lib_step.dependOn(&install_header.step);

    // Proof that the archive is position-independent (see `staticLibrary`).
    // A Rust proc-macro crate is a shared object, and
    // `packages/rust/wgslender-sys` links this archive into one, so an archive
    // that is not PIC fails every Linux consumer of the Rust package at link
    // time (issue #1). macOS cannot notice, everything there is PIC. So the
    // archive is cross-built for both Linux targets the crate maps, the way
    // `build.rs` builds it, and linked whole into a shared object with the
    // same lld rustc uses. Nothing runs: the link is the test.
    const lib_pic_check_step = b.step(
        "lib-pic-check",
        "Prove libwgslender.a links into a shared object on x86_64 and aarch64 Linux (what a Rust proc-macro build does)",
    );
    for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu" }) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch unreachable;
        const archive = staticLibrary(b, b.resolveTargetQuery(query), .ReleaseFast, core_options_mod);
        const link = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", triple, "-shared", "-Wl,--whole-archive" });
        link.addFileArg2(archive.getEmittedBin(), .{});
        link.addArgs(&.{ "-Wl,--no-whole-archive", "-o" });
        _ = link.addOutputFileArg(b.fmt("libwgslender-{s}.so", .{triple}));
        link.setName(b.fmt("link libwgslender.a into a shared object ({s})", .{triple}));
        lib_pic_check_step.dependOn(&link.step);
    }

    // LSP server (WASM). Declared above the `-Dlsp=false` return —
    // unlike the native LSP it needs no `lsp_kit` (lsp/wasm.zig rolls
    // its own JSON-RPC dispatcher over the wire modules) and no `sjon`
    // (project support is native-only), so it stays on the core side of
    // the boundary even though it is an LSP artefact.
    const wgslender_wasm_mod = b.addModule("wgslender-wasm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "build_options", .module = core_options_mod },
        },
    });
    // Wasm-target Handler module — referenced by `lsp/wasm/<feature>.zig`
    // adapters via `@import("Handler")` so they don't need cross-directory
    // relative imports (Zig forbids `../` reaches outside a test module's
    // root path).
    const handler_wasm_mod = b.addModule("Handler-wasm", .{
        .root_source_file = b.path("lsp/Handler.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "wgslender", .module = wgslender_wasm_mod },
            .{ .name = "build_options", .module = core_options_mod },
            .{ .name = "pngine_path", .module = pngine_path_mod },
        },
    });
    // Wire codec tree — manual-JSON helpers shared by every wasm/<feature>.zig
    // adapter. Registered as a build module so `lsp/wasm/<feature>.zig` and
    // its tests can reach `wire/primitives.zig` without a `../`-style
    // relative import (forbidden across module roots).
    const wire_wasm_mod = b.addModule("wire-wasm", .{
        .root_source_file = b.path("lsp/wire_root.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "Handler", .module = handler_wasm_mod },
            .{ .name = "wgslender", .module = wgslender_wasm_mod },
        },
    });
    const lsp_wasm = b.addExecutable(.{
        .name = "wgslender-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("lsp/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "wgslender", .module = wgslender_wasm_mod },
                .{ .name = "Handler", .module = handler_wasm_mod },
                .{ .name = "wire", .module = wire_wasm_mod },
            },
        }),
    });
    lsp_wasm.entry = .disabled;
    lsp_wasm.rdynamic = true;

    const install_lsp_wasm = b.addInstallArtifact(lsp_wasm, .{});
    const lsp_wasm_step = b.step("lsp-wasm", "Build the WGSL LSP WASM module");
    lsp_wasm_step.dependOn(&install_lsp_wasm.step);

    // Release assets — every in-tree copy of the two WASM modules, written
    // from one build.
    //
    // This used to feed npm/wgslender-vscode/dist/ only, and the other three
    // destinations were copied by hand or by a package's own prepublish
    // script. npm/wgslender-lsp/wgslender-lsp.wasm had no writer at all and
    // went stale for a stretch of LSP commits — silently, because a drifted
    // WASM does not crash, it answers questions using the old wire format.
    // Anything shipping a WASM copy belongs in this list.
    //
    // packages/go keeps its own copy because `go:embed` cannot reach outside
    // the module (see packages/go/internal/wasmabi/abi.go). That duplication
    // is unavoidable; what changes here is that a build step writes it.
    //
    // Lives above the `-Dlsp=false` return because it packages only the two
    // wasm artefacts declared above — no lsp_kit, no sjon.
    //
    // Paths are relative to the install prefix (zig-out), hence the `../`.
    const release_asset_copies = [_]*std.Build.Step.InstallFile{
        b.addInstallFile(wasm.getEmittedBin(), "../packages/js-npm/wgslender.wasm"),
        b.addInstallFile(wasm.getEmittedBin(), "../packages/go/internal/wasmabi/wgslender.wasm"),
        b.addInstallFile(wasm.getEmittedBin(), "../npm/wgslender-vscode/dist/wgslender.wasm"),
        b.addInstallFile(lsp_wasm.getEmittedBin(), "../npm/wgslender-lsp/wgslender-lsp.wasm"),
        b.addInstallFile(lsp_wasm.getEmittedBin(), "../npm/wgslender-vscode/dist/wgslender-lsp.wasm"),
    };
    const release_assets_step = b.step("release-assets", "Copy the WASM artefacts into every package that ships one");
    // Kept as an alias: `vscode-assets` is referenced from the extension's
    // own docs and from muscle memory.
    const vscode_assets_step = b.step("vscode-assets", "Alias for release-assets");
    for (release_asset_copies) |copy| {
        release_assets_step.dependOn(&copy.step);
    }
    vscode_assets_step.dependOn(release_assets_step);

    // Compile-level proof that the three project-free graphs stay
    // project-free (pngine-shaders phase 01). The check file carries
    // comptime assertions — `pngine_support` must be false and
    // `wgslender.Pngine` must be compiled out — and is compiled as an
    // object per graph, wired into that graph's step, so
    // `zig build wasm|lib|lsp-wasm` fails if project support ever leaks
    // into one of them. Compile-level rather than a test because the
    // property is per-compilation: the native test binary always
    // carries SJON and cannot see inside another graph.
    //
    // wasm + lsp-wasm share the wasm-target `wgslender-wasm` module —
    // the exact instance lsp-wasm links, and the same file+options the
    // `wasm` executable compiles through src/wasm.zig's relative import.
    const project_free_wasm = b.addObject(.{
        .name = "pngine-project-free-wasm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/pngine_project_free_check.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "build_options", .module = core_options_mod },
                .{ .name = "wgslender", .module = wgslender_wasm_mod },
            },
        }),
    });
    wasm_step.dependOn(&project_free_wasm.step);
    lsp_wasm_step.dependOn(&project_free_wasm.step);
    // The lib graph compiles src/root.zig inside src/lib.zig's own module
    // (relative import), so there is no named root module to hook; this
    // check compiles src/root.zig under the lib graph's exact
    // target/optimize/options — the configuration staticLibrary() builds.
    const project_free_lib_root = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = core_options_mod },
        },
    });
    const project_free_lib = b.addObject(.{
        .name = "pngine-project-free-lib",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/pngine_project_free_check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = core_options_mod },
                .{ .name = "wgslender", .module = project_free_lib_root },
            },
        }),
    });
    lib_step.dependOn(&project_free_lib.step);

    // `-Dlsp=false` returns here, which leaves the six steps declared
    // above it: `run`, `wasm`, `lib`, `lib-pic-check`, `lsp-wasm` and
    // `release-assets` (plus the `vscode-assets` alias). Everything
    // below — the native LSP, the tests, the generators — is gone, so
    // this is a switch for a build that wants the library and nothing
    // else, not a way to trim the LSP out of a normal one.
    //
    // What it buys is the fetch. `b.lazyDependency` registers the
    // dependency as wanted and *then* returns null, so the build runner
    // downloads the tarball and re-runs `build()` even when the
    // requested step is `lib` and the return below skips the whole
    // LSP/test graph. That covers two dependencies now — `lsp_kit`
    // (asked for below) and `sjon` (asked for at the top, native path
    // only) — and each download needs the network, with Zig
    // materializing the result in `zig-pkg/` beside the sources.
    // `wgslender-sys/build.rs` can afford neither: it builds from a
    // crate a consumer unpacked, which cargo checksums and which may
    // well be on a machine that is offline. `-Dlsp=false` asks for
    // neither dependency, so it fetches nothing.
    if (!want_lsp) return;

    // LSP server (native). lsp_kit is marked `.lazy = true`, so it's only
    // fetched when a step that actually needs it is in the build graph
    // (lsp / test — the wasm LSP above rolls its own JSON-RPC and never
    // needed it). If it hasn't been fetched yet, skip the LSP graph —
    // Zig will re-invoke build() after the fetch completes.
    const lsp_kit_dep = b.lazyDependency("lsp_kit", .{
        .target = target,
        .optimize = optimize,
    }) orelse return;
    const lsp_mod = lsp_kit_dep.module("lsp");

    // Handler and bridge modules (registered here so both the LSP
    // executable and the test files can depend on them by name). The
    // bridge module translates `Handler.LspDiagnostic` to the lsp-kit
    // JSON-shaped `lsp.types.Diagnostic` used by publishDiagnostics.
    const handler_mod = b.addModule("Handler", .{
        .root_source_file = b.path("lsp/Handler.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "build_options", .module = native_options_mod },
            .{ .name = "pngine_path", .module = pngine_path_mod },
        },
    });
    // Per-feature native adapters live under lsp/native/. Each one takes
    // a `*Handler` + per-call arena and converts between `Handler` types
    // and `lsp.types.*`. NativeServer keeps the lifecycle / mutex / timer
    // and delegates the per-method body to these. The `lspkit` module
    // (rooted at lsp/lspkit_root.zig) aggregates the shared codec tree —
    // primitives + per-feature shape conversions — so each adapter
    // imports it once and reaches helpers as `lspkit.primitives.*` etc.
    const lspkit_mod = b.addModule("lspkit", .{
        .root_source_file = b.path("lsp/lspkit_root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "wgslender", .module = wgslender_mod },
        },
    });
    // Native-target wire codec tree — manual-JSON encoders shared with the
    // WASM transport. Native side uses these for the diagnostic-corruption
    // regression test and the parity harness.
    const wire_mod = b.addModule("wire", .{
        .root_source_file = b.path("lsp/wire_root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "wgslender", .module = wgslender_mod },
        },
    });
    // The `bridge` alias keeps existing test imports working; the file it
    // points to is now a thin shim over `lspkit/diagnostics.zig`.
    const bridge_mod = b.addModule("bridge", .{
        .root_source_file = b.path("lsp/native/diagnostics.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });
    const native_code_actions_mod = b.addModule("native_code_actions", .{
        .root_source_file = b.path("lsp/native/code_actions.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });
    const native_document_sync_mod = b.addModule("native_document_sync", .{
        .root_source_file = b.path("lsp/native/document_sync.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
        },
    });
    const native_lifecycle_mod = b.addModule("native_lifecycle", .{
        .root_source_file = b.path("lsp/native/lifecycle.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            // Only for `server_info.version` — the LSP reports the core
            // version rather than a literal of its own.
            .{ .name = "wgslender", .module = wgslender_mod },
            // Only for `command_ids` — the advertised executeCommand list
            // comes from the same constants the dispatchers match on.
            .{ .name = "Handler", .module = handler_mod },
        },
    });
    const native_navigation_mod = b.addModule("native_navigation", .{
        .root_source_file = b.path("lsp/native/navigation.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });
    const native_symbols_mod = b.addModule("native_symbols", .{
        .root_source_file = b.path("lsp/native/symbols.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });
    const native_editing_mod = b.addModule("native_editing", .{
        .root_source_file = b.path("lsp/native/editing.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });
    const native_call_hierarchy_mod = b.addModule("native_call_hierarchy", .{
        .root_source_file = b.path("lsp/native/call_hierarchy.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });
    const native_workspace_commands_mod = b.addModule("native_workspace_commands", .{
        .root_source_file = b.path("lsp/native/workspace_commands.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
        },
    });

    // Native-target build of the WASM workspace handlers, used by the
    // workspace-error parity test to drive `handleExecuteCommand` /
    // `handleReflect` directly. The wasm/*.zig source has no
    // wasm-specific intrinsics, so it compiles cleanly for the native
    // target. Sibling `lifecycle.zig` / `diagnostics.zig` are reached
    // via `@import("foo.zig")` and become sub-graph nodes of this
    // module — the test reflects on the field type to construct a
    // matching lifecycle Ctx.
    const wasm_workspace_commands_mod = b.addModule("wasm_workspace_commands", .{
        .root_source_file = b.path("lsp/wasm/workspace_commands.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "wire", .module = wire_mod },
        },
    });

    // Native-target build of the WASM lifecycle handlers, so the
    // serverInfo-version test can read the `initialize` payload the wasm
    // transport emits. Same argument as `wasm_workspace_commands` above:
    // no wasm-specific intrinsics, compiles cleanly for the host. Keep it
    // out of any test that also imports `wasm_workspace_commands` — that
    // module reaches `lifecycle.zig` as a sibling, and a file cannot be
    // both a module root and a path-import inside one compilation.
    const wasm_lifecycle_mod = b.addModule("wasm_lifecycle", .{
        .root_source_file = b.path("lsp/wasm/lifecycle.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "wire", .module = wire_mod },
        },
    });

    // Pure URI/path identity is declared above `wgslender_mod` so the
    // project store can import the same module instance the native server
    // and `lsp/uri.zig` use.

    // NativeServer dispatcher — extracted from main.zig so the Phase 7
    // perf tests can drive the timer-thread + debouncer integration
    // without spawning a real stdio LSP.
    const native_server_mod = b.addModule("NativeServer", .{
        .root_source_file = b.path("lsp/NativeServer.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "build_options", .module = native_options_mod },
            .{ .name = "pngine_path", .module = pngine_path_mod },
            .{ .name = "wgslender", .module = wgslender_mod },
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "bridge", .module = bridge_mod },
            .{ .name = "native_code_actions", .module = native_code_actions_mod },
            .{ .name = "native_document_sync", .module = native_document_sync_mod },
            .{ .name = "native_lifecycle", .module = native_lifecycle_mod },
            .{ .name = "native_navigation", .module = native_navigation_mod },
            .{ .name = "native_symbols", .module = native_symbols_mod },
            .{ .name = "native_editing", .module = native_editing_mod },
            .{ .name = "native_call_hierarchy", .module = native_call_hierarchy_mod },
            .{ .name = "native_workspace_commands", .module = native_workspace_commands_mod },
        },
    });

    const lsp_exe = b.addExecutable(.{
        .name = "wgslender-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("lsp/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lsp", .module = lsp_mod },
                .{ .name = "NativeServer", .module = native_server_mod },
            },
        }),
    });

    const install_lsp = b.addInstallArtifact(lsp_exe, .{});
    const lsp_step = b.step("lsp", "Build the WGSL LSP server");
    lsp_step.dependOn(&install_lsp.step);
    // The native LSP compiles the same enabled `wgslender` module the CLI
    // does; the shared API check object proves that graph sees the full
    // facade (and gains no handler type of its own).
    lsp_step.dependOn(&native_api_check.step);

    // Test data modules
    const validation_data_mod = b.addModule("validation_data", .{
        .root_source_file = b.path("tests/testdata_validation.zig"),
        .target = target,
        .optimize = optimize,
    });
    const semantic_data_mod = b.addModule("semantic_data", .{
        .root_source_file = b.path("tests/testdata_semantic.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Tint expected-file verdict classifier. Lives in the exhaustive tier, so
    // it is present only when that submodule is checked out; its consumers
    // (corpus pinning test, `tint-triage` tool) are gated on the same file.
    const tint_oracle_import: ?std.Build.Module.Import = if (hasFile(b, "tests/exhaustive/tint_oracle.zig")) .{
        .name = "tint_oracle",
        .module = b.addModule("tint_oracle", .{
            .root_source_file = b.path("tests/exhaustive/tint_oracle.zig"),
            .target = target,
            .optimize = optimize,
        }),
    } else null;
    // `handler_mod` and `bridge_mod` are defined above, adjacent to the
    // LSP executable so both binary and tests share the same module graph.

    const test_step = b.step("test", "Run all tests");
    const w: std.Build.Module.Import = .{ .name = "wgslender", .module = wgslender_mod };

    // Unit tests (src/). src/root.zig reads `build_options` (pngine
    // gating) and analyzes src/pngine/Pngine.zig when support resolved,
    // so this test module needs the same imports the wgslender module
    // carries — the native options plus sjon itself.
    _ = addTestStep(b, test_step, "src/root.zig", target, optimize, if (sjon_mod) |m| &.{
        .{ .name = "build_options", .module = native_options_mod },
        .{ .name = "sjon", .module = m },
    } else &.{
        .{ .name = "build_options", .module = native_options_mod },
    });
    // Snapshot tests
    _ = addTestStep(b, test_step, "tests/snapshot_test.zig", target, optimize, &.{w});
    // Validation tests
    _ = addTestStep(b, test_step, "tests/validation_test.zig", target, optimize, &.{ w, .{ .name = "validation_data", .module = validation_data_mod } });
    _ = addTestStep(b, test_step, "tests/validation_location_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/validation_related_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/validation_range_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/validation_spec_ref_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/validation_suggestions_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/lint_warnings_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/lint_rules_test.zig", target, optimize, &.{w});
    // CLI shell logic relocated into src/ (Block 3.4): minify precedence,
    // source-map flag fold, lint config/CLI merge.
    _ = addTestStep(b, test_step, "tests/options_precedence_test.zig", target, optimize, &.{w});
    // MultiVisitor — multi-listener AST walker shared by lint rules.
    _ = addTestStep(b, test_step, "tests/multi_visitor_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/multi_visitor_dispatch_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/validation_dedup_test.zig", target, optimize, &.{ w, .{ .name = "validation_data", .module = validation_data_mod } });
    // Collision tests
    _ = addTestStep(b, test_step, "tests/collision_test.zig", target, optimize, &.{w});
    // Regression tests
    _ = addTestStep(b, test_step, "tests/regression_test.zig", target, optimize, &.{w});
    // Parser recursive-descent depth limit regressions
    _ = addTestStep(b, test_step, "tests/depth_limits_test.zig", target, optimize, &.{w});
    // Parser template-arg postfix-suffix tests (member/index/call inside
    // array<T, ...> template args) — guards against the regression where
    // `parseTemplatePrimaryExprInner` silently dropped postfix suffixes.
    _ = addTestStep(b, test_step, "tests/parser_template_postfix_test.zig", target, optimize, &.{w});
    // Structural precedence pins — assert AST tree shape (printer-independent),
    // so a swapped precedence level is caught even though the flat printer would
    // emit identical text (Block 1.1 precedence-table collapse).
    _ = addTestStep(b, test_step, "tests/parser_minus_split_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/parser_precedence_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/parser_stray_token_test.zig", target, optimize, &.{w});
    // Phony assignment (WGSL §9.3 `_ = expr`) — grammar, use-counting,
    // printing, validation and incremental behaviour of the `.phony` stmt.
    _ = addTestStep(b, test_step, "tests/phony_assignment_test.zig", target, optimize, &.{w});
    // Numeric-literal text fidelity — AST literal value must equal the lexer's
    // byte-exact `source[token.start..token.end]` (no hand-rolled re-scanner).
    _ = addTestStep(b, test_step, "tests/parser_token_text_test.zig", target, optimize, &.{w});
    // Diagnostic JSON escaping — serialized entries must parse under std.json
    // even when a message carries a control byte (< 0x20).
    _ = addTestStep(b, test_step, "tests/diagnostic_json_test.zig", target, optimize, &.{w});
    // Compile artifact diagnostics — syntax errors surface as positioned
    // diagnostics (native + JSON), never as error.OutOfMemory or "compile failed".
    _ = addTestStep(b, test_step, "tests/compile_diagnostics_test.zig", target, optimize, &.{w});
    // Compiler print seam — `Compiler.minifiedText` (the bytes the BPE stage
    // compresses) keeps every binding in both naming modes.
    _ = addTestStep(b, test_step, "tests/compile_text_test.zig", target, optimize, &.{w});
    // Reflect tests
    _ = addTestStep(b, test_step, "tests/reflect_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/reflect_wgslreflect_test.zig", target, optimize, &.{w});
    // Const-inventory (knob-lift Phase 0): module-scope const surface + liftability
    _ = addTestStep(b, test_step, "tests/const_inventory_test.zig", target, optimize, &.{w});
    // Const-expression evaluator characterization pins — lock the divergent
    // Validator (saturating, int-only, depth 32) vs Reflect (wrapping, full
    // domain, depth 64) semantics that ConstEval extraction (C1/C2) unifies.
    _ = addTestStep(b, test_step, "tests/const_eval_test.zig", target, optimize, &.{w});
    // Edits tests — library-level rename / text edit primitives
    _ = addTestStep(b, test_step, "tests/edits_test.zig", target, optimize, &.{w});
    // DocComment tests — the documentation block attached to a declaration
    _ = addTestStep(b, test_step, "tests/doc_comment_test.zig", target, optimize, &.{w});
    // StableId tests — reparse-stable symbol identifiers
    _ = addTestStep(b, test_step, "tests/stable_id_test.zig", target, optimize, &.{w});
    // Declaration / type span tests — spans on AST, removeDeclarationEdit,
    // changeTypeEdit, locateDeclaration, locateType.
    _ = addTestStep(b, test_step, "tests/decl_span_test.zig", target, optimize, &.{w});
    // Incremental.reparse — bulk corpus over compute.toys + composition.
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_corpus_test.zig", target, optimize, &.{w});
    // Incremental.reparse — corpus × mutation-section add/sub coverage
    // with per-symbol use_count oracle (complements the aggregate-sum
    // I-01 in incremental_corpus_test.zig).
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_corpus_addsub_test.zig", target, optimize, &.{w});
    // Non-gating perf smoke for the Phase 2 compound_stmt hot path. Reports
    // a speedup ratio over parseFull on bridge.wgsl and asserts a loose
    // floor so regressions surface in CI logs.
    _ = addTestStep(b, test_step, "tests/lsp_incremental_compound_perf_test.zig", target, optimize, &.{w});
    // AstVisit `.add` / `.sub` mode unit tests — exercises the subtree
    // entry points in isolation from the Incremental driver.
    _ = addTestStep(b, test_step, "tests/astvisit_mode_test.zig", target, optimize, &.{w});
    // RenamePolicy.Builder integration — verifies the parser_wants_no_rename
    // bit and the mirror-to-flags semantics over the compute.toys corpus.
    _ = addTestStep(b, test_step, "tests/rename_policy_test.zig", target, optimize, &.{w});
    // Liveness side-table integration — Dce.mark dual-write parity and
    // minify-path agreement with a fresh DCE on the compute.toys corpus.
    _ = addTestStep(b, test_step, "tests/liveness_test.zig", target, optimize, &.{w});
    // Pipeline `Pass.custom` integration — verifies the public extension
    // point: state observation, mid-pipeline mutation honored downstream,
    // ordering, and the non-strict (skip on missing input) contract.
    _ = addTestStep(b, test_step, "tests/pipeline_custom_pass_test.zig", target, optimize, &.{w});
    // Incremental.reparse — end-to-end add/sub delta scenarios covering
    // per-symbol use_count invariants across a range of symbol-free
    // anchor kinds and round-trip edit sequences.
    _ = addTestStep(b, test_step, "tests/incremental_addsub_test.zig", target, optimize, &.{w});
    // Incremental.reparse — symbol-free hot-path unit tests.
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_mutation_test.zig", target, optimize, &.{w});
    // Incremental.reparse — shared sentinel stub arena identity /
    // deinit-safety contract across every hot-path return.
    _ = addTestStep(b, test_step, "tests/incremental_stub_sentinel_test.zig", target, optimize, &.{w});
    // Incremental.reparse — moved-from state contract: hot paths flip
    // `prev.moved = true`, fallbacks don't, and a second `reparse` on a
    // moved prev returns `error.PrevAlreadyMoved`.
    _ = addTestStep(b, test_step, "tests/incremental_moved_guard_test.zig", target, optimize, &.{w});
    // Incremental.reparse — hot-path targeted fuzz / property tests.
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_mutation_fuzz_test.zig", target, optimize, &.{w});
    // Incremental.reparse — long-tail edge cases (unicode, CRLF, token
    // tag flips, comment-break / comment-close, boundary edits, …).
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_longtail_test.zig", target, optimize, &.{w});
    // Incremental.reparse — long-tail mutation scenarios (M1–M8): attribute
    // args, type-expr fallback, for/switch/if/while compartments, member &
    // call chains, and mixed-anchor churn / retained_arenas growth.
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_mutation_longtail_test.zig", target, optimize, &.{w});
    // Incremental.reparse — error-list fixup across the splice (drop entries
    // inside the old anchor, shift downstream by delta, append add-walk
    // E0102s) verified against a parseFull oracle on the new source.
    _ = addTestStep(b, test_step, "tests/incremental_error_fixup_test.zig", target, optimize, &.{w});
    // Incremental.reparse — non-zero-delta trivia shortcut: gap-confined
    // comment/whitespace edits reuse the module + CST without symbol churn,
    // match a full-parse oracle for CST/AST/errors, and gate token-boundary
    // and watermark behavior.
    _ = addTestStep(b, test_step, "tests/incremental_trivia_test.zig", target, optimize, &.{w});
    // Per-decl `interior_pending` bias mechanism — bias state assertions,
    // burst amortization, and reader absorption contracts.
    _ = addTestStep(b, test_step, "tests/incremental_interior_pending_test.zig", target, optimize, &.{w});
    // CST round-trip — concat of every leaf token equals source, on
    // handcrafted edge cases and the compute.toys corpus.
    _ = addTestStep(b, test_step, "tests/cst_roundtrip_test.zig", target, optimize, &.{w});
    // CST shape snapshots — S-expression assertions on grammar-ambiguity
    // cases (templates vs comparisons, attribute-with-call, parse recovery).
    _ = addTestStep(b, test_step, "tests/cst_shape_test.zig", target, optimize, &.{w});
    // CST subtree splice unit tests — asserts spliceSubtree produces a
    // structurally identical tree to a full parse of the edited source.
    _ = addTestStep(b, test_step, "tests/cst_splice_test.zig", target, optimize, &.{w});
    // Property-based fuzz for Incremental.reparse — random edits must
    // produce the same AST / source as parseFull on the spliced source.
    _ = addTestStep(b, test_step, "tests/exhaustive/incremental_fuzz_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/predeclared_test.zig", target, optimize, &.{w});
    // Semantic tests
    const sd: std.Build.Module.Import = .{ .name = "semantic_data", .module = semantic_data_mod };
    _ = addTestStep(b, test_step, "tests/compute_toys_test.zig", target, optimize, &.{ w, sd });
    _ = addTestStep(b, test_step, "tests/semantic_test.zig", target, optimize, &.{ w, sd });
    // Source map tests
    _ = addTestStep(b, test_step, "tests/sourcemap_test.zig", target, optimize, &.{w});
    // Tint tests — bulk semantic preservation over the real Tint shader corpus.
    // Exhaustive tier: the test file ships in the licensed submodule, and
    // testdata/tint/ is separately optional (absent corpus prints a skip).
    if (addTestStep(b, test_step, "tests/exhaustive/tint_test.zig", target, optimize, &.{w})) |run_tint_tests| {
        const tint_step = b.step("tint-test", "Run Tint semantic preservation tests");
        tint_step.dependOn(run_tint_tests);
    }

    // tint-triage: Tint-oracle conformance worklist/report tool (reports only).
    // setCwd(.) so it resolves `tests/testdata/tint` relative to the repo root
    // regardless of the build's cwd; `--` args pass straight through.
    if (tint_oracle_import) |oracle| {
        const tint_triage_exe = b.addExecutable(.{
            .name = "tint-triage",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/exhaustive/tint_triage.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{ w, oracle },
            }),
        });
        const run_tint_triage = b.addRunArtifact(tint_triage_exe);
        run_tint_triage.setCwd(b.path("."));
        run_tint_triage.addPassthruArgs();
        const tint_triage_step = b.step("tint-triage", "Tint-oracle triage worklist/report tool");
        tint_triage_step.dependOn(&run_tint_triage.step);
        // The tool's pure-fn tests (arg parsing, TSV escaping) run corpus-free.
        _ = addTestStep(b, test_step, "tests/exhaustive/tint_triage.zig", target, optimize, &.{ w, oracle });
    }

    // gen-xid: regenerate src/unicode_xid_data.zig from a UCD
    // DerivedCoreProperties.txt (fetched by scripts/fetch-ucd.sh). setCwd(.) so
    // the default input/output paths resolve against the repo root; the tool
    // writes the data file in place (a side-effecting step, always re-runs).
    // Pure std — no wgslender import.
    const gen_xid_exe = b.addExecutable(.{
        .name = "gen-xid",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_xid.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_gen_xid = b.addRunArtifact(gen_xid_exe);
    run_gen_xid.setCwd(b.path("."));
    // Writes into the source tree; must re-run on every invocation (B14).
    run_gen_xid.has_side_effects = true;
    run_gen_xid.addPassthruArgs();
    const gen_xid_step = b.step("gen-xid", "Regenerate src/unicode_xid_data.zig from the pinned UCD");
    gen_xid_step.dependOn(&run_gen_xid.step);
    // The generator's parse/merge/emit logic is tested corpus-free.
    _ = addTestStep(b, test_step, "tools/gen_xid.zig", target, optimize, &.{});

    // gen-npm: regenerate packages/js-npm/configs.{js,d.ts} from the Zig config
    // pack tables (src/lint/configs.zig) + option specs (src/options.zig).
    // setCwd(.) so the output paths resolve against the repo root; writes both
    // files in place (a side-effecting step, always re-runs).
    const gen_npm_mod = b.createModule(.{
        .root_source_file = b.path("tools/gen_npm.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{w},
    });
    const gen_npm_exe = b.addExecutable(.{ .name = "gen-npm", .root_module = gen_npm_mod });
    const run_gen_npm = b.addRunArtifact(gen_npm_exe);
    run_gen_npm.setCwd(b.path("."));
    // Writes both files in place; always re-runs (B14).
    run_gen_npm.has_side_effects = true;
    const gen_npm_step = b.step("gen-npm", "Regenerate packages/js-npm/configs.{js,d.ts} from the Zig config tables");
    gen_npm_step.dependOn(&run_gen_npm.step);
    // The generator's pure emit logic runs corpus-free in the suite.
    _ = addTestStep(b, test_step, "tools/gen_npm.zig", target, optimize, &.{w});
    // Freshness gate: committed files must match the generator's output.
    _ = addTestStep(b, test_step, "tests/npm_generated_test.zig", target, optimize, &.{ w, .{ .name = "gen_npm", .module = gen_npm_mod } });

    // gen-version: stamp src/root.zig's `pub const version` into every package
    // manifest (Zig, three npm, Cargo's four occurrences). Same setCwd(.) and
    // always-re-runs shape as gen-npm, but it rewrites one field per file
    // rather than emitting whole files — see tools/gen_version.zig.
    const gen_version_mod = b.createModule(.{
        .root_source_file = b.path("tools/gen_version.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{w},
    });
    const gen_version_exe = b.addExecutable(.{ .name = "gen-version", .root_module = gen_version_mod });
    const run_gen_version = b.addRunArtifact(gen_version_exe);
    run_gen_version.setCwd(b.path("."));
    // Rewrites manifest fields in place; always re-runs (B14).
    run_gen_version.has_side_effects = true;
    const gen_version_step = b.step("gen-version", "Stamp src/root.zig's version into every package manifest");
    gen_version_step.dependOn(&run_gen_version.step);
    // Drift gate: every manifest must already carry the canonical version.
    _ = addTestStep(b, test_step, "tests/version_sync_test.zig", target, optimize, &.{ w, .{ .name = "gen_version", .module = gen_version_mod } });
    // Drift gate for the committed WASM artefacts — copy-equality and a
    // version pin. Deliberately *not* a freshness proof; see the file's
    // header for why only `scripts/release.sh` can be one.
    _ = addTestStep(b, test_step, "tests/wasm_freshness_test.zig", target, optimize, &.{w});
    // pngine build-boundary test (pngine-shaders phase 01, Task 1): the
    // native graph resolved SJON, so `pngine_support` is true, a
    // corpus-shaped `(wgsl …)` form is readable through SJON's public
    // AST readers, and `wgslender.Pngine` is present. Registered only
    // when the dependency resolved — on a null (pre-fetch) pass the
    // runner is about to fetch sjon and re-run build() anyway.
    if (sjon_mod) |m| {
        _ = addTestStep(b, test_step, "tests/pngine_build_test.zig", target, optimize, &.{
            w,
            .{ .name = "sjon", .module = m },
        });
        // pngine public Zig API (phase 05, Task 5): drives discovery →
        // assembleRoot → mapDiagnostics → remapSourceMap through the
        // facade alone with an in-memory provider, and asserts the
        // ownership and error contracts docs/pngine-api.md states.
        _ = addTestStep(b, test_step, "tests/pngine_api_test.zig", target, optimize, &.{w});
        // Selection tests import the module defined beside the CLI exe.
        _ = addTestStep(b, test_step, "tests/pngine_cli_test.zig", target, optimize, &.{
            w,
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
        });
        // Composed CLI output (phase 05, Task 2): mapped text/JSON output,
        // root-specific diagnostics, graph errors, and fix scoping.
        _ = addTestStep(b, test_step, "tests/pngine_cli_output_test.zig", target, optimize, &.{
            w,
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
            .{ .name = "PngineOutput", .module = pngine_output_mod },
        });
        // Artifact commands over one selected pngine root (phase 05, Task 3).
        _ = addTestStep(b, test_step, "tests/pngine_artifacts_test.zig", target, optimize, &.{
            w,
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
            .{ .name = "PngineArtifacts", .module = pngine_artifacts_mod },
        });
        // Author-origin source maps for composed minification (phase 05,
        // Task 4): assembled→author translation, hoisted directives, names,
        // inline virtual URIs, CRLF/UTF-16 columns, empty and dropped maps.
        _ = addTestStep(b, test_step, "tests/pngine_sourcemap_test.zig", target, optimize, &.{
            w,
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
            .{ .name = "PngineArtifacts", .module = pngine_artifacts_mod },
        });
        // Flag-table tests live with the CLI so the private spec table is
        // testable without widening its visibility.
        _ = addTestStep(b, test_step, "cli/main.zig", target, optimize, &.{
            w,
            .{ .name = "build_options", .module = native_options_mod },
            .{ .name = "PngineSelection", .module = pngine_selection_mod },
            .{ .name = "PngineOutput", .module = pngine_output_mod },
            .{ .name = "PngineArtifacts", .module = pngine_artifacts_mod },
        });
    }

    // LSP Handler tests
    _ = addTestStep(b, test_step, "lsp/Handler.zig", target, optimize, &.{
        w,
        .{ .name = "build_options", .module = native_options_mod },
        .{ .name = "pngine_path", .module = pngine_path_mod },
    });
    // LSP URI helper tests. The conversion itself lives in the pure
    // `src/pngine/Path.zig` module so the native project identity and the
    // LSP workspace-root decode cannot drift.
    _ = addTestStep(b, test_step, "lsp/uri.zig", target, optimize, &.{
        .{ .name = "pngine_path", .module = pngine_path_mod },
    });
    // pngine path identity (pngine-shaders phase 01, Task 2). Pure std;
    // no SJON and no `wgslender` module, so this runs on the null
    // lazy-dependency pass too.
    _ = addTestStep(b, test_step, "tests/pngine_path_test.zig", target, optimize, &.{
        .{ .name = "pngine_path", .module = pngine_path_mod },
    });
    // pngine fragment assembly (pngine-shaders phase 02, Tasks 1–2). Pure
    // library code; runs on the null lazy-dependency pass too.
    _ = addTestStep(b, test_step, "tests/pngine_assemble_test.zig", target, optimize, &.{
        .{ .name = "pngine_assemble", .module = pngine_assemble_mod },
    });
    // pngine origin mapping (pngine-shaders phase 02, Task 3). Consumes the
    // assembly suite's module types, so it is registered beside it.
    _ = addTestStep(b, test_step, "tests/pngine_mapping_test.zig", target, optimize, &.{
        .{ .name = "pngine_assemble", .module = pngine_assemble_mod },
    });
    // pngine strict extraction (pngine-shaders phase 01, Task 3). The
    // extractor imports SJON, so the module and the suite exist only
    // when the lazy dependency resolved.
    if (sjon_mod) |m| {
        const pngine_extract_mod = b.addModule("pngine_extract", .{
            .root_source_file = b.path("src/pngine/Extract.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "sjon", .module = m },
            },
        });
        _ = addTestStep(b, test_step, "tests/pngine_extract_test.zig", target, optimize, &.{
            .{ .name = "pngine_extract", .module = pngine_extract_mod },
            .{ .name = "sjon", .module = m },
        });
        // pngine discovery and reverse membership (pngine-shaders phase 01,
        // Task 4). These suites import the native `wgslender` graph because
        // `Pngine.Discovery`/`Pngine.Store` must be reachable exactly where
        // the production Handler reaches them; they bind the in-memory
        // provider in `tests/pngine_test_provider.zig`.
        _ = addTestStep(b, test_step, "tests/pngine_discovery_test.zig", target, optimize, &.{w});
        // pngine store overlays / hashes / invalidation / opt-out (Task 5).
        // Imports Handler so the document-lifecycle hooks are exercised as
        // the native LSP wires them.
        _ = addTestStep(b, test_step, "tests/pngine_store_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });
        // pngine native transport (Task 6): watcher registration, watched
        // create/change/delete routing, provider failure, open-buffer
        // precedence and the D45 no-watcher boundaries. Drives the real
        // NativeServer bodies with the in-memory provider.
        _ = addTestStep(b, test_step, "tests/pngine_transport_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "NativeServer", .module = native_server_mod },
        });
        // pngine per-root composed analysis (phase 03, Task 1): assembled
        // validation, content-keyed analysis cache, unsaved-buffer
        // authority and the per-root minify-estimate slot.
        _ = addTestStep(b, test_step, "tests/pngine_analysis_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });
        // pngine request mapping and origin-aware result shapes (phase 04,
        // Task 1): author↔assembled round trips, multi-root contexts, inline
        // origins, invalid positions, and the native Location /
        // WorkspaceChanges codecs. The native adapter cases prove the
        // standalone response shapes did not move.
        _ = addTestStep(b, test_step, "tests/pngine_navigation_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
            .{ .name = "wire", .module = wire_mod },
            .{ .name = "native_navigation", .module = native_navigation_mod },
            .{ .name = "native_symbols", .module = native_symbols_mod },
        });
        // pngine references, document highlights, and safe multi-file rename
        // (phase 04, Task 3): shared declaration identity and dedupe,
        // divergent-root refusal, includeDeclaration, inline reference/edit
        // boundary, unsaved sibling ranges, collision safety and local
        // highlights.
        _ = addTestStep(b, test_step, "tests/pngine_rename_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
            .{ .name = "native_navigation", .module = native_navigation_mod },
            .{ .name = "native_symbols", .module = native_symbols_mod },
        });
        // pngine composed completion and member resolution (phase 04,
        // Task 4): imported/root/inline module scope, assembled-offset
        // locals, shadowing, root type conflicts, sibling member bases and
        // the error-recovery name fallback's compatibility bound.
        _ = addTestStep(b, test_step, "tests/pngine_completion_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });
        // pngine per-file editing views (phase 04, Task 5): semantic-token
        // classification across parts with a local-only token stream,
        // origin-filtered inlay hints, safe quick actions from mapped
        // diagnostics, and the local formatting/outline boundaries.
        _ = addTestStep(b, test_step, "tests/pngine_editing_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });
        // pngine inline virtual documents and native provider parity
        // (phase 04, Task 6): stable URI codec, inline part serving,
        // missing/stale invalidation, cross-boundary navigation and the
        // open-buffer vs filesystem result-shape parity.
        _ = addTestStep(b, test_step, "tests/pngine_virtual_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "lspkit", .module = lspkit_mod },
            .{ .name = "wire", .module = wire_mod },
            .{ .name = "native_editing", .module = native_editing_mod },
            .{ .name = "native_navigation", .module = native_navigation_mod },
            .{ .name = "NativeServer", .module = native_server_mod },
        });
        // pngine composed diagnostic projection (phase 03, Task 2): mapped
        // validator ranges, hoisted directives, part boundaries, related
        // information on another file, EOF fallback and quick-fix safety.
        _ = addTestStep(b, test_step, "tests/pngine_diagnostics_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });
        // pngine whole-unit lint semantics (phase 03, Task 4): liveness
        // intersection across containing roots, local style dedupe,
        // unambiguous module-size findings and safe quick fixes.
        _ = addTestStep(b, test_step, "tests/pngine_lint_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });
        // pngine composed push/pull diagnostics (phase 03, Task 5): sibling
        // republish fanout, pull freshness/result ids, standalone parity,
        // capability advertisement and watched-change refresh requests.
        _ = addTestStep(b, test_step, "tests/pngine_diagnostic_transport_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
            .{ .name = "lsp", .module = lsp_mod },
            .{ .name = "NativeServer", .module = native_server_mod },
        });
        // pngine warm-keystroke budget (phase 03, Task 6). After a warm
        // discovery and root analysis, 200 buffer edits must perform zero
        // discovery scans, zero project provider reads, zero `.sjon` reads
        // and zero unrelated-root analyses. The test prints the counters,
        // so a green run states exactly what it observed.
        _ = addTestStep(b, test_step, "tests/pngine_perf_test.zig", target, optimize, &.{
            w,
            .{ .name = "Handler", .module = handler_mod },
        });

        // pngine corpus acceptance (phase 03, Task 6) — opt-in, like the
        // tint tier. The inercia checkout is a read-only sibling input;
        // without `-Dinercia=<path>` the step prints a plain skip line and
        // exits 0, and the ordinary `test` step never depends on it. The
        // native filesystem provider is the same one `NativeServer` binds,
        // so the gate reads the corpus exactly as the editor does.
        const inercia_path = b.option(
            []const u8,
            "inercia",
            "Path to an inercia-2026 checkout for the opt-in pngine-corpus-test step",
        );
        const corpus_step = b.step(
            "pngine-corpus-test",
            "Run the opt-in pngine diagnostics corpus gate (-Dinercia=<path>)",
        );
        if (inercia_path) |path| {
            if (hasFile(b, "tests/pngine_corpus_test.zig")) {
                const corpus_options = b.addOptions();
                corpus_options.addOptionPathUntracked("inercia_root", b.graph.cwdRelativePath(path));
                const native_source_provider_mod = b.addModule("native_source_provider", .{
                    .root_source_file = b.path("lsp/native/source_provider.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "wgslender", .module = wgslender_mod },
                    },
                });
                const corpus_test = b.addTest(.{
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("tests/pngine_corpus_test.zig"),
                        .target = target,
                        .optimize = optimize,
                        .imports = &.{
                            w,
                            .{ .name = "Handler", .module = handler_mod },
                            .{ .name = "native_source_provider", .module = native_source_provider_mod },
                            .{ .name = "corpus_config", .module = corpus_options.createModule() },
                        },
                    }),
                });
                const run_corpus = b.addRunArtifact(corpus_test);
                // Test runs must execute even on a warm cache (B14).
                run_corpus.has_side_effects = true;
                corpus_step.dependOn(&run_corpus.step);
            } else {
                const skip = b.addSystemCommand(&.{
                    "echo",
                    "pngine corpus gate skipped: tests/pngine_corpus_test.zig is absent",
                });
                corpus_step.dependOn(&skip.step);
            }
        } else {
            const skip = b.addSystemCommand(&.{
                "echo",
                "pngine corpus gate skipped: pass -Dinercia=<path> to enable it",
            });
            corpus_step.dependOn(&skip.step);
        }
    }
    // Code action integration tests
    _ = addTestStep(b, test_step, "tests/code_action_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Node-at-position tests
    _ = addTestStep(b, test_step, "tests/node_at_position_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // LSP feature tests
    _ = addTestStep(b, test_step, "tests/hover_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/definition_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/workspace_symbols_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/references_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/document_highlight_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/rename_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/completion_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/signature_help_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/document_symbols_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/folding_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/type_definition_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/inlay_hints_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/unused_warnings_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/code_lens_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/incremental_sync_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Incremental splice retirement — detached declaration symbols are
    // tombstoned (`Symbol.Flags.is_retired`) and every reporting surface
    // must filter them.
    _ = addTestStep(b, test_step, "tests/incremental_retire_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // LSP-driven analysis cache + wiring tests: every scenario drives
    // openDocument → changeDocumentIncremental → analyzeDocument and
    // cross-checks diagnostics against a fresh analyzeWithOptions oracle
    // on the document's current source (the strongest consistency check
    // for the incremental wiring).
    _ = addTestStep(b, test_step, "tests/lsp_analysis_cache_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // UTF-16 position-encoding regressions: pin that
    // lspPositionToOffset / offsetToLspPosition + the helper-routed
    // diagnostic ranges count UTF-16 code units (matching the
    // `positionEncoding: utf-16` we advertise in initialize).
    _ = addTestStep(b, test_step, "tests/lsp_position_encoding_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // PositionMapper differential gate: the line-index conversions must
    // agree with the linear helpers at every offset of every corpus
    // source (including the 70 KB sceneW.wgsl), `null`s included.
    _ = addTestStep(b, test_step, "tests/lsp_position_mapper_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // bench-lsp: wall-clock timings for the per-result LSP handlers.
    // Deliberately NOT on `test_step` — timings are noisy and the corpus
    // shaders are large; correctness for the same code is gated by
    // tests/lsp_position_mapper_test.zig. Wants -Doptimize=ReleaseFast.
    {
        const bench = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/lsp_bench.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{ w, .{ .name = "Handler", .module = handler_mod } },
            }),
        });
        const run_bench = b.addRunArtifact(bench);
        run_bench.has_side_effects = true; // always re-run; it prints timings
        const bench_step = b.step("bench-lsp", "Benchmark LSP request handlers (use -Doptimize=ReleaseFast)");
        bench_step.dependOn(&run_bench.step);
    }
    // End-to-end publishDiagnostics JSON payload tests — drive WGSL
    // sources through validateDocument + bridge + writeNotification and
    // assert the serialized code / codeDescription.href / relatedInformation
    // shape every editor consumes.
    _ = addTestStep(b, test_step, "tests/lsp_publish_diagnostics_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "bridge", .module = bridge_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    // End-to-end tests for the pull-mode `textDocument/diagnostic`
    // response (LSP 3.17) — drives `bridge.buildPullReport` + `lsp.writeResponse`.
    _ = addTestStep(b, test_step, "tests/lsp_pull_diagnostic_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "bridge", .module = bridge_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    // Unit tests for the shared diagnostic-items JSON encoder. Lives in
    // `lsp/wire/` so both transports (and the parity harness) can reach
    // it as a registered module.
    _ = addTestStep(b, test_step, "lsp/wire/primitives.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/diagnostics.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/navigation.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/call_hierarchy.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/edits.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/symbols.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/code_actions.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/editing.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "lsp/wire/workspace_commands.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/const_inventory_lsp_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Native parity harness — asserts `lspkit/diagnostics.zig` and
    // `wire/diagnostics.zig` produce byte-equivalent JSON for every
    // `QuickFixHint` variant.
    _ = addTestStep(b, test_step, "lsp/lspkit/diagnostics.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    _ = addTestStep(b, test_step, "tests/lsp_diagnostic_parity_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "lspkit", .module = lspkit_mod },
        .{ .name = "wire", .module = wire_mod },
    });
    // Parity harness for navigation + call_hierarchy: same property as
    // diagnostics, but for `lspkit/{navigation,call_hierarchy}.zig` vs
    // `wire/{navigation,call_hierarchy}.zig`.
    _ = addTestStep(b, test_step, "tests/lsp_navigation_parity_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "lspkit", .module = lspkit_mod },
        .{ .name = "wire", .module = wire_mod },
    });
    // Capability-advertisement parity: the native `server_capabilities`
    // struct and the WASM `Handler.capabilities_json` blob must offer
    // the same feature set (values too, executeCommandProvider excepted
    // — its command lists diverge by design).
    _ = addTestStep(b, test_step, "tests/lsp_capabilities_parity_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "wire", .module = wire_mod },
        .{ .name = "native_lifecycle", .module = native_lifecycle_mod },
    });
    // `textDocument/declaration` must answer exactly what
    // `textDocument/definition` answers (WGSL has no forward decls).
    _ = addTestStep(b, test_step, "tests/lsp_declaration_route_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "wire", .module = wire_mod },
        .{ .name = "NativeServer", .module = native_server_mod },
    });
    // Parity harness for symbols + edits + code_actions: same property
    // as the navigation harness but covers the recursive `DocumentSymbol`,
    // the `WorkspaceEdit.changes` map, and the composed `CodeAction`
    // shape — `lspkit/{edits,symbols,code_actions}.zig` vs
    // `wire/{edits,symbols,code_actions}.zig`.
    _ = addTestStep(b, test_step, "tests/lsp_symbols_parity_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "lspkit", .module = lspkit_mod },
        .{ .name = "wire", .module = wire_mod },
    });
    // Parity harness for the editing batch + workspace_commands. Asserts
    // `lspkit/{editing,workspace_commands}.zig` and
    // `wire/{editing,workspace_commands}.zig` produce byte-equivalent
    // JSON, including the InlayHint LabelPart `def_range` null-vs-set
    // case the migration plan called out as a known divergence.
    _ = addTestStep(b, test_step, "tests/lsp_editing_parity_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "lspkit", .module = lspkit_mod },
        .{ .name = "wire", .module = wire_mod },
    });
    // Error-envelope parity for `workspace/executeCommand` — drives both
    // transports' workspace-command error paths and asserts the JSON-RPC
    // `code` matches between native (`@errorName(err)` via lsp-kit) and
    // wasm (hardcoded English via `sendErrorCode`). Each side's message
    // is locked separately so accidental drift fails a test.
    _ = addTestStep(b, test_step, "tests/lsp_workspace_error_parity_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "wire", .module = wire_mod },
        .{ .name = "native_workspace_commands", .module = native_workspace_commands_mod },
        .{ .name = "wasm_workspace_commands", .module = wasm_workspace_commands_mod },
    });
    // Both transports' `initialize` serverInfo must carry the core
    // `wgslender.version`, not a hand-edited literal.
    _ = addTestStep(b, test_step, "tests/lsp_server_info_version_test.zig", target, optimize, &.{
        w,
        .{ .name = "native_lifecycle", .module = native_lifecycle_mod },
        .{ .name = "wasm_lifecycle", .module = wasm_lifecycle_mod },
    });
    // A workspace/configuration response must trigger the client-side
    // pull refreshes (diagnostics, inlay hints, code lenses).
    _ = addTestStep(b, test_step, "tests/lsp_config_refresh_test.zig", target, optimize, &.{
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "wasm_lifecycle", .module = wasm_lifecycle_mod },
    });
    // Internal smoke tests for the shared parity helpers module
    // (`jsonEql`, `expectEqualErrorCode` round-trip, escape-aware
    // `buildAndParseWasmErrorEnvelope`). Lives in its own file so the
    // inline tests don't fire inside every parity-test binary that
    // imports `lsp_parity_helpers.zig` as a sibling module.
    _ = addTestStep(b, test_step, "tests/lsp_parity_helpers_test.zig", target, optimize, &.{
        .{ .name = "lsp", .module = lsp_mod },
        .{ .name = "wire", .module = wire_mod },
    });
    // Standalone test for the lspkit edits + symbols + code_actions
    // bridges (assertions on the resulting `lsp.types.*` shape).
    _ = addTestStep(b, test_step, "lsp/lspkit/edits.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    _ = addTestStep(b, test_step, "lsp/lspkit/symbols.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    _ = addTestStep(b, test_step, "lsp/lspkit/code_actions.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    _ = addTestStep(b, test_step, "lsp/lspkit/editing.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    _ = addTestStep(b, test_step, "lsp/lspkit/workspace_commands.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    // Regression test for publishDiagnostics message/codeDescription.href
    // corruption after codeLens/documentHighlight + incremental edit.
    // Drives the Handler directly and renders through the same
    // `wire/diagnostics.appendDiagnosticItems` path the WASM transport
    // uses, so byte-level assertions see what an editor sees on the wire.
    _ = addTestStep(b, test_step, "lsp/diagnostic_corruption_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "wire", .module = wire_mod },
    });
    // Phase 7 idle-debounce data structure. Pure unit tests against the
    // arm / clear / popDue / nextDeadline contract that the native
    // timer thread will later drive.
    _ = addTestStep(b, test_step, "lsp/Debouncer.zig", target, optimize, &.{});
    // LSP analyze perf smoke: records Lexer.tokenize invocations
    // across a 200-keystroke burst against bridge.wgsl. Enforces a
    // generous upper bound so a reintroduced tokenize path in
    // analyzeDocument surfaces before it ships.
    _ = addTestStep(b, test_step, "tests/lsp_analyze_perf_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // `textDocument/didSave` wiring — handler must be source-preserving
    // and cache-preserving.
    _ = addTestStep(b, test_step, "tests/lsp_did_save_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // `workspace/configuration` + `workspace/didChangeConfiguration`
    // settings merge semantics and inlay-hint gating.
    _ = addTestStep(b, test_step, "tests/lsp_configuration_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Minify-mode settings resolver (precedence merge of magic comment,
    // workspace, and project-config layers).
    _ = addTestStep(b, test_step, "tests/minify_settings_test.zig", target, optimize, &.{w});
    // Per-document magic-comment scanner for `// wgslender-minify-*`
    // directives that override workspace/project mode.
    _ = addTestStep(b, test_step, "tests/magic_comment_test.zig", target, optimize, &.{w});
    // Phase 3 byte-size estimator: dry-run Printer + length-only renamer.
    // Ground-truth parity against wgslender.minifyWithOptions on the
    // compute.toys corpus plus correctness tests on small fixtures.
    _ = addTestStep(b, test_step, "tests/minify_estimator_test.zig", target, optimize, &.{w});
    // LSP-layer plumbing for minifier-mode: Handler settings parse,
    // effectiveMinify accessor, workspace/executeCommand dispatch.
    _ = addTestStep(b, test_step, "tests/lsp_minify_settings_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Phase 4 byte-size inlay hints emitted by the LSP when minifier-mode
    // is `insights` or `strict`.
    _ = addTestStep(b, test_step, "tests/lsp_minify_inlay_hints_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Phase 5a — minify lint rules (`minify/unused-const`,
    // `minify/unused-override`, `minify/external-binding-blocks-rename`)
    // and the LSP wiring that surfaces them in `mode=strict`.
    _ = addTestStep(b, test_step, "tests/lint_minify_rules_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/lsp_minify_rules_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Phase 6 — module-level total-size code lens + showMinifiedOutput
    // command. Lives next to the other lsp_minify_* suites.
    _ = addTestStep(b, test_step, "tests/lsp_minify_code_lens_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // Phase 7 — per-document `MinifyEstimator` cache + recompute
    // notification. Drives the Handler through inlay-hint / code-lens /
    // M-rule paths and verifies a single cached estimator run is
    // shared across all of them, plus the invalidation hooks.
    _ = addTestStep(b, test_step, "tests/lsp_minify_perf_test.zig", target, optimize, &.{
        w,
        .{ .name = "Handler", .module = handler_mod },
        .{ .name = "NativeServer", .module = native_server_mod },
        .{ .name = "lsp", .module = lsp_mod },
    });
    _ = addTestStep(b, test_step, "tests/formatting_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // The plain `format(source)` export's goldens: byte-identical to the LSP
    // handler's formatting over the shared fixtures + testdata, idempotent,
    // and input-preserving on parse failure.
    _ = addTestStep(b, test_step, "tests/format_parity_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/semantic_tokens_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/selection_range_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    _ = addTestStep(b, test_step, "tests/call_hierarchy_test.zig", target, optimize, &.{ w, .{ .name = "Handler", .module = handler_mod } });
    // OOM exhaustive tests
    _ = addTestStep(b, test_step, "tests/oom_test.zig", target, optimize, &.{w});
    // Fuzz tests
    _ = addTestStep(b, test_step, "tests/exhaustive/fuzz_test.zig", target, optimize, &.{w});
    // Determinism tests
    _ = addTestStep(b, test_step, "tests/determinism_test.zig", target, optimize, &.{w});
    // Inference tests (spec §8.2 rank table, and future inference surface).
    _ = addTestStep(b, test_step, "tests/inference/conversion_rank_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/const_classification_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/overload_same_as_arg_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/overload_mixed_args_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/template_inference_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/operator_types_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/operator_result_pin_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/operator_overload_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/struct_return_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/swizzle_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/pointer_reference_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/bitcast_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/math_builtins_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/texture_overload_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/abstract_promotion_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/expr_types_coverage_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/expectation_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/literal_range_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/load_rule_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/overload_engine_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/overload_phase2_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/overload_phase3c_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/overload_phase3d_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/sig_shape_invariant_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/builtin_rejection_test.zig", target, optimize, &.{w});
    _ = addTestStep(b, test_step, "tests/inference/named_edge_cases_test.zig", target, optimize, &.{w});
    if (tint_oracle_import) |oracle| {
        _ = addTestStep(b, test_step, "tests/exhaustive/inference_corpus_pinning_test.zig", target, optimize, &.{ w, oracle });
    }
    // Tint expected-file verdict oracle — pure classifier with corpus-free
    // fixture tests (feeds the triage golden).
    _ = addTestStep(b, test_step, "tests/exhaustive/tint_oracle.zig", target, optimize, &.{});
}

/// True when `path` exists relative to the build root.
///
/// Used to keep the exhaustive test tier (`tests/exhaustive/`, a licensed
/// submodule) optional: a checkout without it configures and tests normally.
fn hasFile(b: *std.Build, path: []const u8) bool {
    // 0.17: the build root is a Cache.Path (root_dir + sub_path), not a
    // Cache.Directory (mapping row B04).
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const full = if (b.root.sub_path.len == 0) path else std.fmt.bufPrint(
        &buf,
        "{s}/{s}",
        .{ b.root.sub_path, path },
    ) catch return false;
    b.root.root_dir.handle.access(b.graph.io, full, .{}) catch return false;
    return true;
}

/// Registers `source` as a test step, skipping it when the file is absent.
///
/// Returns null for a skipped file so callers that hang a named step off the
/// result can skip that too, rather than publishing a step that does nothing.
fn addTestStep(
    b: *std.Build,
    test_step: *std.Build.Step,
    source: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
) ?*std.Build.Step {
    if (!hasFile(b, source)) return null;
    const t = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const run = b.addRunArtifact(t);
    // Zig 0.17 reuses an earlier test run when nothing changed (mapping
    // row B14); a `zig build test` that must always execute its tests —
    // release.sh, CI, watch loops — needs this flag. Portable: 0.16
    // executes test runs unconditionally and ignores the extra work.
    run.has_side_effects = true;
    test_step.dependOn(&run.step);
    return &run.step;
}

/// The C static library, built the way its consumers take it:
/// `packages/rust/wgslender-sys/build.rs`, `examples/c`, and the
/// `lib-pic-check` step that vouches for the first of those.
///
/// Position-independent, which is not Zig's default for a static library.
/// The archive does not stay static: `wgslender-sys` links it into
/// `wgslender-macros`, a proc-macro crate, and a proc-macro crate is a shared
/// object. Without PIC that link dies on Linux — `relocation R_X86_64_32
/// cannot be used against local symbol; recompile with -fPIC` on x86_64,
/// `R_AARCH64_ABS64` in read-only vtables on aarch64 — which is how every
/// published version through 1.4.0 failed the Linux users of the Rust package
/// (issue #1). GNU ld on aarch64 let it through with `DT_TEXTREL` stamped on
/// the result, which is the same defect deferred to load time. Nothing on
/// macOS could have shown it: Mach-O code is PIC whatever is asked for.
/// Executables that link the archive, such as `examples/c`, lose nothing.
fn staticLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options_mod: *std.Build.Module,
) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = "wgslender",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            // src/lib.zig reaches src/root.zig by relative import, so the
            // build_options import (the pngine gating root.zig reads) rides
            // this module — always the core (pngine_support=false) options:
            // the C library is a project-free graph.
            .imports = &.{
                .{ .name = "build_options", .module = build_options_mod },
            },
        }),
    });
}
