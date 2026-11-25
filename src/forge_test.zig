const std = @import("std");
const Rng = @import("gk_rng").Rng;
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const forge = @import("forge.zig");
const schema = @import("standard/schema.zig");
const resolve = @import("standard/resolve.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const gear = @import("econ/gear.zig");
const Account = @import("econ/account.zig").Account;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;
const GearItem = gear.GearItem;
const ItemRarity = gear.ItemRarity;
const client: types.Ctx = .{ .authority = .client };
const src: types.Source = .{ .tag = .forge };

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

fn mk(uid: u32, rarity: ItemRarity, slot: u8, level: u8) GearItem {
    return .{ .uid = uid, .def = 500 + @as(u32, slot), .slot = slot, .rarity = rarity, .tier = 4, .level = level };
}

/// Grants `items` through the grant path (client uids) and funds the wallet.
fn account(items: []const GearItem, cap: u32, overflow: u32) !Account {
    var a = try Account.init(gpa, .{ .stacks = 16, .flags = 4, .gear = cap, .overflow = overflow });
    errdefer a.deinit(gpa);
    var r: types.Receipt = .{};
    try grant.apply(&a, client, &.{ .currency(.gold, 100_000_000), .currency(.materials, 10_000_000) }, src, &r);
    var lines: [types.max_receipt_items]types.Line = undefined;
    for (items, 0..) |it, i| {
        lines[i] = .{ .kind = .gear, .id = it.uid, .amount = 1 };
        while (a.next_uid <= it.uid) _ = a.mintUid(); // client uids must be minted
    }
    if (items.len > 0) try grant.applyItems(&a, client, lines[0..items.len], items, src, &r);
    return a;
}

test "cost rows: rarity scaling, reroll steps and Imbue, as agreed" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    try testing.expectEqual(forge.Cost{ .gold = 900, .materials = 40 }, forge.upgradeCost(cfg, .rare, 7)); // +7 → +8
    const rare = [_]forge.Cost{ .{ .gold = 300, .materials = 12 }, .{ .gold = 375, .materials = 15 }, .{ .gold = 450, .materials = 18 } };
    const legendary = [_]forge.Cost{ .{ .gold = 660, .materials = 27 }, .{ .gold = 825, .materials = 33 }, .{ .gold = 990, .materials = 40 } };
    for (rare, legendary, 0..) |r, l, p| {
        try testing.expectEqual(r, forge.rerollCost(cfg, .rare, @intCast(p)));
        try testing.expectEqual(l, forge.rerollCost(cfg, .legendary, @intCast(p)));
    }
    try testing.expectEqual(forge.Cost{ .gold = 1200, .materials = 48 }, forge.rerollCost(cfg, .rare, 12));
    try testing.expectEqual(forge.Cost{ .gold = 2640, .materials = 106 }, forge.rerollCost(cfg, .legendary, 40));
    try testing.expectEqual(forge.Cost{ .gold = 1500, .materials = 60 }, forge.imbueCost(cfg, .epic));
    try testing.expectEqual(forge.Cost{ .gold = 2200, .materials = 88 }, forge.imbueCost(cfg, .legendary));
    try testing.expectEqual(forge.Cost{ .gold = 3000, .materials = 120 }, forge.imbueCost(cfg, .mythic));
    // Rare +8: 8 + floor(0.5 × (7+9+12+16+20+25+31+40)).
    var it = mk(1, .rare, 0, 8);
    try testing.expectEqual(@as(u64, 88), forge.salvageValue(cfg, &it));
    it.rerolls = 3; // + floor(0.5 × (12+15+18)) on top of the 160 nominal row Materials
    try testing.expectEqual(@as(u64, 8 + (160 + 45) / 2), forge.salvageValue(cfg, &it));
}

/// Exact expected (Gold, Materials) from +0 to the top with an empty bar, over the shipped rows.
fn expectedCost(cfg: *const schema.Forge, rarity: ItemRarity) [2]f64 {
    const n = cfg.upgrade.len;
    const bars = cfg.bonus_bar + 1;
    // e[level][bar], filled from the top level down; bar states only grow within a level.
    var e: [16][101][2]f64 = undefined;
    std.debug.assert(n <= 15 and bars <= 101);
    for (0..bars) |b| e[n][b] = .{ 0, 0 };
    var l: usize = n;
    while (l > 0) {
        l -= 1;
        const c = forge.upgradeCost(cfg, rarity, @intCast(l));
        const row = cfg.upgrade[l];
        const p = @as(f64, @floatFromInt(row.success_bp)) / 10000.0;
        var b: usize = bars;
        while (b > 0) {
            b -= 1;
            for (0..2) |k| {
                const cost: f64 = @floatFromInt(if (k == 0) c.gold else c.materials);
                if (b >= cfg.bonus_bar) {
                    e[l][b][k] = cost + e[@min(n, l + cfg.bonus_levels)][0][k];
                } else {
                    const fail_b = @min(cfg.bonus_bar, b + row.bonus_points);
                    const fail = if (p < 1) e[l][fail_b][k] else 0;
                    e[l][b][k] = cost + p * e[l + 1][b][k] + (1 - p) * fail;
                }
            }
        }
    }
    return e[0][0];
}

test "expected Upgrade cost +0 to +15 matches the model, rounded up" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    const want = [_][2]u64{ .{ 11902, 520 }, .{ 17852, 778 }, .{ 29754, 1285 }, .{ 44630, 1931 }, .{ 65458, 2833 }, .{ 89260, 3853 } };
    for (want, 0..) |w, r| {
        const e = expectedCost(cfg, @enumFromInt(r));
        try testing.expectEqual(w[0], @as(u64, @intFromFloat(@ceil(e[0]))));
        try testing.expectEqual(w[1], @as(u64, @intFromFloat(@ceil(e[1]))));
    }
}

test "simulated Upgrades through the account match the model mean" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try account(&.{mk(1, .rare, 0, 0)}, 4, 0);
    defer a.deinit(gpa);
    var rng = Rng.init(2024);
    var r: types.Receipt = .{};
    const runs = 3000;
    const gold0 = a.currency(.gold);
    var attempts: [runs]u32 = undefined;
    for (0..runs) |i| {
        a.item(1).?.* = mk(1, .rare, 0, 0);
        var n: u32 = 0;
        while (a.item(1).?.level < cfg.upgrade.len) : (n += 1) {
            const before = a.item(1).?.bonus;
            const u = try forge.upgrade(cfg, &a, client, 1, &rng, src, &r);
            if (!u.success) try testing.expect(u.bonus > before or u.bonus == cfg.bonus_bar); // never breaks or downgrades
        }
        attempts[i] = n;
    }
    const mean = @as(f64, @floatFromInt(gold0 - a.currency(.gold))) / runs;
    try testing.expect(@abs(mean - 29753.24) < 29753.24 * 0.015);
    // The bar bounds the bad tail: no run took more than every row's worst case (fill the bar, then succeed).
    var worst: u32 = 0;
    for (cfg.upgrade) |row| worst += (cfg.bonus_bar + row.bonus_points - 1) / row.bonus_points + 1;
    for (attempts) |n| try testing.expect(n <= worst);
}

test "Bonus bar: full bar grants two levels capped at the top; a failure fills, capped" {
    var res = try standardV1();
    defer res.deinit();
    var cfg = res.file.economy.forge;
    var a = try account(&.{mk(1, .epic, 0, 14)}, 4, 0);
    defer a.deinit(gpa);
    var rng = Rng.init(5);
    var r: types.Receipt = .{};
    a.item(1).?.bonus = 100;
    const saved = rng;
    const u = try forge.upgrade(&cfg, &a, client, 1, &rng, src, &r);
    try testing.expectEqual(forge.UpgradeResult{ .success = true, .levels = 1, .bonus = 0 }, u);
    try testing.expectEqual(saved.save(), rng.save()); // a full bar draws nothing
    try testing.expectEqual(@as(u8, 15), a.item(1).?.level);
    try testing.expectError(error.MaxLevel, forge.upgrade(&cfg, &a, client, 1, &rng, src, &r));

    const rows = try gpa.dupe(schema.UpgradeRow, cfg.upgrade);
    defer gpa.free(rows);
    for (rows) |*row| row.success_bp = 1;
    cfg.upgrade = rows;
    a.item(1).?.* = mk(1, .epic, 0, 3);
    a.item(1).?.bonus = 90;
    const f = try forge.upgrade(&cfg, &a, client, 1, &rng, src, &r);
    try testing.expectEqual(forge.UpgradeResult{ .success = false, .levels = 0, .bonus = 100 }, f);
    try testing.expectEqual(@as(u8, 3), a.item(1).?.level);
    const g = try forge.upgrade(&cfg, &a, client, 1, &rng, src, &r);
    try testing.expectEqual(forge.UpgradeResult{ .success = true, .levels = 2, .bonus = 0 }, g);
    try testing.expectEqual(@as(u8, 5), a.item(1).?.level);
}

test "a refused spend changes nothing and draws nothing" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4, .gear = 2 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    var it = mk(1, .rare, 0, 0);
    it.affixes[0] = .{ .id = 1, .value = 5 };
    it.affix_len = 1;
    try testing.expectEqual(@as(u32, 1), a.mintUid());
    try grant.applyItems(&a, client, &.{.{ .kind = .gear, .id = 1, .amount = 1 }}, &.{it}, src, &r);
    var rng = Rng.init(1);
    const saved = rng;
    const rows = a.ledger.len;
    try testing.expectError(error.Insufficient, forge.upgrade(cfg, &a, client, 1, &rng, src, &r));
    try testing.expectError(error.Insufficient, forge.reroll(cfg, &a, client, 1, 0, &.{.{ .id = 2, .min = 1, .max = 9 }}, &rng, src, &r));
    try testing.expectEqual(saved.save(), rng.save());
    try testing.expectEqual(rows, a.ledger.len);
    try testing.expectEqual(it, a.item(1).?.*);
}

test "reroll: other affixes stay locked, the rerolled one may return, weights steer the draw" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var it = mk(1, .rare, 0, 0);
    it.affixes[0] = .{ .id = 1, .value = 5 };
    it.affixes[1] = .{ .id = 2, .value = 7 };
    it.affix_len = 2;
    var a = try account(&.{it}, 2, 0);
    defer a.deinit(gpa);
    var rng = Rng.init(11);
    var r: types.Receipt = .{};
    const pool = [_]forge.AffixRoll{ .{ .id = 1, .min = 8, .max = 15 }, .{ .id = 2, .min = 1, .max = 3 }, .{ .id = 3, .min = -4, .max = 4, .weight = 3 } };
    try testing.expectEqual(@as(u32, 4), try forge.rerollOdds(a.item(1).?, 0, &pool));
    var seen = [_]u32{ 0, 0, 0, 0 };
    const gold0 = a.currency(.gold);
    for (0..400) |_| {
        const got = try forge.reroll(cfg, &a, client, 1, 0, &pool, &rng, src, &r);
        seen[got.id] += 1;
        const e = pool[got.id - 1];
        try testing.expect(got.value >= e.min and got.value <= e.max);
        try testing.expectEqual(@as(u16, 2), a.item(1).?.affixes[1].id); // locked
    }
    try testing.expectEqual(@as(u32, 0), seen[2]);
    try testing.expect(seen[1] > 60 and seen[3] > seen[1] * 2);
    try testing.expectEqual(@as(u16, 400), a.item(1).?.rerolls);
    var spent: i64 = 0;
    for (0..400) |p| spent += @intCast(forge.rerollCost(cfg, .rare, @intCast(p)).gold);
    try testing.expectEqual(spent, gold0 - a.currency(.gold));

    const g = a.currency(.gold);
    try testing.expectError(error.EmptyPool, forge.reroll(cfg, &a, client, 1, 0, &.{.{ .id = 2, .min = 1, .max = 2 }}, &rng, src, &r));
    try testing.expectError(error.InvalidPool, forge.reroll(cfg, &a, client, 1, 0, &.{.{ .id = 3, .min = 1, .max = 2, .weight = 0 }}, &rng, src, &r));
    try testing.expectError(error.InvalidIndex, forge.reroll(cfg, &a, client, 1, 2, &pool, &rng, src, &r));
    try testing.expectEqual(g, a.currency(.gold));
}

test "Transfer: 80%, refused without gain, same slot; the source stays at +0" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try account(&.{ mk(1, .common, 0, 10), mk(2, .legendary, 0, 3), mk(3, .epic, 1, 0), mk(4, .rare, 0, 9) }, 8, 0);
    defer a.deinit(gpa);
    a.item(1).?.bonus = 40;
    try testing.expectError(error.SlotMismatch, forge.transfer(cfg, &a, 1, 3));
    try testing.expectError(error.SameItem, forge.transfer(cfg, &a, 1, 1));
    try testing.expectError(error.NoGain, forge.transfer(cfg, &a, 1, 4)); // floor(8.0) = 8 < 9
    try testing.expectEqual(@as(u8, 8), try forge.transfer(cfg, &a, 1, 2));
    try testing.expectEqual(@as(u8, 8), a.item(2).?.level);
    try testing.expectEqual(@as(u8, 8), a.item(2).?.transferred);
    const s = a.item(1).?;
    try testing.expect(s.level == 0 and s.bonus == 0 and s.transferred == 0);
}

test "no Upgrade → Transfer → Salvage cycle pays more than salvaging directly" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try account(&.{ mk(1, .common, 0, 0), mk(2, .common, 0, 0) }, 4, 0);
    defer a.deinit(gpa);
    const max: u8 = @intCast(cfg.upgrade.len);
    for (0..6) |rs| for (0..6) |rt| {
        var ls: u8 = 1;
        while (ls <= max) : (ls += 1) {
            var lt: u8 = 0;
            while (lt < max) : (lt += 1) {
                const s0 = mk(1, @enumFromInt(rs), 0, ls);
                const t0 = mk(2, @enumFromInt(rt), 0, lt);
                const direct = forge.salvageValue(cfg, &s0) + forge.salvageValue(cfg, &t0);
                a.item(1).?.* = s0;
                a.item(2).?.* = t0;
                _ = forge.transfer(cfg, &a, 1, 2) catch |e| {
                    try testing.expectEqual(error.NoGain, e);
                    continue;
                };
                const after = forge.salvageValue(cfg, a.item(1).?) + forge.salvageValue(cfg, a.item(2).?);
                try testing.expect(after <= direct);
            }
        }
    };
}

test "a +3 target receiving +8 refunds no rows; later upgrades refund only above transferred" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try account(&.{ mk(1, .common, 0, 10), mk(2, .legendary, 0, 3) }, 4, 0);
    defer a.deinit(gpa);
    _ = try forge.transfer(cfg, &a, 1, 2);
    try testing.expectEqual(@as(u64, 32), forge.salvageValue(cfg, a.item(2).?));
    a.item(2).?.level = 9; // one paid upgrade, +8 → +9: row Materials 46 × 2.2, rounded up
    try testing.expectEqual(@as(u64, 32 + forge.scaled(46, 2200) / 2), forge.salvageValue(cfg, a.item(2).?));
}

test "Salvage: Materials and the item leave together; equipped, socketed and locked items are refused" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try account(&.{ mk(1, .rare, 0, 8), mk(2, .epic, 1, 0), mk(3, .epic, 2, 0), mk(4, .epic, 3, 0) }, 8, 0);
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const m0 = a.currency(.materials);
    try testing.expectEqual(@as(u64, 88), try forge.salvage(cfg, &a, client, 1, src, &r));
    try testing.expectEqual(m0 + 88, a.currency(.materials));
    try testing.expect(!a.holdsGear(1));
    try testing.expectEqual(types.Outcome.applied, r.lines()[1].outcome);
    try testing.expectEqual(@as(i64, -1), r.lines()[1].amount);
    _ = try forge.equip(&a, 2, 7);
    try testing.expectError(error.Equipped, forge.salvage(cfg, &a, client, 2, src, &r));
    a.item(3).?.socket_count = 1;
    a.item(3).?.sockets[0] = 40;
    try testing.expectError(error.Socketed, forge.salvage(cfg, &a, client, 3, src, &r));
    a.item(4).?.locked = true;
    try testing.expectError(error.Locked, forge.salvage(cfg, &a, client, 4, src, &r));
    try testing.expectError(error.NotFound, forge.salvage(cfg, &a, client, 1, src, &r));
}

test "Imbue, fusion, sockets and equip" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var it = mk(2, .legendary, 1, 0);
    it.socket_count = 2;
    var a = try account(&.{ mk(1, .rare, 1, 0), it, mk(3, .epic, 1, 0) }, 4, 0);
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const sets = [_]u16{ 4, 9 };
    try testing.expectError(error.RarityTooLow, forge.imbue(cfg, &a, client, 1, 4, &sets, src, &r));
    try testing.expectError(error.NotEligible, forge.imbue(cfg, &a, client, 2, 5, &sets, src, &r));
    const g0 = a.currency(.gold);
    try forge.imbue(cfg, &a, client, 2, 4, &sets, src, &r);
    try testing.expectError(error.NoChange, forge.imbue(cfg, &a, client, 2, 4, &sets, src, &r));
    try forge.imbue(cfg, &a, client, 2, 9, &sets, src, &r);
    try testing.expectEqual(@as(?u16, 9), a.item(2).?.set);
    try testing.expectEqual(g0 - 2 * 2200, a.currency(.gold));

    const r1 = (forge.RuneId{ .type = 3, .level = 1 }).pack();
    const r2 = (forge.RuneId{ .type = 3, .level = 2 }).pack();
    try testing.expectEqual(@as(u32, 0x0302), r2);
    try grant.apply(&a, client, &.{.{ .kind = .runes, .id = r1, .amount = 4 }}, src, &r);
    const g1 = a.currency(.gold);
    try testing.expectEqual(r2, try forge.fuse(cfg, &a, client, r1, src, &r));
    try testing.expectEqual(@as(i64, 1), a.balance(.runes, r1));
    try testing.expectEqual(@as(i64, 1), a.balance(.runes, r2));
    try testing.expectEqual(g1 - 500, a.currency(.gold));
    try testing.expectError(error.Insufficient, forge.fuse(cfg, &a, client, r1, src, &r));
    try testing.expectError(error.MaxLevel, forge.fuse(cfg, &a, client, 0x0305, src, &r));
    for ([_]u32{ 0x0300, 0x0306, 0x0100_0001 }) |bad| try testing.expectError(error.InvalidLevel, forge.fuse(cfg, &a, client, bad, src, &r));
    // The last price is level IV → V.
    try grant.apply(&a, client, &.{.{ .kind = .runes, .id = 0x0304, .amount = 3 }}, src, &r);
    const g2 = a.currency(.gold);
    try testing.expectEqual(@as(u32, 0x0305), try forge.fuse(cfg, &a, client, 0x0304, src, &r));
    try testing.expectEqual(g2 - 13500, a.currency(.gold));

    try forge.socket(cfg, &a, client, 2, 1, r2, src, &r);
    try testing.expectEqual(@as(i64, 0), a.balance(.runes, r2));
    try testing.expectError(error.SocketFull, forge.socket(cfg, &a, client, 2, 1, r1, src, &r));
    try testing.expectError(error.InvalidIndex, forge.socket(cfg, &a, client, 2, 2, r1, src, &r));
    try testing.expectError(error.InvalidLevel, forge.socket(cfg, &a, client, 2, 0, 0x0300, src, &r));
    try forge.unsocket(&a, client, 2, 1, src, &r);
    try testing.expectEqual(@as(i64, 1), a.balance(.runes, r2));
    try testing.expectError(error.SocketEmpty, forge.unsocket(&a, client, 2, 1, src, &r));

    try testing.expectEqual(@as(?u32, null), try forge.equip(&a, 1, 7));
    try testing.expectEqual(@as(?u32, 1), try forge.equip(&a, 3, 7)); // same slot, same hero: 1 comes off
    try testing.expectEqual(@as(?u32, null), a.item(1).?.hero);
    try testing.expectEqual(@as(?u32, 7), a.item(3).?.hero);
}

test "gear grants: a full inventory overflows, a full box refuses, claims move items back" {
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4, .gear = 1, .overflow = 1 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const items = [_]GearItem{ mk(a.mintUid(), .rare, 0, 0), mk(a.mintUid(), .epic, 1, 0) };
    const lines = [_]types.Line{ .{ .kind = .gear, .id = items[0].uid, .amount = 1 }, .{ .kind = .gear, .id = items[1].uid, .amount = 1 } };
    var outcomes: [2]types.Outcome = undefined;
    try grant.previewItems(&a, client, &lines, &items, &outcomes);
    try testing.expectEqual([2]types.Outcome{ .applied, .overflowed }, outcomes);
    try grant.applyItems(&a, client, &lines, &items, src, &r);
    try testing.expectEqual(@as(u8, 2), r.items_len);
    try testing.expectEqual(types.Outcome.overflowed, r.lines()[1].outcome);
    try testing.expect(a.findOverflow(items[1].uid) != null);

    const third = mk(a.mintUid(), .rare, 2, 0);
    try testing.expectError(error.CapacityExceeded, grant.applyItems(&a, client, &.{.{ .kind = .gear, .id = third.uid, .amount = 1 }}, &.{third}, src, &r));
    try testing.expectError(error.CapacityExceeded, forge.claimOverflow(&a, items[1].uid));
    try grant.apply(&a, client, &.{.{ .kind = .gear, .id = items[0].uid, .amount = -1 }}, src, &r);
    try forge.claimOverflow(&a, items[1].uid);
    try testing.expect(a.item(items[1].uid) != null and a.overflow_len == 0);
}

test "gear grants: bodies, uid ranges and server receipts" {
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4, .gear = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const it = mk(a.mintUid(), .rare, 0, 0);
    const line: types.Line = .{ .kind = .gear, .id = it.uid, .amount = 1 };
    try testing.expectError(error.InvalidItem, grant.applyItems(&a, client, &.{line}, &.{}, src, &r)); // no body
    try testing.expectError(error.InvalidItem, grant.applyItems(&a, client, &.{}, &.{it}, src, &r)); // no line
    const srv = mk(gear.server_uid_bit | 5, .mythic, 0, 0);
    try testing.expectError(error.InvalidItem, grant.applyItems(&a, client, &.{.{ .kind = .gear, .id = srv.uid, .amount = 1 }}, &.{srv}, src, &r));
    try grant.applyItems(&a, client, &.{line}, &.{it}, src, &r);
    try testing.expectError(error.InvalidItem, grant.applyItems(&a, client, &.{line}, &.{it}, src, &r)); // already held

    var rec: types.Receipt = .{ .source = .{ .tag = .offer }, .server_seq = 1 };
    rec.buf[0] = .{ .kind = .gear, .id = srv.uid, .amount = 1 };
    rec.len = 1;
    rec.item_buf[0] = srv;
    rec.items_len = 1;
    try testing.expectEqual(grant.ServerApply.applied, try grant.applyServer(&a, &rec, &rec)); // out aliases
    try testing.expectEqual(gear.ItemRarity.mythic, a.item(srv.uid).?.rarity);
    try testing.expectEqual(@as(u8, 1), rec.items_len);

    var bad: types.Receipt = .{ .server_seq = 2 };
    const cl = mk(a.mintUid(), .rare, 0, 0);
    bad.buf[0] = .{ .kind = .gear, .id = cl.uid, .amount = 1 };
    bad.len = 1;
    bad.item_buf[0] = cl;
    bad.items_len = 1;
    try testing.expectError(error.InvalidItem, grant.applyServer(&a, &bad, &r)); // client range in a server receipt
    try testing.expectEqual(@as(u64, 1), a.server_seq);
}

test "auto-salvage swaps matching unlocked drops for Materials before the grant" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var items = [_]GearItem{ mk(1, .common, 0, 0), mk(2, .epic, 1, 0), mk(3, .common, 2, 0) };
    items[2].locked = true;
    var lines = [_]types.Line{ .currency(.gold, 50), .{ .kind = .gear, .id = 1, .amount = 1 }, .{ .kind = .gear, .id = 2, .amount = 1 }, .{ .kind = .gear, .id = 3, .amount = 1 } };
    const n = forge.autoSalvage(cfg, 1 << @intFromEnum(ItemRarity.common), &lines, &items);
    try testing.expectEqual(@as(usize, 4), n.lines);
    try testing.expectEqual(@as(usize, 2), n.items);
    try testing.expectEqual(types.Line.currency(.materials, 2), lines[1]);
    try testing.expectEqual(@as(u32, 2), items[0].uid);
    try testing.expectEqual(@as(u32, 3), items[1].uid);
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4, .gear = 4 });
    defer a.deinit(gpa);
    for (0..3) |_| _ = a.mintUid();
    var r: types.Receipt = .{};
    try grant.applyItems(&a, client, lines[0..n.lines], items[0..n.items], src, &r);
    try testing.expectEqual(@as(i64, 2), a.currency(.materials));
    try testing.expect(!a.holdsGear(1) and a.holdsGear(2) and a.holdsGear(3));
}

test "gear grants: malformed bodies and unminted client uids are refused" {
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4, .gear = 8 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const uid = a.mintUid();
    const good = mk(uid, .rare, 0, 3);
    var bad: [5]GearItem = .{ good, good, good, good, good };
    bad[0].affix_len = gear.max_affixes + 1;
    bad[1].socket_count = gear.max_sockets + 1;
    bad[2].sockets[0] = 40; // beyond socket_count 0
    bad[3].transferred = 4;
    bad[4].hero = 7;
    const line: types.Line = .{ .kind = .gear, .id = uid, .amount = 1 };
    for (&bad) |*b| try testing.expectError(error.InvalidItem, grant.applyItems(&a, client, &.{line}, b[0..1], src, &r));
    const unminted = mk(a.next_uid, .rare, 0, 0);
    try testing.expectError(error.InvalidItem, grant.applyItems(&a, client, &.{.{ .kind = .gear, .id = unminted.uid, .amount = 1 }}, &.{unminted}, src, &r));
    try grant.applyItems(&a, client, &.{line}, &.{good}, src, &r);
    try testing.expectEqual(@as(u64, 0), a.server_seq);
}

test "gear grants: items may alias the receipt they are written to" {
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4, .gear = 4 });
    defer a.deinit(gpa);
    const b1 = mk(a.mintUid(), .rare, 0, 0);
    const b2 = mk(a.mintUid(), .epic, 1, 0);
    var r: types.Receipt = .{};
    r.item_buf[0] = b1;
    r.item_buf[1] = b2;
    r.items_len = 2;
    try grant.applyItems(&a, client, &.{ .{ .kind = .gear, .id = b2.uid, .amount = 1 }, .{ .kind = .gear, .id = b1.uid, .amount = 1 } }, r.items(), src, &r);
    try testing.expectEqual(b1, a.item(b1.uid).?.*);
    try testing.expectEqual(b2, a.item(b2.uid).?.*);
    try testing.expectEqual(b2, r.items()[0]);
}

test "a client revoke of socketed gear is refused; a server revoke returns the Runes first" {
    var a = try account(&.{mk(1, .epic, 0, 0)}, 2, 0);
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    a.item(1).?.socket_count = 3;
    a.item(1).?.sockets = .{ 0x0101, null, 0x0101 };
    const revoke: types.Line = .{ .kind = .gear, .id = 1, .amount = -1 };
    try testing.expectError(error.InvalidItem, grant.apply(&a, client, &.{revoke}, src, &r));
    const server: types.Ctx = .{ .authority = .server };
    var outcomes: [1]types.Outcome = undefined;
    try grant.preview(&a, server, &.{revoke}, &outcomes);
    try testing.expectEqual([1]types.Outcome{.applied}, outcomes);
    try testing.expectError(error.InvalidItem, grant.apply(&a, server, &.{ revoke, revoke }, src, &r)); // one line per item
    try grant.apply(&a, server, &.{revoke}, src, &r);
    try testing.expect(!a.holdsGear(1));
    try testing.expectEqual(@as(i64, 2), a.balance(.runes, 0x0101));
    try testing.expectEqual(@as(usize, 3), r.lines().len); // two Rune returns, then the revoke
    try testing.expectEqual(types.Kind.runes, r.lines()[0].kind);
    try testing.expectEqual(types.Kind.gear, r.lines()[2].kind);
}

test "an item above the shipped rows salvages and transfers within them" {
    var res = try standardV1();
    defer res.deinit();
    const cfg = &res.file.economy.forge;
    var a = try account(&.{ mk(1, .rare, 0, 40), mk(2, .rare, 0, 0) }, 2, 0);
    defer a.deinit(gpa);
    try testing.expectEqual(forge.salvageValue(cfg, &mk(1, .rare, 0, 15)), forge.salvageValue(cfg, a.item(1).?));
    try testing.expectEqual(@as(u8, 15), try forge.transfer(cfg, &a, 1, 2));
}
