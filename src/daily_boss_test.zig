const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const boss = @import("daily_boss.zig");
const schema = @import("standard/schema.zig");
const resolve = @import("standard/resolve.zig");
const types = @import("econ/types.zig");
const Account = @import("econ/account.zig").Account;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;
const server: types.Ctx = .{ .authority = .server };
const client: types.Ctx = .{ .authority = .client };
const monday: i64 = 1_795_392_000; // 2026-11-23 00:00 UTC

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

test "cut ranks and thresholds: Silver at the median, Gold at the top quartile, ties at a cut reach the tier" {
    try testing.expectEqual(@as(u64, 0), boss.cutRank(0, 500));
    try testing.expectEqual(@as(u64, 1), boss.cutRank(1, 250));
    try testing.expectEqual(@as(u64, 2), boss.cutRank(3, 500));
    try testing.expectEqual(@as(u64, 25), boss.cutRank(100, 250));

    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.daily_boss;
    const scores = [_]u64{ 900, 800, 700, 700, 500, 400, 300, 100 };
    var thr: [schema.max_boss_tiers]u64 = undefined;
    boss.thresholds(cfg, &scores, &thr);
    try testing.expectEqual(@as(u64, 700), thr[0]); // 4th of 8
    try testing.expectEqual(@as(u64, 800), thr[1]); // 2nd of 8
    try testing.expectEqual(@as(?u8, 1), boss.tierOf(cfg, &thr, 800));
    try testing.expectEqual(@as(?u8, 0), boss.tierOf(cfg, &thr, 700));
    try testing.expectEqual(@as(?u8, null), boss.tierOf(cfg, &thr, 500));
    // A lone player is the whole distribution: Gold.
    boss.thresholds(cfg, &.{42}, &thr);
    try testing.expectEqual(@as(?u8, 1), boss.tierOf(cfg, &thr, 42));
}

test "v1 participation pays once a day on the server; a retried close never pays twice" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.daily_boss;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var st: boss.State = .{};
    var r: types.Receipt = .{};
    const day = boss.dayOf(monday + 3600);

    try testing.expectError(error.ServerAuthoritative, boss.participate(cfg, &st, day, &a, client, &r));
    try testing.expectEqual(boss.State{}, st);
    try boss.participate(cfg, &st, day, &a, server, &r);
    try testing.expectEqual(types.SourceTag.daily_boss, r.source.tag);
    try testing.expectError(error.AlreadyPaid, boss.participate(cfg, &st, day, &a, server, &r));
    try testing.expectEqual(@as(i64, 200), a.currency(.gold));
    try testing.expectEqual(@as(i64, 10), a.currency(.gems));
    // A late verdict for an earlier seed still pays once; one older than the window is stale.
    var b = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer b.deinit(gpa);
    var late: boss.State = .{};
    try boss.participate(cfg, &late, day + 1, &b, server, &r);
    try boss.participate(cfg, &late, day, &b, server, &r);
    try testing.expectError(error.AlreadyPaid, boss.participate(cfg, &late, day, &b, server, &r));
    try testing.expectError(error.Stale, boss.participate(cfg, &late, day + 1 - boss.participation_window, &b, server, &r));
    try boss.participate(cfg, &late, day + 20, &b, server, &r);
    try testing.expectEqual(@as(u8, 1), late.paid);
    try testing.expectEqual(@as(i64, 200 * 3), b.currency(.gold));

    const thr = [_]u64{ 700, 800 };
    try testing.expectEqual(@as(?u8, 0), try boss.close(cfg, &st, day, 750, &thr, null, &a, server, &r));
    try testing.expectEqual(types.SourceTag.daily_boss_tier, r.source.tag);
    try testing.expectEqual(@as(i64, 500), a.currency(.gold));
    try testing.expectEqual(@as(i64, 25), a.currency(.materials));
    try testing.expectError(error.AlreadyPaid, boss.close(cfg, &st, day, 750, &thr, null, &a, server, &r));
    // The highest tier only: Gold pays 600 Gold and 30 Materials, not Silver's on top.
    try testing.expectEqual(@as(?u8, 1), try boss.close(cfg, &st, day + 1, 900, &thr, null, &a, server, &r));
    try testing.expectEqual(@as(i64, 1100), a.currency(.gold));
    try testing.expectEqual(@as(i64, 55), a.currency(.materials));
    // Below every tier: no receipt, but the day is closed.
    r = .{};
    try testing.expectEqual(@as(?u8, null), try boss.close(cfg, &st, day + 2, 100, &thr, null, &a, server, &r));
    try testing.expectEqual(@as(u8, 0), r.len);
    try testing.expectEqual(@as(?i64, day + 2), st.closed);
}

test "five Gold days in a week pay the title once; a new week starts the count again" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.daily_boss;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var st: boss.State = .{};
    var r: types.Receipt = .{};
    const thr = [_]u64{ 700, 800 };
    const title: types.Line = .{ .kind = .cosmetic, .id = 7, .amount = 1 };
    const mon = boss.dayOf(monday);

    // Mon, Tue Gold; Wed Silver; Thu–Sat Gold (the fifth Gold day); Sun Gold again.
    const best = [_]u64{ 900, 900, 750, 900, 900, 900, 900 };
    for (best, 0..) |b, i| {
        _ = try boss.close(cfg, &st, mon + @as(i64, @intCast(i)), b, &thr, title, &a, server, &r);
        try testing.expectEqual(i >= 5, a.owns(.cosmetic, 7));
    }
    try testing.expect(st.titled);
    try testing.expectEqual(@as(u8, 6), st.week_days);
    // Next Monday: a new week.
    _ = try boss.close(cfg, &st, mon + 7, 900, &thr, title, &a, server, &r);
    try testing.expectEqual(@as(u8, 1), st.week_days);
    try testing.expect(!st.titled);
}

test "a failed close leaves the state unchanged" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.daily_boss;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 0 });
    defer a.deinit(gpa);
    var st: boss.State = .{ .week = @import("calendar.zig").period(.per_week, monday, .{}).?, .week_days = 4 };
    var r: types.Receipt = .{};
    const before = st;
    const thr = [_]u64{ 700, 800 };
    // The fifth Gold day's title needs a flag slot the account does not have.
    try testing.expectError(error.CapacityExceeded, boss.close(cfg, &st, boss.dayOf(monday) + 4, 900, &thr, .{ .kind = .cosmetic, .id = 7, .amount = 1 }, &a, server, &r));
    try testing.expectEqual(before, st);
}

test "daily boss standard checks" {
    var res = try standardV1();
    defer res.deinit();
    var why: []const u8 = "";
    const gold300 = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 300 }};
    const gems = [_]schema.OfferLine{.{ .kind = .currency, .id = 4, .amount = 5 }};
    const shards = [_]schema.OfferLine{.{ .kind = .shards, .id = 1, .amount = 5 }};
    const decor = [_]schema.OfferLine{.{ .kind = .decor, .id = 1, .amount = 1 }}; // Comfort is income in resss02
    const flair = [_]schema.OfferLine{ .{ .kind = .currency, .id = 0, .amount = 300 }, .{ .kind = .cosmetic, .id = 9, .amount = 1 } };
    const part = res.file.economy.daily_boss.participation;
    const bad = [_]schema.DailyBoss{
        .{ .participation = part, .tiers = &.{.{ .id = "s", .top_permille = 500, .reward = &gems }} },
        .{ .participation = part, .tiers = &.{.{ .id = "s", .top_permille = 500, .reward = &shards }} },
        .{ .participation = part, .tiers = &.{.{ .id = "s", .top_permille = 500, .reward = &decor }} },
        .{ .participation = part, .tiers = &.{ .{ .id = "s", .top_permille = 250, .reward = &gold300 }, .{ .id = "g", .top_permille = 500, .reward = &gold300 } } },
        .{ .participation = part, .tiers = &.{.{ .id = "s", .top_permille = 0, .reward = &gold300 }} },
        .{ .tiers = &.{.{ .id = "s", .top_permille = 500, .reward = &gold300 }} },
        .{ .participation = part, .tiers = &.{.{ .id = "s", .top_permille = 500, .reward = &gold300 }}, .weekly = .{ .tier = 1, .days = 5 } },
    };
    for (bad) |b| {
        var e = res.file.economy;
        e.daily_boss = b;
        e.passes = .{};
        try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    }
    var off = res.file.economy;
    off.daily_boss = .{};
    off.passes = .{}; // v1's pass counts Daily Boss points
    try schema.validate(&off, &why);
    off.daily_boss = .{ .participation = part, .tiers = &.{.{ .id = "s", .top_permille = 500, .reward = &flair }} };
    try schema.validate(&off, &why);
}
