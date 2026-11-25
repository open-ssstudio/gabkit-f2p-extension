const std = @import("std");
const login = @import("login.zig");
const types = @import("econ/types.zig");
const Account = @import("econ/account.zig").Account;

const testing = std.testing;
const gpa = testing.allocator;
const client: types.Ctx = .{ .authority = .client };
const monday: i64 = 1_795_392_000;
const day: i64 = 86_400;

const d1 = [_]types.Line{.{ .kind = .currency, .id = 0, .amount = 10 }};
const d2 = [_]types.Line{.{ .kind = .currency, .id = 0, .amount = 20 }};

test "a login calendar pays once a UTC day; consecutive restarts after a gap; no repeat stops" {
    var a = try Account.init(gpa, .{ .stacks = 2, .flags = 2 });
    defer a.deinit(gpa);
    var r: types.Receipt = .{};
    const cum: login.Config = .{ .days = &.{ &d1, &d2 } };
    try cum.validate(&.{});
    var st: login.State = .{};
    try login.claim(&cum, &st, monday, &a, client, &r);
    try testing.expectError(error.AlreadyClaimed, login.claim(&cum, &st, monday + 3600, &a, client, &r));
    try login.claim(&cum, &st, monday + 5 * day, &a, client, &r); // a gap does not matter
    try testing.expectEqual(@as(i64, 30), a.currency(.gold));
    try testing.expectError(error.Finished, login.claim(&cum, &st, monday + 6 * day, &a, client, &r));

    const con: login.Config = .{ .days = &.{ &d1, &d2 }, .mode = .consecutive, .repeat = true };
    var cs: login.State = .{};
    try login.claim(&con, &cs, monday, &a, client, &r);
    try login.claim(&con, &cs, monday + day, &a, client, &r);
    try login.claim(&con, &cs, monday + 2 * day, &a, client, &r); // repeats: day 1 again
    try login.claim(&con, &cs, monday + 4 * day, &a, client, &r); // missed a day: back to day 1
    try testing.expectEqual(@as(i64, 30 + 10 + 20 + 10 + 10), a.currency(.gold));
    // A finished calendar without repeat stays finished after a missed day.
    const once: login.Config = .{ .days = &.{&d1}, .mode = .consecutive };
    var os: login.State = .{};
    try login.claim(&once, &os, monday, &a, client, &r);
    try testing.expectError(error.Finished, login.claim(&once, &os, monday + 3 * day, &a, client, &r));
    try testing.expectError(error.InvalidLogin, (login.Config{ .days = &.{} }).validate(&.{}));
}
