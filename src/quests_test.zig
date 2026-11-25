const std = @import("std");
const ErrorDetail = @import("gk_foundation").ErrorDetail;
const quests = @import("quests.zig");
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

// dsq's daily orders: claim Inn rewards, clear a stage, defeat an Elite, a tutorial objective; any three of four.
const counters = [_]quests.Counter{
    .{ .name = "inn_claims" },
    .{ .name = "stage_clears" },
    .{ .name = "elite_defeats" },
    .{ .name = "tutorial_steps" },
    .{ .name = "gems_spent", .paid = true },
};
const orders = [_]quests.Task{
    .{ .counter = 0, .target = 1 },
    .{ .counter = 1, .target = 1 },
    .{ .counter = 2, .target = 1 },
    .{ .counter = 3, .target = 1 },
};

fn facts(now: i64) quests.Facts {
    return .{ .now = now, .install_at = monday };
}

fn finishThree(st: *quests.SetState, q: *const schema.QuestSet, now: i64) void {
    for (0..3) |c| _ = st.record(q, &orders, @intCast(c), 1, facts(now));
}

test "v1 daily orders: any three of four, the opening bonus seven times, then the base" {
    var res = try standardV1();
    defer res.deinit();
    const qs = &res.file.economy.quests;
    const q = quests.find(qs, "daily_orders").?;
    const set: usize = 0;
    try testing.expectEqualStrings("daily_orders", qs.sets[set].id);

    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var st: quests.SetState = .{};
    var r: types.Receipt = .{};

    _ = st.record(q, &orders, 0, 1, facts(monday));
    _ = st.record(q, &orders, 1, 1, facts(monday));
    try testing.expectEqual(@as(u32, 2), st.points(q, &orders, facts(monday)));
    try testing.expectError(error.NothingToClaim, quests.claim(qs, set, &orders, &st, facts(monday), &a, client, &r));
    _ = st.record(q, &orders, 2, 5, facts(monday)); // capped at the target
    try testing.expectEqual(@as(u32, 3), st.points(q, &orders, facts(monday)));

    for (0..8) |d| {
        const now = monday + @as(i64, @intCast(d)) * day;
        if (d > 0) finishThree(&st, q, now);
        const before = a.currency(.scrolls);
        _ = try quests.claim(qs, set, &orders, &st, facts(now), &a, client, &r);
        try testing.expectEqual(types.SourceTag.quest, r.source.tag);
        // Seven opening completions at 1 + 7 Scrolls, then the base 1.
        try testing.expectEqual(@as(i64, if (d < 7) 8 else 1), a.currency(.scrolls) - before);
        try testing.expectError(error.NothingToClaim, quests.claim(qs, set, &orders, &st, facts(now), &a, client, &r));
    }
    try testing.expectEqual(@as(i64, 8 * 400), a.currency(.gold));
    try testing.expectEqual(@as(i64, 8 * 80), a.balance(.hero_xp, 0));
    try testing.expectEqual(@as(u16, 8), st.claims[0]);
}

test "a reached, unclaimed milestone is paid after the period ends; the opening count survives resets" {
    var res = try standardV1();
    defer res.deinit();
    const qs = &res.file.economy.quests;
    const set: usize = 1;
    const q = &qs.sets[set];
    try testing.expectEqualStrings("weekly_contract", q.id);

    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var st: quests.SetState = .{};
    var r: types.Receipt = .{};
    finishThree(&st, q, monday + day);

    // Next week, nothing new done: the owed contract still pays, with the opening bonus (6 + 8 Scrolls, 60 Gems).
    const next_week = monday + 7 * day;
    try testing.expectEqual(@as(u8, 0), st.claimable(q, &orders, facts(next_week)));
    try testing.expect(st.hasClaim(q, &orders, facts(next_week)));
    try testing.expectEqual(@as(u32, 1), st.due(q, &orders, facts(next_week))[0]);
    try testing.expectError(error.ServerAuthoritative, quests.claim(qs, set, &orders, &st, facts(next_week), &a, client, &r));
    _ = try quests.claim(qs, set, &orders, &st, facts(next_week), &a, server, &r);
    try testing.expectEqual(@as(i64, 14), a.currency(.scrolls));
    try testing.expectEqual(@as(i64, 60), a.currency(.gems));

    // The opening contract never pays twice, whatever the calendar does.
    finishThree(&st, q, next_week);
    try testing.expectEqual(@as(u32, 1), try quests.claim(qs, set, &orders, &st, facts(next_week), &a, server, &r));
    try testing.expectEqual(@as(i64, 20), a.currency(.scrolls));
}

test "a failed grant leaves the set state unchanged" {
    var res = try standardV1();
    defer res.deinit();
    const qs = &res.file.economy.quests;
    const q = &qs.sets[1];
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var st: quests.SetState = .{};
    var r: types.Receipt = .{};
    finishThree(&st, q, monday);
    const before = st;
    try testing.expectError(error.ServerAuthoritative, quests.claim(qs, 1, &orders, &st, facts(monday), &a, client, &r));
    try testing.expectEqual(before, st);
}

test "an activity ladder pays each milestone once per period; a task list counts only in its window" {
    const reward = [_]schema.OfferLine{.{ .kind = .currency, .id = 0, .amount = 100 }};
    const ladder: schema.QuestSet = .{ .id = "activity", .reset = .per_day, .window_days = 7, .milestones = &.{
        .{ .points = 20, .reward = &reward },
        .{ .points = 40, .reward = &reward },
    } };
    const qs: schema.Quests = .{ .sets = &.{ladder} };
    const tasks = [_]quests.Task{ .{ .counter = 1, .target = 3, .points = 20 }, .{ .counter = 0, .target = 1, .points = 20 } };
    const q = &qs.sets[0];

    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var st: quests.SetState = .{};
    var r: types.Receipt = .{};
    try testing.expect(st.record(q, &tasks, 1, 3, facts(monday)));
    _ = try quests.claim(&qs, 0, &tasks, &st, facts(monday), &a, client, &r);
    try testing.expectEqual(@as(i64, 100), a.currency(.gold));
    try testing.expect(st.record(q, &tasks, 0, 1, facts(monday)));
    try testing.expect(!st.record(q, &tasks, 0, 1, facts(monday))); // already at target
    _ = try quests.claim(&qs, 0, &tasks, &st, facts(monday), &a, client, &r);
    try testing.expectEqual(@as(i64, 200), a.currency(.gold));

    // Outside the 7-day window nothing counts, and a locked set counts nothing either.
    try testing.expect(!st.record(q, &tasks, 0, 1, facts(monday + 7 * day)));
    var locked = facts(monday + day);
    locked.unlocked = false;
    try testing.expect(!st.record(q, &tasks, 0, 1, locked));
}

test "quest content checks: known sets and counters, no paid counters, a reachable last milestone" {
    var res = try standardV1();
    defer res.deinit();
    const qs = &res.file.economy.quests;
    var why: []const u8 = "";
    const ok: quests.Content = .{ .counters = &counters, .sets = &.{.{ .set = "daily_orders", .tasks = &orders }} };
    try ok.validate(qs, &why);

    const paid = [_]quests.Task{ .{ .counter = 4, .target = 100 }, .{ .counter = 1, .target = 1 }, .{ .counter = 2, .target = 1 } };
    const short = orders[0..2];
    const cases = [_]quests.Content{
        .{ .counters = &counters, .sets = &.{.{ .set = "nope", .tasks = &orders }} },
        .{ .counters = &counters, .sets = &.{.{ .set = "daily_orders", .tasks = &paid }} },
        .{ .counters = &counters, .sets = &.{.{ .set = "daily_orders", .tasks = short }} },
        .{ .counters = &counters, .sets = &.{ .{ .set = "daily_orders", .tasks = &orders }, .{ .set = "daily_orders", .tasks = &orders } } },
        .{ .counters = counters[0..2], .sets = &.{.{ .set = "daily_orders", .tasks = &orders }} },
    };
    for (cases) |c| try testing.expectError(error.InvalidQuests, c.validate(qs, &why));
}

test "a quest set whose claim cannot fit one receipt is refused" {
    var res = try standardV1();
    defer res.deinit();
    var e = res.file.economy;
    const n_ms = schema.max_quest_milestones;
    const reward = comptime blk: {
        var rs: [n_ms][8]schema.OfferLine = undefined;
        for (0..n_ms) |m| {
            for (0..8) |i| rs[m][i] = .{ .kind = .token, .id = m * 8 + i + 1, .amount = 1 };
        }
        break :blk rs;
    };
    const bonus = [_]schema.OfferLine{.{ .kind = .token, .id = 999, .amount = 1 }};
    var ms: [n_ms]schema.QuestMilestone = undefined;
    for (&ms, 0..) |*m, k| m.* = .{ .points = @intCast(k + 1), .reward = &reward[k] };
    var why: []const u8 = "";
    const fits: schema.QuestSet = .{ .id = "big", .reset = .per_day, .milestones = &ms };
    e.quests = .{ .sets = &.{fits} };
    e.passes = .{}; // v1's pass counts the v1 sets
    try schema.validate(&e, &why); // 64 distinct lines fit
    ms[0].opening = .{ .count = 1, .bonus = &bonus };
    try testing.expectError(error.InvalidValue, schema.validate(&e, &why));
    try testing.expect(std.mem.indexOf(u8, why, "receipt") != null);
}
