//! Upgrade tracks (retention step 11): levels on cost curves, ranks in Shards and/or Essence, a level cap per rank,
//! and an opt-in reset.
//!
//! Heroes are one track, built from the signed `hero` block by `hero` (Gold and Hero XP per level, `rank_units` paid
//! in the hero's Shards or Essence at one unit each, no reset). Pets, mounts and artifacts are standard `tracks`
//! (none at v1). The skill tree is not a currency track: its points come from the level (`skillPoints`) and its
//! respec is free and refunds nothing.
//!
//! State is caller-owned per item (a proposed save module, blocked; see hub spec product/save-proposal.md) and written only after
//! the grant succeeds. Level-ups are client operations the server verifies by replaying the receipts.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const Track = schema.Track;
const max_costs = schema.max_track_costs;

pub const Error = types.Error || error{
    /// The target level or rank is not above the current one, or a reset would refund nothing.
    NothingToDo,
    /// The target level is past the current rank's cap.
    AtCap,
    /// Already at the last rank.
    MaxRank,
    /// The Shards and Essence do not sum to the rank's units, or use a payment the track does not allow.
    BadSplit,
    /// The track has no reset.
    ResetOff,
};

/// The hero track over the signed `hero` block (`schema.heroTrack`). `buf` must outlive the track. A game holding a
/// `standard.Loaded` uses `loaded.heroTrack()` instead, which lives as long as the economy.
pub fn hero(h: *const schema.Hero, buf: *[2]schema.TrackCost) Track {
    return schema.heroTrack(h, buf);
}

pub fn maxRank(t: *const Track) u8 {
    return @intCast(t.rank_units.len + 1);
}

/// The level cap at `rank`.
pub fn cap(t: *const Track, rank: u8) u16 {
    return @intCast(@min(t.max_level, @as(u32, t.level_cap_per_rank) * rank + t.level_cap_offset));
}

/// Each level cost summed over new levels from+1..to, in `level_cost` order.
pub fn levelCost(t: *const Track, from: u16, to: u16) [max_costs]i64 {
    std.debug.assert(from <= to and to <= t.max_level and t.level_cost.len <= max_costs); // checkTrack
    var sum: [max_costs]i64 = @splat(0);
    var l: i64 = from + 1;
    while (l <= to) : (l += 1) for (t.level_cost, 0..) |c, k| {
        sum[k] += c.curve.at(l); // checkTrack: the whole climb fits i64
    };
    return sum;
}

/// Units from rank `a` to rank `b` (`rank_units[i]` is new rank i + 2).
pub fn rankUnits(t: *const Track, a: u8, b: u8) i64 {
    std.debug.assert(a >= 1 and a <= b and b <= maxRank(t));
    var s: i64 = 0;
    var r: usize = a;
    while (r < b) : (r += 1) s += t.rank_units[r - 1];
    return s;
}

/// Skill points at `level`: one each `levels_per_point` levels, at most `max_points` (content values; dsq and
/// resss02: 4 and 15).
pub fn skillPoints(level: u16, levels_per_point: u16, max_points: u16) u16 {
    std.debug.assert(levels_per_point > 0);
    return @min(max_points, level / levels_per_point);
}

pub const State = struct {
    level: u16 = 1,
    rank: u8 = 1,
    /// Level costs paid, per `level_cost` entry; a reset refunds from these.
    paid: [max_costs]i64 = @splat(0),
    shards_paid: i64 = 0,
    essence_paid: i64 = 0,
};

/// Raises item `item` to level `to` in one receipt `{ .track_level, item }`, spending every level cost.
pub fn levelUp(t: *const Track, st: *State, item: u32, to: u16, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    if (to <= st.level) return error.NothingToDo;
    if (to > cap(t, st.rank)) return error.AtCap;
    const sum = levelCost(t, st.level, to);
    var lines: [max_costs]Line = undefined;
    var n: usize = 0;
    var next = st.*;
    for (t.level_cost, 0..) |c, k| {
        if (sum[k] == 0) continue;
        lines[n] = .{ .kind = c.kind, .id = c.id, .amount = sum[k] };
        n += 1;
        next.paid[k] = std.math.add(i64, next.paid[k], sum[k]) catch return error.Overflow;
    }
    std.debug.assert(n > 0); // checkTrack: every level costs something
    try grant.spend(acct, ctx, lines[0..n], .{ .tag = .track_level, .ref = item }, out);
    next.level = to;
    st.* = next;
}

/// Raises item `item` to rank `to`, paying the ranks' units as the player split them (`shards` of the item's Shards,
/// `essence` Essence), in one receipt `{ .track_rank, item }`. Keyed by the target, so a retried call is
/// `NothingToDo`, never a second rank.
pub fn rankUp(t: *const Track, st: *State, item: u32, to: u8, shards: u32, essence: u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    std.debug.assert(st.rank >= 1); // load check
    if (to <= st.rank) return error.NothingToDo;
    if (to > maxRank(t)) return error.MaxRank;
    const units = rankUnits(t, st.rank, to);
    if (@as(i64, shards) + essence != units) return error.BadSplit;
    if ((t.rank_pays == .shards and essence > 0) or (t.rank_pays == .essence and shards > 0)) return error.BadSplit;
    var lines: [2]Line = undefined;
    var n: usize = 0;
    if (shards > 0) {
        lines[n] = .{ .kind = .shards, .id = item, .amount = shards };
        n += 1;
    }
    if (essence > 0) {
        lines[n] = Line.currency(.essence, essence);
        n += 1;
    }
    try grant.spend(acct, ctx, lines[0..n], .{ .tag = .track_rank, .ref = item }, out);
    var next = st.*;
    next.rank = to;
    next.shards_paid += shards;
    next.essence_paid += essence;
    st.* = next;
}

/// Resets item `item` to level 1, rank 1, refunding ⌊paid × refund_permille / 1000⌋ of every cost and of the Shards
/// and Essence ranks took, in one receipt `{ .track_reset, item }`. `ResetOff` unless the track enables it.
pub fn reset(t: *const Track, st: *State, item: u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    const r: i64 = t.reset_refund_permille orelse return error.ResetOff;
    var lines: [max_costs + 2]Line = undefined;
    var n: usize = 0;
    for (t.level_cost, 0..) |c, k| {
        const a = refund(st.paid[k], r);
        if (a == 0) continue;
        lines[n] = .{ .kind = c.kind, .id = c.id, .amount = a };
        n += 1;
    }
    const sh = refund(st.shards_paid, r);
    if (sh > 0) {
        lines[n] = .{ .kind = .shards, .id = item, .amount = sh };
        n += 1;
    }
    const es = refund(st.essence_paid, r);
    if (es > 0) {
        lines[n] = Line.currency(.essence, es);
        n += 1;
    }
    if (n == 0) return error.NothingToDo;
    try grant.apply(acct, ctx, lines[0..n], .{ .tag = .track_reset, .ref = item }, out);
    st.* = .{};
}

/// ⌊paid × permille / 1000⌋ without overflow; never more than `paid` (permille ≤ 1000, checkTrack).
fn refund(paid: i64, permille: i64) i64 {
    return @intCast(@divFloor(@as(i128, paid) * permille, 1000));
}
