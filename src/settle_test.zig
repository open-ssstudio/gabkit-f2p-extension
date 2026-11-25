const std = @import("std");
const Rng = @import("gk_rng").Rng;
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const idle = @import("idle.zig");
const settle = @import("settle.zig");
const resolve = @import("standard/resolve.zig");
const types = @import("econ/types.zig");
const gear = @import("econ/gear.zig");
const Account = @import("econ/account.zig").Account;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;
const client: types.Ctx = .{ .authority = .client };
const monday: i64 = 1_795_392_000;
const dsq12 = [_]u8{ 5, 6, 1 };
const rooms8 = [_]u8{ 3, 4, 1 };

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

fn piece(a: *Account, rarity: gear.ItemRarity) gear.GearItem {
    return .{ .uid = a.mintUid(), .def = 1, .slot = 0, .rarity = rarity, .tier = 1, .affix_len = 0, .affixes = undefined, .socket_count = 0, .sockets = @splat(null), .hero = null };
}

test "back-loaded shares: per completed round, complete groups exact" {
    var res = try standardV1();
    defer res.deinit();
    const f = &res.file.economy.farm;
    try testing.expectEqual(@as(u32, 120_000), try settle.sharePpm(f, &dsq12, 3));
    try testing.expectEqual(@as(u32, 600_000), try settle.sharePpm(f, &dsq12, 11));
    try testing.expectEqual(@as(u32, 1_000_000), try settle.sharePpm(f, &dsq12, 12));
    try testing.expectEqual(@as(u32, 1_000_000), try settle.sharePpm(f, &[_]u8{ 4, 5, 1 }, 10));
    try testing.expectEqual(@as(u32, 200_000), try settle.sharePpm(f, &rooms8, 3));
    try testing.expectError(error.InvalidRun, settle.sharePpm(f, &rooms8, 9));
    try testing.expectError(error.InvalidRun, settle.sharePpm(f, &[_]u8{ 8 }, 8));
}

test "repeat clears fill the farm cap; the first clear and other loot stay outside it" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try Account.init(gpa, .{ .stacks = 16, .flags = 4, .gear = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var farm: settle.Farm = .{};
    var carry: idle.Carry = .{};
    // First clear of a boss stage at S 12: 2 × (100 + 120) Gold, plus the 20-minute basket of 108/h.
    const first = try settle.settle(e, &farm, &carry, .{ .attempt = 1, .s = 12, .end = .clear, .first_clear = true, .boss = true, .groups = &dsq12, .rounds_done = 12 }, &a, client, monday, &r);
    try testing.expectEqual([3]u32{ 20_000, 20_000, 20_000 }, first.charged_mmin);
    try testing.expectEqual(@as(i64, 440 + 36), a.currency(.gold));
    try testing.expectEqual(@as(i64, 16), a.currency(.essence)); // 12 + 4.8, boss only, not doubled
    try testing.expectEqual(types.SourceTag.stage_settlement, r.source.tag);
    try testing.expectEqual(@as(u64, 1), r.source.ref);

    for (2..7) |i| _ = try settle.settle(e, &farm, &carry, .{ .attempt = i, .s = 12, .end = .clear, .groups = &dsq12, .rounds_done = 12 }, &a, client, monday, &r);
    try testing.expectEqual(@as(i64, 440 + 6 * 36), a.currency(.gold));
    try testing.expect(!farm.hasRoom(&e.farm, monday));
    const runes = [_]types.Line{.{ .kind = .runes, .id = 0x101, .amount = 2 }};
    const capped = try settle.settle(e, &farm, &carry, .{ .attempt = 7, .s = 12, .end = .clear, .groups = &dsq12, .rounds_done = 12, .loot = &runes }, &a, client, monday, &r);
    try testing.expectEqual([3]u32{ 0, 0, 0 }, capped.charged_mmin);
    try testing.expectEqual(@as(i64, 440 + 6 * 36), a.currency(.gold));
    try testing.expectEqual(@as(i64, 2), a.balance(.runes, 0x101));
    // The next day the cap is fresh.
    _ = try settle.settle(e, &farm, &carry, .{ .attempt = 8, .s = 12, .end = .clear, .groups = &dsq12, .rounds_done = 12 }, &a, client, monday + idle.day_s, &r);
    try testing.expectEqual(@as(i64, 440 + 7 * 36), a.currency(.gold));
}

test "a wipe keeps 70%: the basket share, floored stackables, ⌈n × 0.7⌉ best pieces; the cap charges only what pays" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try Account.init(gpa, .{ .stacks = 16, .flags = 4, .gear = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var farm: settle.Farm = .{};
    var carry: idle.Carry = .{};
    var items = [_]gear.GearItem{ piece(&a, .rare), piece(&a, .common), piece(&a, .epic), piece(&a, .rare) };
    const uids = [_]u32{ items[0].uid, items[1].uid, items[2].uid, items[3].uid };
    const loot = [_]types.Line{.{ .kind = .runes, .id = 0x101, .amount = 5 }};
    const s = try settle.settle(e, &farm, &carry, .{
        .attempt = 1,
        .s = 12,
        .end = .wipe,
        .groups = &dsq12,
        .rounds_done = 11,
        .gate_mmin = .{ 0, 0, 10_000 },
        .loot = &loot,
        .items = &items,
    }, &a, client, monday, &r);
    // 20 min × 60% × 70% = 8.4 min; Materials adds 10 gate minutes × 70%.
    try testing.expectEqual([3]u32{ 8_400, 8_400, 15_400 }, s.charged_mmin);
    try testing.expectEqual(@as(i64, 15), a.currency(.gold)); // 108 × 8.4 / 60 = 15.12
    try testing.expectEqual(@as(i64, 3), a.balance(.runes, 0x101));
    try testing.expectEqual(@as(usize, 3), s.kept);
    try testing.expect(a.holdsGear(uids[2]) and a.holdsGear(uids[0]) and a.holdsGear(uids[3]) and !a.holdsGear(uids[1]));
    try testing.expectEqual(uids[2], items[0].uid); // best first, then collection order
    try testing.expectEqual(uids[0], items[1].uid);

    // A retreat keeps everything collected: 3 of 8 rooms is 20%.
    const ret = try settle.settle(e, &farm, &carry, .{ .attempt = 2, .s = 12, .end = .retreat, .groups = &rooms8, .rounds_done = 3 }, &a, client, monday, &r);
    try testing.expectEqual(@as(u32, 4_000), ret.charged_mmin[0]);

    var one = [_]gear.GearItem{piece(&a, .common)};
    try testing.expectEqual(@as(usize, 1), settle.keepItems(&one, 700));
}

test "gate currency is clipped by the remaining cap" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try Account.init(gpa, .{ .stacks = 16, .flags = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var farm: settle.Farm = .{ .day = idle.day(monday), .used_mmin = .{ 110_000, 110_000, 110_000 } };
    var carry: idle.Carry = .{};
    const s = try settle.settle(e, &farm, &carry, .{ .attempt = 1, .s = 0, .end = .clear, .groups = &dsq12, .rounds_done = 12, .gate_mmin = .{ 0, 0, 30_000 } }, &a, client, monday, &r);
    try testing.expectEqual([3]u32{ 10_000, 10_000, 10_000 }, s.charged_mmin);
    try testing.expectEqual([3]u32{ 120_000, 120_000, 120_000 }, farm.used_mmin);
}

test "settlement is retry-safe and atomic; bad runs are refused" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try Account.init(gpa, .{ .stacks = 16, .flags = 4, .gear = 0, .overflow = 0 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var farm: settle.Farm = .{};
    var carry: idle.Carry = .{};
    const ok: settle.Run = .{ .attempt = 5, .s = 3, .end = .clear, .groups = &dsq12, .rounds_done = 12 };
    _ = try settle.settle(e, &farm, &carry, ok, &a, client, monday, &r);
    const after = farm;
    const gold = a.currency(.gold);
    try testing.expectError(error.AlreadySettled, settle.settle(e, &farm, &carry, ok, &a, client, monday, &r));
    try testing.expectEqual(after, farm);
    try testing.expectEqual(gold, a.currency(.gold));

    var short = ok;
    short.attempt = 6;
    short.rounds_done = 11;
    try testing.expectError(error.InvalidRun, settle.settle(e, &farm, &carry, short, &a, client, monday, &r));
    var fc = short;
    fc.end = .retreat;
    fc.first_clear = true;
    try testing.expectError(error.InvalidRun, settle.settle(e, &farm, &carry, fc, &a, client, monday, &r));
    var fs = fc;
    fs.first_clear = false;
    fs.rounds_done = 12;
    fs.farm_stage = 2;
    try testing.expectError(error.InvalidRun, settle.settle(e, &farm, &carry, fs, &a, client, monday, &r));
    var flag = fs;
    flag.farm_stage = null;
    flag.loot = &.{.{ .kind = .cosmetic, .id = 1, .amount = 1 }};
    try testing.expectError(error.InvalidLine, settle.settle(e, &farm, &carry, flag, &a, client, monday, &r));
    flag.loot = &.{.{ .kind = .runes, .id = 0x101, .amount = std.math.maxInt(i64) }};
    try testing.expectError(error.Overflow, settle.settle(e, &farm, &carry, flag, &a, client, monday, &r));

    // No room for the piece: nothing is paid and the cap and carry are unchanged.
    var items = [_]gear.GearItem{piece(&a, .rare)};
    var full = ok;
    full.attempt = 7;
    full.items = &items;
    const c0 = carry;
    try testing.expectError(error.CapacityExceeded, settle.settle(e, &farm, &carry, full, &a, client, monday, &r));
    try testing.expectEqual(after, farm);
    try testing.expectEqual(c0, carry);
    try testing.expectEqual(gold, a.currency(.gold));
}

test "farm stage: the day's first repeat clear is guaranteed, then 10% while the cap has room" {
    var res = try standardV1();
    defer res.deinit();
    const f = &res.file.economy.farm;
    var rng = Rng.init(8);
    const saved = rng;
    var farm: settle.Farm = .{};
    try testing.expect(settle.farmDrop(f, farm, 3, monday, &rng));
    try testing.expectEqual(saved.save(), rng.save()); // no draw
    farm = .{ .day = idle.day(monday), .stage_mask = 1 << 3 };
    var hits: u32 = 0;
    for (0..10_000) |_| hits += @intFromBool(settle.farmDrop(f, farm, 3, monday, &rng));
    try testing.expect(hits > 900 and hits < 1100);
    try testing.expect(settle.farmDrop(f, farm, 4, monday, &rng)); // another chapter
    try testing.expect(settle.farmDrop(f, farm, 3, monday + idle.day_s, &rng)); // a new day
    farm.used_mmin = @splat(120_000);
    try testing.expect(!settle.farmDrop(f, farm, 3, monday, &rng));
}

test "gear drops at settlement go to the overflow box when the inventory is full" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    var a = try Account.init(gpa, .{ .stacks = 16, .flags = 4, .gear = 1, .overflow = 4 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var farm: settle.Farm = .{};
    var carry: idle.Carry = .{};
    const held = piece(&a, .rare);
    var drops = [_]gear.GearItem{ held, piece(&a, .epic), piece(&a, .common) };
    _ = try settle.settle(e, &farm, &carry, .{ .attempt = 1, .s = 5, .end = .clear, .groups = &rooms8, .rounds_done = 8, .items = drops[0..1] }, &a, client, monday, &r);
    try testing.expect(a.findGear(held.uid) != null); // the inventory is now full
    try testing.expectEqual(Account.GearRoom{ .inventory = 0, .overflow = 4 }, a.gearRoom());
    try testing.expect(a.gearRoom().fits(4) and !a.gearRoom().fits(5));

    const loot = [_]types.Line{.{ .kind = .runes, .id = 0x101, .amount = 4 }};
    const s = try settle.settle(e, &farm, &carry, .{ .attempt = 2, .s = 5, .end = .wipe, .groups = &rooms8, .rounds_done = 5, .loot = &loot, .items = drops[1..] }, &a, client, monday, &r);
    try testing.expectEqual(@as(usize, 2), s.kept); // ⌈2 × 0.7⌉
    try testing.expectEqual(@as(usize, 2), a.overflow_len);
    var overflowed: usize = 0;
    for (r.lines()) |l| if (l.kind == .gear) {
        try testing.expectEqual(types.Outcome.overflowed, l.outcome);
        overflowed += 1;
    };
    try testing.expectEqual(@as(usize, 2), overflowed);
    try testing.expectEqual(@as(u8, 2), r.items_len);
    try testing.expectEqual(@as(i64, 2), a.balance(.runes, 0x101)); // ⌊4 × 0.7⌋
}
