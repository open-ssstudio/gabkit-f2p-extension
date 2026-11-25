const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const event = @import("event.zig");
const schema = @import("standard/schema.zig");
const resolve = @import("standard/resolve.zig");
const store = @import("store.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;
const server: types.Ctx = .{ .authority = .server };
const client: types.Ctx = .{ .authority = .client };
const t0: i64 = 1_795_392_000;
const day: i64 = 86_400;

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

const gold_line = [_]types.Line{types.Line.currency(.gold, 500)};
const shards = [_]types.Line{.{ .kind = .shards, .id = 12, .amount = 5 }};
const ev: event.Event = .{
    .id = 7,
    .start = t0,
    .end = t0 + 7 * day,
    .token = 50,
    .shop = &.{ .{ .cost = 100, .gain = &gold_line, .limit = 2 }, .{ .cost = 300, .gain = &shards, .limit = 1 } },
    .leftover = .{ .currency = .gold, .tokens_per_unit = 1 },
};
const pools: store.Content = .{ .hero_pool = &.{12}, .tokens = &.{ .{ .id = 60 }, .{ .id = 61, .scored = true }, .{ .id = 62, .choices = &.{ .{ .kind = .hero, .id = 12 }, .{ .kind = .hero, .id = 13 } } } } };

fn tokens(a: *Account, n: i64) !void {
    var r: types.Receipt = .{};
    try grant.apply(a, server, &.{.{ .kind = .token, .id = 50, .amount = n }}, .{ .tag = .server }, &r);
}

test "an event shop sells inside its window up to each row's limit; close converts every leftover token" {
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var st: event.State = .{};
    var r: types.Receipt = .{};
    try tokens(&a, 650);
    try testing.expectError(error.OutsideWindow, event.buy(&ev, 0, &st, t0 - 1, &a, client, &r));
    try event.buy(&ev, 0, &st, t0, &a, client, &r);
    try testing.expectEqual(types.SourceTag.event_shop, r.source.tag);
    try event.buy(&ev, 0, &st, t0 + day, &a, client, &r);
    try testing.expectError(error.OverLimit, event.buy(&ev, 0, &st, t0 + day, &a, client, &r));
    try testing.expectEqual(@as(i64, 1000), a.currency(.gold));
    var poor = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer poor.deinit(gpa);
    var ps: event.State = .{};
    try testing.expectError(error.Insufficient, event.buy(&ev, 1, &ps, t0, &poor, client, &r));
    try testing.expectEqual(event.State{}, ps);

    try testing.expectError(error.NotEnded, event.close(&ev, &st, t0 + 7 * day - 1, &a, client, &r));
    var odd = ev;
    odd.leftover.tokens_per_unit = 100;
    try event.close(&odd, &st, t0 + 7 * day, &a, client, &r);
    try testing.expectEqual(types.SourceTag.event_leftover, r.source.tag);
    try testing.expectEqual(@as(i64, 0), a.balance(.token, 50));
    try testing.expectEqual(@as(i64, 1000 + 5), a.currency(.gold)); // 450 tokens, rounded up to 5
    try testing.expectError(error.Closed, event.close(&odd, &st, t0 + 8 * day, &a, client, &r));
    // Tokens credited after the close (a run that settled late) still convert.
    try tokens(&a, 1);
    try event.close(&odd, &st, t0 + 8 * day, &a, client, &r);
    try testing.expectEqual(@as(i64, 1000 + 5 + 1), a.currency(.gold));
    try testing.expectError(error.Closed, event.buy(&odd, 1, &st, t0 + 2 * day, &a, client, &r));

    // A new event starts fresh only after the last one closed.
    var next = ev;
    next.id = 8;
    var open: event.State = .{ .event = 7 };
    try testing.expectError(error.Unsettled, event.buy(&next, 0, &open, t0, &a, client, &r));
    try tokens(&a, 100);
    try event.buy(&next, 0, &st, t0, &a, client, &r);
    try testing.expectEqual(@as(?u32, 8), st.event);
}

test "a shop row refuses an owned flag before taking tokens; a band pays once per board across events" {
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const hero = [_]types.Line{.{ .kind = .hero, .id = 12, .amount = 1 }};
    var hev = ev;
    hev.shop = &.{.{ .cost = 300, .gain = &hero, .limit = 2 }};
    var st: event.State = .{};
    try tokens(&a, 600);
    try event.buy(&hev, 0, &st, t0, &a, client, &r);
    try testing.expectError(error.Owned, event.buy(&hev, 0, &st, t0, &a, client, &r));
    try testing.expectEqual(@as(i64, 300), a.balance(.token, 50));
    try testing.expectEqual(@as(u16, 1), st.bought[0]);

    const cos = [_]schema.OfferLine{.{ .kind = .cosmetic, .id = 900, .amount = 1 }};
    const b: schema.Bands = .{ .id = "b", .scored_by = .play, .rows = &.{.{ .to_rank = 1, .reward = &cos }} };
    // Band for event 7 paid before the event's close: the close keeps the record, so a retry refuses.
    var s7: event.State = .{ .event = 6, .closed = true };
    try event.payBand(&b, 0, &.{}, 7, &s7.banded, &a, server, &r);
    var ev7 = ev;
    ev7.id = 7;
    try event.close(&ev7, &s7, ev7.end, &a, client, &r);
    try testing.expectError(error.AlreadyPaid, event.payBand(&b, 0, &.{}, 7, &s7.banded, &a, server, &r));
    // A player paid for event 6 who never touched event 7 still gets event 7's band.
    var s6: event.State = .{ .event = 6, .closed = true, .banded = 6 };
    try event.payBand(&b, 0, &.{}, 7, &s6.banded, &a, server, &r);
    try testing.expectEqual(@as(u64, 7), s6.banded);
}

test "rank bands: rank rows first, then permille; duel and play policies" {
    var res = try standardV1();
    defer res.deinit();
    const nameplate = [_]schema.OfferLine{.{ .kind = .cosmetic, .amount = 1 }};
    const gold = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 1000 }};
    const b: schema.Bands = .{ .id = "board", .scored_by = .play, .rows = &.{
        .{ .to_rank = 1, .reward = &nameplate },
        .{ .to_rank = 10, .reward = &gold },
        .{ .top_permille = 100, .reward = &gold },
    } };
    try testing.expectEqual(@as(?usize, 0), event.bandOf(&b, 1, 1000));
    try testing.expectEqual(@as(?usize, 1), event.bandOf(&b, 10, 1000));
    try testing.expectEqual(@as(?usize, 2), event.bandOf(&b, 100, 1000));
    try testing.expectEqual(@as(?usize, null), event.bandOf(&b, 101, 1000));
    // A small board: 11 players, the best 10% is ⌈1.1⌉ = 2 ranks, so rank 11 reaches no row.
    try testing.expectEqual(@as(?usize, null), event.bandOf(&b, 11, 11));

    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var paid: u64 = 0;
    try testing.expectError(error.ServerAuthoritative, event.payBand(&b, 0, &.{900}, 7, &paid, &a, client, &r));
    try testing.expectError(error.InvalidFill, event.payBand(&b, 0, &.{}, 7, &paid, &a, server, &r));
    try event.payBand(&b, 0, &.{900}, 7, &paid, &a, server, &r);
    try testing.expect(a.owns(.cosmetic, 900));
    try testing.expectEqual(types.SourceTag.rank_band, r.source.tag);
    try testing.expectError(error.AlreadyPaid, event.payBand(&b, 0, &.{900}, 7, &paid, &a, server, &r));

    var why: []const u8 = "";
    var e = res.file.economy;
    e.duels.season_band = null; // its band is replaced below
    e.events = .{ .bands = &.{b} };
    try schema.validate(&e, &why);
    var duel = b;
    duel.scored_by = .duel;
    e.events = .{ .bands = &.{duel} };
    try schema.validate(&e, &why); // dsq: pvp.rewards resources
    e.pvp.rewards = .cosmetic_only; // resss02
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    try testing.expect(std.mem.indexOf(u8, why, "cosmetics only") != null);

    const gems = [_]schema.OfferLine{.{ .kind = .currency, .id = 4, .amount = 10 }};
    const bad_rows = [_][]const schema.RankRow{
        &.{.{ .reward = &gold }},
        &.{.{ .to_rank = 1, .top_permille = 10, .reward = &gold }},
        &.{ .{ .to_rank = 10, .reward = &gold }, .{ .to_rank = 10, .reward = &gold } },
        &.{ .{ .top_permille = 10, .reward = &gold }, .{ .to_rank = 10, .reward = &gold } },
        &.{.{ .top_permille = 1001, .reward = &gold }},
        &.{.{ .to_rank = 1, .reward = &gems }},
    };
    e.pvp.rewards = .resources;
    for (bad_rows) |rows| {
        e.events = .{ .bands = &.{.{ .id = "x", .scored_by = .play, .rows = rows }} };
        try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    }
}

test "event content checks" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var why: []const u8 = "";
    try ev.validate(e, &pools, &why);
    var twice = ev;
    twice.shop = &.{.{ .cost = 1, .gain = &.{ types.Line.currency(.gold, 1), types.Line.currency(.gold, 2) }, .limit = 1 }};
    try testing.expectError(error.InvalidEvent, twice.validate(e, &pools, &why));
    const gems = [_]types.Line{types.Line.currency(.gems, 10)};
    const scrolls = [_]types.Line{types.Line.currency(.scrolls, 1)};
    const ent = [_]types.Line{.{ .kind = .entitlement, .id = 1, .amount = 1 }};
    const own = [_]types.Line{.{ .kind = .token, .id = 50, .amount = 1 }};
    const scored = [_]types.Line{.{ .kind = .token, .id = 61, .amount = 1 }};
    const stranger = [_]types.Line{.{ .kind = .shards, .id = 13, .amount = 1 }};
    const gear = [_]types.Line{.{ .kind = .gear, .id = 77, .amount = 1 }};
    const selector = [_]types.Line{.{ .kind = .token, .id = 62, .amount = 1 }};
    const Case = struct { gain: []const types.Line, msg: []const u8 };
    const cases = [_]Case{
        .{ .gain = &gems, .msg = "no Gems or Scrolls" },
        .{ .gain = &scrolls, .msg = "no Gems or Scrolls" },
        .{ .gain = &ent, .msg = "no entitlements" },
        .{ .gain = &own, .msg = "its own token" },
        .{ .gain = &scored, .msg = "scored attempt" },
        .{ .gain = &stranger, .msg = "not recruitable" },
        .{ .gain = &gear, .msg = "no gear" },
        .{ .gain = &selector, .msg = "opens to a hero" },
    };
    for (cases) |c| {
        var bad = ev;
        bad.shop = &.{.{ .cost = 1, .gain = c.gain, .limit = 1 }};
        try testing.expectError(error.InvalidEvent, bad.validate(e, &pools, &why));
        try testing.expect(std.mem.indexOf(u8, why, c.msg) != null);
    }
    var zero = ev;
    zero.id = 0;
    try testing.expectError(error.InvalidEvent, zero.validate(e, &pools, &why));
    var season = ev;
    season.pass = "season";
    try testing.expectError(error.InvalidEvent, season.validate(e, &pools, &why));
    try testing.expect(std.mem.indexOf(u8, why, "per_event") != null);
    var essence = ev;
    essence.leftover.currency = .essence;
    try testing.expectError(error.InvalidEvent, essence.validate(e, &pools, &why));
    // The Event Pass is a standard family, signed price, unused until an event adopts it.
    const ep = schema.findOffer(e.store.offers, "event_pass").?;
    try testing.expectEqual(@as(u32, 499), ep.usd_cents);
    try testing.expectEqual(schema.Limit.per_event, ep.limit);
}
