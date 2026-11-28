const std = @import("std");
const resolve = @import("resolve.zig");
const root = @import("root.zig");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const v1 = @import("standard_files").v1;

const testing = std.testing;
const gpa = testing.allocator;

fn run(overrides: []const u8, manifest: ?[]const u8, detail: *ErrorDetail) resolve.Error!resolve.Result {
    return runOn(v1, overrides, manifest, detail);
}

fn runOn(standard: []const u8, overrides: []const u8, manifest: ?[]const u8, detail: *ErrorDetail) resolve.Error!resolve.Result {
    return resolve.resolve(gpa, .{ .standard_json = standard, .overrides_json = overrides, .manifest_json = manifest }, detail);
}

/// v1 with one key replaced, for rules no published value exercises (open keys, the unsigned header). Caller frees.
fn v1With(old: []const u8, new: []const u8) ![]u8 {
    const out = try std.mem.replaceOwned(u8, gpa, v1, old, new);
    if (std.mem.eql(u8, out, v1)) return error.TestUnexpectedResult;
    return out;
}

/// v1 with `inn.comfort_bonus_cap` open again (v1 itself fills it).
fn v1Open() ![]u8 {
    return v1With("\"comfort_bonus_cap\": 10", "\"comfort_bonus_cap\": null");
}

fn expectFails(want: resolve.Error, overrides: []const u8, manifest: ?[]const u8, msg_part: []const u8) !void {
    return expectFailsOn(v1, want, overrides, manifest, msg_part);
}

fn expectFailsOn(standard: []const u8, want: resolve.Error, overrides: []const u8, manifest: ?[]const u8, msg_part: []const u8) !void {
    var d: ErrorDetail = .{};
    try testing.expectError(want, runOn(standard, overrides, manifest, &d));
    if (std.mem.indexOf(u8, d.message(), msg_part) == null) {
        std.debug.print("detail: {s}\n", .{d.message()});
        return error.TestUnexpectedResult;
    }
}

test "no overrides resolves to the standard" {
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.deviations.len);
    try testing.expectEqual(@as(u16, 60), r.file.economy.hero.max_level);
    try testing.expectEqual(@as(?u16, 10), r.file.economy.inn.comfort_bonus_cap);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "No deviations") != null);
    // v1's pass tables are dsq's proposal, not yet signed.
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "`passes.list`") != null);

    // The resolved file loads back with the same rules hash.
    var l = try root.load(gpa, r.resolved_json);
    defer l.deinit();
    try testing.expectEqual(r.rules_hash, l.rules.hash);
    try testing.expectEqual(@as(u16, 1), l.rules.standard);
    try testing.expectEqual(@as(u32, 240), l.economy().hero.rank_units[8]);
}

test "overrides and per-element deviations" {
    var d: ErrorDetail = .{};
    var r = try run(
        \\{"game":"g","standard":1,"overrides":{
        \\  "duels.enabled":{"value":false,"reason":"no PvP yet","base":true},
        \\  "pvp.rewards":{"value":"cosmetic_only","reason":"money never buys rank","base":"resources"},
        \\  "inn.comfort_bonus_cap":{"value":20,"reason":"Comfort hook","base":10},
        \\  "quick_nap.gem_prices":{"value":[50,100,150,200],"reason":"softer third nap","base":[50,100,200,200]}}}
    , "{\"hooks\":[\"inn.income_multiplier\"]}", &d);
    defer r.deinit();
    try testing.expectEqual(@import("schema.zig").PvpRewards.cosmetic_only, r.file.economy.pvp.rewards);
    try testing.expectEqual(@as(?u16, 20), r.file.economy.inn.comfort_bonus_cap);
    try testing.expectEqual(@as(usize, 4), r.deviations.len);
    // Sorted by key; the array override lists only its changed element.
    try testing.expectEqualStrings("duels.enabled", r.deviations[0].key);
    try testing.expectEqualStrings("inn.comfort_bonus_cap", r.deviations[1].key);
    try testing.expectEqual(resolve.DeviationKind.overridden, r.deviations[1].kind);
    try testing.expectEqualStrings("pvp.rewards", r.deviations[2].key);
    try testing.expectEqualStrings("quick_nap.gem_prices[2]", r.deviations[3].key);
    try testing.expectEqualStrings("200", r.deviations[3].standard);
    try testing.expectEqualStrings("150", r.deviations[3].value);
}

test "a retune changes the rules hash" {
    var d: ErrorDetail = .{};
    var base = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer base.deinit();
    var tuned = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8,\"reason\":\"r\",\"base\":10}}}", null, &d);
    defer tuned.deinit();
    try testing.expect(base.rules_hash != tuned.rules_hash);
}

test "bake errors" {
    try expectFails(error.UnknownKey, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"inn.nope\":{\"value\":1,\"reason\":\"r\"}}}", null, "inn.nope");
    try expectFails(error.UnknownKey, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap.x\":{\"value\":1,\"reason\":\"r\"}}}", null, "no such key");
    try expectFails(error.MissingReason, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8,\"reason\":\"  \"}}}", null, "reason");
    try expectFails(error.MissingReason, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8}}}", null, "ads.daily_cap");
    try expectFails(error.NoOpOverride, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":10,\"reason\":\"r\"}}}", null, "equals");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":\"ten\",\"reason\":\"r\"}}}", null, "type");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":-1,\"reason\":\"r\"}}}", null, "type");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"pvp.rewards\":{\"value\":\"gold\",\"reason\":\"r\"}}}", null, "type");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":null,\"reason\":\"r\"}}}", null, "clear");
    try expectFails(error.VersionMismatch, "{\"game\":\"g\",\"standard\":2,\"overrides\":{}}", null, "v2");
    try expectFails(error.InvalidOverrides, "{\"game\":\"g\",\"standard\":1,\"overrides\":{},\"extra\":1}", null, "extra");
    try expectFails(error.UnknownHook, "{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", "{\"hooks\":[\"inn.typo\"]}", "inn.typo");
}

test "typed comparison catches coerced no-ops" {
    try expectFails(error.NoOpOverride, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":\"10\",\"reason\":\"r\"}}}", null, "equals");
    try expectFails(error.NoOpOverride, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":10.0,\"reason\":\"r\"}}}", null, "equals");
    try expectFails(error.NoOpOverride, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"pvp.rewards\":{\"value\":0,\"reason\":\"r\"}}}", null, "equals");
}

test "overlapping keys, parent overrides and bad denominators" {
    try expectFails(error.InvalidOverrides,
        \\{"game":"g","standard":1,"overrides":{
        \\ "farm":{"value":{"daily_cap_inn_hours":3,"repeat_clear_minutes":20},"reason":"r"},
        \\ "farm.repeat_clear_minutes":{"value":25,"reason":"r"}}}
    , null, "overlaps");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"hero.level_xp\":{\"value\":{\"base\":1,\"num\":1,\"den\":0},\"reason\":\"r\",\"base\":{\"base\":12,\"num\":2,\"den\":5}}}}", null, "denominator");
}

test "open keys: a hook requires a fill, a fill requires the hook" {
    // v1 fills its only open key; the rules still hold for a version that leaves one open.
    const open = try v1Open();
    defer gpa.free(open);
    var d: ErrorDetail = .{};
    var f = try runOn(open, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"inn.comfort_bonus_cap\":{\"value\":20,\"reason\":\"Comfort hook\",\"base\":null}}}", "{\"hooks\":[\"inn.income_multiplier\"]}", &d);
    defer f.deinit();
    try testing.expectEqual(@as(?u16, 20), f.file.economy.inn.comfort_bonus_cap);
    try testing.expectEqual(resolve.DeviationKind.filled, f.deviations[0].kind);
    try expectFailsOn(open, error.OpenKeyRequired, "{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", "{\"hooks\":[\"inn.income_multiplier\"]}", "comfort_bonus_cap");
    try expectFailsOn(open, error.FillWithoutHook, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"inn.comfort_bonus_cap\":{\"value\":20,\"reason\":\"r\",\"base\":null}}}", null, "hook");
    // v1 itself: the hook needs no fill.
    var h = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", "{\"hooks\":[\"inn.income_multiplier\"]}", &d);
    h.deinit();

    // A parent override that omits the open key keeps it open, written canonically.
    var r = try runOn(open,
        \\{"game":"g","standard":1,"overrides":{"inn":{"value":{
        \\ "gold_e4":{"base":600000,"per_s":40000},"hero_xp_e4":{"base":70000,"per_s":3000},
        \\ "materials_e4":{"base":15000,"per_s":400},"essence_e4":{"base":3600,"per_s":45},
        \\ "cap_hours":14,"comfort_club_cap_hours":16},"reason":"r","base":{
        \\ "gold_e4":{"base":600000,"per_s":40000},"hero_xp_e4":{"base":70000,"per_s":3000},
        \\ "materials_e4":{"base":15000,"per_s":400},"essence_e4":{"base":3600,"per_s":45},
        \\ "cap_hours":12,"comfort_club_cap_hours":16,"comfort_bonus_cap":null}}}}
    , null, &d);
    defer r.deinit();
    try testing.expectEqual(@as(u16, 14), r.file.economy.inn.cap_hours);
    try testing.expectEqual(@as(?u16, null), r.file.economy.inn.comfort_bonus_cap);
    var l = try root.load(gpa, r.resolved_json);
    defer l.deinit();
    try expectFailsOn(open, error.OpenKeyRequired,
        \\{"game":"g","standard":1,"overrides":{"inn":{"value":{
        \\ "gold_e4":{"base":600000,"per_s":40000},"hero_xp_e4":{"base":70000,"per_s":3000},
        \\ "materials_e4":{"base":15000,"per_s":400},"essence_e4":{"base":3600,"per_s":45},
        \\ "cap_hours":14,"comfort_club_cap_hours":16},"reason":"r","base":{
        \\ "gold_e4":{"base":600000,"per_s":40000},"hero_xp_e4":{"base":70000,"per_s":3000},
        \\ "materials_e4":{"base":15000,"per_s":400},"essence_e4":{"base":3600,"per_s":45},
        \\ "cap_hours":12,"comfort_club_cap_hours":16,"comfort_bonus_cap":null}}}}
    , "{\"hooks\":[\"inn.income_multiplier\"]}", "comfort_bonus_cap");
}

test "the v1 hash is stable and covers the version" {
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    // Locks the standard: a change to v1.json or to hashing moves this value. Update it deliberately.
    try testing.expectEqualStrings("0d6c52d5b365c4c2", r.file.rules_hash);
    const edited = try std.mem.replaceOwned(u8, gpa, r.resolved_json, "\"standard\": 1", "\"standard\": 2");
    defer gpa.free(edited);
    try testing.expectError(error.CorruptData, root.load(gpa, edited));
}

test "a loaded file owns its strings" {
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    const copy = try gpa.dupe(u8, r.resolved_json);
    var l = try root.load(gpa, copy);
    defer l.deinit();
    @memset(copy, 'x');
    gpa.free(copy);
    try testing.expectEqualStrings("g", l.parsed.value.game);
}

test "base: required, type-checked, and a moved standard is reported as shadowed" {
    try expectFails(error.MissingBase, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8,\"reason\":\"r\"}}}", null, "now 10");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8,\"reason\":\"r\",\"base\":\"x\"}}}", null, "base");
    try expectFails(error.InvalidOverrides, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8,\"reason\":\"r\",\"bse\":10}}}", null, "bse");

    // The override was written when the cap was 9; the standard now says 10.
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{\"ads.daily_cap\":{\"value\":8,\"reason\":\"r\",\"base\":9}}}", null, &d);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.deviations.len);
    try testing.expectEqual(resolve.DeviationKind.shadowed, r.deviations[1].kind);
    try testing.expectEqualStrings("10", r.deviations[1].standard);
    try testing.expectEqualStrings("9", r.deviations[1].value);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "| `ads.daily_cap` | shadowed | `10` | written against `9` |") != null);
}

test "banner bake checks" {
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"banner.recruit.odds_bp\":{\"value\":{\"rare\":8900,\"epic\":900,\"legendary\":300},\"reason\":\"r\",\"base\":{\"rare\":8900,\"epic\":900,\"legendary\":200}}}}", null, "sum to 10000");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"banner.gear.pity\":{\"value\":0,\"reason\":\"r\",\"base\":20}}}", null, "pity");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"banner.recruit.featured_bp\":{\"value\":10001,\"reason\":\"r\",\"base\":5000}}}", null, "featured_bp");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"banner.recruit.ten_floor\":{\"value\":\"legendary\",\"reason\":\"r\",\"base\":\"epic\"}}}", null, "ten_floor");
    try expectFails(error.TypeMismatch,
        \\{"game":"g","standard":1,"overrides":{"banner.gear.tiers":{"reason":"r",
        \\ "value":[{"tier":5,"odds_bp":{"legendary":8500,"mythic":1500}},{"tier":4,"odds_bp":{"legendary":9500,"mythic":500}}],
        \\ "base":[{"tier":4,"odds_bp":{"legendary":9500,"mythic":500}},{"tier":5,"odds_bp":{"legendary":8500,"mythic":1500}}]}}}
    , null, "ascending");
}

test "unsigned keys must name standard values and head the deviation list" {
    var d: ErrorDetail = .{};
    const head = "\"keys\": [\"passes.list\"]";
    const bad = try v1With(head, "\"keys\": [\"forge.trasfer\"]");
    defer gpa.free(bad);
    try testing.expectError(error.UnknownKey, runOn(bad, "{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", null, &d));
    const good = try v1With(head, "\"keys\": [\"forge.transfer\"]");
    defer gpa.free(good);
    var r = try runOn(good, "{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "**Unsigned standard values**") != null);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "`forge.transfer`") != null);
}

test "store bake checks" {
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"store.growth_funds\":{\"value\":[{\"id\":\"f\",\"premium_offer\":\"comfort_club\",\"basic_offer\":\"loadout_expansion\",\"milestones\":[[{\"kind\":\"cosmetic\",\"id\":1,\"amount\":1}]]}],\"reason\":\"r\",\"base\":[]}}}", null, "currency or a stack");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"store.vault.daily_ceiling\":{\"value\":1501,\"reason\":\"r\",\"base\":100}}}", null, "daily_ceiling");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"store.quiet_min_minutes\":{\"value\":121,\"reason\":\"r\",\"base\":30}}}", null, "quiet_min_minutes");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"store.gem_packs\":{\"value\":[{\"usd_cents\":99,\"gems\":80},{\"usd_cents\":499,\"gems\":390}],\"reason\":\"r\",\"base\":[]}}}", null, "Gems per cent");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"store.fund_basic_permille\":{\"value\":1001,\"reason\":\"r\",\"base\":100}}}", null, "fund_basic_permille");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"store.rebate\":{\"value\":{\"tiers\":[{\"gems_spent\":3000,\"scrolls\":7},{\"gems_spent\":1000,\"scrolls\":2}]},\"reason\":\"r\",\"base\":{\"tiers\":[{\"gems_spent\":1000,\"scrolls\":2},{\"gems_spent\":3000,\"scrolls\":7},{\"gems_spent\":6000,\"scrolls\":15},{\"gems_spent\":12000,\"scrolls\":30}]}}}}", null, "ascend");
}

test "settlement and expedition bake checks" {
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"farm.backload_permille\":{\"value\":[200,400,300],\"reason\":\"r\",\"base\":[200,400,400]}}}", null, "sum to 1000");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"settlement.keep_permille.wipe\":{\"value\":1001,\"reason\":\"r\",\"base\":700}}}", null, "keep_permille");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"expeditions.comfort_club_slots\":{\"value\":9,\"reason\":\"r\",\"base\":5}}}", null, "slots");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"expeditions.signal.trip_hours\":{\"value\":3,\"reason\":\"r\",\"base\":8}}}", null, "signal");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"expeditions.rune_level\":{\"value\":6,\"reason\":\"r\",\"base\":1}}}", null, "rune_level");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"farm.stage_drop_bp\":{\"value\":10001,\"reason\":\"r\",\"base\":1000}}}", null, "stage_drop_bp");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"settlement.first_clear.boss_k\":{\"value\":0,\"reason\":\"r\",\"base\":2}}}", null, "boss_k");
}

test "forge bake checks" {
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"forge.bonus_bar\":{\"value\":15,\"reason\":\"r\",\"base\":100}}}", null, "bonus_points");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"forge.rarity_permille.rare\":{\"value\":0,\"reason\":\"r\",\"base\":1000}}}", null, "rarity_permille");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"forge.reroll.cap_permille\":{\"value\":900,\"reason\":\"r\",\"base\":4000}}}", null, "cap_permille");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"forge.upgrade\":{\"value\":[],\"reason\":\"r\",\"base\":[]}}}", null, "rows");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"forge.salvage.refund_permille\":{\"value\":1001,\"reason\":\"r\",\"base\":500}}}", null, "refund_permille");
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"forge.rune_fusion.inputs\":{\"value\":1,\"reason\":\"r\",\"base\":3}}}", null, "inputs");
}

test "standard validation" {
    var d: ErrorDetail = .{};
    const ov = "{\"game\":\"g\",\"standard\":1,\"overrides\":{}}";
    const bad_null = try std.mem.replaceOwned(u8, gpa, v1, "\"daily_cap\": 10", "\"daily_cap\": null");
    defer gpa.free(bad_null);
    try testing.expectError(error.InvalidStandard, resolve.resolve(gpa, .{ .standard_json = bad_null, .overrides_json = ov }, &d));
    const missing = try std.mem.replaceOwned(u8, gpa, v1, "\"max_level\": 60,", "");
    defer gpa.free(missing);
    try testing.expectError(error.InvalidStandard, resolve.resolve(gpa, .{ .standard_json = missing, .overrides_json = ov }, &d));
}

test "a tampered resolved file fails to load" {
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"g\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    const tampered = try std.mem.replaceOwned(u8, gpa, r.resolved_json, "\"daily_cap\": 10", "\"daily_cap\": 99");
    defer gpa.free(tampered);
    try testing.expectError(error.CorruptData, root.load(gpa, tampered));
}

fn questOverride(comptime points: []const u8, comptime amount: []const u8) []const u8 {
    return "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"quests.sets\":{\"value\":[{\"id\":\"a\",\"reset\":\"per_day\"," ++
        "\"milestones\":[{\"points\":" ++ points ++ ",\"reward\":[{\"kind\":\"currency\",\"id\":0,\"amount\":" ++ amount ++
        "}]}]}],\"reason\":\"r\",\"base\":[]}," ++ no_pass ++ "}}";
}

/// Clears v1's pass, which counts the v1 quest sets.
const no_pass = "\"passes.list\":{\"value\":[],\"reason\":\"r\",\"base\":[]}";

test "quest sets: an override is checked like the standard" {
    var d: ErrorDetail = .{};
    var ok = try run(questOverride("2", "5"), null, &d);
    ok.deinit();
    try expectFails(error.TypeMismatch, questOverride("0", "5"), null, "points");
    try expectFails(error.TypeMismatch, questOverride("2", "0"), null, "amount");
    // Dropping a quest set the pass counts is refused.
    try expectFails(error.TypeMismatch, "{\"game\":\"g\",\"standard\":1,\"overrides\":{\"quests.sets\":{\"value\":[],\"reason\":\"r\",\"base\":[]}}}", null, "unknown quest set");
}

// ---- game-owned configs (`resolveConfig`)

/// v1's economy wrapped as a game config, after `edit` changes the parsed tree. Caller frees.
fn configOf(preset: ?u16, edit: ?*const fn (std.mem.Allocator, *std.json.Value) anyerror!void) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, a, v1, .{});
    var econ = tree.object.get("economy").?;
    if (edit) |f| try f(a, &econ);
    if (preset) |p| return std.json.Stringify.valueAlloc(gpa, .{ .game = "g", .preset = p, .economy = econ }, .{});
    return std.json.Stringify.valueAlloc(gpa, .{ .game = "g", .economy = econ }, .{});
}

fn at(e: *std.json.Value, path: []const []const u8) *std.json.Value {
    var cur = e;
    for (path) |p| cur = cur.object.getPtr(p).?;
    return cur;
}

fn runConfig(cfg: []const u8, preset: ?[]const u8, manifest: ?[]const u8, d: *ErrorDetail) resolve.Error!resolve.Result {
    return resolve.resolveConfig(gpa, .{ .config_json = cfg, .preset_json = preset, .manifest_json = manifest }, d);
}

test "a config equal to the preset hashes like it and reports no differences" {
    const cfg = try configOf(1, null);
    defer gpa.free(cfg);
    var d: ErrorDetail = .{};
    var r = try runConfig(cfg, v1, null, &d);
    defer r.deinit();
    var s = try run("{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer s.deinit();
    try testing.expectEqual(s.rules_hash, r.rules_hash);
    try testing.expectEqual(@as(usize, 0), r.deviations.len);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "No differences") != null);
    try testing.expectEqual(@as(u16, 1), try resolve.configPreset(gpa, cfg, &d));

    var loaded = try root.load(gpa, r.resolved_json);
    defer loaded.deinit();
    try testing.expectEqual(r.rules_hash, loaded.rules.hash);
    try testing.expectEqualStrings("g", loaded.parsed.value.game);
}

test "a config lists its differences from the preset without reasons" {
    const cfg = try configOf(1, struct {
        fn f(a: std.mem.Allocator, e: *std.json.Value) !void {
            at(e, &.{ "banner", "recruit" }).*.object.getPtr("pity").?.* = .{ .integer = 50 };
            // A key left out takes its schema default (the Comfort cap: null), compared typed.
            _ = at(e, &.{"inn"}).object.orderedRemove("comfort_bonus_cap");
            _ = a;
        }
    }.f);
    defer gpa.free(cfg);
    var d: ErrorDetail = .{};
    var r = try runConfig(cfg, v1, null, &d);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.deviations.len);
    try testing.expectEqualStrings("banner.recruit.pity", r.deviations[0].key);
    try testing.expectEqualStrings("40", r.deviations[0].standard);
    try testing.expectEqualStrings("50", r.deviations[0].value);
    try testing.expectEqual(resolve.DeviationKind.differs, r.deviations[0].kind);
    try testing.expectEqualStrings("inn.comfort_bonus_cap", r.deviations[1].key);
    try testing.expectEqualStrings("null", r.deviations[1].value);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "| `banner.recruit.pity` | `40` | `50` |") != null);
}

test "a config with no preset seeds its hash with 0" {
    const cfg = try configOf(null, null);
    defer gpa.free(cfg);
    var d: ErrorDetail = .{};
    var r = try runConfig(cfg, null, null, &d);
    defer r.deinit();
    try testing.expectEqual(@as(u16, 0), r.file.standard);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "names no preset") != null);
    var s = try run("{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer s.deinit();
    try testing.expect(s.rules_hash != r.rules_hash);
    var loaded = try root.load(gpa, r.resolved_json);
    defer loaded.deinit();
    try testing.expectEqual(@as(u16, 0), loaded.rules.standard);
}

fn expectConfigFails(want: resolve.Error, cfg: []const u8, preset: ?[]const u8, manifest: ?[]const u8, msg_part: []const u8) !void {
    var d: ErrorDetail = .{};
    try testing.expectError(want, runConfig(cfg, preset, manifest, &d));
    if (std.mem.indexOf(u8, d.message(), msg_part) == null) {
        std.debug.print("detail: {s}\n", .{d.message()});
        return error.TestUnexpectedResult;
    }
}

test "config errors: header, nulls, hooks, preset and value rules" {
    try expectConfigFails(error.InvalidConfig, "{\"game\":\"g\",\"economy\":{},\"overrides\":{}}", null, null, "unknown field 'overrides'");
    try expectConfigFails(error.InvalidConfig, "{\"economy\":{}}", null, null, "needs 'game'");
    try expectConfigFails(error.InvalidConfig, "{\"game\":\"g\",\"preset\":0,\"economy\":{}}", null, null, "'preset'");

    const null_inn = try configOf(null, struct {
        fn f(_: std.mem.Allocator, e: *std.json.Value) !void {
            at(e, &.{"inn"}).object.getPtr("cap_hours").?.* = .null;
        }
    }.f);
    defer gpa.free(null_inn);
    // A null is a schema question: refused on a required field, accepted on an optional one (next test).
    try expectConfigFails(error.TypeMismatch, null_inn, null, null, "does not match the schema");

    const open = try configOf(null, struct {
        fn f(_: std.mem.Allocator, e: *std.json.Value) !void {
            at(e, &.{"inn"}).object.getPtr("comfort_bonus_cap").?.* = .null;
        }
    }.f);
    defer gpa.free(open);
    try expectConfigFails(error.OpenKeyRequired, open, null, "{\"hooks\":[\"inn.income_multiplier\"]}", "needs a value");
    // The same null with no hook is fine.
    var d: ErrorDetail = .{};
    var ok = try runConfig(open, null, null, &d);
    ok.deinit();

    const named = try configOf(1, null);
    defer gpa.free(named);
    try expectConfigFails(error.VersionMismatch, named, null, null, "no preset file");
    const bare = try configOf(null, null);
    defer gpa.free(bare);
    try expectConfigFails(error.VersionMismatch, bare, v1, null, "names no preset");

    const bad_pity = try configOf(null, struct {
        fn f(_: std.mem.Allocator, e: *std.json.Value) !void {
            at(e, &.{ "banner", "recruit" }).object.getPtr("pity").?.* = .{ .integer = 0 };
        }
    }.f);
    defer gpa.free(bad_pity);
    try expectConfigFails(error.TypeMismatch, bad_pity, null, null, "config economy: ");
}

test "a resolved economy written whole, optional nulls included, is a config with the same hash" {
    var d: ErrorDetail = .{};
    var s = try run("{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, a, s.resolved_json, .{});
    var econ = tree.object.get("economy").?;
    try at(&econ, &.{"daily_boss"}).object.put(a, "weekly", .null);
    try at(&econ, &.{"duels"}).object.put(a, "season_band", .null);
    const cfg = try std.json.Stringify.valueAlloc(gpa, .{ .game = "dsq", .preset = 1, .economy = econ }, .{});
    defer gpa.free(cfg);
    var r = try runConfig(cfg, v1, null, &d);
    defer r.deinit();
    try testing.expectEqual(@as(?@TypeOf(r.file.economy.daily_boss.weekly.?), null), r.file.economy.daily_boss.weekly);
}

test "config differences: array elements, array length, preset version, escaping" {
    const cfg = try configOf(1, struct {
        fn f(a: std.mem.Allocator, e: *std.json.Value) !void {
            // Same length: one row per changed element.
            const tiers = at(e, &.{ "banner", "gear" }).object.getPtr("tiers").?;
            tiers.array.items[0].object.getPtr("tier").?.* = .{ .integer = 3 };
            // Another length: one row for the whole array.
            const prices = at(e, &.{"quick_nap"}).object.getPtr("gem_prices").?;
            try prices.array.append(.{ .integer = 400 });
            // Free strings with table characters.
            at(e, &.{"events"}).object.getPtr("bands").?.array.items[0].object.getPtr("id").?.* = .{ .string = "a|b`c" };
            at(e, &.{"duels"}).object.getPtr("season_band").?.* = .{ .string = "a|b`c" };
            _ = a;
        }
    }.f);
    defer gpa.free(cfg);
    var d: ErrorDetail = .{};
    var r = resolve.resolveConfig(gpa, .{ .config_json = cfg, .preset_json = v1 }, &d) catch |e| {
        std.debug.print("detail: {s}\n", .{d.message()});
        return e;
    };
    defer r.deinit();
    var keys: [8][]const u8 = undefined;
    for (r.deviations, 0..) |x, i| keys[i] = x.key;
    try testing.expectEqualStrings("banner.gear.tiers[0].tier", keys[0]);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "| `quick_nap.gem_prices` | `[50,100,200,200]` | `[50,100,200,200,400]` |") != null);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "``\"a\\|b`c\"``") != null);

    // A preset file of another version than the config names.
    const v2 = try std.mem.replaceOwned(u8, gpa, v1, "\"version\": 1", "\"version\": 2");
    defer gpa.free(v2);
    try expectConfigFails(error.VersionMismatch, cfg, v2, null, "names preset v1");
}

test "config reasons and kept unsigned preset values" {
    const preset = try v1With("\"keys\": [\"passes.list\"]", "\"keys\": [\"inn.cap_hours\", \"banner.recruit\"]");
    defer gpa.free(preset);
    const Edit = struct {
        fn f(_: std.mem.Allocator, e: *std.json.Value) !void {
            at(e, &.{ "banner", "recruit" }).object.getPtr("pity").?.* = .{ .integer = 50 };
        }
    };
    const plain = try configOf(1, Edit.f);
    defer gpa.free(plain);
    // Splice a reasons map in front of "economy".
    const with = try std.mem.replaceOwned(u8, gpa, plain, "\"economy\":", "\"reasons\":{\"banner\":\"faster pity | for a short season\"},\"economy\":");
    defer gpa.free(with);
    var d: ErrorDetail = .{};
    var r = try runConfig(with, preset, null, &d);
    defer r.deinit();
    try testing.expectEqualStrings("faster pity | for a short season", r.deviations[0].reason);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "| Key | Preset | Game | Reason |") != null);
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "faster pity \\| for a short season |") != null);
    // inn.cap_hours is unchanged, so it stays flagged; banner.recruit changed, so the game owns it now.
    try testing.expect(std.mem.indexOf(u8, r.deviations_md, "**Unsigned preset values kept** (proposed, not yet signed off by both owners): `inn.cap_hours`.") != null);

    const stray = try std.mem.replaceOwned(u8, gpa, plain, "\"economy\":", "\"reasons\":{\"inn\":\"x\"},\"economy\":");
    defer gpa.free(stray);
    try expectConfigFails(error.InvalidConfig, stray, preset, null, "does not differ");
    const blank = try std.mem.replaceOwned(u8, gpa, plain, "\"economy\":", "\"reasons\":{\"banner\":\" \"},\"economy\":");
    defer gpa.free(blank);
    try expectConfigFails(error.InvalidConfig, blank, preset, null, "non-empty");
}

// ---- player-protection bounds (docs/bounds.md)

test "v1 sits inside every bound" {
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    const bounds = @import("bounds.zig");
    try testing.expectEqual(@as(u32, 481), bounds.featuredSharePermille(&r.file.economy));
    const gg = bounds.guaranteeGems(&r.file.economy);
    try testing.expectEqual(@as(u64, 18_000), gg.recruit);
    try testing.expectEqual(@as(u64, 14_000), gg.gear);
}

test "bounds refuse an override past them, and so does a config" {
    const Case = struct { key: []const u8, value: []const u8, base: []const u8, msg: []const u8 };
    for ([_]Case{
        .{ .key = "store.quiet_min_minutes", .value = "29", .base = "30", .msg = "(B1)" },
        .{ .key = "store.moments", .value = "{\"per_day\":2,\"lifetime_hours\":24}", .base = "{\"per_day\":1,\"lifetime_hours\":24}", .msg = "(B2)" },
        .{ .key = "store.reminders", .value = "{\"per_day\":1,\"lifetime_hours\":25}", .base = "{\"per_day\":1,\"lifetime_hours\":24}", .msg = "(B3)" },
        .{ .key = "banner.recruit.pity", .value = "61", .base = "40", .msg = "(B4)" },
        .{ .key = "banner.gear.pity", .value = "41", .base = "20", .msg = "(B4)" },
        // 2 × 20 pulls × 901 Gems: 36,040.
        .{ .key = "banner.gear.cost_gems", .value = "901", .base = "350", .msg = "(B4b)" },
        // The single price is cheaper: 2 × 40 × 10 Scrolls × 50 Gems = 40,000.
        .{ .key = "banner.recruit.cost_scrolls", .value = "{\"single\":10,\"ten\":200}", .base = "{\"single\":5,\"ten\":45}", .msg = "(B4b)" },
        .{ .key = "banner.recruit.featured_bp", .value = "4999", .base = "5000", .msg = "(B5)" },
        .{ .key = "banner.gear.featured_bp", .value = "4999", .base = "5000", .msg = "(B5)" },
        // 30 Scrolls a week over 2 weeks against 187: 32%.
        .{ .key = "banner.cadence_days", .value = "14", .base = "21", .msg = "(B6)" },
        .{ .key = "forge.bonus_bar", .value = "105", .base = "100", .msg = "(B7)" },
        .{ .key = "ads.daily_cap", .value = "11", .base = "10", .msg = "(B8)" },
    }) |c| {
        const ov = try std.fmt.allocPrint(gpa, "{{\"game\":\"g\",\"standard\":1,\"overrides\":{{\"{s}\":{{\"value\":{s},\"reason\":\"x\",\"base\":{s}}}}}}}", .{ c.key, c.value, c.base });
        defer gpa.free(ov);
        var d: ErrorDetail = .{};
        const got = run(ov, null, &d);
        if (got) |r| {
            var rr = r;
            rr.deinit();
            std.debug.print("{s}: passed\n", .{c.key});
            return error.TestUnexpectedResult;
        } else |_| {}
        if (std.mem.indexOf(u8, d.message(), c.msg) == null) {
            std.debug.print("{s}: {s}\n", .{ c.key, d.message() });
            return error.TestUnexpectedResult;
        }
    }
    const cfg = try configOf(null, struct {
        fn f(_: std.mem.Allocator, e: *std.json.Value) !void {
            at(e, &.{"ads"}).object.getPtr("daily_cap").?.* = .{ .integer = 11 };
        }
    }.f);
    defer gpa.free(cfg);
    try expectConfigFails(error.TypeMismatch, cfg, null, null, "(B8)");
}

test "live config keeps the bounds" {
    var d: ErrorDetail = .{};
    var r = try run("{\"game\":\"dsq\",\"standard\":1,\"overrides\":{}}", null, &d);
    defer r.deinit();
    const live = @import("live.zig");
    var why: []const u8 = "";
    const e = try live.applyLive(r.file.economy, .{ .ads = .{ .daily_cap = 8 } }, &why);
    try testing.expectEqual(@as(u16, 8), e.ads.daily_cap);
    try testing.expectError(error.OutOfBounds, live.applyLive(r.file.economy, .{ .ads = .{ .daily_cap = 11 } }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "(B8)") != null);
}
