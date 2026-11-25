const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const content = @import("content.zig");
const forge = @import("forge.zig");
const gear = @import("econ/gear.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;
const resolve = @import("standard/resolve.zig");
const files = @import("standard_files");
const streamRng = @import("rng_streams.zig").streamRng;

const testing = std.testing;
const gpa = testing.allocator;

fn standardV1() !resolve.Result {
    var d: ErrorDetail = .{};
    return resolve.resolve(gpa, .{ .standard_json = files.v1, .overrides_json = "{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}" }, &d);
}

test "dsq's draft content passes; pools scale by rarity and tier" {
    var res = try standardV1();
    defer res.deinit();
    const parsed = try std.json.parseFromSlice(content.Content, gpa, files.dsq_content, .{});
    defer parsed.deinit();
    const c = &parsed.value;
    var why: []const u8 = "";
    try content.validate(c, &res.file.economy, &why);
    try testing.expectEqual(content.Status.draft, c.status);

    var buf: [content.max_pool_rows]forge.AffixRoll = undefined;
    // Common Tier I weapon Might: 200–350 × 0.6 = 120–210.
    const common = content.scaledPool(c, 0, .common, 1, &buf).?;
    try testing.expectEqual(@as(usize, 8), common.len);
    try testing.expectEqual(forge.AffixRoll{ .id = 1, .min = 120, .max = 210, .weight = 30 }, common[0]);
    // Mythic Tier V: 350 × 1.6 × 1.2 = 672, floored to 670 (gear-content.md's top of any range).
    const top = content.scaledPool(c, 0, .mythic, 5, &buf).?;
    try testing.expectEqual(@as(i32, 670), top[0].max);
    try testing.expectEqual(@as(?[]const forge.AffixRoll, null), content.scaledPool(c, 0, .rare, 6, &buf));

    var sets: [content.max_sets]u16 = undefined;
    try testing.expectEqual(@as(usize, 6), content.eligibleSets(c, 3, &sets).len);
}

test "a unique power sits outside the affixes, so a reroll never reaches it" {
    var a = try Account.init(gpa, .{ .stacks = 8, .flags = 8, .gear = 4 });
    defer a.deinit(gpa);
    var res = try standardV1();
    defer res.deinit();
    const uid = a.mintUid();
    var it: gear.GearItem = .{ .uid = uid, .def = 9, .slot = 5, .rarity = .legendary, .tier = 1, .power = 77, .affix_len = 4 };
    it.affixes[0..4].* = .{ .{ .id = 1, .value = 300 }, .{ .id = 2, .value = 300 }, .{ .id = 4, .value = 300 }, .{ .id = 5, .value = 300 } };
    var r: types.Receipt = .{};
    try grant.applyItems(&a, .{ .authority = .server }, &.{ .{ .kind = .gear, .id = uid, .amount = 1 }, types.Line.currency(.gold, 100_000), types.Line.currency(.materials, 10_000) }, &.{it}, .{ .tag = .server }, &r);
    const pool = [_]forge.AffixRoll{ .{ .id = 1, .min = 1, .max = 2 }, .{ .id = 2, .min = 1, .max = 2 }, .{ .id = 4, .min = 1, .max = 2 }, .{ .id = 5, .min = 1, .max = 2 }, .{ .id = 6, .min = 1, .max = 2 } };
    var rng = streamRng(7, .forge);
    for (0..4) |i| _ = try forge.reroll(&res.file.economy.forge, &a, .{ .authority = .client }, uid, @intCast(i), &pool, &rng, .{ .tag = .forge }, &r);
    try testing.expectEqual(@as(?u16, 77), a.item(uid).?.power);
    try testing.expectEqual(@as(u8, 4), a.item(uid).?.affix_len);
}

test "content checks refuse what the Forge and the id space cannot hold" {
    var res = try standardV1();
    defer res.deinit();
    const e = &res.file.economy;
    const parsed = try std.json.parseFromSlice(content.Content, gpa, files.dsq_content, .{});
    defer parsed.deinit();
    const ok = parsed.value;
    var why: []const u8 = "";

    const Case = struct { c: content.Content, msg: []const u8 };
    var collide = ok;
    collide.sets = &.{.{ .id = 3, .name = "Clash", .slots = &.{0} }};
    var thin = ok;
    thin.pools = &.{ .{ .slot = 0, .rolls = ok.pools[0].rolls[0..5] }, ok.pools[1], ok.pools[2], ok.pools[3], ok.pools[4], ok.pools[5] };
    var missing = ok;
    missing.pools = ok.pools[0..5];
    var high = ok;
    high.starter_gear = &.{.{ .def = 1, .affixes = &.{.{ .id = 1, .value = 220 }} }};
    var foreign = ok;
    foreign.starter_gear = &.{.{ .def = 1, .affixes = &.{.{ .id = 2, .value = 150 }} }};
    var two = ok;
    two.starter_gear = &.{.{ .def = 1, .affixes = &.{ .{ .id = 1, .value = 150 }, .{ .id = 10, .value = 200 } } }};
    var sets_early = ok;
    sets_early.rarity.rare.set = true;
    var no_power = ok;
    no_power.gear = &.{.{ .id = 9, .name = "Ledgerlight", .slot = 5, .rarity = .legendary }};
    var common_power = ok;
    common_power.powers = &.{.{ .id = 200, .name = "Ledgerlight", .slots = &.{5} }};
    common_power.gear = &.{.{ .id = 9, .name = "Ledgerlight", .slot = 5, .rarity = .common, .power = 200 }};
    var recruit = ok;
    recruit.heroes = &.{.{ .id = 1, .name = "Nilo Penn", .rarity = .rare, .access = .recruit, .recruit = false }};
    var dup_hero = ok;
    dup_hero.heroes = &.{ ok.heroes[0], ok.heroes[0] };
    var huge = ok;
    huge.pools = &.{ .{ .slot = 0, .rolls = &.{ .{ .id = 1, .min = 1000, .max = std.math.maxInt(i32) }, .{ .id = 2, .min = 1000, .max = 2000 }, .{ .id = 3, .min = 1000, .max = 2000 }, .{ .id = 4, .min = 1000, .max = 2000 }, .{ .id = 5, .min = 1000, .max = 2000 }, .{ .id = 6, .min = 1000, .max = 2000 } } }, ok.pools[1], ok.pools[2], ok.pools[3], ok.pools[4], ok.pools[5] };
    huge.starter_gear = &.{};
    var round0 = ok;
    round0.round_to = 0;
    var unknown_power = ok;
    unknown_power.gear = &.{.{ .id = 9, .name = "Ledgerlight", .slot = 5, .rarity = .legendary, .power = 300 }};
    var misfit = ok;
    misfit.powers = &.{.{ .id = 300, .name = "Ledgerlight", .slots = &.{5} }};
    misfit.gear = &.{.{ .id = 9, .name = "Ledgerlight", .slot = 0, .rarity = .legendary, .power = 300 }};
    var power_affix = ok;
    power_affix.powers = &.{.{ .id = 1, .name = "Ledgerlight", .slots = &.{5} }};
    var two_pools = ok;
    two_pools.pools = &.{ ok.pools[0], ok.pools[0], ok.pools[1], ok.pools[2], ok.pools[3], ok.pools[4], ok.pools[5] };
    const many_rows = comptime blk: {
        var rows: [content.max_pool_rows + 1]forge.AffixRoll = undefined;
        for (&rows, 0..) |*r, i| r.* = .{ .id = @intCast(i + 1), .min = 100, .max = 200 };
        break :blk rows;
    };
    var many_affixes: [content.max_pool_rows + 1]content.AffixDef = undefined;
    for (&many_affixes, 0..) |*a, i| a.* = .{ .id = @intCast(i + 1), .name = "x" };
    var wide = ok;
    wide.affixes = &many_affixes;
    wide.sets = &.{};
    wide.pools = &.{ .{ .slot = 0, .rolls = &many_rows }, ok.pools[1], ok.pools[2], ok.pools[3], ok.pools[4], ok.pools[5] };
    var tiny = ok;
    tiny.pools = &.{ .{ .slot = 0, .rolls = &.{ .{ .id = 1, .min = 5, .max = 20 }, .{ .id = 2, .min = 100, .max = 200 }, .{ .id = 3, .min = 100, .max = 200 }, .{ .id = 4, .min = 100, .max = 200 }, .{ .id = 5, .min = 100, .max = 200 }, .{ .id = 6, .min = 100, .max = 200 } } }, ok.pools[1], ok.pools[2], ok.pools[3], ok.pools[4], ok.pools[5] };
    tiny.starter_gear = &.{};
    var few_tiers = ok;
    few_tiers.tier_permille = ok.tier_permille[0..3];
    var signed = ok;
    signed.status = .signed;
    for ([_]Case{
        .{ .c = collide, .msg = "set id is also an affix" },
        .{ .c = thin, .msg = "one row more" },
        .{ .c = missing, .msg = "every gear slot needs a pool" },
        .{ .c = high, .msg = "outside its scaled range" },
        .{ .c = foreign, .msg = "not in its slot's pool" },
        .{ .c = two, .msg = "affix count" },
        .{ .c = sets_early, .msg = "min_rarity" },
        .{ .c = no_power, .msg = "needs its power" },
        .{ .c = common_power, .msg = "does not carry" },
        .{ .c = recruit, .msg = "recruit pools" },
        .{ .c = dup_hero, .msg = "share an id" },
        .{ .c = huge, .msg = "overflows at the top scale" },
        .{ .c = round0, .msg = "round_to" },
        .{ .c = unknown_power, .msg = "unknown power" },
        .{ .c = misfit, .msg = "does not fit its slot" },
        .{ .c = power_affix, .msg = "power id is also an affix" },
        .{ .c = two_pools, .msg = "two pools share a slot" },
        .{ .c = wide, .msg = "max_pool_rows" },
        .{ .c = tiny, .msg = "scales to 0" },
        .{ .c = few_tiers, .msg = "gear banner pulls a tier" },
        .{ .c = signed, .msg = "no recruitable Epic hero" },
    }) |k| {
        try testing.expectError(error.InvalidContent, content.validate(&k.c, e, &why));
        if (std.mem.indexOf(u8, why, k.msg) == null) {
            std.debug.print("expected '{s}', got '{s}'\n", .{ k.msg, why });
            return error.TestUnexpectedResult;
        }
    }
}

test "content enums are names, never numbers" {
    var res = try standardV1();
    defer res.deinit();
    var why: []const u8 = "";
    // The fixture with its first hero's rarity written as a number.
    const needle = "\"rarity\": \"rare\"";
    const at = std.mem.indexOf(u8, files.dsq_content, needle).?;
    const bad = try std.mem.concat(gpa, u8, &.{ files.dsq_content[0..at], "\"rarity\": 0", files.dsq_content[at + needle.len ..] });
    defer gpa.free(bad);
    try testing.expectError(error.UnexpectedToken, content.load(gpa, bad, &res.file.economy, &why));
    var ok = try content.load(gpa, files.dsq_content, &res.file.economy, &why);
    ok.deinit();
}
