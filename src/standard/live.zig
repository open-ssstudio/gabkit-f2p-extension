//! Live config: the server-sent layer. It may change only the live-ops keys, and it can express no others: a key
//! that is not a field here cannot arrive live. Systems add their live keys as they land (banner schedule and
//! featured items: step 2; prices and offers: step 5).

const std = @import("std");
const schema = @import("schema.zig");

pub const LiveOps = struct {
    ads: ?struct { daily_cap: u16 } = null,
    banner: ?LiveBanner = null,
};

/// The current banner's featured items. Not part of the economy: systems read them directly, and live validation
/// checks them against content pools (`banner.checkFeatured`).
pub const LiveBanner = struct {
    featured_hero: ?u32 = null,
    /// Slot to featured Mythic, as `{slot, item}` rows; a slot appears at most once.
    featured_gear: []const FeaturedGear = &.{},
};

pub const FeaturedGear = @import("../banner.zig").FeaturedGear;

/// Shape rules for the live banner block. Pool membership needs content, so the game runs `banner.checkFeatured`.
pub fn checkBanner(b: LiveBanner) error{DuplicateSlot}!void {
    for (b.featured_gear, 0..) |f, i| {
        for (b.featured_gear[i + 1 ..]) |g| if (g.slot == f.slot) return error.DuplicateSlot;
    }
}

/// The economy with the live layer on top. Pure; the base stays untouched. The result must keep every
/// player-protection bound (docs/bounds.md), so a live ad cap past B8 is refused with `OutOfBounds` (`why` names
/// the bound). A live key that moves a value another bound reads joins this check when it lands.
pub fn applyLive(base: schema.Economy, ops: LiveOps, why: *[]const u8) error{OutOfBounds}!schema.Economy {
    var e = base;
    if (ops.ads) |ads| e.ads.daily_cap = ads.daily_cap;
    @import("bounds.zig").check(&e, why) catch return error.OutOfBounds;
    return e;
}

/// Strict parse: an unknown key (a curve, odds outside banner rows) is an error, never ignored.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) std.json.ParseError(std.json.Scanner)!std.json.Parsed(LiveOps) {
    return std.json.parseFromSlice(LiveOps, gpa, bytes, .{});
}

test "live config touches only live-ops keys" {
    const gpa = std.testing.allocator;
    var p = try parse(gpa, "{\"ads\":{\"daily_cap\":12}}");
    defer p.deinit();
    try std.testing.expectEqual(@as(u16, 12), p.value.ads.?.daily_cap);
    try std.testing.expectError(error.UnknownField, parse(gpa, "{\"hero\":{\"max_level\":99}}"));
    try std.testing.expectError(error.UnknownField, parse(gpa, "{\"banner\":{\"odds_bp\":{}}}"));
    var b = try parse(gpa, "{\"banner\":{\"featured_hero\":7,\"featured_gear\":[{\"slot\":2,\"item\":90},{\"slot\":2,\"item\":91}]}}");
    defer b.deinit();
    try std.testing.expectError(error.DuplicateSlot, checkBanner(b.value.banner.?));
}
