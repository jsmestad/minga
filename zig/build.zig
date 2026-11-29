const std = @import("std");

const GeneratedArtifact = struct {
    path: []const u8,
    generator: []const u8,
};

const generated_zig_artifacts = [_]GeneratedArtifact{
    .{ .path = "src/generated/protocol_opcodes.zig", .generator = "mix protocol.gen" },
    .{ .path = "src/generated/protocol_schema_test.zig", .generator = "mix protocol.gen" },
    .{ .path = "src/generated/protocol_command_size.zig", .generator = "mix protocol.gen" },
    .{ .path = "src/generated/language_aliases.zig", .generator = "mix language_aliases.gen" },
};

fn ensureGeneratedZigArtifacts(b: *std.Build) void {
    var missing: [generated_zig_artifacts.len]GeneratedArtifact = undefined;
    var missing_count: usize = 0;

    for (generated_zig_artifacts) |artifact| {
        b.dependOnFileMetadata(b.path(artifact.path));
        if (b.root.access(b.graph.io, artifact.path, .{})) |_| {} else |err| switch (err) {
            error.FileNotFound => {
                missing[missing_count] = artifact;
                missing_count += 1;
            },
            else => std.debug.panic("failed to check for generated Zig build artifacts at {s}: {s}", .{ artifact.path, @errorName(err) }),
        }
    }

    if (missing_count == 0) return;

    std.debug.print("error: missing generated Zig build artifacts.\nRun the listed generator(s) from the repository root, then rerun `zig build` in `zig/`.\nMissing files:\n", .{});
    for (missing[0..missing_count]) |artifact| {
        std.debug.print("  - {s} (run `{s}`)\n", .{ artifact.path, artifact.generator });
    }
    std.process.exit(1);
}

/// Configure native helpers, parser tests, and the highlight benchmark.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Zig's x86_64 ELF linker rejects R_X86_64_PC64 relocations in newer glibc .sframe sections.
    // Use LLVM code generation with bundled LLD for Linux x86_64 final links; leave other targets on Zig's default.
    // LLD alone crashes when paired with Zig 0.16's default x86_64 code generator.
    const use_lld: ?bool = if (target.result.os.tag == .linux and target.result.cpu.arch == .x86_64) true else null;

    ensureGeneratedZigArtifacts(b);

    // ── Tree-sitter static library ────────────────────────────────────────
    // Always optimize vendored C code — query compilation is 100x slower
    // in debug mode, and we never debug third-party C libraries.
    const c_optimize: std.builtin.OptimizeMode = .ReleaseFast;
    // Measurement only (#4472): `-Dc-assertions=true` keeps the vendored C's assert() calls, which ReleaseFast
    // removes by defining NDEBUG. Off by default, so the shipping build is unchanged.
    const c_assertions = b.option(bool, "c-assertions", "Compile the vendored tree-sitter C with assert() enabled") orelse false;

    // Query-cursor work counters are compiled into the highlight benchmark only; the parser and its tests never
    // carry them.
    const parser_options = b.addOptions();
    parser_options.addOption(bool, "highlight_work_counters", false);
    const bench_options = b.addOptions();
    bench_options.addOption(bool, "highlight_work_counters", true);

    const ts_lib = b.addLibrary(.{
        .name = "tree-sitter",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = c_optimize,
        }),
    });
    ts_lib.root_module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter/src/lib.c"),
        .flags = if (c_assertions) &.{ "-std=c11", "-D_GNU_SOURCE", "-UNDEBUG" } else &.{ "-std=c11", "-D_GNU_SOURCE" },
    });
    ts_lib.root_module.addIncludePath(b.path("vendor/tree-sitter/src"));
    ts_lib.root_module.addIncludePath(b.path("vendor/tree-sitter/include"));
    ts_lib.root_module.link_libc = true;

    // ── Grammar static libraries ───────────────────────────────────────
    const Grammar = struct {
        name: []const u8,
        has_scanner: bool,
        /// Extra C flags for the scanner (e.g. to suppress UB in vendored code).
        scanner_extra_flags: []const []const u8 = &.{},
    };
    const grammars = [_]Grammar{
        .{ .name = "elixir", .has_scanner = true },
        .{ .name = "heex", .has_scanner = false },
        .{ .name = "json", .has_scanner = false },
        // YAML scanner casts char* to int16_t* without alignment guarantees.
        .{ .name = "yaml", .has_scanner = true, .scanner_extra_flags = &.{"-fno-sanitize=undefined"} },
        .{ .name = "toml", .has_scanner = true },
        .{ .name = "markdown", .has_scanner = true },
        .{ .name = "markdown_inline", .has_scanner = true },
        .{ .name = "ruby", .has_scanner = true },
        .{ .name = "javascript", .has_scanner = true },
        .{ .name = "typescript", .has_scanner = true },
        .{ .name = "tsx", .has_scanner = true },
        .{ .name = "go", .has_scanner = false },
        .{ .name = "rust", .has_scanner = true },
        .{ .name = "zig", .has_scanner = false },
        .{ .name = "erlang", .has_scanner = true },
        .{ .name = "bash", .has_scanner = true },
        .{ .name = "c", .has_scanner = false },
        .{ .name = "cpp", .has_scanner = true },
        .{ .name = "html", .has_scanner = true },
        .{ .name = "css", .has_scanner = true },
        .{ .name = "lua", .has_scanner = true },
        .{ .name = "python", .has_scanner = true },
        .{ .name = "kotlin", .has_scanner = true },
        .{ .name = "gleam", .has_scanner = true },
        .{ .name = "java", .has_scanner = false },
        .{ .name = "c_sharp", .has_scanner = true },
        .{ .name = "php", .has_scanner = true },
        .{ .name = "dockerfile", .has_scanner = true },
        .{ .name = "hcl", .has_scanner = true },
        .{ .name = "scss", .has_scanner = true },
        .{ .name = "graphql", .has_scanner = false },
        .{ .name = "nix", .has_scanner = true },
        .{ .name = "ocaml", .has_scanner = true },
        .{ .name = "haskell", .has_scanner = true },
        .{ .name = "scala", .has_scanner = true },
        .{ .name = "r", .has_scanner = true },
        .{ .name = "dart", .has_scanner = true },
        .{ .name = "make", .has_scanner = false },
        .{ .name = "diff", .has_scanner = false },
        .{ .name = "elisp", .has_scanner = false },
        .{ .name = "clojure", .has_scanner = false },
        .{ .name = "objc", .has_scanner = false },
        .{ .name = "sql", .has_scanner = true },
        .{ .name = "xml", .has_scanner = true },
        .{ .name = "ini", .has_scanner = false },
        .{ .name = "swift", .has_scanner = true },
        .{ .name = "vim", .has_scanner = true },
        .{ .name = "protobuf", .has_scanner = false },
        .{ .name = "fish", .has_scanner = true },
        .{ .name = "perl", .has_scanner = true },
    };

    var grammar_libs: [grammars.len]*std.Build.Step.Compile = undefined;
    for (grammars, 0..) |g, i| {
        grammar_libs[i] = addGrammar(b, target, c_optimize, g.name, g.has_scanner, g.scanner_extra_flags, c_assertions);
    }

    const test_step = b.step("test", "Run unit tests");

    // Translate the same platform headers with the pinned Zig toolchain, without a separate build dependency.
    const parser_c = b.addTranslateC(.{
        .root_source_file = b.path("src/parser_bindings.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    // ── Parser executable (tree-sitter only) ──────────────────────────────
    // The Zig renderer (libvaxis/zigzag) was removed in #2223. This build now
    // produces the parser, POSIX transport helpers, and highlight benchmark.
    const parser_exe = b.addExecutable(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .name = "minga-parser",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parser_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    parser_exe.root_module.addOptions("build_options", parser_options);
    parser_exe.root_module.addImport("parser_c", parser_c);
    parser_exe.root_module.link_libc = true;
    parser_exe.root_module.addCSourceFile(.{ .file = b.path("src/regex_sizeof.c"), .flags = &.{"-std=c11"} });
    parser_exe.root_module.linkLibrary(ts_lib);
    for (grammar_libs) |gl| parser_exe.root_module.linkLibrary(gl);
    b.installArtifact(parser_exe);

    // ── Hook runner executable (one-shot POSIX process-group helper) ─────
    const hook_runner_exe = b.addExecutable(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .name = "minga-hook-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hook_runner_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    hook_runner_exe.root_module.link_libc = true;
    b.installArtifact(hook_runner_exe);

    // ── Shell output reader (one-credit POSIX FIFO transport) ────────────
    const shell_output_reader_exe = b.addExecutable(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .name = "minga-shell-output-reader",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shell_output_reader_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    shell_output_reader_exe.root_module.link_libc = true;
    if (target.result.os.tag == .macos) {
        const darwin_select = b.addTranslateC(.{
            .root_source_file = b.path("src/shell_output_reader_darwin.h"),
            .target = target,
            .optimize = optimize,
        });
        shell_output_reader_exe.root_module.addImport("darwin_select", darwin_select.createModule());
    }
    b.installArtifact(shell_output_reader_exe);

    // ── Clone tree (copy-on-write clone for agent overlays) ──────────────
    const clone_tree_exe = b.addExecutable(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .name = "minga-clone-tree",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/clone_tree_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    clone_tree_exe.root_module.link_libc = true;
    b.installArtifact(clone_tree_exe);

    // Language server process lifetime guard (stdio stays on the original pipes).
    const lsp_guard_exe = b.addExecutable(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .name = "minga-lsp-guard",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    lsp_guard_exe.root_module.addCSourceFile(.{ .file = b.path("src/lsp_guard.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    b.installArtifact(lsp_guard_exe);

    // Parser tests (highlighter, predicates, posix_regex)
    const parser_tests = b.addTest(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parser_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    parser_tests.root_module.addOptions("build_options", parser_options);
    parser_tests.root_module.addImport("parser_c", parser_c);
    parser_tests.root_module.link_libc = true;
    parser_tests.root_module.addCSourceFile(.{ .file = b.path("src/regex_sizeof.c"), .flags = &.{"-std=c11"} });
    parser_tests.root_module.linkLibrary(ts_lib);
    for (grammar_libs) |gl| parser_tests.root_module.linkLibrary(gl);

    const run_parser_tests = b.addRunArtifact(parser_tests);
    test_step.dependOn(&run_parser_tests.step);

    // ── Query/grammar compile guard ──────────────────────────────────────
    // Dedicated, explicitly-named step that compiles every shipped tree-sitter
    // query against its vendored grammar and fails on the first that does not
    // compile. This catches "silent drift": a grammar bump that renames or
    // removes a node makes `ts_query_new` return null at runtime, which only
    // logs a warning and yields no highlights. `zig build query-check` (and
    // CI) turn that into a hard failure. The same test also runs under
    // `zig build test`; this step lets CI surface it by name.
    const query_check_step = b.step("query-check", "Compile every shipped query against its grammar");
    const query_check_tests = b.addTest(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parser_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = &.{"query guard:"},
    });
    query_check_tests.root_module.addOptions("build_options", parser_options);
    query_check_tests.root_module.addImport("parser_c", parser_c);
    query_check_tests.root_module.link_libc = true;
    query_check_tests.root_module.addCSourceFile(.{ .file = b.path("src/regex_sizeof.c"), .flags = &.{"-std=c11"} });
    query_check_tests.root_module.linkLibrary(ts_lib);
    for (grammar_libs) |gl| query_check_tests.root_module.linkLibrary(gl);
    const run_query_check = b.addRunArtifact(query_check_tests);
    query_check_step.dependOn(&run_query_check.step);

    const hook_runner_tests = b.addTest(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hook_runner_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    hook_runner_tests.root_module.link_libc = true;

    const run_hook_runner_tests = b.addRunArtifact(hook_runner_tests);
    test_step.dependOn(&run_hook_runner_tests.step);

    const clone_tree_tests = b.addTest(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/clone_tree_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    clone_tree_tests.root_module.link_libc = true;

    const run_clone_tree_tests = b.addRunArtifact(clone_tree_tests);
    test_step.dependOn(&run_clone_tree_tests.step);

    // Tree-sitter highlight benchmark: the synthetic edit loop used by autoresearch, or per-edit work counts and
    // stage times for a fixture and edit script (#4472). Pass arguments after `--`; `--help` lists them.
    const highlight_bench = b.addExecutable(.{
        .use_llvm = use_lld,
        .use_lld = use_lld,
        .name = "highlight-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/highlight_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    highlight_bench.root_module.addOptions("build_options", bench_options);
    highlight_bench.root_module.addImport("parser_c", parser_c);
    highlight_bench.root_module.link_libc = true;
    highlight_bench.root_module.addCSourceFile(.{ .file = b.path("src/regex_sizeof.c"), .flags = &.{"-std=c11"} });
    highlight_bench.root_module.linkLibrary(ts_lib);
    for (grammar_libs) |gl| highlight_bench.root_module.linkLibrary(gl);

    const run_highlight_bench = b.addRunArtifact(highlight_bench);
    run_highlight_bench.addPassthruArgs();
    const highlight_bench_step = b.step("highlight-bench", "Run tree-sitter highlight benchmark");
    highlight_bench_step.dependOn(&run_highlight_bench.step);

    // Installs only the benchmark binary (into the prefix's bin/), for scripts that run it many times.
    const install_highlight_bench = b.addInstallArtifact(highlight_bench, .{});
    const install_highlight_bench_step = b.step("highlight-bench-install", "Install the tree-sitter highlight benchmark");
    install_highlight_bench_step.dependOn(&install_highlight_bench.step);
}

/// Build a static library for a tree-sitter grammar.
/// Each grammar has `src/parser.c` and optionally `src/scanner.c`.
fn addGrammar(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    has_scanner: bool,
    scanner_extra_flags: []const []const u8,
    c_assertions: bool,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = b.fmt("ts-grammar-{s}", .{name}),
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
    });
    lib.root_module.link_libc = true;

    const grammar_dir = b.fmt("vendor/grammars/{s}/src", .{name});
    lib.root_module.addIncludePath(b.path(grammar_dir));
    lib.root_module.addIncludePath(b.path("vendor/tree-sitter/include"));

    // parser.c
    lib.root_module.addCSourceFile(.{
        .file = b.path(b.fmt("vendor/grammars/{s}/src/parser.c", .{name})),
        .flags = if (c_assertions) &.{ "-std=c11", "-UNDEBUG" } else &.{"-std=c11"},
    });

    // scanner.c (optional)
    if (has_scanner) {
        // Build flags: always -std=c11, plus any grammar-specific extras
        var flag_buf: [8][]const u8 = undefined;
        flag_buf[0] = "-std=c11";
        var flag_count: usize = 1;
        for (scanner_extra_flags) |f| {
            flag_buf[flag_count] = f;
            flag_count += 1;
        }
        if (c_assertions) {
            flag_buf[flag_count] = "-UNDEBUG";
            flag_count += 1;
        }

        lib.root_module.addCSourceFile(.{
            .file = b.path(b.fmt("vendor/grammars/{s}/src/scanner.c", .{name})),
            .flags = flag_buf[0..flag_count],
        });
    }

    return lib;
}
