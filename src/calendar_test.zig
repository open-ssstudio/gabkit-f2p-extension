const std = @import("std");
const calendar = @import("calendar.zig");
const schema = @import("standard/schema.zig");
const idle = @import("idle.zig");

const testing = std.testing;
const monday: i64 = 1_795_392_000; // 2026-11-23 00:00 UTC
const day: i64 = 86_400;

const Calendar = calendar.Calendar;
const Allowance = calendar.Allowance;
const AllowanceState = calendar.AllowanceState;

test "per_season keys by the season id, per_event by the event id" {
    try testing.expectEqual(@as(?i64, 3), calendar.period(.per_season, monday, .{ .season = 3, .event = 9 }));
    try testing.expectEqual(@as(?i64, 9), calendar.period(.per_event, monday, .{ .season = 3, .event = 9 }));
}

test "season calendar: the running row, the gap before the first, and the next start" {
    const cal: Calendar = .{ .seasons = &.{
        .{ .id = 1, .start = monday },
        .{ .id = 2, .start = monday + 56 * day },
    } };
    try cal.validate();
    try testing.expectEqual(@as(?calendar.Season, null), cal.at(monday - 1));
    try testing.expectEqual(@as(u32, 1), cal.at(monday).?.id);
    try testing.expectEqual(@as(u32, 1), cal.at(monday + 56 * day - 1).?.id);
    try testing.expectEqual(@as(u32, 2), cal.at(monday + 56 * day).?.id);
    // The last season runs on until content schedules the next.
    try testing.expectEqual(@as(u32, 2), cal.at(monday + 400 * day).?.id);
    try testing.expectEqual(@as(?i64, day), cal.untilNext(monday + 55 * day));
    try testing.expectEqual(@as(?i64, null), cal.untilNext(monday + 56 * day));

    const unsorted: Calendar = .{ .seasons = &.{ .{ .id = 1, .start = monday }, .{ .id = 2, .start = monday } } };
    try testing.expectError(error.InvalidCalendar, unsorted.validate());
    const repeated: Calendar = .{ .seasons = &.{ .{ .id = 1, .start = monday }, .{ .id = 1, .start = monday + day } } };
    try testing.expectError(error.InvalidCalendar, repeated.validate());
}

test "allowance validation: entries, a period, no ad refill on a scored mode" {
    try (Allowance{ .free = 3, .scored = true }).validate();
    try (Allowance{ .free = 0, .ad = 1 }).validate();
    try testing.expectError(error.InvalidAllowance, (Allowance{ .free = 0 }).validate());
    try testing.expectError(error.InvalidAllowance, (Allowance{ .free = 1, .period = .none }).validate());
    try testing.expectError(error.ScoredRefill, (Allowance{ .free = 3, .ad = 1, .scored = true }).validate());
}

test "free entries refill at the UTC day boundary" {
    const boss: Allowance = .{ .free = 3, .scored = true };
    var st: AllowanceState = .{};
    try testing.expectEqual(@as(u16, 3), st.left(boss, monday, .{}).free);
    for (1..4) |a| try st.take(boss, monday + 10, .{}, a);
    try testing.expectError(error.AllowanceUsed, st.take(boss, monday + day - 1, .{}, 4));
    try testing.expectEqual(@as(u16, 0), st.left(boss, monday + day - 1, .{}).free);
    try testing.expectEqual(@as(u16, 3), st.left(boss, monday + day, .{}).free);
    try st.take(boss, monday + day, .{}, 5);
    try testing.expectEqual(@as(u16, 2), st.left(boss, monday + day, .{}).free);
}

test "ad entries: after the free ones, against the daily ad cap, both or neither" {
    // dsq: two free entries per resource mode, one ad entry shared across the two (its own allowance).
    const mode: Allowance = .{ .free = 2 };
    const shared_ad: Allowance = .{ .free = 0, .ad = 1 };
    const ads_cfg: schema.Ads = .{ .daily_cap = 1 };
    var ads: idle.Ads = .{};
    var st: AllowanceState = .{};
    var extra: AllowanceState = .{};

    var with_ad: Allowance = mode;
    with_ad.ad = 1;
    try testing.expectError(error.FreeLeft, st.takeAd(with_ad, &ads, &ads_cfg, monday, .{}, 10));
    try st.take(mode, monday, .{}, 4);
    try st.take(mode, monday, .{}, 5);
    try testing.expectError(error.AllowanceUsed, st.take(mode, monday, .{}, 6));

    try extra.takeAd(shared_ad, &ads, &ads_cfg, monday, .{}, 11);
    try testing.expectEqual(@as(u16, 0), ads.left(&ads_cfg, monday));
    try testing.expectError(error.AllowanceUsed, extra.takeAd(shared_ad, &ads, &ads_cfg, monday, .{}, 12));

    // Next day: the ad cap is spent elsewhere first, so the ad entry is refused and nothing is written.
    var other: idle.Ads = ads;
    try other.take(&ads_cfg, monday + day);
    const before = extra;
    try testing.expectError(error.AdCapReached, extra.takeAd(shared_ad, &other, &ads_cfg, monday + day, .{}, 13));
    try testing.expectEqual(before, extra);
}

test "a per_season allowance resets with the season, not the day" {
    const cfg: Allowance = .{ .free = 1, .period = .per_season };
    var st: AllowanceState = .{};
    try st.take(cfg, monday, .{ .season = 1 }, 7);
    try testing.expectError(error.AllowanceUsed, st.take(cfg, monday + 30 * day, .{ .season = 1 }, 8));
    try st.take(cfg, monday + 56 * day, .{ .season = 2 }, 9);
}

test "an attempt spends its entry once: retries, reconnects and the day boundary" {
    const boss: Allowance = .{ .free = 1, .scored = true };
    var st: AllowanceState = .{};
    try st.take(boss, monday + day - 60, .{}, 77);
    // A resend after a disconnect, and a reconnect after 00:00 UTC, spend nothing.
    try st.take(boss, monday + day - 30, .{}, 77);
    try st.take(boss, monday + day + 30, .{}, 77);
    try testing.expectEqual(@as(u16, 1), st.left(boss, monday + day + 30, .{}).free);
    // A new attempt spends from the new day.
    try st.take(boss, monday + day + 60, .{}, 78);
    try testing.expectError(error.AllowanceUsed, st.take(boss, monday + day + 90, .{}, 79));
}
