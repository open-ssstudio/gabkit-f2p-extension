const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const duel = @import("duel.zig");
const ladder = @import("ladder.zig");
const event = @import("event.zig");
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

test "v1 duels are DESIGN §10's Beacon Duels" {
    var res = try standardV1();
    defer res.deinit();
    const d = &res.file.economy.duels;
    try testing.expect(d.enabled);
    try testing.expectEqual(@as(usize, 5), d.leagues.len);
    try testing.expectEqual(@as(usize, 0), duel.leagueOf(d, 1099));
    try testing.expectEqual(@as(usize, 1), duel.leagueOf(d, 1100));
    try testing.expectEqual(@as(usize, 3), duel.leagueOf(d, 1549));
    try testing.expectEqual(@as(usize, 4), duel.leagueOf(d, 2400));
    // 1,000 plus half the distance.
    try testing.expectEqual(@as(u32, 1200), duel.seasonStart(d, 1400));
    try testing.expectEqual(@as(u32, 900), duel.seasonStart(d, 800));
    try testing.expectEqual(@as(u32, 1000), duel.seasonStart(d, 1001));
    // Admiral: 5 Scrolls + 80 Gems; two wins a day: 5 Gems + 300 Gold each.
    try testing.expectEqual(@as(i64, 5), d.leagues[4].weekly[0].amount);
    try testing.expectEqual(@as(i64, 80), d.leagues[4].weekly[1].amount);
    try testing.expectEqual(@as(u8, 2), d.daily_wins.count);
    try testing.expectEqual(@as(u8, 5), d.entries.daily);
}

test "Elo: K 32 on attack, 16 on defense, the gap capped at 800" {
    try testing.expectEqual(@as(u16, 5000), duel.expected(1000, 1000));
    try testing.expectEqual(@as(u16, 10_000 - 2403), duel.expected(1200, 1000));
    try testing.expectEqual(@as(u16, 2403), duel.expected(1000, 1200));
    try testing.expectEqual(@as(u16, 99), duel.expected(0, 5000));
    try testing.expectEqual(@as(u32, 1016), duel.update(1000, 1000, true, 32));
    try testing.expectEqual(@as(u32, 992), duel.update(1000, 1000, false, 16));
    // Beating a far stronger player gains almost the full K; a rating never goes below 0.
    try testing.expectEqual(@as(u32, 1032), duel.update(1000, 1900, true, 32));
    try testing.expectEqual(@as(u32, 0), duel.update(10, 10, false, 32));
}

test "the first two attack wins of a day pay; a result pays once" {
    var res = try standardV1();
    defer res.deinit();
    const d = &res.file.economy.duels;
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: duel.State = .{};
    var r: types.Receipt = .{};
    try testing.expectError(error.ServerAuthoritative, duel.win(d, &st, 1, monday, &a, client, &r));
    try testing.expect(try duel.win(d, &st, 1, monday, &a, server, &r));
    try testing.expectEqual(types.SourceTag.duel_win, r.source.tag);
    try testing.expectError(error.AlreadyPaid, duel.win(d, &st, 1, monday, &a, server, &r));
    try testing.expect(try duel.win(d, &st, 2, monday + 60, &a, server, &r));
    try testing.expect(!try duel.win(d, &st, 3, monday + 120, &a, server, &r));
    try testing.expectEqual(@as(i64, 10), a.currency(.gems));
    try testing.expectEqual(@as(i64, 600), a.currency(.gold));
    try testing.expect(try duel.win(d, &st, 4, monday + day, &a, server, &r));
    try testing.expectEqual(@as(i64, 15), a.currency(.gems));

    var off = d.*;
    off.enabled = false;
    try testing.expectError(error.Disabled, duel.win(&off, &st, 5, monday, &a, server, &r));
}

test "weekly rollover pays the league; the season frame pays the best checkpoint" {
    var res = try standardV1();
    defer res.deinit();
    const d = &res.file.economy.duels;
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: duel.State = .{};
    var r: types.Receipt = .{};
    const w0 = @divFloor(monday, 7 * day); // any key that increases by week
    try duel.rollover(d, &st, 1, w0, 1260, &a, server, &r); // Beacon: 3 + 40
    try testing.expectError(error.AlreadyPaid, duel.rollover(d, &st, 1, w0, 1260, &a, server, &r));
    try duel.rollover(d, &st, 1, w0 + 1, 1420, &a, server, &r); // Lighthouse: 4 + 60
    try duel.rollover(d, &st, 1, w0 + 2, 1300, &a, server, &r); // Beacon again
    try testing.expectEqual(@as(i64, 10), a.currency(.scrolls));
    try testing.expectEqual(@as(i64, 140), a.currency(.gems));
    try testing.expectEqual(types.SourceTag.duel_week, r.source.tag);

    // Next season's first rollover runs before this season's end: it pays, but sets no checkpoint over season 1's.
    try duel.rollover(d, &st, 2, w0 + 3, 1000, &a, server, &r);
    try testing.expectEqual(@as(i64, 11), a.currency(.scrolls));
    try testing.expectEqual(@as(u32, 1), st.season);
    try testing.expectError(error.Unsettled, duel.seasonEnd(d, &st, 2, 1000, &.{0}, &a, server, &r));
    // Defenses dropped the player to Tide at the end; the frame is Lighthouse's, the highest checkpoint.
    try testing.expectEqual(@as(usize, 1), duel.frameHoles(d, &st, 1, 1050));
    try testing.expectError(error.InvalidFill, duel.seasonEnd(d, &st, 1, 1050, &.{}, &a, server, &r));
    try duel.seasonEnd(d, &st, 1, 1050, &.{404}, &a, server, &r);
    try testing.expect(a.owns(.cosmetic, 404));
    try testing.expectError(error.AlreadyPaid, duel.seasonEnd(d, &st, 1, 1050, &.{404}, &a, server, &r));

    try testing.expectEqual(@as(u32, 0), st.season);
    try duel.rollover(d, &st, 2, w0 + 4, 1000, &a, server, &r);
    try testing.expectEqual(@as(u32, 2), st.season);
    // A late rollover of the framed season still pays, but sets no checkpoint.
    try duel.rollover(d, &st, 1, w0 + 5, 1300, &a, server, &r);
    try testing.expectEqual(@as(u8, 1), st.best);

    // A season with no checkpoint, framed after the next one began: paid on its final rating, the next kept.
    var late: duel.State = .{ .framed = 2 };
    try duel.rollover(d, &late, 4, w0 + 20, 1000, &a, server, &r);
    try duel.seasonEnd(d, &late, 3, 1420, &.{406}, &a, server, &r);
    try testing.expect(a.owns(.cosmetic, 406));
    try testing.expectEqual(@as(u32, 4), late.season);
    var off = d.*;
    off.enabled = false;
    try testing.expectEqual(@as(usize, 0), duel.frameHoles(&off, &late, 4, 1000));

    // The season's top 100 per matchmaking band: the duel band, board = season id.
    const b = event.findBands(&res.file.economy.events, d.season_band.?).?;
    try testing.expectEqual(@as(?usize, 0), event.bandOf(b, 100, 5000));
    try event.payBand(b, 0, &.{505}, 1, &st.banded, &a, server, &r);
    try testing.expectError(error.AlreadyPaid, event.payBand(b, 0, &.{505}, 1, &st.banded, &a, server, &r));
}

test "duel standard checks" {
    var res = try standardV1();
    defer res.deinit();
    var why: []const u8 = "";
    const base = res.file.economy;
    const essence = [_]schema.OfferLine{.{ .kind = .currency, .id = 2, .amount = 1 }};
    const gear = [_]schema.OfferLine{.{ .kind = .gear, .id = 1, .amount = 1 }};
    const hole = [_]schema.OfferLine{.{ .kind = .cosmetic, .amount = 1 }};
    const gems = [_]schema.OfferLine{.{ .kind = .currency, .id = 4, .amount = 5 }};
    const Case = struct { leagues: []const schema.League, msg: []const u8 };
    const cases = [_]Case{
        .{ .leagues = &.{.{ .id = "a", .min_rating = 0, .weekly = &essence }}, .msg = "Gold, Scrolls, Gems" },
        .{ .leagues = &.{.{ .id = "a", .min_rating = 0, .weekly = &gear }}, .msg = "Gold, Scrolls, Gems" },
        .{ .leagues = &.{.{ .id = "a", .min_rating = 0, .weekly = &hole }}, .msg = "hole" },
        .{ .leagues = &.{.{ .id = "a", .min_rating = 0, .frame = &gems }}, .msg = "frame is a cosmetic" },
        .{ .leagues = &.{.{ .id = "a", .min_rating = 100 }}, .msg = "rating 0" },
        .{ .leagues = &.{ .{ .id = "a", .min_rating = 0 }, .{ .id = "b", .min_rating = 0 } }, .msg = "ascend" },
    };
    for (cases) |c| {
        var e = base;
        e.duels.leagues = c.leagues;
        try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
        try testing.expect(std.mem.indexOf(u8, why, c.msg) != null);
    }
    // resss02's cosmetic_only refuses dsq's Scrolls and Gems unless duels are off.
    var e = base;
    e.pvp.rewards = .cosmetic_only;
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    try testing.expect(std.mem.indexOf(u8, why, "cosmetics only") != null);
    e.duels.enabled = false;
    try schema.validate(&e, &why);
    // A season band must be a duel band, and a duel band never pays Materials.
    e = base;
    e.duels.season_band = "nope";
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    const mats = [_]schema.OfferLine{.{ .kind = .currency, .id = 1, .amount = 500 }};
    e = base;
    e.events = .{ .bands = &.{.{ .id = "duel_season", .scored_by = .duel, .rows = &.{.{ .to_rank = 100, .reward = &mats }} }} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    try testing.expect(std.mem.indexOf(u8, why, "Gold and cosmetics") != null);
    // A frame of two cosmetics would fail every season end.
    const two = [_]schema.OfferLine{.{ .kind = .cosmetic, .amount = 2 }};
    e = base;
    e.duels.leagues = &.{.{ .id = "a", .min_rating = 0, .frame = &two }};
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
}

test "brackets promote and demote; guild chests pay cosmetics once per period" {
    const b: schema.Bracket = .{ .id = "weekly", .size = 30, .promote = 5, .demote = 5 };
    try testing.expectEqual(ladder.Move.promote, ladder.placement(&b, 5, 30));
    try testing.expectEqual(ladder.Move.stay, ladder.placement(&b, 25, 30));
    try testing.expectEqual(ladder.Move.demote, ladder.placement(&b, 26, 30));
    try testing.expectEqual(ladder.Move.promote, ladder.placement(&b, 4, 8)); // small bracket: promotion first
    try testing.expectEqual(ladder.Move.demote, ladder.placement(&b, 6, 8));

    const cos = [_]schema.OfferLine{.{ .kind = .cosmetic, .amount = 1 }};
    const g: schema.GuildGoal = .{ .id = "boss", .reset = .per_week, .min_contribution = 100, .thresholds = &.{ .{ .score = 1000, .reward = &cos }, .{ .score = 5000, .reward = &cos } } };
    var a = try Account.init(gpa, .{ .stacks = 2, .flags = 8 });
    defer a.deinit(gpa);
    var st: ladder.GuildState = .{};
    var r: types.Receipt = .{};
    const fills = [_]u32{ 71, 72 };
    try testing.expectError(error.ServerAuthoritative, ladder.payChests(&g, 0, &st, 10, 2000, 150, &fills, &a, client, &r));
    try testing.expectError(error.BelowMinimum, ladder.payChests(&g, 0, &st, 10, 2000, 99, &fills, &a, server, &r));
    try ladder.payChests(&g, 0, &st, 10, 2000, 150, &fills, &a, server, &r);
    try testing.expect(a.owns(.cosmetic, 71) and !a.owns(.cosmetic, 72));
    try testing.expectError(error.NothingToPay, ladder.payChests(&g, 0, &st, 10, 2000, 150, &fills, &a, server, &r));
    try ladder.payChests(&g, 0, &st, 10, 6000, 150, &fills, &a, server, &r);
    try testing.expect(a.owns(.cosmetic, 72));
    try testing.expectError(error.Stale, ladder.payChests(&g, 0, &st, 9, 6000, 150, &fills, &a, server, &r));
    try ladder.payChests(&g, 0, &st, 11, 1000, 150, &fills, &a, server, &r); // a new week starts over
    try testing.expectEqual(@as(u16, 1), st.paid);

    var why: []const u8 = "";
    var res = try standardV1();
    defer res.deinit();
    var e = res.file.economy;
    const gold = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 100 }};
    const paid_goal: schema.GuildGoal = .{ .id = "x", .reset = .per_week, .min_contribution = 0, .thresholds = &.{.{ .score = 1, .reward = &gold }} };
    e.guild = .{ .goals = &.{paid_goal} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    try testing.expect(std.mem.indexOf(u8, why, "cosmetics only") != null);
    e.guild = .{ .goals = &.{g} };
    try schema.validate(&e, &why);
    e.ladders = .{ .brackets = &.{.{ .id = "w", .size = 10, .promote = 6, .demote = 5 }} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    // 9 thresholds of 8 lines would not fit one receipt.
    e.ladders = .{};
    const eight: [8]schema.OfferLine = @splat(.{ .kind = .cosmetic, .amount = 1 });
    var ts: [9]@typeInfo(@TypeOf(g.thresholds)).pointer.child = undefined;
    for (&ts, 0..) |*t, i| t.* = .{ .score = i + 1, .reward = &eight };
    e.guild = .{ .goals = &.{.{ .id = "big", .reset = .per_week, .min_contribution = 0, .thresholds = &ts }} };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    try testing.expect(std.mem.indexOf(u8, why, "one receipt") != null);
}

test "no standard reward line grants a duel entry or scored token" {
    var res = try standardV1();
    defer res.deinit();
    var e = res.file.economy;
    const store = @import("store.zig");
    const content: store.Content = .{ .tokens = &.{ .{ .id = 8 }, .{ .id = 9, .duel_only = true }, .{ .id = 10, .choices = &.{.{ .kind = .token, .id = 9 }} }, .{ .id = 11, .choices = &.{.{ .kind = .token, .id = 8 }} } } };
    // A selector that opens to a duel entry is refused like the entry; one that opens to a plain token is fine.
    try testing.expect(store.tokenProblem(&content, 10) != null);
    try testing.expect(store.tokenProblem(&content, 11) == null);
    const login = @import("login.zig");
    const day1 = [_]types.Line{.{ .kind = .token, .id = 10, .amount = 1 }};
    try testing.expectError(error.InvalidLogin, (login.Config{ .days = &.{&day1} }).validate(&content));
    var why: []const u8 = "";
    try store.validateRewardTokens(&e, &content, &why);
    const entry = [_]schema.OfferLine{.{ .kind = .token, .id = 9, .amount = 1 }};
    e.daily_boss.participation = &entry;
    try testing.expectError(error.InvalidCatalog, store.validateRewardTokens(&e, &content, &why));
    try testing.expect(std.mem.indexOf(u8, why, "duel") != null);
}
