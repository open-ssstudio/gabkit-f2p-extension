const std = @import("std");
const Rng = @import("gk_rng").Rng;
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const banner = @import("banner.zig");
const schema = @import("standard/schema.zig");
const resolve = @import("standard/resolve.zig");
const econ_types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;

/// Standard v1 with no overrides, so the tests run on the shipped values.
fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = v1, .overrides_json = "{\"game\":\"t\",\"standard\":1,\"overrides\":{}}" }, &d);
}

/// Expected pulls to a top result with hard pity: sum over k < pity of (1-p)^k.
fn expectedPulls(top_bp: u16, pity: u16) f64 {
    const q = 1.0 - @as(f64, @floatFromInt(top_bp)) / 10000.0;
    var sum: f64 = 0;
    var qk: f64 = 1;
    for (0..pity) |_| {
        sum += qk;
        qk *= q;
    }
    return sum;
}

fn expectApprox(want: f64, got: f64, tol: f64) !void {
    if (@abs(want - got) > tol) {
        std.debug.print("want {d:.3}, got {d:.3}\n", .{ want, got });
        return error.TestExpectedApproxEq;
    }
}

const hero_pools: banner.RecruitPools = .{ .rare = &.{ 1, 2, 3 }, .epic = &.{ 10, 11 }, .legendary = &.{ 20, 21, 22 } };
const gear_pool: banner.GearPool = .{ .legendary = &.{ 100, 101 }, .mythic = &.{ 200, 201, 202 } };

test "model check values: expected pulls with pity and the 50:50" {
    var r = try standardV1();
    defer r.deinit();
    const b = r.file.economy.banner;
    // The featured item takes (2 - f) top results on average with a carried guarantee; f = 0.5 gives 1.5.
    const legendary = expectedPulls(b.recruit.odds_bp.legendary, b.recruit.pity);
    try expectApprox(27.72, legendary, 0.01);
    try expectApprox(41.6, legendary * 1.5, 0.05);
    try expectApprox(187.0, legendary * 1.5 * 4.5, 0.5); // Scrolls, at the ten-recruit rate
    const t4 = b.gear.tiers[0].odds_bp.mythic;
    const t5 = b.gear.tiers[1].odds_bp.mythic;
    try expectApprox(12.83, expectedPulls(t4, b.gear.pity), 0.005);
    try expectApprox(19.25, expectedPulls(t4, b.gear.pity) * 1.5, 0.005);
    try expectApprox(6.41, expectedPulls(t5, b.gear.pity), 0.005);
    try expectApprox(9.61, expectedPulls(t5, b.gear.pity) * 1.5, 0.005);
}

test "simulated gear pulls match the model and never exceed the worst case" {
    var r = try standardV1();
    defer r.deinit();
    const cfg = &r.file.economy.banner.gear;
    for ([_]u8{ 4, 5 }, [_]f64{ 19.25, 9.61 }) |tier, want| {
        var pity: banner.Pity = .{};
        var rng = Rng.init(@as(u64, 0x5eed) ^ tier);
        var pulls: u64 = 0;
        var since_featured: u32 = 0;
        var worst: u32 = 0;
        var got: u64 = 0;
        while (got < 20000) {
            const res = try banner.gear(cfg, tier, gear_pool, 202, pity, rng);
            pity = res.pity;
            rng = res.rng;
            pulls += 1;
            since_featured += 1;
            try testing.expect(pity.since < cfg.pity);
            if (res.pull.featured) {
                try testing.expectEqual(@as(u32, 202), res.pull.item);
                worst = @max(worst, since_featured);
                since_featured = 0;
                got += 1;
            } else if (res.pull.rarity == .mythic) {
                try testing.expect(res.pull.item != 202); // a lost roll never pays the featured item
            }
        }
        try expectApprox(want, @as(f64, @floatFromInt(pulls)) / 20000.0, want * 0.02);
        try testing.expect(worst <= 2 * cfg.pity);
    }
}

test "simulated recruits match 41.6 per featured hero, at most 80" {
    var r = try standardV1();
    defer r.deinit();
    const cfg = &r.file.economy.banner.recruit;
    var pity: banner.Pity = .{};
    var rng = Rng.init(42);
    var out: [1]banner.RecruitPull = undefined;
    var pulls: u64 = 0;
    var since: u32 = 0;
    var worst: u32 = 0;
    var got: u64 = 0;
    while (got < 10000) {
        const res = try banner.recruit(cfg, hero_pools, 22, pity, rng, 1, &out);
        pity = res.pity;
        rng = res.rng;
        pulls += 1;
        since += 1;
        if (res.pulls[0].featured) {
            worst = @max(worst, since);
            since = 0;
            got += 1;
        } else if (res.pulls[0].rarity == .legendary) {
            try testing.expect(res.pulls[0].hero != 22); // a lost roll never pays the featured hero
        }
    }
    try expectApprox(41.6, @as(f64, @floatFromInt(pulls)) / 10000.0, 41.6 * 0.02);
    try testing.expect(worst <= 80);
}

test "pity forces the top result and a lost 50:50 sets the guarantee" {
    var r = try standardV1();
    defer r.deinit();
    var cfg = r.file.economy.banner.gear;
    cfg.featured_bp = 0; // every roll loses
    const res = try banner.gear(&cfg, 4, gear_pool, 202, .{ .since = cfg.pity - 1 }, Rng.init(1));
    try testing.expectEqual(schema.GearRarity.mythic, res.pull.rarity);
    try testing.expect(!res.pull.featured and res.pull.item != 202);
    try testing.expectEqual(banner.Pity{ .since = 0, .guaranteed = true }, res.pity);
    // The guarantee pays the featured item even when the roll would lose.
    const next = try banner.gear(&cfg, 4, gear_pool, 202, .{ .since = cfg.pity - 1, .guaranteed = true }, res.rng);
    try testing.expect(next.pull.featured and next.pull.item == 202);
    try testing.expectEqual(banner.Pity{}, next.pity);
}

test "guarantee set, Mythic in another slot: since resets, the guarantee stays" {
    var r = try standardV1();
    defer r.deinit();
    const cfg = &r.file.economy.banner.gear;
    const live = [_]banner.FeaturedGear{.{ .slot = 0, .item = 202 }};
    // Slot 3 features nothing.
    const other = try banner.gear(cfg, 5, gear_pool, banner.featuredFor(&live, 3), .{ .since = cfg.pity - 1, .guaranteed = true }, Rng.init(7));
    try testing.expectEqual(schema.GearRarity.mythic, other.pull.rarity);
    try testing.expect(!other.pull.featured);
    try testing.expectEqual(banner.Pity{ .since = 0, .guaranteed = true }, other.pity);
    // The next Mythic in the featured slot pays the featured piece.
    const feat = try banner.gear(cfg, 5, gear_pool, banner.featuredFor(&live, 0), .{ .since = cfg.pity - 1, .guaranteed = true }, other.rng);
    try testing.expect(feat.pull.featured and feat.pull.item == 202);
    try testing.expect(!feat.pity.guaranteed);
}

test "free Mythic: uses the guarantee, leaves since, checks the slot" {
    var r = try standardV1();
    defer r.deinit();
    var cfg = r.file.economy.banner.gear;
    const live = [_]banner.FeaturedGear{.{ .slot = 0, .item = 202 }};
    const g = try banner.freeFeatured(&cfg, &live, 0, gear_pool.mythic, .{ .since = 13, .guaranteed = true }, Rng.init(3));
    try testing.expect(g.pull.featured and g.pull.item == 202);
    try testing.expectEqual(banner.Pity{ .since = 13, .guaranteed = false }, g.pity);
    cfg.featured_bp = 0;
    const lost = try banner.freeFeatured(&cfg, &live, 0, gear_pool.mythic, .{ .since = 13 }, Rng.init(3));
    try testing.expect(!lost.pull.featured and lost.pull.item != 202);
    try testing.expectEqual(banner.Pity{ .since = 13, .guaranteed = true }, lost.pity);
    try testing.expectError(error.SlotNotFeatured, banner.freeFeatured(&cfg, &live, 1, gear_pool.mythic, .{}, Rng.init(3)));
}

test "ten-recruit floor: an all-Rare ten turns its tenth into an Epic, after pity and the 50:50" {
    var r = try standardV1();
    defer r.deinit();
    var cfg = r.file.economy.banner.recruit;
    cfg.odds_bp = .{ .rare = 10000, .epic = 0, .legendary = 0 };
    var out: [10]banner.RecruitPull = undefined;
    const res = try banner.recruit(&cfg, hero_pools, 22, .{}, Rng.init(9), 10, &out);
    for (res.pulls[0..9]) |p| try testing.expectEqual(schema.RecruitRarity.rare, p.rarity);
    try testing.expectEqual(schema.RecruitRarity.epic, res.pulls[9].rarity);
    try testing.expectEqual(@as(u16, 10), res.pity.since); // the floor doesn't touch pity
    // Pity lands on the third pull: the batch holds a Legendary, so the floor stays out.
    const p2 = try banner.recruit(&cfg, hero_pools, 22, .{ .since = cfg.pity - 3 }, Rng.init(9), 10, &out);
    try testing.expectEqual(schema.RecruitRarity.legendary, p2.pulls[2].rarity);
    try testing.expectEqual(schema.RecruitRarity.rare, p2.pulls[9].rarity);
    try testing.expectEqual(@as(u16, 7), p2.pity.since);
}

test "a ten with two copies of an unowned hero: the second becomes Shards in one exchange" {
    var r = try standardV1();
    defer r.deinit();
    var cfg = r.file.economy.banner.recruit;
    cfg.odds_bp = .{ .rare = 10000, .epic = 0, .legendary = 0 };
    const pools: banner.RecruitPools = .{ .rare = &.{5}, .epic = &.{6}, .legendary = &.{ 20, 21 } };
    var out: [10]banner.RecruitPull = undefined;
    const roll = try banner.recruit(&cfg, pools, null, .{}, Rng.init(1), 10, &out);

    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8 });
    defer a.deinit(gpa);
    var rc: econ_types.Receipt = .{};
    const src: econ_types.Source = .{ .tag = .banner };
    try grant.apply(&a, .{ .authority = .client }, &.{.currency(.scrolls, cfg.cost_scrolls.ten)}, src, &rc);

    var gain: [10]econ_types.Line = undefined;
    for (roll.pulls, &gain) |p, *l| l.* = .{ .kind = .hero, .id = p.hero, .amount = 1 };
    var outcomes: [10]econ_types.Outcome = undefined;
    try grant.preview(&a, .{ .authority = .client }, &gain, &outcomes);
    try testing.expectEqual(econ_types.Outcome.applied, outcomes[0]);
    try testing.expectEqual(econ_types.Outcome.already_owned, outcomes[1]);
    for (roll.pulls, &gain, outcomes) |p, *l, o| {
        if (o == .already_owned) l.* = .{ .kind = .shards, .id = p.hero, .amount = banner.duplicateShards(&cfg, p.rarity) };
    }
    try grant.exchange(&a, .{ .authority = .client }, &.{.currency(.scrolls, cfg.cost_scrolls.ten)}, &gain, src, &rc);
    try testing.expect(a.owns(.hero, 5) and a.owns(.hero, 6));
    try testing.expectEqual(@as(i64, 8 * 10), a.balance(.shards, 5));
    try testing.expectEqual(@as(i64, 0), a.currency(.scrolls));
}

test "pure calls: same inputs, same results; bad inputs are errors" {
    var r = try standardV1();
    defer r.deinit();
    const cfg = &r.file.economy.banner;
    var o1: [10]banner.RecruitPull = undefined;
    var o2: [10]banner.RecruitPull = undefined;
    const a = try banner.recruit(&cfg.recruit, hero_pools, 21, .{ .since = 5 }, Rng.init(77), 10, &o1);
    const b = try banner.recruit(&cfg.recruit, hero_pools, 21, .{ .since = 5 }, Rng.init(77), 10, &o2);
    try testing.expectEqualSlices(banner.RecruitPull, a.pulls, b.pulls);
    try testing.expectEqual(a.pity, b.pity);

    try testing.expectError(error.InvalidCount, banner.recruit(&cfg.recruit, hero_pools, null, .{}, Rng.init(1), 5, &o1));
    try testing.expectError(error.OutputTooSmall, banner.recruit(&cfg.recruit, hero_pools, null, .{}, Rng.init(1), 10, o1[0..3]));
    try testing.expectError(error.FeaturedNotInPool, banner.recruit(&cfg.recruit, hero_pools, 99, .{}, Rng.init(1), 1, &o1));
    try testing.expectError(error.UnknownTier, banner.gear(&cfg.gear, 3, gear_pool, null, .{}, Rng.init(1)));
    try testing.expectError(error.EmptyPool, banner.checkFeatured(&.{202}, 202));
    try testing.expectError(error.FeaturedNotInPool, banner.checkFeatured(&.{ 202, 202, 1 }, 202));
}
