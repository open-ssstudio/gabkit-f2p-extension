const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const track = @import("track.zig");
const pass = @import("pass.zig");
const quests = @import("quests.zig");
const schema = @import("standard/schema.zig");
const resolve = @import("standard/resolve.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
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

fn give(a: *Account, lines: []const types.Line) !void {
    var r: types.Receipt = .{};
    try grant.apply(a, server, lines, .{ .tag = .server }, &r);
}

test "the hero track is the signed hero block" {
    var res = try standardV1();
    defer res.deinit();
    const h = &res.file.economy.hero;
    var buf: [2]schema.TrackCost = undefined;
    const t = track.hero(h, &buf);
    var why: []const u8 = "";
    try schema.checkTrack(&t, &why);
    // DESIGN §7: level cap = min(60, 6 × Rank + 4).
    try testing.expectEqual(@as(u16, 10), track.cap(&t, 1));
    try testing.expectEqual(@as(u16, 60), track.cap(&t, 10));
    try testing.expectEqual(@as(u8, 10), track.maxRank(&t));
    const c = track.levelCost(&t, 1, 10);
    var xp: i64 = 0;
    var gold: i64 = 0;
    var l: i64 = 2;
    while (l <= 10) : (l += 1) {
        xp += h.level_xp.at(l);
        gold += h.level_gold.at(l);
    }
    try testing.expectEqual(xp, c[0]);
    try testing.expectEqual(gold, c[1]);
    try testing.expectEqual(@as(i64, h.rank_units[0] + h.rank_units[1]), track.rankUnits(&t, 1, 3));
    // A point at each fourth level: 15 at level 60.
    try testing.expectEqual(@as(u16, 15), track.skillPoints(60, 4, 15));
    try testing.expectEqual(@as(u16, 2), track.skillPoints(11, 4, 15));
}

test "levels spend Gold and Hero XP up to the rank cap; ranks take any Shard and Essence split" {
    var res = try standardV1();
    defer res.deinit();
    var buf: [2]schema.TrackCost = undefined;
    const t = track.hero(&res.file.economy.hero, &buf);
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: track.State = .{};
    var r: types.Receipt = .{};
    const cost = track.levelCost(&t, 1, 10);
    try testing.expectError(error.AtCap, track.levelUp(&t, &st, 7, 11, &a, client, &r));
    try testing.expectError(error.Insufficient, track.levelUp(&t, &st, 7, 10, &a, client, &r));
    try testing.expectEqual(track.State{}, st);
    try give(&a, &.{ .{ .kind = .hero_xp, .id = 0, .amount = cost[0] }, types.Line.currency(.gold, cost[1]) });
    try track.levelUp(&t, &st, 7, 10, &a, client, &r);
    try testing.expectEqual(types.SourceTag.track_level, r.source.tag);
    try testing.expectEqual(@as(u64, 7), r.source.ref);
    try testing.expectEqual(@as(i64, 0), a.currency(.gold));
    try testing.expectEqual(@as(u16, 10), st.level);
    try testing.expectError(error.NothingToDo, track.levelUp(&t, &st, 7, 10, &a, client, &r));

    const units = t.rank_units[0];
    try give(&a, &.{ .{ .kind = .shards, .id = 7, .amount = 3 }, types.Line.currency(.essence, units) });
    try testing.expectError(error.BadSplit, track.rankUp(&t, &st, 7, 2, 3, units, &a, client, &r));
    try track.rankUp(&t, &st, 7, 2, 3, units - 3, &a, client, &r);
    // A retry is keyed by the target rank: it never buys the next one.
    try testing.expectError(error.NothingToDo, track.rankUp(&t, &st, 7, 2, 0, units, &a, client, &r));
    try testing.expectEqual(@as(u8, 2), st.rank);
    try testing.expectEqual(@as(i64, 0), a.balance(.shards, 7));
    try testing.expectEqual(@as(i64, 3), a.currency(.essence));
    try testing.expectEqual(types.SourceTag.track_rank, r.source.tag);
    // Heroes never reset.
    try testing.expectError(error.ResetOff, track.reset(&t, &st, 7, &a, client, &r));
}

test "an opt-in reset refunds at most what was paid; tracks check their shape" {
    const curve: schema.Quadratic = .{ .base = 100, .num = 0, .den = 1 };
    const t: schema.Track = .{ .id = "pet", .max_level = 5, .level_cap_per_rank = 5, .level_cap_offset = 0, .level_cost = &.{.{ .kind = .currency, .id = 1, .curve = curve }}, .rank_units = &.{10}, .rank_pays = .shards, .reset_refund_permille = 500 };
    var why: []const u8 = "";
    try schema.checkTrack(&t, &why);
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: track.State = .{};
    var r: types.Receipt = .{};
    try give(&a, &.{ types.Line.currency(.materials, 400), .{ .kind = .shards, .id = 3, .amount = 10 }, types.Line.currency(.essence, 10) });
    try testing.expectError(error.BadSplit, track.rankUp(&t, &st, 3, 2, 0, 10, &a, client, &r)); // Shards only
    try track.rankUp(&t, &st, 3, 2, 10, 0, &a, client, &r);
    try testing.expectError(error.MaxRank, track.rankUp(&t, &st, 3, 3, 10, 0, &a, client, &r));
    try track.levelUp(&t, &st, 3, 5, &a, client, &r);
    try track.reset(&t, &st, 3, &a, client, &r);
    try testing.expectEqual(@as(i64, 200), a.currency(.materials));
    try testing.expectEqual(@as(i64, 5), a.balance(.shards, 3));
    try testing.expectEqual(track.State{}, st);
    try testing.expectError(error.NothingToDo, track.reset(&t, &st, 3, &a, client, &r));

    // An Essence-only track refuses Shards.
    var ess = t;
    ess.rank_pays = .essence;
    var st2: track.State = .{};
    try testing.expectError(error.BadSplit, track.rankUp(&ess, &st2, 3, 2, 5, 5, &a, client, &r));
    try track.rankUp(&ess, &st2, 3, 2, 0, 10, &a, client, &r);
    // The level cap is computed wide: no overflow at a large cap per rank.
    var wide = t;
    wide.level_cap_per_rank = 60_000;
    wide.level_cap_offset = 60_000;
    try testing.expectEqual(@as(u16, 5), track.cap(&wide, 2));

    const Case = struct { t: schema.Track, msg: []const u8 };
    var gems = t;
    gems.level_cost = &.{.{ .kind = .currency, .id = 4, .curve = curve }};
    var over = t;
    over.reset_refund_permille = 1001;
    var huge = t;
    huge.level_cost = &.{.{ .kind = .currency, .id = 0, .curve = .{ .base = 1, .num = std.math.maxInt(i64) / 4, .den = 1 } }};
    var no_rank = t;
    no_rank.rank_units = &.{};
    var free = t;
    free.level_cost = &.{.{ .kind = .currency, .id = 1, .curve = .{ .base = 0, .num = 0, .den = 1 } }};
    var short = t;
    short.level_cap_per_rank = 2;
    var zero = t;
    zero.reset_refund_permille = 0;
    for ([_]Case{
        .{ .t = gems, .msg = "Gold, Materials" },
        .{ .t = over, .msg = "1..1000" },
        .{ .t = zero, .msg = "1..1000" },
        .{ .t = huge, .msg = "overflows" },
        .{ .t = no_rank, .msg = "rank costs" },
        .{ .t = free, .msg = "cost at least" },
        .{ .t = short, .msg = "reach max_level" },
    }) |c| {
        try testing.expectError(error.InvalidValue, schema.checkTrack(&c.t, &why));
        try testing.expect(std.mem.indexOf(u8, why, c.msg) != null);
    }
    // The bake checks the signed hero block as a track too.
    var bad_hero = try standardV1();
    defer bad_hero.deinit();
    var eh = bad_hero.file.economy;
    eh.hero.level_cap_per_rank = 1;
    try testing.expectError(error.InvalidValue, schema.validate(&eh, &why));
    try testing.expect(std.mem.indexOf(u8, why, "reach max_level") != null);
    var res = try standardV1();
    defer res.deinit();
    var e = res.file.economy;
    e.tracks = &.{ t, t };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
}

test "pass catch-up lifts a player behind the curve up to it, never past" {
    const gold = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 1 }};
    const p: schema.Pass = .{ .id = "s", .reset = .per_season, .tiers = 40, .points_per_tier = 100, .sources = &.{.{ .from = .daily_boss, .points = 20 }}, .tracks = &.{.{ .id = "free", .rewards = &.{.{ .tier = 1, .reward = &gold }} }}, .catch_up = .{ .behind_tiers = 2, .bonus_permille = 1000 } };
    var f: pass.Facts = .{ .now = monday + 28 * day, .scope = .{ .season = 1 }, .period = .{ .start = monday, .days = 56 } };
    try testing.expectEqual(@as(u16, 20), pass.curveTier(&p, f));
    var edge = f;
    edge.now = monday - day;
    try testing.expectEqual(@as(u16, 0), pass.curveTier(&p, edge));
    edge.now = monday + 90 * day;
    try testing.expectEqual(@as(u16, 40), pass.curveTier(&p, edge));
    var st: pass.State = .{};
    try pass.addPoints(&p, &st, 500, f); // tier 0, far behind: doubled
    try testing.expectEqual(@as(u32, 1000), st.points);
    st.points = 1950; // tier 19, 1 behind: within behind_tiers, no bonus
    try pass.addPoints(&p, &st, 20, f);
    try testing.expectEqual(@as(u32, 1970), st.points);
    st.points = 1700; // tier 17, 3 behind: the bonus stops at the curve's 2000
    try pass.addPoints(&p, &st, 200, f);
    try testing.expectEqual(@as(u32, 2000), st.points);
    st.points = 2500; // ahead of the curve: never pulled back
    try pass.addPoints(&p, &st, 20, f);
    try testing.expectEqual(@as(u32, 2520), st.points);
    // No period: no bonus.
    f.period = null;
    st.points = 0;
    try pass.addPoints(&p, &st, 100, f);
    try testing.expectEqual(@as(u32, 100), st.points);

    var res = try standardV1();
    defer res.deinit();
    var why: []const u8 = "";
    var once = p;
    once.reset = .once;
    var e = res.file.economy;
    e.passes = .{ .list = &.{once} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
}

test "a comeback set opens at each return for its window" {
    const reward = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 500 }};
    const q: schema.QuestSet = .{ .id = "comeback", .reset = .once, .window_days = 7, .window_from = .@"return", .return_gap_days = 14, .milestones = &.{.{ .points = 1, .reward = &reward }} };
    try testing.expect(!quests.isReturn(&q, monday, monday + 13 * day));
    try testing.expect(quests.isReturn(&q, monday, monday + 14 * day));
    const back = monday + 30 * day;
    var f: quests.Facts = .{ .now = back + day, .install_at = monday };
    try testing.expect(!quests.SetState.open(&q, f)); // never returned
    f.returned_at = back;
    try testing.expect(quests.SetState.open(&q, f));
    f.now = back + 7 * day;
    try testing.expect(!quests.SetState.open(&q, f));

    // Reached and unclaimed at one return, it is owed at the next; a stale return never reopens a period.
    const tasks = [_]quests.Task{.{ .counter = 0, .target = 1 }};
    var st: quests.SetState = .{};
    f.now = back + day;
    try testing.expect(st.record(&q, &tasks, 0, 1, f));
    try testing.expectEqual(@as(u32, 1), st.due(&q, &tasks, f)[0]);
    const again = back + 40 * day;
    f.returned_at = again;
    f.now = again + day;
    try testing.expectEqual(@as(u32, 1), st.due(&q, &tasks, f)[0]); // owed
    try testing.expect(st.record(&q, &tasks, 0, 1, f));
    try testing.expectEqual(@as(u32, 2), st.due(&q, &tasks, f)[0]);
    // A rolled-back `returned_at` claims in the current period; going forward again never reopens it.
    f.returned_at = back;
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const qs: schema.Quests = .{ .sets = &.{q} };
    _ = try quests.claim(&qs, 0, &tasks, &st, f, &a, server, &r);
    try testing.expectEqual(@as(i64, 1000), a.currency(.gold));
    f.returned_at = again;
    try testing.expect(!st.record(&q, &tasks, 0, 1, f));
    try testing.expect(!st.hasClaim(&q, &tasks, f));

    var res = try standardV1();
    defer res.deinit();
    var why: []const u8 = "";
    var e = res.file.economy;
    e.passes = .{}; // its point sources name v1's quest sets
    var weekly = q;
    weekly.reset = .per_week;
    e.quests = .{ .sets = &.{weekly} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    var no_gap = q;
    no_gap.return_gap_days = null;
    e.quests = .{ .sets = &.{no_gap} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    e.quests = .{ .sets = &.{q} };
    try schema.validate(&e, &why);
}

test "the loaded hero track matches track.hero and survives a copy" {
    var res = try standardV1();
    defer res.deinit();
    var loaded = try @import("standard/root.zig").load(gpa, res.resolved_json);
    defer loaded.deinit();
    const copy = loaded.heroTrack().*;
    var buf: [2]schema.TrackCost = undefined;
    const t = track.hero(&res.file.economy.hero, &buf);
    for (1..20) |lvl| try testing.expectEqual(track.levelCost(&t, @intCast(lvl), @intCast(lvl + 1)), track.levelCost(&copy, @intCast(lvl), @intCast(lvl + 1)));
    try testing.expectEqual(track.cap(&t, 3), track.cap(&copy, 3));
}
