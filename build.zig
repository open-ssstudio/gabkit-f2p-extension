const std = @import("std");

/// Module `f2p`: host-free rules (std + GabKit only). Tool `f2p-bake`: resolves a game's economy from the pinned
/// standard preset and its override file, or from a config the game owns. Games call `addEconomy` from their own build.zig.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "gk_rng", .module = gabkit.module("gk_rng") },
        .{ .name = "gk_foundation", .module = gabkit.module("gk_foundation") },
        .{ .name = "gk_hash", .module = gabkit.module("gk_hash") },
    };

    _ = b.addModule("f2p", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });

    // The bake runs on the build machine: its own host-targeted module graph, so a game cross-compiling `f2p` for a
    // device still builds the tool natively.
    const gabkit_host = b.dependency("gabkit", .{ .target = b.graph.host, .optimize = optimize });
    const f2p_host = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_rng", .module = gabkit_host.module("gk_rng") },
            .{ .name = "gk_foundation", .module = gabkit_host.module("gk_foundation") },
            .{ .name = "gk_hash", .module = gabkit_host.module("gk_hash") },
        },
    });
    const bake_exe = b.addExecutable(.{
        .name = "f2p-bake",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/f2p-bake/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "f2p", .module = f2p_host },
                .{ .name = "gk_foundation", .module = gabkit_host.module("gk_foundation") },
            },
        }),
    });
    b.installArtifact(bake_exe);

    // The economy model (a port of resss03's tools/economy_model.py): host-only, never part of the `f2p` module.
    const model_exe = b.addExecutable(.{
        .name = "f2p-model",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/f2p-model/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            // libm's pow, which CPython's float ** calls, for bit parity with the reference.
            .link_libc = true,
            .imports = &.{.{ .name = "f2p", .module = f2p_host }},
        }),
    });
    b.installArtifact(model_exe);

    const test_step = b.step("test", "Run the package tests");
    // Tests embed the standard files through a generated module; the library module never carries them.
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("standard/economy/v1.json"), "v1.json");
    _ = wf.addCopyFile(b.path("tests/fixtures/dsq.content.json"), "dsq.content.json");
    const files_mod = b.createModule(.{ .root_source_file = wf.add("standard_files.zig", "pub const v1 = @embedFile(\"v1.json\");\npub const dsq_content = @embedFile(\"dsq.content.json\");\n") });
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    test_mod.addImport("standard_files", files_mod);
    const unit = b.addTest(.{ .root_module = test_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // End to end: the bake tool over the committed fixtures, deviation list compared with its golden.
    const e2e = addEconomyWith(b, bake_exe, b.path("standard/economy"), .{
        .overrides = b.path("tests/fixtures/resss02.overrides.json"),
        .manifest = b.path("tests/fixtures/resss02.manifest.json"),
    });
    const diff = b.addSystemCommand(&.{ "diff", "-u" });
    diff.addFileArg(b.path("tests/fixtures/resss02.deviations.md"));
    diff.addFileArg(e2e.deviations);
    diff.expectExitCode(0);
    test_step.dependOn(&diff.step);
    // A game-owned config: the same checks, differences from its preset listed against their golden.
    const cfg = addEconomyWith(b, bake_exe, b.path("standard/economy"), .{ .config = b.path("tests/fixtures/sample.config.json") });
    const cfg_diff = b.addSystemCommand(&.{ "diff", "-u" });
    cfg_diff.addFileArg(b.path("tests/fixtures/sample.deviations.md"));
    cfg_diff.addFileArg(cfg.deviations);
    cfg_diff.expectExitCode(0);
    test_step.dependOn(&cfg_diff.step);

    // The model over dsq's content: its tables must match the reference's output, kept as the golden.
    const dsq = addEconomyWith(b, bake_exe, b.path("standard/economy"), .{
        .overrides = b.path("tests/fixtures/dsq.overrides.json"),
        .content = b.path("tests/fixtures/dsq.content.json"),
    });
    const model_run = addModel(b, model_exe, dsq.resolved, b.path("tests/fixtures/dsq.model.json"), false);
    const model_diff = b.addSystemCommand(&.{ "diff", "-u" });
    model_diff.addFileArg(b.path("tests/fixtures/dsq.model.md"));
    model_diff.addFileArg(model_run.captureStdOut(.{}));
    model_diff.expectExitCode(0);
    test_step.dependOn(&model_diff.step);
    const model_unit = b.addTest(.{ .root_module = model_exe.root_module });
    test_step.dependOn(&b.addRunArtifact(model_unit).step);

    // `zig build model-check`: every game's assertions. A stub game prints UNCHECKED, never a pass.
    const check_step = b.step("model-check", "Run the economy model's assertions for every game");
    const dsq_check = addModel(b, model_exe, dsq.resolved, b.path("tests/fixtures/dsq.model.json"), true);
    dsq_check.stdio = .inherit;
    check_step.dependOn(&dsq_check.step);
    const r02 = addEconomyWith(b, bake_exe, b.path("standard/economy"), .{
        .overrides = b.path("tests/fixtures/resss02.overrides.json"),
        .manifest = b.path("tests/fixtures/resss02.manifest.json"),
    });
    // Drop `--allow-stub` once resss02's content is ready; until then the step prints UNCHECKED and does not fail.
    const r02_check = addModel(b, model_exe, r02.resolved, b.path("tests/fixtures/resss02.model.json"), true);
    r02_check.addArg("--allow-stub");
    r02_check.stdio = .inherit;
    check_step.dependOn(&r02_check.step);
}

fn addModel(b: *std.Build, exe: *std.Build.Step.Compile, resolved: std.Build.LazyPath, content: std.Build.LazyPath, check: bool) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.addArg("--economy");
    run.addFileArg(resolved);
    run.addArg("--content");
    run.addFileArg(content);
    if (check) run.addArg("--check");
    return run;
}

pub const EconomyOptions = struct {
    /// Exactly one of `overrides` and `config`. The override file builds on a standard preset:
    /// `{ "game": "...", "standard": N, "overrides": { "<dotted.key>": { "value", "reason", "base" } } }`.
    overrides: ?std.Build.LazyPath = null,
    /// A whole economy the game owns: `{ "game": "...", "preset": N (optional), "economy": { ... } }`. The same checks
    /// run; differences from the named preset are listed, without reasons (docs/config.md).
    config: ?std.Build.LazyPath = null,
    /// The game's content manifest (`{ "hooks": [...] }`); omitted means no hooks.
    manifest: ?std.Build.LazyPath = null,
    /// The game's store catalog (`{ "offers": [...], "content": {...} }`, `f2p.store.Catalog`), checked against the
    /// resolved store's guardrails; omitted means no catalog check.
    catalog: ?std.Build.LazyPath = null,
    /// The game's content (`f2p.content.Content`: heroes, gear slots and rules, affix pools, sets, starter gear),
    /// checked against the resolved economy; omitted means no content check.
    content: ?std.Build.LazyPath = null,
};

pub const BakedEconomy = struct {
    /// Resolved economy JSON, loaded at run time with `f2p.standard.load`.
    resolved: std.Build.LazyPath,
    /// Generated deviation list (Markdown) for the game's design docs.
    deviations: std.Build.LazyPath,
};

/// Resolves a game's economy at build time. A failed check fails the build with the bake's message.
pub fn addEconomy(b: *std.Build, dep: *std.Build.Dependency, options: EconomyOptions) BakedEconomy {
    return addEconomyWith(b, dep.artifact("f2p-bake"), dep.path("standard/economy"), options);
}

fn addEconomyWith(b: *std.Build, exe: *std.Build.Step.Compile, standard_dir: std.Build.LazyPath, options: EconomyOptions) BakedEconomy {
    if ((options.overrides == null) == (options.config == null)) @panic("addEconomy: set exactly one of .overrides and .config");
    const run = b.addRunArtifact(exe);
    run.addArg("--standard-dir");
    run.addDirectoryArg(standard_dir);
    if (options.overrides) |o| {
        run.addArg("--overrides");
        run.addFileArg(o);
    } else {
        run.addArg("--config");
        run.addFileArg(options.config.?);
    }
    if (options.manifest) |m| {
        run.addArg("--manifest");
        run.addFileArg(m);
    }
    if (options.catalog) |c| {
        run.addArg("--catalog");
        run.addFileArg(c);
    }
    if (options.content) |c| {
        run.addArg("--content");
        run.addFileArg(c);
    }
    run.addArg("--out");
    const resolved = run.addOutputFileArg("economy.resolved.json");
    run.addArg("--deviations");
    const deviations = run.addOutputFileArg("deviations.md");
    // The standard directory arg hashes only its path; the depfile names the version file read, so editing it reruns.
    run.addArg("--depfile");
    _ = run.addDepFileOutputArg("bake.d");
    return .{ .resolved = resolved, .deviations = deviations };
}
