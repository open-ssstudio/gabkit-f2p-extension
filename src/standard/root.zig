//! The standard economy: its schema, the build-time resolver, and the run-time loader of a resolved file.

const std = @import("std");
const types = @import("../econ/types.zig");

pub const schema = @import("schema.zig");
pub const resolve = @import("resolve.zig");
pub const live = @import("live.zig");
pub const bounds = @import("bounds.zig");

pub const Economy = schema.Economy;
pub const File = resolve.File;

pub const Loaded = struct {
    parsed: std.json.Parsed(File),
    rules: types.RulesId,
    /// Built once at load; its costs live in the parse arena, so the track is safe to copy and keep.
    hero_track: schema.Track,

    pub fn economy(self: *const Loaded) *const Economy {
        return &self.parsed.value.economy;
    }

    /// The hero track (`track.hero`), valid until `deinit`.
    pub fn heroTrack(self: *const Loaded) *const schema.Track {
        return &self.hero_track;
    }

    pub fn deinit(self: *Loaded) void {
        self.parsed.deinit();
    }
};

pub const LoadError = std.json.ParseError(std.json.Scanner) || error{CorruptData};

/// Parses a resolved economy file (the output of `f2p-bake`) and checks its rules hash and value rules. Allocates at
/// load only; the result owns its strings, so `bytes` may be freed afterwards.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8) LoadError!Loaded {
    var parsed = try std.json.parseFromSlice(File, gpa, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const want = std.fmt.parseInt(u64, parsed.value.rules_hash, 16) catch return error.CorruptData;
    // The hash covers the economy tree as written, so it is computed from the JSON, not the typed struct.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    const econ = if (tree == .object) tree.object.get("economy") orelse return error.CorruptData else return error.CorruptData;
    const got = try resolve.rulesHash(arena.allocator(), parsed.value.standard, econ);
    if (want != got) return error.CorruptData;
    var why: []const u8 = "";
    schema.validate(&parsed.value.economy, &why) catch return error.CorruptData;
    const costs = try parsed.arena.allocator().create([2]schema.TrackCost);
    const hero_track = schema.heroTrack(&parsed.value.economy.hero, costs);
    return .{ .parsed = parsed, .rules = .{ .standard = parsed.value.standard, .hash = got }, .hero_track = hero_track };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("resolve_test.zig");
}
