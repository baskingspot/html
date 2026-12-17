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

    // Every step below needs testingx, which is lazy so a consumer never
    // fetches it. On the first configure pass it is not fetched yet, and the
    // build runner fetches it and reruns this script.
    const testingx = try b.dependencyLazy("testingx", .{ .target = target });
    const runner: std.Build.Step.Compile.TestRunner = .{
        .path = testingx.path("src/runner.zig"),
        .mode = .simple,
    };
    const test_step = b.step("test", "Run the unit tests and the tokenizer and tree construction corpora");

    const mod_tests = b.addTest(.{ .root_module = mod, .test_runner = runner });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    test_step.dependOn(&run_mod_tests.step);

    // The corpus tests read files under `test/` at run time. The guide's
    // examples run against the same public module as the corpora.
    for ([_][]const u8{ "test/tokenizer.zig", "test/tree.zig", "docs/examples/root.zig" }) |path| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "html", .module = mod }},
        });
        const tests = b.addTest(.{ .root_module = test_mod, .test_runner = runner });
        const run_tests = b.addRunArtifact(tests);
        run_tests.setCwd(b.path("."));
        test_step.dependOn(&run_tests.step);
    }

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
    test_step.dependOn(&b.addRunArtifact(replay).step);
    const fuzz = b.addTest(.{ .root_module = stream_mod, .use_llvm = true });
    b.step("fuzz", "Fuzz the streaming tokenizer and parser with --fuzz=N")
        .dependOn(&b.addRunArtifact(fuzz).step);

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
    b.step("bench", "Run the parse benchmarks (ReleaseFast); the numbers are not claims")
        .dependOn(&run_bench.step);
    b.step("bench-install", "Install the parse benchmark driver (zig-out/bin/parse-zig)")
        .dependOn(&b.addInstallArtifact(bench_exe, .{}).step);
}
