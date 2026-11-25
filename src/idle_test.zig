const std = @import("std");
const Rng = @import("gk_rng").Rng;
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const idle = @import("idle.zig");
const settle = @import("settle.zig");
const resolve = @import("standard/resolve.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const gear = @import("econ/gear.zig");
const Account = @import("econ/account.zig").Account;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;
const client: types.Ctx = .{ .authority = .client };
const server: types.Ctx = .{ .authority = .server };
const h: i64 = 3600;
/// A Monday, 00:00 UTC (2026-11-23).
const monday: i64 = 1_795_392_000;

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

fn newAccount() !Account {
    return Account.init(gpa, .{ .stacks = 16, .flags = 4, .gear = 8, .overflow = 0 });
}

fn xp(a: *const Account) i64 {
    return a.balance(.hero_xp, 0);
}

test "model check: Inn rate and first clear for S = 1..120" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var s: u32 = 1;
    while (s <= 120) : (s += 1) {
        // economy_model.py inn_hour(S) and stage_settlement(S), scaled by 1e4 (all exact in integers).
        const si: u64 = s;
        try testing.expectEqual([4]u64{ (60 + 4 * si) * 10_000, 70_000 + 3_000 * si, 15_000 + 400 * si, 3_600 + 45 * si }, idle.innRate(&e.inn, s));
        const boss = s % 12 == 0;
        const k: u64 = if (boss) 2 else 1;
        const ess: u64 = if (boss) 120_000 + 4_000 * si else 0;
        try testing.expectEqual([4]u64{ (100 + 10 * si) * 10_000 * k, (18 + si) * 10_000 * k, (20_000 + 600 * si) * k, ess }, settle.firstClear(&e.settlement, s, boss));
    }
}

test "clock: monotonic; days at 00:00 UTC, weeks from Monday" {
    var c: idle.Clock = .{};
    _ = c.observe(1000);
    const back = c.observe(400);
    try testing.expectEqual(@as(i64, 1000), back.now);
    try testing.expectEqual(@as(i64, 600), back.backwards_s);
    try testing.expectEqual(@as(i64, 5000), c.observe(6000).forward_s);
    try testing.expectEqual(idle.week(monday), idle.week(monday + 7 * idle.day_s - 1));
    try testing.expectEqual(idle.week(monday) - 1, idle.week(monday - 1));
    try testing.expectEqual(idle.day(monday) + 1, idle.day(monday + idle.day_s));
}

test "Inn: carry keeps fractions across claims; the cap; checkpoints bank the old rate" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try newAccount();
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var carry: idle.Carry = .{};
    var inn: idle.Inn = .start(monday, .{ .s = 0 });
    try idle.claimInn(e, &inn, &carry, false, &a, client, monday + h, &r);
    try testing.expectEqual(@as(i64, 60), a.currency(.gold));
    try testing.expectEqual(@as(i64, 7), xp(&a));
    try testing.expectEqual(@as(i64, 1), a.currency(.materials));
    try testing.expectEqual(@as(i64, 0), a.currency(.essence));
    try testing.expectEqual([4]u16{ 0, 0, 5000, 3600 }, carry.e4);
    try idle.claimInn(e, &inn, &carry, false, &a, client, monday + 2 * h, &r);
    try testing.expectEqual(@as(i64, 3), a.currency(.materials)); // 1.5 + 0.5 carried
    try testing.expectEqual([4]u16{ 0, 0, 0, 7200 }, carry.e4);

    // 20 h away pays the 12 h cap; Comfort Club's 16 h.
    try testing.expectEqual(@as(u32, 12 * 3600), inn.accrued(&e.inn, false, monday + 22 * h));
    try testing.expectEqual(@as(u32, 16 * 3600), inn.accrued(&e.inn, true, monday + 22 * h));

    // Comfort Club bought after 16 h away: a checkpoint under the old flag keeps the claim at 12 h.
    var club: idle.Inn = .start(0, .{ .s = 0 });
    club.checkpoint(&e.inn, false, 16 * h, club.rate);
    try testing.expectEqual(@as(u64, 12 * 60 * 10_000), club.preview(&e.inn, true, 16 * h)[0]);
    try testing.expectEqual(@as(u64, 16 * 60 * 10_000), club.preview(&e.inn, true, 20 * h)[0]); // then up to 16 h

    // 10 h at S 0, then S 12: two more hours fill the cap at the new rate.
    var later: idle.Inn = .start(0, .{ .s = 0 });
    later.checkpoint(&e.inn, false, 10 * h, .{ .s = 12 });
    try testing.expectEqual(@as(u64, (10 * 60 + 2 * 108) * 10_000), later.preview(&e.inn, false, 30 * h)[0]);
}

test "Inn: the bonus hook needs its cap; doubled claims spend an ad atomically" {
    var res = try standardV1();
    defer res.deinit();
    var e = res.file.economy;
    var a = try newAccount();
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var carry: idle.Carry = .{};
    const boosted: idle.Inn = .start(0, .{ .s = 0, .bonus_pct = 20 });
    // v1's cap is 10 %: a 20 % bonus clamps to it.
    try testing.expectEqual(@as(u64, 660_000), boosted.preview(&e.inn, false, h)[0]);
    e.inn.comfort_bonus_cap = null; // an open key: no bonus
    try testing.expectEqual(@as(u64, 600_000), boosted.preview(&e.inn, false, h)[0]);
    e.inn.comfort_bonus_cap = 10;

    var inn: idle.Inn = .start(monday, .{ .s = 0 });
    var ads: idle.Ads = .{ .day = idle.day(monday), .used = 9 };
    try idle.claimInnDouble(&e, &inn, &carry, &ads, false, &a, client, monday + h, &r);
    try testing.expectEqual(@as(i64, 120), a.currency(.gold));
    try testing.expectEqual(@as(u16, 0), ads.left(&e.ads, monday + h));
    const before = inn;
    try testing.expectError(error.AdCapReached, idle.claimInnDouble(&e, &inn, &carry, &ads, false, &a, client, monday + 2 * h, &r));
    try testing.expectEqual(before, inn);
    try testing.expectEqual(@as(u16, 10), ads.left(&e.ads, monday + idle.day_s)); // a new day
}

test "Quick Nap: free first, then Gems on the server only; the Inn timer is untouched" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try newAccount();
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var carry: idle.Carry = .{};
    var nap: idle.Nap = .{};
    const nap_inn: idle.Inn = .start(monday, .{ .s = 12 });
    try grant.apply(&a, server, &.{.currency(.gems, 1000)}, .{ .tag = .server }, &r);
    try idle.quickNap(e, &nap, &carry, &nap_inn, &a, client, monday, &r);
    try testing.expectEqual(@as(i64, 216), a.currency(.gold));
    try testing.expectEqual(@as(u32, 50), nap.price(&e.quick_nap, monday));
    try testing.expectError(error.ServerAuthoritative, idle.quickNap(e, &nap, &carry, &nap_inn, &a, client, monday, &r));
    try idle.quickNap(e, &nap, &carry, &nap_inn, &a, server, monday, &r);
    try testing.expectEqual(@as(i64, 950), a.currency(.gems));
    try testing.expectEqual(@as(u32, 100), nap.price(&e.quick_nap, monday));
    for (0..3) |_| try idle.quickNap(e, &nap, &carry, &nap_inn, &a, server, monday, &r);
    try testing.expectEqual(@as(u32, 200), nap.price(&e.quick_nap, monday)); // the last price repeats
    try testing.expectEqual(@as(u32, 0), nap.price(&e.quick_nap, monday + idle.day_s));
}

test "expeditions: snapshot at start, preview equals claim, limits, Signal route, recall" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try newAccount();
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var carry: idle.Carry = .{};
    var ex: idle.Expeditions = .{};
    var rng = Rng.init(3);
    const runes = [_]u16{ 1, 2, 3 };
    try testing.expectError(error.EmptyPool, idle.startTrip(e, &ex, 0, 8, false, false, 24, &.{}, monday, &rng));
    try testing.expectError(error.InvalidHours, idle.startTrip(e, &ex, 0, 3, false, false, 24, &runes, monday, &rng));
    try testing.expectError(error.InvalidSlot, idle.startTrip(e, &ex, 3, 1, false, false, 24, &runes, monday, &rng));
    try idle.startTrip(e, &ex, 3, 1, false, true, 24, &runes, monday, &rng); // Comfort Club's fourth slot
    try idle.startTrip(e, &ex, 0, 8, false, false, 24, &runes, monday, &rng);
    try testing.expectError(error.SlotBusy, idle.startTrip(e, &ex, 0, 1, false, false, 24, &runes, monday, &rng));
    const p = try ex.preview(e, 0);
    try testing.expectEqual(@as(u64, (15_000 + 400 * 24) * 8 / 6), p.amounts_e4[2]);
    try testing.expectEqual(@as(u64, (3_600 + 45 * 24) * 8 / 6), p.amounts_e4[3]);
    try testing.expectError(error.NotReady, idle.claimTrip(e, &ex, &carry, 0, &a, client, monday + 8 * h - 1, &r));
    const paid = try idle.claimTrip(e, &ex, &carry, 0, &a, client, monday + 8 * h, &r);
    try testing.expectEqual(p, paid);
    try testing.expectEqual(@as(i64, 3), a.currency(.materials)); // 3.28
    if (p.rune) |id| try testing.expectEqual(@as(i64, 1), a.balance(.runes, id));
    try testing.expectError(error.DailyHoursUsed, idle.startTrip(e, &ex, 0, 1, false, false, 24, &runes, monday + 8 * h, &rng));

    // The Signal route: Scrolls for Essence, Materials kept, once a week.
    try idle.startTrip(e, &ex, 1, 8, true, false, 24, &runes, monday, &rng);
    try testing.expectError(error.SignalUsed, idle.startTrip(e, &ex, 2, 8, true, false, 24, &runes, monday, &rng));
    const sp = try ex.preview(e, 1);
    try testing.expectEqual(@as(u16, 3), sp.scrolls);
    try testing.expectEqual(@as(u64, 0), sp.amounts_e4[3]);
    try testing.expect(sp.amounts_e4[2] > 0);
    try idle.recallTrip(&ex, 1);
    try testing.expectError(error.SlotIdle, idle.recallTrip(&ex, 1));
    try testing.expectError(error.SignalUsed, idle.startTrip(e, &ex, 1, 8, true, false, 24, &runes, monday + 2 * idle.day_s, &rng));
    try idle.startTrip(e, &ex, 1, 8, true, false, 24, &runes, monday + 7 * idle.day_s, &rng);
}

test "expeditions: 8-hour trips roll a level-I Rune at 25%" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var rng = Rng.init(99);
    const runes = [_]u16{ 1, 2, 3, 4, 5, 6 };
    var hits: u32 = 0;
    for (0..8000) |_| {
        var ex: idle.Expeditions = .{};
        try idle.startTrip(e, &ex, 0, 8, false, false, 10, &runes, monday, &rng);
        if (ex.trips[0].rune) |id| {
            hits += 1;
            try testing.expectEqual(@as(u32, 1), id & 0xff);
            try testing.expect(id >> 8 >= 1 and id >> 8 <= 6);
        }
    }
    try testing.expect(hits > 1900 and hits < 2100);
}
