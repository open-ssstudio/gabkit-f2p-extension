const std = @import("std");
const privilege = @import("privilege.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;

const testing = std.testing;
const server: types.Ctx = .{ .authority = .server };
const client: types.Ctx = .{ .authority = .client };
const monday: i64 = 1_795_392_000; // 2026-11-23 00:00 UTC
const day: i64 = 86_400;
const week: u32 = 7 * 86_400;

test "a timed privilege extends from its end while active and from now once lapsed" {
    var rows: [2]privilege.Row = undefined;
    var t: privilege.Table = .{ .rows = &rows };
    try testing.expect(!t.active(5, monday));
    try testing.expectError(error.ServerAuthoritative, t.extend(5, week, monday, 1, client));
    try testing.expectError(error.InvalidLength, t.extend(5, 0, monday, 1, server));
    try testing.expectEqual(monday + 7 * day, try t.extend(5, week, monday, 1, server));
    // A retry of the same operation never adds a second week.
    try testing.expectError(error.AlreadyApplied, t.extend(5, week, monday, 1, server));
    try testing.expectEqual(monday + 14 * day, try t.extend(5, week, monday + day, 2, server));
    try testing.expect(t.active(5, monday + 14 * day - 1));
    try testing.expect(!t.active(5, monday + 14 * day));
    // Lapsed: starts again from now.
    try testing.expectEqual(monday + 27 * day, try t.extend(5, week, monday + 20 * day, 3, server));

    // Full: a lapsed row is reused, an active table refuses.
    _ = try t.extend(6, week, monday + 20 * day, 4, server);
    try testing.expectError(error.CapacityExceeded, t.extend(7, week, monday + 21 * day, 5, server));
    try testing.expectEqual(monday + 37 * day, try t.extend(7, week, monday + 30 * day, 6, server));
    try testing.expectEqual(@as(?i64, null), t.expiry(5));
    try testing.expectEqual(@as(usize, 2), t.len);

    // Revoke ends it now; a revoke of what the table never held is refused.
    try t.revoke(7, monday + 31 * day, 7, server);
    try testing.expect(!t.active(7, monday + 31 * day));
    try testing.expectError(error.NotHeld, t.revoke(9, monday, 8, server));
    try testing.expectError(error.AlreadyApplied, t.revoke(7, monday, 7, server));
}

test "holds reads permanent flags and timed privileges; a stipend owes missed days up to the end" {
    const gpa = testing.allocator;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    var rows: [1]privilege.Row = undefined;
    var t: privilege.Table = .{ .rows = &rows };
    try testing.expect(!privilege.holds(&a, &t, 3, monday));
    var r: types.Receipt = .{};
    try grant.apply(&a, server, &.{.{ .kind = .entitlement, .id = 3, .amount = 1 }}, .{ .tag = .server }, &r);
    try testing.expect(privilege.holds(&a, &t, 3, monday));
    _ = try t.extend(4, week, monday, 1, server);
    try testing.expect(privilege.holds(&a, &t, 4, monday + day));
    try testing.expect(!privilege.holds(&a, &t, 4, monday + 7 * day));

    const end = monday + 7 * day; // held Monday..Sunday
    const first = @divFloor(monday, day);
    // Paid Monday, back on Thursday: Tuesday and Wednesday are mailed, Thursday too.
    try testing.expectEqual(@as(u32, 3), privilege.owedDays(first, monday + 3 * day + 3600, end));
    // Back a month later: only up to Sunday, the last held day.
    try testing.expectEqual(@as(u32, 6), privilege.owedDays(first, monday + 30 * day, end));
    try testing.expectEqual(@as(u32, 0), privilege.owedDays(first + 6, monday + 30 * day, end));
}
