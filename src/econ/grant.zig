//! The one grant path: every currency, stack, flag and gear change goes through `apply`, `spend`, `exchange`, `open`
//! or `applyServer` (the `*Items` forms carry gear bodies). Each call validates the whole bundle against the running state first, then commits: a failure
//! changes nothing and writes no ledger row. Lines are evaluated in order, so a bundle granting the same flag twice
//! reports the second line `already_owned`, in `preview` and `apply` alike.

const std = @import("std");
const types = @import("types.zig");
const account = @import("account.zig");

const Account = account.Account;
const Line = types.Line;
const Ctx = types.Ctx;
const Source = types.Source;
const Receipt = types.Receipt;
const Outcome = types.Outcome;
const Error = types.Error;
const GearItem = types.GearItem;
const server_uid_bit = @import("gear.zig").server_uid_bit;
const gear = @import("gear.zig");

const Sign = enum { add, sub, signed };

const Pending = struct {
    kind: types.Kind,
    id: u32,
    key: u64,
    holding: types.Holding,
    /// Requested change.
    delta: i64,
    /// Change actually made (0 for a flag no-op).
    eff: i64 = 0,
    after: i64 = 0,
    outcome: Outcome = .applied,
    /// A stack key absent from the account, on its first line in the bundle.
    new_entry: bool = false,
    /// Gear: the body index (a +1 line), and whether the item sits in (or goes to) the overflow box.
    body: u8 = 0,
    in_overflow: bool = false,
    /// A Rune line the grant added to return a revoked item's sockets (not one of the caller's lines).
    returned: bool = false,
};

/// Which uid range a gear grant may use.
const UidRule = enum { client, server_receipt, any };

const Plan = struct {
    items: [types.max_receipt_lines]Pending = undefined,
    len: usize = 0,
    /// Server receipts: the Gem mirror follows the server even below zero; `syncPremium` reconciles it.
    gems_mirror: bool = false,
    uid_rule: UidRule = .client,
    bodies: []const GearItem = &.{},

    fn push(self: *Plan, ctx: Ctx, line: Line, sign: Sign) Error!void {
        if (self.len == types.max_receipt_lines) return error.TooManyLines;
        const h = types.holding(line.kind);
        switch (h) {
            .instance => {},
            .wallet => {
                if (line.id >= types.currency_count) return error.InvalidLine;
                if (line.id == @intFromEnum(types.Currency.gems) and ctx.authority == .client) return error.ServerAuthoritative;
            },
            .stack => if (line.kind == .hero_xp and line.id != 0) return error.InvalidLine,
            .flag => {},
        }
        const delta: i64 = switch (h) {
            .flag, .instance => switch (sign) {
                .sub => return error.InvalidLine,
                .add, .signed => if (line.amount == 1 or line.amount == -1) line.amount else return error.InvalidLine,
            },
            else => switch (sign) {
                .add => if (line.amount > 0) line.amount else return error.InvalidLine,
                .sub => if (line.amount > 0) -line.amount else return error.InvalidLine,
                .signed => if (line.amount != 0) line.amount else return error.InvalidLine,
            },
        };
        self.items[self.len] = .{ .kind = line.kind, .id = line.id, .key = account.key(line.kind, line.id), .holding = h, .delta = delta };
        self.len += 1;
    }

    /// Resolves every line against the account plus the earlier lines of the bundle. Pure.
    fn evaluate(self: *Plan, acct: *const Account) Error!void {
        if (self.bodies.len > types.max_receipt_items) return error.InvalidItem;
        var new_stacks: u32 = 0;
        // Commit runs in order, so the flag table must hold the peak occupancy, not just the final one.
        var flags_now: usize = acct.flag_len;
        var flags_peak: usize = acct.flag_len;
        // Gear decides inventory or overflow per line, in commit order.
        var gear_now: usize = acct.gear_len;
        var overflow_now: usize = acct.overflow_len;
        var used: std.StaticBitSet(types.max_receipt_items) = .empty;
        for (self.items[0..self.len], 0..) |*p, i| {
            var prior = acct.balance(p.kind, p.id);
            var seen = false;
            var prior_overflow = p.holding == .instance and acct.findOverflow(p.id) != null;
            for (self.items[0..i]) |q| if (q.key == p.key) {
                prior = q.after;
                seen = true;
                prior_overflow = q.in_overflow;
            };
            // One line per item a bundle: the socket checks and Rune returns read the held item.
            if (p.holding == .instance and seen) return error.InvalidItem;
            p.new_entry = !seen and p.holding == .stack and acct.findStack(p.key) == null;
            switch (p.holding) {
                .instance => {
                    if (p.delta == 1) {
                        if (prior == 1) return error.InvalidItem; // a uid is granted once
                        const in_server_range = p.id & server_uid_bit != 0;
                        switch (self.uid_rule) {
                            // A client uid must come from mintUid, so a replay mints the same ones.
                            .client => if (in_server_range or p.id >= acct.next_uid) return error.InvalidItem,
                            .server_receipt => if (!in_server_range) return error.InvalidItem,
                            .any => {},
                        }
                        const b = for (self.bodies, 0..) |body, bi| {
                            if (body.uid == p.id and !used.isSet(bi)) break bi;
                        } else return error.InvalidItem;
                        if (!wellFormed(&self.bodies[b])) return error.InvalidItem;
                        used.set(b);
                        p.body = @intCast(b);
                        if (gear_now < acct.gear.len) {
                            gear_now += 1;
                        } else if (overflow_now < acct.overflow.len) {
                            overflow_now += 1;
                            p.in_overflow = true;
                            p.outcome = .overflowed;
                        } else return error.CapacityExceeded;
                        p.eff = 1;
                    } else if (prior == 0) {
                        p.outcome = .not_owned;
                    } else {
                        // Its Runes would vanish; only a server revoke may take socketed gear.
                        if (self.uid_rule == .client and socketedHeld(acct, p.id)) return error.InvalidItem;
                        p.eff = -1;
                        p.in_overflow = prior_overflow;
                        if (prior_overflow) overflow_now -= 1 else gear_now -= 1;
                    }
                    p.after = prior + p.eff;
                },
                .flag => {
                    if (p.delta == 1 and prior == 1) {
                        p.outcome = .already_owned;
                    } else if (p.delta == -1 and prior == 0) {
                        p.outcome = .not_owned;
                    } else {
                        p.eff = p.delta;
                    }
                    p.after = prior + p.eff;
                    if (p.eff == 1) flags_now += 1 else if (p.eff == -1) flags_now -= 1;
                    flags_peak = @max(flags_peak, flags_now);
                },
                else => {
                    const after, const ov = @addWithOverflow(prior, p.delta);
                    if (ov != 0) return error.Overflow;
                    const mirror = self.gems_mirror and p.kind == .currency and p.id == @intFromEnum(types.Currency.gems);
                    if (after < 0 and !mirror) return error.Insufficient;
                    p.eff = p.delta;
                    p.after = after;
                    if (p.new_entry) new_stacks += 1;
                },
            }
        }
        if (acct.stack_len + new_stacks > acct.stack_keys.len) return error.CapacityExceeded;
        if (flags_peak > acct.flag_keys.len) return error.CapacityExceeded;
        if (used.count() != self.bodies.len) return error.InvalidItem; // every body belongs to a +1 line
    }

    fn commit(self: *const Plan, acct: *Account, ctx: Ctx, src: Source, out: *Receipt) void {
        out.* = .{ .source = src, .rules = ctx.rules };
        for (self.items[0..self.len]) |p| {
            switch (p.holding) {
                .wallet => acct.wallet[p.id] = p.after,
                .stack => if (acct.findStack(p.key)) |i| {
                    acct.stack_counts[i] = p.after;
                } else acct.insertStack(p.key, p.after),
                .flag => if (p.eff == 1) acct.insertFlag(p.key) else if (p.eff == -1) acct.removeFlag(p.key),
                .instance => if (p.eff == 1) {
                    acct.insertGear(self.bodies[p.body], p.in_overflow);
                    out.item_buf[out.items_len] = self.bodies[p.body];
                    out.items_len += 1;
                } else if (p.eff == -1) {
                    _ = acct.removeGear(p.id);
                },
            }
            acct.ledger.append(.{ .seq = 0, .source = src, .kind = p.kind, .id = p.id, .delta = p.eff, .after = p.after, .outcome = p.outcome });
            out.buf[out.len] = .{ .kind = p.kind, .id = p.id, .amount = p.eff, .outcome = p.outcome };
            out.len += 1;
        }
    }
};

/// A body the grant can hold: within the fixed arrays, unused sockets empty, not equipped, `transferred <= level`.
/// The level's bound against the upgrade rows is the Forge's (grant has no config).
fn wellFormed(b: *const GearItem) bool {
    if (b.uid == 0 or b.affix_len > gear.max_affixes or b.socket_count > gear.max_sockets) return false;
    if (b.transferred > b.level or b.hero != null) return false;
    for (b.sockets[b.socket_count..]) |s| if (s != null) return false;
    return true;
}

fn heldItem(acct: *const Account, uid: u32) ?*const GearItem {
    if (acct.findGear(uid)) |i| return &acct.gear[i];
    if (acct.findOverflow(uid)) |i| return &acct.overflow[i];
    return null;
}

fn socketedHeld(acct: *const Account, uid: u32) bool {
    return if (heldItem(acct, uid)) |it| it.socketed() else false;
}

/// Pushes the gain lines. Under server authority a gear `-1` of a held item first returns its socketed Runes as
/// `+1` lines, in the same receipt, so a revoke never takes earned Runes. A signed server receipt already carries
/// those lines (the server made them this way), so it is not expanded again.
fn pushGain(plan: *Plan, acct: *const Account, ctx: Ctx, gain: []const Line, sign: Sign) Error!void {
    for (gain) |l| {
        if (plan.uid_rule == .any and l.kind == .gear and l.amount == -1) {
            if (heldItem(acct, l.id)) |it| for (it.sockets[0..it.socket_count]) |s| if (s) |rune| {
                try plan.push(ctx, .{ .kind = .runes, .id = rune, .amount = 1 }, .add);
                plan.items[plan.len - 1].returned = true;
            };
        }
        try plan.push(ctx, l, sign);
    }
}



fn run(acct: *Account, ctx: Ctx, cost: []const Line, gain: []const Line, items_in: []const GearItem, gain_sign: Sign, src: Source, out: *Receipt) Error!void {
    if (items_in.len > types.max_receipt_items) return error.InvalidItem;
    var copy: [types.max_receipt_items]GearItem = undefined; // `items_in` may point into `out.item_buf`
    @memcpy(copy[0..items_in.len], items_in);
    const items = copy[0..items_in.len];
    var plan: Plan = .{
        .gems_mirror = gain_sign == .signed,
        .uid_rule = if (gain_sign == .signed) .server_receipt else if (ctx.authority == .server) .any else .client,
        .bodies = items,
    };
    for (cost) |l| try plan.push(ctx, l, .sub);
    try pushGain(&plan, acct, ctx, gain, gain_sign);
    try plan.evaluate(acct);
    plan.commit(acct, ctx, src, out);
}

/// Grants a bundle. Stack and wallet amounts are > 0; a flag line is +1 (grant) or -1 (revoke, e.g. a refund).
pub fn apply(acct: *Account, ctx: Ctx, bundle: []const Line, src: Source, out: *Receipt) Error!void {
    return run(acct, ctx, &.{}, bundle, &.{}, .add, src, out);
}

/// `apply` with gear: each `{gear, uid, +1}` line takes its body from `items` (one body per line, no extras); a
/// `-1` line removes the item. Under client authority uids come from `Account.mintUid`. A full inventory sends the
/// item to the overflow box (`overflowed`); only a full box is `CapacityExceeded`.
pub fn applyItems(acct: *Account, ctx: Ctx, bundle: []const Line, items: []const GearItem, src: Source, out: *Receipt) Error!void {
    return run(acct, ctx, &.{}, bundle, items, .add, src, out);
}

/// What `apply` would do, line by line, without changing anything. A caller that converts duplicates (the offer
/// layer to Gems at the pack rate, recruits and milestones to Shards) swaps each `already_owned` line for its
/// conversion and then calls `apply` once.
pub fn preview(acct: *const Account, ctx: Ctx, bundle: []const Line, outcomes: []Outcome) Error!void {
    return previewItems(acct, ctx, bundle, &.{}, outcomes);
}

/// `preview` with gear bodies. A purchase flow refuses checkout on an `overflowed` line.
pub fn previewItems(acct: *const Account, ctx: Ctx, bundle: []const Line, items: []const GearItem, outcomes: []Outcome) Error!void {
    std.debug.assert(outcomes.len >= bundle.len);
    var plan: Plan = .{ .uid_rule = if (ctx.authority == .server) .any else .client, .bodies = items };
    try pushGain(&plan, acct, ctx, bundle, .add);
    try plan.evaluate(acct);
    var i: usize = 0;
    for (plan.items[0..plan.len]) |p| if (!p.returned) {
        outcomes[i] = p.outcome;
        i += 1;
    };
}

/// Spends a cost bundle (amounts > 0, no flags). `Insufficient` if any line would go below zero.
pub fn spend(acct: *Account, ctx: Ctx, cost: []const Line, src: Source, out: *Receipt) Error!void {
    return run(acct, ctx, cost, &.{}, &.{}, .add, src, out);
}

/// Spends `cost` and grants `gain` in one commit; the gain is evaluated after the cost.
pub fn exchange(acct: *Account, ctx: Ctx, cost: []const Line, gain: []const Line, src: Source, out: *Receipt) Error!void {
    return run(acct, ctx, cost, gain, &.{}, .add, src, out);
}

/// `exchange` with gear bodies for the gain (a Gear Banner pull, an offer with gear).
pub fn exchangeItems(acct: *Account, ctx: Ctx, cost: []const Line, gain: []const Line, items: []const GearItem, src: Source, out: *Receipt) Error!void {
    return run(acct, ctx, cost, gain, items, .add, src, out);
}

/// Opens one token (a selector, skip or box): spends it and grants `gain`, the lines the token's content row
/// yields for the player's choice. The choice set is content, frozen once the token id ships.
pub fn open(acct: *Account, ctx: Ctx, token_id: u32, gain: []const Line, src: Source, out: *Receipt) Error!void {
    const cost = [_]Line{.{ .kind = .token, .id = token_id, .amount = 1 }};
    return run(acct, ctx, &cost, gain, &.{}, .add, src, out);
}

pub const ServerApply = enum {
    applied,
    /// The receipt's seq is at or below the last applied one: already applied, nothing changed. Not a failure: an
    /// IAP duplicate returns its original receipt and lands here.
    already_applied,
};

/// Applies a server receipt on the client, exactly once and in order. Lines are signed (the server may have spent
/// and granted); Gem lines are allowed here because the server made them. Lines with amount 0 (the server's own
/// `already_owned`/`not_owned`) change nothing. `error.Gap`: an earlier receipt is missing; refetch from
/// `acct.server_seq + 1`.
///
/// The server already committed the receipt, so a refusal here blocks every later one until fixed:
/// `CapacityExceeded` means grow the account (`Account.grow`) and retry; `Insufficient` on a client-owned stack is a
/// state divergence to report and resync. The Gem mirror never refuses: it follows the server, even below zero.
/// `out` may alias `receipt`.
pub fn applyServer(acct: *Account, receipt: *const Receipt, out: *Receipt) (Error || error{Gap})!ServerApply {
    const seq = receipt.server_seq;
    if (seq <= acct.server_seq) return .already_applied;
    if (seq != acct.server_seq + 1) return error.Gap;
    if (receipt.len > types.max_receipt_lines) return error.TooManyLines;
    if (receipt.items_len > types.max_receipt_items) return error.InvalidItem;
    const items_n = receipt.items_len;
    const bodies: [types.max_receipt_items]GearItem = receipt.item_buf; // out may alias receipt
    var gain: [types.max_receipt_lines]Line = undefined;
    var n: usize = 0;
    for (receipt.lines()) |l| if (l.amount != 0) {
        gain[n] = .{ .kind = l.kind, .id = l.id, .amount = l.amount };
        n += 1;
    };
    const ctx: Ctx = .{ .authority = .server, .rules = receipt.rules };
    const source = receipt.source;
    try run(acct, ctx, &.{}, gain[0..n], bodies[0..items_n], .signed, source, out);
    out.server_seq = seq;
    acct.server_seq = seq;
    return .applied;
}

/// Sets the Gem mirror to the server's balance (boot or refetch). The ledger records the difference. The server may
/// report a negative balance (a chargeback); the mirror shows it as is.
pub fn syncPremium(acct: *Account, balance: i64) void {
    const gi = @intFromEnum(types.Currency.gems);
    const delta = balance -| acct.wallet[gi]; // server values: saturate rather than trap
    if (delta == 0) return;
    acct.wallet[gi] = balance;
    acct.ledger.append(.{ .seq = 0, .source = .{ .tag = .server }, .kind = .currency, .id = gi, .delta = delta, .after = balance, .outcome = .applied });
}
