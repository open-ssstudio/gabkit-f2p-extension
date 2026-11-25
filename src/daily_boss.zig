//! Daily Boss rewards (brief §5.8, retention step 7b): participation, score tiers from the day's percentile, and the
//! weekly title.
//!
//! Attempts are a scored content allowance (`calendar.Allowance`, `scored = true`): server-issued seeds, the same seed
//! and normalized loaner loadout for everyone, no paid or ad refill. This module only pays. The server runs it:
//! participation pays Gems, and the tiers read every player's verified score.
//!
//! - **Participation:** the day's first completed scored attempt pays `participation`, once per UTC day.
//! - **Tiers:** at the day's close the server sorts the day's verified best scores, `thresholds` cuts them at each
//!   tier's `top_permille`, and `close` pays each player the highest tier reached. Ties at a cut all reach the tier.
//! - **Weekly title:** a player who reaches `weekly.tier` or higher on `weekly.days` days of one week gets the game's
//!   title, once per week.
//!
//! State is the server's (`State`, one per player); each call writes it only after its grant succeeds, and refuses a
//! day it has already paid, so a retried job never pays twice.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const calendar = @import("calendar.zig");
const idle = @import("idle.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const DailyBoss = schema.DailyBoss;

pub const Error = types.Error || error{
    AlreadyPaid,
    /// A participation day older than the window, or a close for a day before the last one closed. Not a payment:
    /// the caller must surface it (a job runner that reads it as success drops a reward).
    Stale,
};

/// Participation pays a late verdict for a seed up to this many days behind the newest one paid.
pub const participation_window = 8;

/// The UTC day index of `now` (an attempt belongs to the day its seed was issued).
pub fn dayOf(now: i64) i64 {
    return calendar.period(.per_day, now, .{}).?;
}

/// How many of `n` scores the best `permille` covers: ceil(n × permille / 1000), and at least 1 when `n > 0`. A server
/// that keeps a histogram rather than a sorted list cuts at this rank.
pub fn cutRank(n: u64, permille: u16) u64 {
    if (n == 0) return 0;
    return @max(1, (n * permille + 999) / 1000);
}

/// Each tier's threshold from the day's verified best scores, sorted descending (one per player who completed a
/// scored attempt). `out` holds one threshold per tier.
pub fn thresholds(cfg: *const DailyBoss, sorted_desc: []const u64, out: []u64) void {
    std.debug.assert(sorted_desc.len > 0 and out.len >= cfg.tiers.len);
    for (cfg.tiers, 0..) |t, k| out[k] = sorted_desc[cutRank(sorted_desc.len, t.top_permille) - 1];
}

/// The highest tier `best` reaches, or null.
pub fn tierOf(cfg: *const DailyBoss, thr: []const u64, best: u64) ?u8 {
    std.debug.assert(thr.len >= cfg.tiers.len);
    var tier: ?u8 = null;
    for (0..cfg.tiers.len) |k| {
        if (best >= thr[k]) tier = @intCast(k);
    }
    return tier;
}

pub const State = struct {
    /// The newest day participation paid, and the days paid in the window behind it (bit i: `participated - i`).
    participated: ?i64 = null,
    paid: u8 = 0,
    /// The last day `close` ran for this player.
    closed: ?i64 = null,
    /// The week (`per_week` period) `week_days` counts, the days in it at the weekly tier, and whether its title paid.
    week: ?i64 = null,
    week_days: u8 = 0,
    titled: bool = false,
};

/// Pays participation for `day`'s first completed scored attempt. `AlreadyPaid` for a later attempt that day. A verdict
/// that arrives after a newer day paid still pays, within `participation_window` days; older is `Stale`.
pub fn participate(cfg: *const DailyBoss, st: *State, day: i64, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    std.debug.assert(cfg.participation.len > 0); // a game without a Daily Boss never calls this
    var next = st.*;
    if (st.participated) |last| {
        if (day > last) {
            const shift = day - last;
            next.participated = day;
            next.paid = if (shift >= participation_window) 1 else (st.paid << @intCast(shift)) | 1;
        } else {
            const back = last - day;
            if (back >= participation_window) return error.Stale;
            const bit = @as(u8, 1) << @intCast(back);
            if (st.paid & bit != 0) return error.AlreadyPaid;
            next.paid |= bit;
        }
    } else {
        next.participated = day;
        next.paid = 1;
    }
    var lines: [schema.max_milestone_lines]Line = undefined;
    for (cfg.participation, 0..) |l, i| lines[i] = .{ .kind = l.kind, .id = l.id.?, .amount = l.amount };
    try grant.apply(acct, ctx, lines[0..cfg.participation.len], .{ .tag = .daily_boss, .ref = @bitCast(day) }, out);
    st.* = next;
}

/// Closes `day` for one player whose verified best score was `best`: pays the highest tier reached and, when this day
/// completes the week's count, `title` (the game's weekly title, a cosmetic line; null when it has none). Days close
/// in order: `AlreadyPaid` for the day last closed, `Stale` for an earlier one. Returns the tier reached. When nothing is due
/// it writes no receipt and leaves `out` untouched.
pub fn close(cfg: *const DailyBoss, st: *State, day: i64, best: u64, thr: []const u64, title: ?Line, acct: *Account, ctx: Ctx, out: *Receipt) Error!?u8 {
    if (st.closed) |d| {
        if (d == day) return error.AlreadyPaid;
        if (d > day) return error.Stale;
    }
    const tier = tierOf(cfg, thr, best);
    var next = st.*;
    next.closed = day;
    const week = calendar.period(.per_week, day * idle.day_s, .{}).?;
    if (next.week == null or next.week.? != week) {
        next.week = week;
        next.week_days = 0;
        next.titled = false;
    }
    var lines: [schema.max_milestone_lines + 1]Line = undefined;
    var n: usize = 0;
    if (tier) |k| for (cfg.tiers[k].reward) |l| {
        lines[n] = .{ .kind = l.kind, .id = l.id.?, .amount = l.amount };
        n += 1;
    };
    if (cfg.weekly) |w| if (tier != null and tier.? >= w.tier) {
        next.week_days += 1;
        if (next.week_days >= w.days and !next.titled) {
            next.titled = true;
            if (title) |t| {
                std.debug.assert(t.kind == .cosmetic and t.amount == 1); // content: the title is a cosmetic
                lines[n] = t;
                n += 1;
            }
        }
    };
    if (n > 0) try grant.apply(acct, ctx, lines[0..n], .{ .tag = .daily_boss_tier, .ref = @bitCast(day) }, out);
    st.* = next;
    return tier;
}
