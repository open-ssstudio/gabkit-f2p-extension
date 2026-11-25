const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const store = @import("store.zig");
const schema = @import("standard/schema.zig");
const resolve = @import("standard/resolve.zig");
const types = @import("econ/types.zig");
const gear = @import("econ/gear.zig");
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

fn offer(s: *const schema.Store, family: []const u8) *const schema.Offer {
    return schema.findOffer(s.offers, family).?;
}

test "limit periods: UTC day, Monday week, calendar month, event, once" {
    try testing.expectEqual(@as(?i64, null), store.period(.none, monday, .{}));
    try testing.expectEqual(@as(?i64, 0), store.period(.once, monday, .{}));
    try testing.expectEqual(store.period(.per_day, monday, .{}), store.period(.per_day, monday + day - 1, .{}));
    try testing.expect(store.period(.per_day, monday, .{}).? != store.period(.per_day, monday + day, .{}).?);
    try testing.expectEqual(store.period(.per_week, monday, .{}), store.period(.per_week, monday + 7 * day - 1, .{}));
    try testing.expect(store.period(.per_week, monday - 1, .{}).? != store.period(.per_week, monday, .{}).?);
    // November 2026 runs to the 30th: Monday the 23rd + 7 days is 2026-11-30, + 8 is December.
    try testing.expectEqual(@as(i64, 2026 * 12 + 10), store.month(monday + 7 * day));
    try testing.expectEqual(@as(i64, 2026 * 12 + 11), store.month(monday + 8 * day));
    try testing.expectEqual(@as(?i64, 42), store.period(.per_event, monday, .{ .event = 42 }));
}

test "offer checks: unlock, newcomer window, limits; the store is never quiet" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    const rank = offer(s, "rankup_s");
    try store.check(rank, .{ .now = monday, .install_at = 0 });
    try testing.expectError(error.OverLimit, store.check(rank, .{ .now = monday, .install_at = 0, .bought = 1 }));
    try testing.expectError(error.Locked, store.check(rank, .{ .now = monday, .install_at = 0, .unlocked = false }));
    try store.check(offer(s, "forge_s"), .{ .now = monday, .install_at = 0, .bought = 9 }); // no limit

    const newcomer: schema.Offer = .{ .family = "newcomer", .usd_cents = 199, .contents = &.{}, .limit = .once, .window_days = 14 };
    try store.check(&newcomer, .{ .now = monday + 14 * day - 1, .install_at = monday });
    try testing.expectError(error.OutsideWindow, store.check(&newcomer, .{ .now = monday + 14 * day, .install_at = monday }));
}

test "Gem ladder refund: best rate at or below the price, no double" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    try testing.expectEqual(@as(u32, 80), store.refundGems(s, 99));
    try testing.expectEqual(@as(u32, 500), store.refundGems(s, 499));
    try testing.expectEqual(@as(u32, 1050), store.refundGems(s, 999));
    try testing.expectEqual(@as(u32, 1575), store.refundGems(s, 1499)); // ⌊1499 × 1050 / 999⌋
    try testing.expectEqual(@as(u32, 2200), store.refundGems(s, 1999));
    try testing.expectEqual(@as(u32, 0), store.refundGems(s, 98));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), store.refundGems(s, std.math.maxInt(u32)));

    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    try testing.expectEqual(@as(u32, 1575), try store.refund(s, 1499, &a, server, 7, &r));
    try testing.expectEqual(@as(i64, 1575), a.currency(.gems));
    try testing.expectEqual(types.SourceTag.offer, r.source.tag);
}

test "Gem packs double the first purchase of each size" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var firsts: store.PackFirsts = .{};
    try testing.expectEqual(@as(u32, 1000), try store.buyPack(s, 1, &firsts, &a, server, 1, &r));
    try testing.expectEqual(@as(u32, 500), try store.buyPack(s, 1, &firsts, &a, server, 2, &r));
    try testing.expectEqual(@as(u32, 160), try store.buyPack(s, 0, &firsts, &a, server, 3, &r));
    try testing.expectEqual(@as(i64, 1660), a.currency(.gems));
    try testing.expectError(error.ServerAuthoritative, store.buyPack(s, 2, &firsts, &a, client, 4, &r));
    try testing.expectEqual(@as(u64, 0b011), firsts.mask); // a refused grant records no double
    try testing.expectError(error.UnknownPack, store.packGems(s, 6, firsts));
}

test "bundles fill holes in order; gear holes take matching bodies; owned flags refuse" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 4, .gear = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const founder = offer(s, "founder");
    const body: gear.GearItem = .{ .uid = gear.server_uid_bit | 5, .def = 77, .slot = 0, .rarity = .epic, .tier = 1 };
    var buf: [8]types.Line = undefined;
    const lines = try store.bundle(founder, &.{ 77, 9 }, &.{body}, &buf);
    try testing.expectEqual(body.uid, lines[2].id);
    try testing.expectEqual(@as(u32, 9), lines[3].id);
    try testing.expectError(error.InvalidFill, store.bundle(founder, &.{77}, &.{body}, &buf));
    try testing.expectError(error.InvalidFill, store.bundle(founder, &.{ 78, 9 }, &.{body}, &buf));
    try testing.expectError(error.InvalidFill, store.bundle(founder, &.{ 77, 9 }, &.{}, &buf));

    try testing.expectError(error.ServerAuthoritative, store.purchase(founder, &.{ 77, 9 }, null, &.{body}, &a, client, 1, &r));
    try store.purchase(founder, &.{ 77, 9 }, null, &.{body}, &a, server, 1, &r);
    try testing.expect(a.holdsGear(body.uid));
    try testing.expectEqual(@as(i64, 1000), a.currency(.gems));
    try testing.expectEqual(@as(i64, 1), a.balance(.decor, 9));

    const twice = [_]types.Line{ .{ .kind = .cosmetic, .id = 4, .amount = 1 }, .{ .kind = .cosmetic, .id = 4, .amount = 1 } };
    try testing.expectError(error.InvalidFill, store.refuseOwned(&a, &twice));

    const club = offer(s, "comfort_club");
    try store.purchase(club, &.{3}, null, &.{}, &a, server, 2, &r);
    try testing.expectError(error.Owned, store.purchase(club, &.{3}, null, &.{}, &a, server, 3, &r));
}

test "value badges: Gems and Scrolls only, against the ladder at the same price" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    const g = res.file.economy.free_budget.gems_per_scroll;
    const gs = [_]schema.OfferLine{ .{ .kind = .currency, .id = 4, .amount = 1000 }, .{ .kind = .currency, .id = 3, .amount = 60 } };
    try testing.expectEqual(@as(?u32, 380), store.badgePercent(s, g, 999, &gs)); // (1000 + 3000) / 1050
    try testing.expectEqual(@as(?u32, null), store.badgePercent(s, g, 999, offer(s, "founder").contents));
    try testing.expectEqual(@as(?u32, null), store.badgePercent(s, g, 499, offer(s, "forge_s").contents));
    try testing.expectEqual(@as(?u32, null), store.badgePercent(s, g, 0, offer(s, "daily_free_gems").contents));
}

test "Growth Fund I: Premium totals, Basic 10% floored, retroactive and claimed once" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var claims: store.FundClaims = .{};

    // Premium bought after Chapter 3: Chapters 1-3 pay at once.
    try store.claimFund(s, 0, .{ .premium = true }, 0b00111, &claims, &a, server, &r);
    try testing.expectEqual(@as(i64, 900), a.currency(.gems));
    try testing.expectEqual(@as(i64, 30), a.currency(.scrolls));
    try testing.expectEqual(@as(i64, 50), a.currency(.essence));
    try testing.expectEqual(types.SourceTag.growth_fund, r.source.tag);
    try testing.expectEqual(@as(usize, 3), r.lines().len); // merged per currency
    try testing.expectError(error.NothingToClaim, store.claimFund(s, 0, .{ .premium = true }, 0b00111, &claims, &a, server, &r));
    try testing.expectError(error.NothingToClaim, store.claimFund(s, 0, .{}, 0b11111, &claims, &a, server, &r));

    // The rest of Premium and all of Basic.
    try store.claimFund(s, 0, .{ .premium = true, .basic = true }, 0b11111, &claims, &a, server, &r);
    try testing.expectEqual(@as(i64, 2200 + 220), a.currency(.gems));
    try testing.expectEqual(@as(i64, 60 + 6), a.currency(.scrolls));
    try testing.expectEqual(@as(i64, 350 + 35), a.currency(.essence));
    try testing.expectEqual(store.FundClaims{ .premium = 0b11111, .basic = 0b11111 }, claims);

    try testing.expectError(error.UnknownFund, store.claimFund(s, 2, .{ .premium = true }, 1, &claims, &a, server, &r));

    // A refused grant leaves the claims alone.
    var fresh: store.FundClaims = .{};
    try testing.expectError(error.ServerAuthoritative, store.claimFund(s, 0, .{ .premium = true }, 1, &fresh, &a, client, &r));
    try testing.expectEqual(store.FundClaims{}, fresh);
}

test "Gem Vault: daily ceiling, cap, open empties it" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    var v: store.Vault = .{};
    try testing.expectEqual(@as(u32, 100), store.vaultFill(s, &v, 250, monday));
    try testing.expectEqual(@as(u32, 0), store.vaultFill(s, &v, 1, monday + 3600));
    var d: i64 = 1;
    while (d < 20) : (d += 1) _ = store.vaultFill(s, &v, 500, monday + d * day);
    try testing.expectEqual(@as(u32, 1500), v.gems); // full after 15 days

    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    try testing.expectError(error.ServerAuthoritative, store.vaultOpen(&v, &a, client, 1, &r));
    try testing.expectEqual(@as(u32, 1500), v.gems);
    try testing.expectEqual(@as(u32, 1500), try store.vaultOpen(&v, &a, server, 1, &r));
    try testing.expectEqual(@as(u32, 0), v.gems);
    try testing.expectError(error.VaultEmpty, store.vaultOpen(&v, &a, server, 2, &r));
}

test "Gem Rebate tiers" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    try testing.expectEqual(@as(u32, 0), store.rebateScrolls(s, 999));
    try testing.expectEqual(@as(u32, 2), store.rebateScrolls(s, 1000));
    try testing.expectEqual(@as(u32, 15), store.rebateScrolls(s, 11_999));
    try testing.expectEqual(@as(u32, 30), store.rebateScrolls(s, 1_000_000));
}

test "pushed offers: quiet window, daily count, never in a run or after dismissal" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    var p: store.Pushed = .{};
    const t = monday + 10 * 3600;
    try testing.expectEqual(t + 24 * 3600, try store.issue(s, &p, .moment, t, false, false));
    try testing.expectError(error.PushedCapReached, store.issue(s, &p, .moment, t + 60, false, false));
    // B2: one pushed offer a day across both kinds.
    try testing.expectError(error.PushedCapReached, store.issue(s, &p, .reminder, t + 60, false, false));
    _ = try store.issue(s, &p, .moment, t + day, false, false); // next day
    try testing.expectError(error.InRun, store.issue(s, &p, .reminder, t + 2 * day, true, false));
    try testing.expectError(error.Dismissed, store.issue(s, &p, .reminder, t + 2 * day, false, true));

    // A wipe: quiet for at least 30 min, then until a positive moment, at most 120 min.
    p.setback(t);
    p.positive(); // a clear 5 min later does not cut the minimum
    try testing.expect(p.quiet(s, t + 29 * 60));
    try testing.expect(!p.quiet(s, t + 30 * 60));
    p.setback(t);
    try testing.expect(p.quiet(s, t + 119 * 60));
    try testing.expect(!p.quiet(s, t + 120 * 60));
    try testing.expectError(error.Quiet, store.issue(s, &p, .reminder, t + 60 * 60, false, false));
    try testing.expectEqual(@as(u8, 0), p.shown[1]); // a refusal counts nothing
}

test "catalog guardrails" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    const content: store.Content = .{
        .gear_pool = &.{77},
        .hero_pool = &.{12},
        .decor = &.{ .{ .id = 1, .comfort = 40 }, .{ .id = 2, .comfort = 40, .free_twin = 1 }, .{ .id = 3, .comfort = 60, .free_twin = 1 }, .{ .id = 4, .comfort = 60, .free_twin = 3 }, .{ .id = 5, .comfort = 100, .free_twin = 5 } },
        .tokens = &.{ .{ .id = 5 }, .{ .id = 6, .scored = true }, .{ .id = 8, .chance = true }, .{ .id = 9, .chance = true, .odds_table = "rune_box" }, .{ .id = 10, .choices = &.{.{ .kind = .gear, .id = 78 }} } },
        .cosmetic_entitlements = &.{30},
    };
    const ok = [_]store.CatalogRow{
        .{ .offer_id = 1, .sku = "founder", .family = "founder", .fills = &.{ 77, 2 } },
        .{ .offer_id = 2, .sku = "hero", .family = "featured_hero", .fills = &.{12} },
        .{ .offer_id = 3, .sku = "starter", .family = "starter", .fills = &.{5} },
        .{ .offer_id = 4, .sku = "outfit", .family = "game", .usd_cents = 299, .contents = &.{ .{ .kind = .cosmetic, .id = 4, .amount = 1 }, .{ .kind = .entitlement, .id = 30, .amount = 1 } } },
        .{ .offer_id = 5, .sku = "pass_s1", .family = "season_pass", .fills = &.{40} },
        .{ .offer_id = 6, .sku = "deluxe_up_s1", .family = "season_pass_deluxe_upgrade", .fills = &.{ 41, 5 }, .requires = 40 },
    };
    var why: []const u8 = "";
    try store.validateCatalog(s, &.{ .offers = &ok, .content = content }, &why);

    const Case = struct { row: store.CatalogRow, msg: []const u8 };
    const cases = [_]Case{
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "founder", .fills = &.{ 78, 2 } }, .msg = "gear that does not drop" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "founder", .fills = &.{ 77, 3 } }, .msg = "more Comfort" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "founder", .fills = &.{ 77, 1 } }, .msg = "free twin" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "founder", .fills = &.{ 77, 4 } }, .msg = "different, free piece" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "founder", .fills = &.{ 77, 5 } }, .msg = "different, free piece" },
        .{ .row = .{ .offer_id = 9, .sku = "founder", .family = "forge_s" }, .msg = "share a sku" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "forge_s", .limit = .per_day }, .msg = "limit" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "game", .usd_cents = 299, .contents = &.{ .{ .kind = .cosmetic, .id = 4, .amount = 1 }, .{ .kind = .cosmetic, .id = 4, .amount = 1 } } }, .msg = "twice" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "featured_hero", .fills = &.{13} }, .msg = "not recruitable" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "starter", .fills = &.{6} }, .msg = "scored" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "starter", .fills = &.{8} }, .msg = "chance token" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "starter", .fills = &.{9} }, .msg = "chance token" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "starter", .fills = &.{10} }, .msg = "opens to gear that does not drop" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "starter", .fills = &.{} }, .msg = "fills" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "nope" }, .msg = "unknown standard family" },
        .{ .row = .{ .offer_id = 1, .sku = "x", .family = "forge_s" }, .msg = "share an offer_id" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "game", .usd_cents = 299, .contents = &.{.{ .kind = .currency, .id = 3, .amount = 10 }} }, .msg = "only cosmetics" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "game", .usd_cents = 299, .contents = &.{.{ .kind = .entitlement, .id = 31, .amount = 1 }} }, .msg = "only cosmetics" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "forge_s", .usd_cents = 1 }, .msg = "own price" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "season_pass_deluxe_upgrade", .fills = &.{ 41, 5 } }, .msg = "must name the base" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "season_pass_deluxe_upgrade", .fills = &.{ 41, 5 }, .requires = 40 }, .msg = "no row of its base family" },
        .{ .row = .{ .offer_id = 9, .sku = "x", .family = "forge_s", .requires = 40 }, .msg = "only an upgrade" },
    };
    for (cases) |c| {
        const rows = [_]store.CatalogRow{ ok[0], c.row };
        try testing.expectError(error.InvalidCatalog, store.validateCatalog(s, &.{ .offers = &rows, .content = content }, &why));
        if (std.mem.indexOf(u8, why, c.msg) == null) {
            std.debug.print("expected '{s}', got '{s}'\n", .{ c.msg, why });
            return error.TestUnexpectedResult;
        }
    }
}

test "an upgrade is locked to owners of its base entitlement; the standard checks its base" {
    var res = try standardV1();
    defer res.deinit();
    const s = &res.file.economy.store;
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const up = offer(s, "season_pass_deluxe_upgrade");
    try testing.expectError(error.Locked, store.purchase(up, &.{ 41, 5 }, 40, &.{}, &a, server, 1, &r));
    try testing.expectError(error.Locked, store.purchase(up, &.{ 41, 5 }, null, &.{}, &a, server, 1, &r)); // fails closed
    try store.purchase(offer(s, "season_pass"), &.{40}, null, &.{}, &a, server, 2, &r);
    try store.purchase(up, &.{ 41, 5 }, 40, &.{}, &a, server, 3, &r);
    try testing.expect(a.owns(.entitlement, 41));
    try testing.expectEqual(@as(i64, 10), a.balance(.token, 5));

    var why: []const u8 = "";
    var offers: [64]schema.Offer = undefined;
    const n = s.offers.len;
    @memcpy(offers[0..n], s.offers);
    const k = for (offers[0..n], 0..) |o, i| {
        if (o.upgrade_of != null) break i;
    } else unreachable;
    for ([_][]const u8{ "nope", "season_pass_deluxe_upgrade", "forge_s" }) |base| {
        offers[k].upgrade_of = base;
        var e = res.file.economy;
        e.store.offers = offers[0..n];
        try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    }
}
