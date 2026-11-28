//! Weekly brackets and guild goals (retention step 10): reward rules only.
//!
//! The server owns bracket grouping, guild membership, contribution and chat. This file holds the pure placement rule
//! and the pay-once guild chest. Neither game sets values at v1 (dsq's guild is phase 2): a game opts in with
//! `ladders.brackets` and `guild.goals`.
//!
//! - **Brackets** sit beside rating leagues, never replace them: groups of `size`, the top `promote` move up, the
//!   bottom `demote` move down.
//! - **Guild chests:** each threshold the guild's score reaches in a period opens a chest for every member whose
//!   contribution is at least `min_contribution`. Chests are cosmetics only (schema check), so a guild never pays
//!   power or rank. The server pays the period's chests at its close; a call during the period pays early.
//!
//! State is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md) and written only after the
//! grant succeeds.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;

pub const Error = types.Error || error{
    /// No threshold reached and unpaid.
    NothingToPay,
    /// The member's contribution is below the goal's minimum.
    BelowMinimum,
    /// A period older than the one the state holds.
    Stale,
    /// The fills do not match the goal's holes.
    InvalidFill,
};

// ---- Brackets ----

pub const Move = enum { promote, stay, demote };

/// The move for rank `rank` (1-based) of a bracket of `n` players. Promotion wins when a small bracket would overlap.
pub fn placement(b: *const schema.Bracket, rank: u32, n: u32) Move {
    std.debug.assert(rank >= 1 and rank <= n and n <= b.size);
    if (rank <= b.promote) return .promote;
    if (rank + b.demote > n) return .demote;
    return .stay;
}

// ---- Guild goals ----

pub const GuildState = struct {
    /// The period of `paid`; null for none.
    period: ?i64 = null,
    /// Thresholds paid in `period` (bit t).
    paid: u16 = 0,
};

/// The cosmetic holes in the goal, filled in order (threshold, then line).
pub fn holes(g: *const schema.GuildGoal) usize {
    var n: usize = 0;
    for (g.thresholds) |t| for (t.reward) |l| {
        n += @intFromBool(l.id == null);
    };
    return n;
}

/// Pays the member every threshold `score` reaches in `period` (`calendar.period(g.reset, ...)`) and not yet paid, in
/// one receipt `{ .guild_chest, index }`. Server authority: the server owns the score and the contribution.
pub fn payChests(g: *const schema.GuildGoal, index: usize, st: *GuildState, period: i64, score: u64, contribution: u32, fills: []const u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    std.debug.assert(g.thresholds.len <= schema.max_guild_thresholds); // schema.validate
    if (ctx.authority != .server) return error.ServerAuthoritative;
    if (fills.len != holes(g)) return error.InvalidFill;
    var next = st.*;
    if (next.period) |p| {
        if (period < p) return error.Stale;
        if (period > p) next = .{ .period = period };
    } else next.period = period;
    if (contribution < g.min_contribution) return error.BelowMinimum;
    var lines: [types.max_receipt_lines]Line = undefined;
    var n: usize = 0;
    var hole: usize = 0;
    for (g.thresholds, 0..) |t, k| {
        const bit = @as(u16, 1) << @intCast(k);
        const due = score >= t.score and next.paid & bit == 0;
        for (t.reward) |l| {
            const id = l.id orelse blk: {
                hole += 1;
                break :blk fills[hole - 1];
            };
            if (!due) continue;
            if (n == lines.len) return error.TooManyLines;
            lines[n] = .{ .kind = l.kind, .id = id, .amount = l.amount };
            n += 1;
        }
        if (due) next.paid |= bit;
    }
    if (n == 0) return error.NothingToPay;
    try grant.apply(acct, ctx, lines[0..n], .{ .tag = .guild_chest, .ref = index }, out);
    st.* = next;
}
