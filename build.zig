const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The one exported module. Everything below is a developer step, so a
    // consumer's fetch graph stops at this module.
    const mod = b.addModule("html", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.pkg_hash.len != 0) return;

    // Register the option even on the first pass that fetches testingx.
    const case = b.option([]const u8, "case", "Replay FILE:NUMBER with test-tokenizer or test-tree (one-based)");

    // Every step below needs testingx, which is lazy so a consumer never
    // fetches it. On the first configure pass it is not fetched yet, and the
    // build runner fetches it and reruns this script.
    const testingx = try b.dependencyLazy("testingx", .{ .target = target });
    const runner: std.Build.Step.Compile.TestRunner = .{
        .path = testingx.path("src/runner.zig"),
        .mode = .simple,
    };
    const test_step = b.step("test", "Run all five test suites");
    const unit = b.step("test-unit", "Run the module's unit tests");
    const tokenizer = b.step("test-tokenizer", "Run the tokenizer tests");
    const tree = b.step("test-tree", "Run the tree tests");
    const examples = b.step("test-examples", "Run the examples tests");
    const stream = b.step("test-stream", "Replay the streaming seeds");
    const fuzz = b.step("fuzz", "Fuzz the streaming tokenizer and parser with --fuzz=N");
    const verify = b.step("bench-verify", "Measure whole versus bytewise verification in cases/sec");
    const bench = b.step("bench", "Run the parse benchmarks (ReleaseFast); the numbers are not claims");
    const bench_install = b.step("bench-install", "Install the parse benchmark driver (zig-out/bin/parse-zig)");

    // Editing HTML_TEST_CASE snapshots the entire environment in Zig 0.17.
    // Don't carry a testingx filter or skip list into the next invocation.
    b.graph.poisonCache();

    // The corpus tests read files under `test/` at run time. The guide's
    // examples run against the same public module as the corpora.
    for ([_]struct { *std.Build.Step, []const u8 }{
        .{ tokenizer, "test/tokenizer.zig" },
        .{ tree, "test/tree.zig" },
        .{ examples, "docs/examples/root.zig" },
    }) |suite| {
        const step, const path = suite;
        if (case != null and step == examples) continue;
        const test_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "html", .module = mod }},
        });
        const tests = b.addTest(.{ .root_module = test_mod, .test_runner = runner });
        const run_tests = b.addRunArtifact(tests);
        run_tests.setCwd(b.path("."));
        if (case) |id| {
            run_tests.setEnvironmentVariable("HTML_TEST_CASE", id);
            // A replay must run the selected case or report an error.
            run_tests.removeEnvironmentVariable("TESTINGX_SKIP");
            run_tests.removeEnvironmentVariable("TESTINGX_ALLOW_EMPTY_FILTER");
            run_tests.addArg("--filter=corpus$");
        } else {
            run_tests.removeEnvironmentVariable("HTML_TEST_CASE");
        }
        step.dependOn(&run_tests.step);
    }

    if (case != null) {
        const invalid = b.addFail("Use -Dcase with test-tokenizer or test-tree");
        for (b.top_level_steps.values()) |top| {
            if (&top.step != tokenizer and &top.step != tree) top.step.dependOn(&invalid.step);
        }
        return;
    }

    for ([_]*std.Build.Step{ unit, tokenizer, tree, examples, stream }) |step| test_step.dependOn(step);
    const mod_tests = b.addTest(.{ .root_module = mod, .test_runner = runner });
    unit.dependOn(&b.addRunArtifact(mod_tests).step);

    // testingx replays the seeds. Mutation needs the built-in runner and
    // LLVM coverage, so only the opt-in fuzz step uses them.
    const stream_mod = b.createModule(.{
        .root_source_file = b.path("test/stream.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "html", .module = mod },
            .{ .name = "testingx", .module = testingx.module("testingx") },
        },
    });
    const replay = b.addTest(.{ .root_module = stream_mod, .test_runner = runner });
    stream.dependOn(&b.addRunArtifact(replay).step);
    const mutation = b.addTest(.{ .root_module = stream_mod, .use_llvm = true });
    fuzz.dependOn(&b.addRunArtifact(mutation).step);

    // Run with the same testing allocator as the streaming seeds.
    const verification = b.createModule(.{
        .root_source_file = b.path("test/verify.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "html", .module = mod }},
    });
    const verify_tests = b.addTest(.{ .root_module = verification, .test_runner = runner });
    verify.dependOn(&b.addRunArtifact(verify_tests).step);

    // The Zig arm of the parse benchmarks (bench/README.md). It is always
    // ReleaseFast, and it reads `bench/corpus-gen` from the build root.
    const bench_exe = b.addExecutable(.{
        .name = "parse-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/zig/parse.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "html", .module = b.createModule(.{
                    .root_source_file = b.path("src/root.zig"),
                    .target = target,
                    .optimize = .ReleaseFast,
                }) },
                .{ .name = "testingx", .module = testingx.module("testingx") },
            },
        }),
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.setCwd(b.path("."));
    run_bench.addPassthruArgs();
    bench.dependOn(&run_bench.step);
    bench_install.dependOn(&b.addInstallArtifact(bench_exe, .{}).step);
}
