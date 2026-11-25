const std = @import("std");
const Rng = @import("gk_rng").Rng;
const types = @import("types.zig");
const grant = @import("grant.zig");
const Account = @import("account.zig").Account;

const testing = std.testing;
const Line = types.Line;
const gold = types.Currency.gold;
const client: types.Ctx = .{ .authority = .client };
const server: types.Ctx = .{ .authority = .server };
const src: types.Source = .{ .tag = .quest, .ref = 9 };

fn newAccount() !Account {
    return Account.init(testing.allocator, .{ .stacks = 8, .flags = 4 });
}

fn snapshot(a: *const Account) struct { [types.currency_count]i64, u32, u32, u16, u64 } {
    return .{ a.wallet, a.stack_len, a.flag_len, a.ledger.len, a.ledger.next_seq };
}

test "apply and spend write receipts and ledger rows" {
    var a = try newAccount();
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    try grant.apply(&a, client, &.{ .currency(gold, 500), .{ .kind = .shards, .id = 3, .amount = 20 } }, src, &r);
    try testing.expectEqual(@as(i64, 500), a.currency(gold));
    try testing.expectEqual(@as(i64, 20), a.balance(.shards, 3));
    try testing.expectEqual(@as(usize, 2), r.lines().len);
    try testing.expectEqual(src, r.source);

    try grant.spend(&a, client, &.{.currency(gold, 120)}, src, &r);
    try testing.expectEqual(@as(i64, 380), a.currency(gold));
    try testing.expectEqual(@as(i64, -120), r.lines()[0].amount);
    const row = a.ledger.last().?;
    try testing.expectEqual(@as(i64, -120), row.delta);
    try testing.expectEqual(@as(i64, 380), row.after);
    try testing.expectEqual(@as(u64, 3), row.seq);
}

test "a failing line changes nothing" {
    var a = try newAccount();
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    try grant.apply(&a, client, &.{.currency(gold, 100)}, src, &r);
    const before = snapshot(&a);
    try testing.expectError(error.Insufficient, grant.spend(&a, client, &.{ .currency(gold, 50), .currency(.materials, 1) }, src, &r));
    try testing.expectError(error.InvalidLine, grant.apply(&a, client, &.{ .currency(gold, 5), .currency(gold, 0) }, src, &r));
    try testing.expectError(error.InvalidLine, grant.apply(&a, client, &.{.{ .kind = .currency, .id = 9, .amount = 1 }}, src, &r));
    try testing.expectError(error.InvalidLine, grant.apply(&a, client, &.{.{ .kind = .hero_xp, .id = 1, .amount = 1 }}, src, &r));
    try testing.expectError(error.InvalidLine, grant.apply(&a, client, &.{.{ .kind = .hero, .id = 1, .amount = 2 }}, src, &r));
    try testing.expectError(error.InvalidLine, grant.spend(&a, client, &.{.{ .kind = .hero, .id = 1, .amount = 1 }}, src, &r));
    try testing.expectError(error.InvalidItem, grant.apply(&a, client, &.{.{ .kind = .gear, .id = 1, .amount = 1 }}, src, &r)); // no body
    try testing.expectError(error.Overflow, grant.apply(&a, client, &.{ .currency(gold, 1), .currency(gold, std.math.maxInt(i64)) }, src, &r));
    try testing.expectEqual(before, snapshot(&a));
}

test "gems are server-authoritative" {
    var a = try newAccount();
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    try testing.expectError(error.ServerAuthoritative, grant.apply(&a, client, &.{.currency(.gems, 10)}, src, &r));
    try testing.expectError(error.ServerAuthoritative, grant.spend(&a, client, &.{.currency(.gems, 10)}, src, &r));
    try grant.apply(&a, server, &.{.currency(.gems, 10)}, src, &r);
    try grant.spend(&a, server, &.{.currency(.gems, 4)}, src, &r);
    try testing.expectEqual(@as(i64, 6), a.currency(.gems));

    grant.syncPremium(&a, 50);
    try testing.expectEqual(@as(i64, 50), a.currency(.gems));
    try testing.expectEqual(@as(i64, 44), a.ledger.last().?.delta);
}

test "flags: duplicates are reported in order, revokes of unowned are no-ops" {
    var a = try newAccount();
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    // A ten-recruit with two copies of a new Legendary, and an entitlement already owned.
    try grant.apply(&a, client, &.{.{ .kind = .entitlement, .id = 1, .amount = 1 }}, src, &r);
    const bundle = [_]Line{
        .{ .kind = .hero, .id = 7, .amount = 1 },
        .{ .kind = .hero, .id = 7, .amount = 1 },
        .{ .kind = .entitlement, .id = 1, .amount = 1 },
    };
    var outcomes: [3]types.Outcome = undefined;
    try grant.preview(&a, client, &bundle, &outcomes);
    try testing.expectEqualSlices(types.Outcome, &.{ .applied, .already_owned, .already_owned }, &outcomes);

    try grant.apply(&a, client, &bundle, src, &r);
    for (r.lines(), outcomes) |l, o| try testing.expectEqual(o, l.outcome);
    try testing.expectEqual(@as(i64, 0), r.lines()[1].amount);
    try testing.expect(a.owns(.hero, 7));
    try testing.expectEqual(types.Outcome.already_owned, a.ledger.last().?.outcome);

    try grant.apply(&a, client, &.{ .{ .kind = .entitlement, .id = 1, .amount = -1 }, .{ .kind = .entitlement, .id = 2, .amount = -1 } }, src, &r);
    try testing.expect(!a.owns(.entitlement, 1));
    try testing.expectEqual(types.Outcome.applied, r.lines()[0].outcome);
    try testing.expectEqual(@as(i64, -1), r.lines()[0].amount);
    try testing.expectEqual(types.Outcome.not_owned, r.lines()[1].outcome);
}

test "capacity is checked before commit" {
    var a = try Account.init(testing.allocator, .{ .stacks = 2, .flags = 1 });
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    const before = snapshot(&a);
    try testing.expectError(error.CapacityExceeded, grant.apply(&a, client, &.{
        .{ .kind = .runes, .id = 1, .amount = 1 },
        .{ .kind = .runes, .id = 2, .amount = 1 },
        .{ .kind = .runes, .id = 3, .amount = 1 },
    }, src, &r));
    try testing.expectError(error.CapacityExceeded, grant.apply(&a, client, &.{
        .{ .kind = .cosmetic, .id = 1, .amount = 1 },
        .{ .kind = .cosmetic, .id = 2, .amount = 1 },
    }, src, &r));
    // A no-op revoke before a grant of the same flag still needs the slot.
    try testing.expectError(error.CapacityExceeded, grant.apply(&a, client, &.{
        .{ .kind = .cosmetic, .id = 1, .amount = -1 },
        .{ .kind = .cosmetic, .id = 1, .amount = 1 },
        .{ .kind = .cosmetic, .id = 2, .amount = 1 },
    }, src, &r));
    try testing.expectEqual(before, snapshot(&a));
    // A revoke frees its slot for a later line.
    try grant.apply(&a, client, &.{.{ .kind = .cosmetic, .id = 1, .amount = 1 }}, src, &r);
    try grant.apply(&a, client, &.{ .{ .kind = .cosmetic, .id = 1, .amount = -1 }, .{ .kind = .cosmetic, .id = 2, .amount = 1 } }, src, &r);
    try testing.expect(a.owns(.cosmetic, 2));
    // The same key twice needs one slot.
    try grant.apply(&a, client, &.{ .{ .kind = .runes, .id = 1, .amount = 1 }, .{ .kind = .runes, .id = 1, .amount = 2 } }, src, &r);
    try testing.expectEqual(@as(i64, 3), a.balance(.runes, 1));
}

test "open spends one token and grants the choice atomically" {
    var a = try newAccount();
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    const selector: u32 = 40;
    const choice = [_]Line{.{ .kind = .shards, .id = 12, .amount = 30 }};
    try testing.expectError(error.Insufficient, grant.open(&a, client, selector, &choice, .{ .tag = .token_open }, &r));
    try testing.expectEqual(@as(i64, 0), a.balance(.shards, 12));

    try grant.apply(&a, client, &.{.{ .kind = .token, .id = selector, .amount = 1 }}, src, &r);
    try grant.open(&a, client, selector, &choice, .{ .tag = .token_open }, &r);
    try testing.expectEqual(@as(i64, 0), a.balance(.token, selector));
    try testing.expectEqual(@as(i64, 30), a.balance(.shards, 12));
    try testing.expectEqual(@as(usize, 2), r.lines().len);
    try testing.expectEqual(@as(i64, -1), r.lines()[0].amount);
}

test "server receipts apply once, in order" {
    var a = try newAccount();
    defer a.deinit(testing.allocator);
    var out: types.Receipt = .{};
    var r1: types.Receipt = .{ .source = .{ .tag = .offer, .ref = 5 }, .server_seq = 1 };
    r1.buf[0] = .{ .kind = .currency, .id = @intFromEnum(types.Currency.gems), .amount = 300 };
    r1.buf[1] = .{ .kind = .entitlement, .id = 2, .amount = 1 };
    r1.buf[2] = .{ .kind = .cosmetic, .id = 4, .amount = 0, .outcome = .already_owned };
    r1.len = 3;
    try testing.expectEqual(grant.ServerApply.applied, try grant.applyServer(&a, &r1, &out));
    try testing.expectEqual(@as(i64, 300), a.currency(.gems));
    try testing.expect(a.owns(.entitlement, 2));
    try testing.expectEqual(@as(u64, 1), out.server_seq);
    try testing.expectEqual(@as(usize, 2), out.lines().len);

    try testing.expectEqual(grant.ServerApply.already_applied, try grant.applyServer(&a, &r1, &out));
    try testing.expectEqual(@as(i64, 300), a.currency(.gems));

    var r3 = r1;
    r3.server_seq = 3;
    try testing.expectError(error.Gap, grant.applyServer(&a, &r3, &out));

    // A refused receipt (a client-owned stack below zero) changes nothing and keeps the seq.
    var r2: types.Receipt = .{ .source = .{ .tag = .banner }, .server_seq = 2 };
    r2.buf[0] = .{ .kind = .currency, .id = @intFromEnum(types.Currency.gems), .amount = -350 };
    r2.buf[1] = .{ .kind = .runes, .id = 1, .amount = -1 };
    r2.len = 2;
    try testing.expectError(error.Insufficient, grant.applyServer(&a, &r2, &out));
    try testing.expectEqual(@as(u64, 1), a.server_seq);
    try testing.expectEqual(@as(i64, 300), a.currency(.gems));

    // The Gem mirror follows the server below zero; out may alias the receipt.
    r2.len = 1;
    try testing.expectEqual(grant.ServerApply.applied, try grant.applyServer(&a, &r2, &r2));
    try testing.expectEqual(@as(i64, -50), a.currency(.gems));
    try testing.expectEqual(@as(u64, 2), a.server_seq);
    try testing.expectEqual(@as(u64, 2), r2.server_seq);

    var bad: types.Receipt = .{ .server_seq = 3 };
    bad.len = types.max_receipt_lines + 1;
    try testing.expectError(error.TooManyLines, grant.applyServer(&a, &bad, &out));
    grant.syncPremium(&a, -20);
    try testing.expectEqual(@as(i64, -20), a.currency(.gems));
    // A negative mirror (a clawback) blocks Gem spending: refused, not asserted, on client and server alike.
    var outcomes: [1]types.Outcome = undefined;
    try testing.expectError(error.ServerAuthoritative, grant.preview(&a, client, &.{.currency(.gems, 1)}, &outcomes));
    try testing.expectError(error.Insufficient, grant.spend(&a, server, &.{.currency(.gems, 1)}, src, &out));
    try grant.apply(&a, server, &.{.currency(.gems, 25)}, src, &out);
    try testing.expectEqual(@as(i64, 5), a.currency(.gems));
}

test "grow keeps rows and raises capacity" {
    var a = try Account.init(testing.allocator, .{ .stacks = 1, .flags = 1 });
    defer a.deinit(testing.allocator);
    var r: types.Receipt = .{};
    try grant.apply(&a, client, &.{ .{ .kind = .shards, .id = 5, .amount = 3 }, .{ .kind = .hero, .id = 1, .amount = 1 } }, src, &r);
    try testing.expectError(error.CapacityExceeded, grant.apply(&a, client, &.{.{ .kind = .shards, .id = 2, .amount = 1 }}, src, &r));
    try a.grow(testing.allocator, .{ .stacks = 4, .flags = 3 });
    try grant.apply(&a, client, &.{ .{ .kind = .shards, .id = 2, .amount = 1 }, .{ .kind = .hero, .id = 0, .amount = 1 } }, src, &r);
    try testing.expectEqual(@as(i64, 3), a.balance(.shards, 5));
    try testing.expectEqual(@as(i64, 1), a.balance(.shards, 2));
    try testing.expect(a.owns(.hero, 0) and a.owns(.hero, 1));
}

test "randomized bundles keep the ledger invariant and atomicity" {
    var a = try Account.init(testing.allocator, .{ .stacks = 6, .flags = 3 });
    defer a.deinit(testing.allocator);
    var rng = Rng.init(0xF2F2);
    var r: types.Receipt = .{};
    const kinds = [_]types.Kind{ .currency, .shards, .runes, .hero, .entitlement };
    for (0..4000) |_| {
        var bundle: [6]Line = undefined;
        const n = 1 + rng.below(6);
        for (bundle[0..n]) |*l| {
            const k = kinds[rng.below(kinds.len)];
            l.* = switch (types.holding(k)) {
                .wallet => .currency(@enumFromInt(rng.below(4)), 1 + rng.below(50)),
                .flag => .{ .kind = k, .id = rng.below(3), .amount = if (rng.below(2) == 0) 1 else -1 },
                else => .{ .kind = k, .id = rng.below(4), .amount = 1 + rng.below(50) },
            };
        }
        const before = snapshot(&a);
        const seq0 = a.ledger.next_seq;
        var bal0: [6]i64 = undefined;
        for (bundle[0..n], 0..) |l, i| bal0[i] = a.balance(l.kind, l.id);
        const res = if (rng.below(3) == 0) grant.spend(&a, client, bundle[0..n], src, &r) else grant.apply(&a, client, bundle[0..n], src, &r);
        res catch {
            try testing.expectEqual(before, snapshot(&a));
            continue;
        };
        try testing.expectEqual(seq0 + n, a.ledger.next_seq);
        // Per key: the deltas of this call's ledger rows (and receipt lines) sum to the balance change.
        for (bundle[0..n], 0..) |l, i| {
            var sum: i64 = 0;
            for (a.ledger.len - n..a.ledger.len) |j| {
                const row = a.ledger.at(j);
                if (row.kind == l.kind and row.id == l.id) sum += row.delta;
            }
            var rsum: i64 = 0;
            for (r.lines()) |rl| if (rl.kind == l.kind and rl.id == l.id) {
                rsum += rl.amount;
            };
            try testing.expectEqual(a.balance(l.kind, l.id) - bal0[i], sum);
            try testing.expectEqual(sum, rsum);
        }
    }
}
