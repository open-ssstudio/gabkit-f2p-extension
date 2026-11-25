//! f2p-bake: resolves one game's economy, from the pinned standard preset and the game's override file, or from a
//! whole config the game owns.
//!
//!   f2p-bake (--overrides <file> | --config <file>) [--standard-dir <dir>] [--manifest <file>] [--catalog <file>]
//!            [--content <file>] --out <resolved.json> --deviations <md> [--depfile <file>]
//!
//! Reads `<dir>/v<N>.json` for the version the override file pins, or the preset a config names (a config with no
//! preset needs no standard directory). Exit 1 with the bake message on a failed check.

const std = @import("std");
const f2p = @import("f2p");
const resolve = f2p.standard.resolve;
const ErrorDetail = @import("gk_foundation").ErrorDetail;

const Io = std.Io;

const usage = "usage: f2p-bake (--overrides <file> | --config <file>) [--standard-dir <dir>] [--manifest <file>] [--catalog <file>] [--content <file>] --out <resolved.json> --deviations <md> [--depfile <file>]\n";

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var err_buf: [1024]u8 = undefined;
    var errw = Io.File.stderr().writer(io, &err_buf);
    const err = &errw.interface;
    defer err.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var standard_dir: ?[]const u8 = null;
    var overrides: ?[]const u8 = null;
    var config: ?[]const u8 = null;
    var manifest: ?[]const u8 = null;
    var catalog: ?[]const u8 = null;
    var content: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var deviations: ?[]const u8 = null;
    var depfile: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) {
            try err.writeAll(usage);
            return 2;
        }
        const a = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, a, "--standard-dir")) standard_dir = v else if (std.mem.eql(u8, a, "--overrides")) overrides = v else if (std.mem.eql(u8, a, "--config")) config = v else if (std.mem.eql(u8, a, "--manifest")) manifest = v else if (std.mem.eql(u8, a, "--catalog")) catalog = v else if (std.mem.eql(u8, a, "--content")) content = v else if (std.mem.eql(u8, a, "--out")) out = v else if (std.mem.eql(u8, a, "--deviations")) deviations = v else if (std.mem.eql(u8, a, "--depfile")) depfile = v else {
            try err.print("unknown argument '{s}'\n{s}", .{ a, usage });
            return 2;
        }
    }
    if ((overrides == null) == (config == null) or out == null or deviations == null) {
        try err.writeAll(usage);
        return 2;
    }
    const input = overrides orelse config.?;

    const cwd = Io.Dir.cwd();
    const limit: Io.Limit = .limited(16 << 20);
    const in_bytes = cwd.readFileAlloc(io, input, gpa, limit) catch |e| return unreadable(err, input, e);
    defer gpa.free(in_bytes);
    var detail: ErrorDetail = .{};
    const version = if (overrides != null)
        resolve.pinnedVersion(gpa, in_bytes, &detail) catch |e| return fail(err, input, e, &detail)
    else
        resolve.configPreset(gpa, in_bytes, &detail) catch |e| return fail(err, input, e, &detail);

    // The preset file: always for an override file, and for a config that names one.
    var std_path: ?[]const u8 = null;
    defer if (std_path) |p| gpa.free(p);
    var std_bytes: ?[]const u8 = null;
    defer if (std_bytes) |s| gpa.free(s);
    if (version != 0) {
        const dir = standard_dir orelse {
            try err.print("f2p-bake: {s}: standard v{d} needs --standard-dir\n", .{ input, version });
            return 1;
        };
        std_path = try std.fmt.allocPrint(gpa, "{s}/v{d}.json", .{ dir, version });
        std_bytes = cwd.readFileAlloc(io, std_path.?, gpa, limit) catch |e| {
            try err.print("f2p-bake: {s}: standard v{d} not found ({s})\n", .{ input, version, @errorName(e) });
            return 1;
        };
    }
    const mf_bytes = if (manifest) |m| cwd.readFileAlloc(io, m, gpa, limit) catch |e| return unreadable(err, m, e) else null;
    defer if (mf_bytes) |m| gpa.free(m);

    var result = (if (overrides != null) resolve.resolve(gpa, .{
        .standard_json = std_bytes.?,
        .overrides_json = in_bytes,
        .manifest_json = mf_bytes,
    }, &detail) else resolve.resolveConfig(gpa, .{
        .config_json = in_bytes,
        .preset_json = std_bytes,
        .manifest_json = mf_bytes,
    }, &detail)) catch |e| return fail(err, input, e, &detail);
    defer result.deinit();

    if (catalog) |path| {
        const bytes = cwd.readFileAlloc(io, path, gpa, limit) catch |e| return unreadable(err, path, e);
        defer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const cat = std.json.parseFromSliceLeaky(f2p.store.Catalog, arena.allocator(), bytes, .{}) catch |e| {
            try err.print("f2p-bake: {s}: catalog does not match the schema ({s})\n", .{ path, @errorName(e) });
            return 1;
        };
        var why: []const u8 = "";
        f2p.store.validateCatalog(&result.file.economy.store, &cat, &why) catch |e| {
            try err.print("f2p-bake: {s}: {s}: {s}\n", .{ path, @errorName(e), why });
            return 1;
        };
        f2p.store.validateRewardTokens(&result.file.economy, &cat.content, &why) catch |e| {
            try err.print("f2p-bake: {s}: {s}: {s}\n", .{ path, @errorName(e), why });
            return 1;
        };
    }

    if (content) |path| {
        const bytes = cwd.readFileAlloc(io, path, gpa, limit) catch |e| return unreadable(err, path, e);
        defer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const c = std.json.parseFromSliceLeaky(f2p.content.Content, arena.allocator(), bytes, .{}) catch |e| {
            try err.print("f2p-bake: {s}: content does not match the schema ({s})\n", .{ path, @errorName(e) });
            return 1;
        };
        if (!std.mem.eql(u8, c.game, result.file.game)) {
            try err.print("f2p-bake: {s}: content is for game '{s}', the economy for '{s}'\n", .{ path, c.game, result.file.game });
            return 1;
        }
        var why: []const u8 = "";
        f2p.content.validate(&c, &result.file.economy, &why) catch |e| {
            try err.print("f2p-bake: {s}: {s}: {s}\n", .{ path, @errorName(e), why });
            return 1;
        };
        if (c.status == .draft) {
            try err.print("f2p-bake: note: {s}: content status draft (unsigned values)\n", .{path});
            if (f2p.content.recruitGap(&c, &result.file.economy)) |gap| try err.print("f2p-bake: note: {s}: {s} (an error once signed)\n", .{ path, gap });
        }
    }

    // Guardrails that live in files the bake wasn't given (docs/bounds.md §3).
    if (catalog == null and result.file.economy.store.offers.len > 0)
        try err.print("f2p-bake: note: {s}: store guardrails unchecked (no --catalog); ship no offers without a checked catalog\n", .{input});
    if (result.file.economy.ads.daily_cap > 0)
        try err.print("f2p-bake: note: {s}: ad guardrails unchecked (no ad placement content check yet)\n", .{input});

    try cwd.writeFile(io, .{ .sub_path = out.?, .data = result.resolved_json });
    try cwd.writeFile(io, .{ .sub_path = deviations.?, .data = result.deviations_md });
    if (depfile) |d| {
        // Make-style: every input the outputs depend on, so the build reruns the bake when the standard file changes.
        var w: Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try writeDepPath(&w.writer, out.?);
        try w.writer.writeByte(':');
        for ([_]?[]const u8{ std_path, input, manifest, catalog, content }) |p| if (p) |path| {
            try w.writer.writeByte(' ');
            try writeDepPath(&w.writer, path);
        };
        try w.writer.writeByte('\n');
        try cwd.writeFile(io, .{ .sub_path = d, .data = w.written() });
    }
    return 0;
}

fn writeDepPath(w: *Io.Writer, path: []const u8) !void {
    for (path) |c| {
        if (c == ' ' or c == '#' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
}

fn unreadable(err: *Io.Writer, path: []const u8, e: anyerror) !u8 {
    try err.print("f2p-bake: {s}: cannot read ({s})\n", .{ path, @errorName(e) });
    return 1;
}

fn fail(err: *Io.Writer, path: []const u8, e: anyerror, detail: *const ErrorDetail) !u8 {
    try err.print("f2p-bake: {s}: {s}: {s}\n", .{ path, @errorName(e), detail.message() });
    return 1;
}
