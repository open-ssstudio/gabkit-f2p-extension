const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const pass = @import("pass.zig");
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
const day: i64 = 86_400;

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

const season1: pass.Facts = .{ .now = monday, .scope = .{ .season = 1 } };
// Free cosmetics at 10, 25, 40; outfits at 20, 40; the deluxe frame at 1.
const fills = [_]u32{ 101, 102, 103, 201, 202, 301 };

fn sum(p: *const schema.Pass, track: usize, kind: types.Kind, id: u32) i64 {
    var s: i64 = 0;
    for (p.tracks[track].rewards) |r| for (r.reward) |l| {
        if (l.kind == kind and l.id != null and l.id.? == id) s += l.amount;
    };
    return s;
}

test "v1 season pass sums to DESIGN §10's season totals" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    const p = &e.passes.list[pass.find(&e.passes, "season").?];
    try testing.expectEqual(@as(i64, 16_000), sum(p, 0, .currency, 0));
    try testing.expectEqual(@as(i64, 2_000), sum(p, 0, .hero_xp, 0));
    try testing.expectEqual(@as(i64, 400), sum(p, 0, .currency, 1));
    try testing.expectEqual(@as(i64, 80), sum(p, 0, .currency, 2));
    try testing.expectEqual(@as(i64, 1_000), sum(p, 1, .currency, 4));
    try testing.expectEqual(@as(i64, 30), sum(p, 1, .currency, 3));
    try testing.expectEqual(@as(i64, 240), sum(p, 1, .currency, 2));
    try testing.expectEqual(@as(i64, 800), sum(p, 2, .currency, 4));
    try testing.expectEqual(@as(usize, 6), pass.holes(p));
    // Ten skips are a quarter of the tiers.
    const dl = schema.findOffer(e.store.offers, "season_pass_deluxe").?;
    try testing.expectEqual(@as(i64, 10), dl.contents[2].amount);
}

test "points come only from listed sources; a late premium pays every reached tier" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    const p = &e.passes.list[0];
    try testing.expectEqual(@as(u32, 50), pass.pointsFor(p, &e.quests, .{ .tag = .quest, .ref = 0 }, 1));
    try testing.expectEqual(@as(u32, 200), pass.pointsFor(p, &e.quests, .{ .tag = .quest, .ref = 1 }, 1));
    try testing.expectEqual(@as(u32, 20), pass.pointsFor(p, &e.quests, .{ .tag = .daily_boss }, 1));
    try testing.expectEqual(@as(u32, 0), pass.pointsFor(p, &e.quests, .{ .tag = .offer }, 1));
    try testing.expectEqual(@as(u32, 0), pass.pointsFor(p, &e.quests, .{ .tag = .daily_boss_tier }, 1));
    // Owed milestones paid in the same claim each count.
    try testing.expectEqual(@as(u32, 150), pass.pointsFor(p, &e.quests, .{ .tag = .quest, .ref = 0 }, 3));
    // No season running: no phantom period.
    var none: pass.State = .{};
    try testing.expectError(error.NotRunning, pass.addPoints(p, &none, 50, .{ .now = monday }));

    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: pass.State = .{};
    var r: types.Receipt = .{};
    try pass.addPoints(p, &st, 1050, season1); // tier 10: the first band pays 200 Gold and 1 Essence a tier
    try pass.claim(p, 0, &st, season1, &fills, &a, client, &r);
    try testing.expectEqual(@as(i64, 2000), a.currency(.gold));
    try testing.expect(a.owns(.cosmetic, 101));
    try testing.expectError(error.NothingToClaim, pass.claim(p, 0, &st, season1, &fills, &a, client, &r));

    // Premium bought at tier 10 pays its ten tiers at once; Gems need the server.
    var prem = season1;
    prem.owned = 0b010;
    try testing.expectError(error.ServerAuthoritative, pass.claim(p, 0, &st, prem, &fills, &a, client, &r));
    try pass.claim(p, 0, &st, prem, &fills, &a, server, &r);
    try testing.expectEqual(@as(i64, 250), a.currency(.gems));
    try testing.expectEqual(@as(i64, 6), a.currency(.scrolls)); // tiers 4 and 8
    try testing.expectEqual(@as(i64, 10 + 60), a.currency(.essence));
}

test "skips spend tokens and stop at the last tier; overflow is opt-in" {
    var res = try standardV1();
    defer res.deinit();
    const p = &res.file.economy.passes.list[0];
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: pass.State = .{};
    var r: types.Receipt = .{};
    try grantTokens(&a, 10);
    try pass.addPoints(p, &st, 3150, season1); // tier 31, 50 into 32
    try testing.expectError(error.SkipPastEnd, pass.skip(p, 0, &st, season1, 5, 10, &a, server, &r));
    try pass.skip(p, 0, &st, season1, 5, 9, &a, server, &r);
    try testing.expectEqual(@as(u16, 40), pass.tierAt(p, st.points));
    try testing.expectEqual(@as(u32, 4050), st.points); // the player's own 50 stay
    try testing.expectEqual(@as(i64, 1), a.balance(.token, 5));
    try testing.expectError(error.SkipPastEnd, pass.skip(p, 0, &st, season1, 5, 1, &a, server, &r));
    var fresh: pass.State = .{};
    try testing.expectError(error.Insufficient, pass.skip(p, 0, &fresh, season1, 6, 1, &a, server, &r));
    try testing.expectEqual(pass.State{}, fresh);
}

fn grantTokens(a: *Account, n: i64) !void {
    var r: types.Receipt = .{};
    try @import("econ/grant.zig").apply(a, server, &.{.{ .kind = .token, .id = 5, .amount = n }}, .{ .tag = .server }, &r);
}

test "a new season refuses until the ended one is settled; settle pays what was reached and owned" {
    var res = try standardV1();
    defer res.deinit();
    const p = &res.file.economy.passes.list[0];
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: pass.State = .{};
    var r: types.Receipt = .{};
    try pass.addPoints(p, &st, 250, season1);
    var s2 = season1;
    s2.scope.season = 2;
    s2.now = monday + 56 * day;
    try testing.expectError(error.Unsettled, pass.addPoints(p, &st, 50, s2));
    try testing.expectError(error.NotEnded, pass.settle(p, 0, &st, season1, &fills, &a, server, &r));
    var ended = s2;
    ended.owned = 0b100; // deluxe owned last season
    try pass.settle(p, 0, &st, ended, &fills, &a, server, &r);
    try testing.expectEqual(@as(i64, 400), a.currency(.gold));
    try testing.expectEqual(@as(i64, 40), a.currency(.gems));
    try testing.expect(a.owns(.cosmetic, 301));
    try testing.expectEqual(pass.State{}, st);
    try pass.addPoints(p, &st, 50, s2);
    try testing.expectEqual(@as(u32, 50), st.points);
}

test "overflow chests repeat past the last tier" {
    const gold = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 7 }};
    const p: schema.Pass = .{ .id = "ev", .reset = .once, .tiers = 2, .points_per_tier = 10, .sources = &.{.{ .from = .daily_boss, .points = 1 }}, .tracks = &.{.{ .id = "free", .rewards = &.{.{ .tier = 2, .reward = &gold }} }}, .overflow = .{ .points = 5, .reward = &gold } };
    var a = try Account.init(gpa, .{ .stacks = 2, .flags = 2 });
    defer a.deinit(gpa);
    var st: pass.State = .{};
    var r: types.Receipt = .{};
    const f: pass.Facts = .{ .now = monday };
    try pass.addPoints(&p, &st, 34, f); // tier 2, then 14 over: two chests
    try pass.claim(&p, 0, &st, f, &.{}, &a, client, &r);
    try testing.expectEqual(@as(i64, 7 + 14), a.currency(.gold));
    try pass.addPoints(&p, &st, 1, f);
    try pass.claim(&p, 0, &st, f, &.{}, &a, client, &r);
    try testing.expectEqual(@as(i64, 28), a.currency(.gold));
}

test "pass standard checks" {
    var res = try standardV1();
    defer res.deinit();
    var why: []const u8 = "";
    const base = res.file.economy.passes.list[0];
    const hero = [_]schema.OfferLine{.{ .kind = .entitlement, .amount = 1 }};
    const bad_track = [_]schema.PassTrack{.{ .id = "free", .rewards = &.{.{ .tier = 1, .reward = &hero }} }};
    var cases: [5]schema.Pass = @splat(base);
    cases[0].reset = .per_day;
    cases[1].tiers = 65;
    cases[2].tracks = &bad_track;
    cases[3].sources = &.{.{ .from = .quest, .set = "nope", .points = 5 }};
    cases[4].sources = &.{ .{ .from = .daily_boss, .points = 5 }, .{ .from = .daily_boss, .points = 6 } };
    for (cases) |c| {
        var e = res.file.economy;
        e.passes = .{ .list = &.{c} };
        try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    }
}

test "a 64-tier pass reaches and pays its last tier" {
    const gold = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 1 }};
    var rows: [64]schema.PassTier = undefined;
    for (&rows, 0..) |*row, i| row.* = .{ .tier = @intCast(i + 1), .reward = &gold };
    const p: schema.Pass = .{
        .id = "long",
        .reset = .once,
        .tiers = 64,
        .points_per_tier = 10,
        .sources = &.{.{ .from = .daily_boss, .points = 10 }},
        .tracks = &.{.{ .id = "free", .rewards = &rows }},
    };
    var a = try Account.init(gpa, .{ .stacks = 2, .flags = 2 });
    defer a.deinit(gpa);
    var st: pass.State = .{};
    var r: types.Receipt = .{};
    const f: pass.Facts = .{ .now = monday };
    try pass.addPoints(&p, &st, 640, f);
    try pass.claim(&p, 0, &st, f, &.{}, &a, client, &r);
    try testing.expectEqual(@as(i64, 64), a.currency(.gold));
    try testing.expectEqual(~@as(u64, 0), st.claimed[0]);
    try testing.expectError(error.NothingToClaim, pass.claim(&p, 0, &st, f, &.{}, &a, client, &r));
}
