//! Timed privileges (retention step 12): the primitive only. No v1 values, and no offer sells one.
//!
//! A privilege is an entitlement held until `expires_at`, in its own table beside the account's flags. The flags, the
//! store's `Owned` rule and the per-season pass entitlement are unchanged: a permanent entitlement (Comfort Club) stays
//! a flag, and `holds` reads both. Extending an active privilege adds to its end; a lapsed one starts again from now.
//!
//! The table is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md), sized by the caller, and
//! server-written: each change carries the server's increasing operation id, so a retried change never applies twice.
//! A stipend, if one ever exists, mails every missed day up to the privilege's end (`owedDays`).

const std = @import("std");
const types = @import("econ/types.zig");
const idle = @import("idle.zig");
const Account = @import("econ/account.zig").Account;

const Ctx = types.Ctx;

pub const Error = error{
    ServerAuthoritative,
    /// This operation id is at or below the last one applied.
    AlreadyApplied,
    /// No free row: every row holds an active privilege.
    CapacityExceeded,
    /// A zero-length extension.
    InvalidLength,
    Overflow,
    /// `revoke` of an entitlement the table does not hold.
    NotHeld,
};

pub const Row = struct {
    entitlement: u32,
    /// Exclusive: held while `now < expires_at`.
    expires_at: i64,
};

pub const Table = struct {
    /// Caller-owned storage; `len` rows are in use, lapsed ones included until reused.
    rows: []Row,
    len: usize = 0,
    /// The last server operation id applied.
    last_op: u64 = 0,

    /// The row for `entitlement`, lapsed or not.
    fn find(self: *const Table, entitlement: u32) ?usize {
        for (self.rows[0..self.len], 0..) |r, i| if (r.entitlement == entitlement) return i;
        return null;
    }

    /// When `entitlement` lapses, or null when the table holds no row for it (a lapsed row returns its past end).
    pub fn expiry(self: *const Table, entitlement: u32) ?i64 {
        const i = self.find(entitlement) orelse return null;
        return self.rows[i].expires_at;
    }

    pub fn active(self: *const Table, entitlement: u32, now: i64) bool {
        const e = self.expiry(entitlement) orelse return false;
        return now < e;
    }

    /// Extends `entitlement` by `seconds`: from its current end while active, from `now` otherwise. Server operation
    /// `op` (ids increase per account). Returns the new end.
    pub fn extend(self: *Table, entitlement: u32, seconds: u32, now: i64, op: u64, ctx: Ctx) Error!i64 {
        if (ctx.authority != .server) return error.ServerAuthoritative;
        if (op <= self.last_op) return error.AlreadyApplied;
        if (seconds == 0) return error.InvalidLength;
        const slot: usize, const from: i64 = if (self.find(entitlement)) |i|
            .{ i, @max(now, self.rows[i].expires_at) }
        else if (self.len < self.rows.len)
            .{ self.len, now }
        else
            .{ self.lapsed(now) orelse return error.CapacityExceeded, now };
        const end = std.math.add(i64, from, seconds) catch return error.Overflow;
        self.rows[slot] = .{ .entitlement = entitlement, .expires_at = end };
        if (slot == self.len) self.len += 1;
        self.last_op = op;
        return end;
    }

    /// Ends `entitlement` now (a refund or chargeback), as server operation `op`.
    pub fn revoke(self: *Table, entitlement: u32, now: i64, op: u64, ctx: Ctx) Error!void {
        if (ctx.authority != .server) return error.ServerAuthoritative;
        if (op <= self.last_op) return error.AlreadyApplied;
        const i = self.find(entitlement) orelse return error.NotHeld;
        self.rows[i].expires_at = @min(self.rows[i].expires_at, now);
        self.last_op = op;
    }

    /// A lapsed row to reuse.
    fn lapsed(self: *const Table, now: i64) ?usize {
        for (self.rows[0..self.len], 0..) |r, i| if (r.expires_at <= now) return i;
        return null;
    }
};

/// Whether the player holds `entitlement` at `now`: owned as a permanent flag, or an active timed privilege.
pub fn holds(acct: *const Account, t: *const Table, entitlement: u32, now: i64) bool {
    return acct.owns(.entitlement, entitlement) or t.active(entitlement, now);
}

/// UTC days a daily stipend owes: each day after `last_paid_day` (an `idle.day` index) up to today, but none past the
/// privilege's last held day. Missed days are mailed, never lost, and never paid past the end.
pub fn owedDays(last_paid_day: i64, now: i64, expires_at: i64) u32 {
    const last_held = idle.day(expires_at - 1);
    const until = @min(idle.day(now), last_held);
    return if (until > last_paid_day) @intCast(@min(until - last_paid_day, std.math.maxInt(u32))) else 0;
}
