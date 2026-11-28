//! Pass engine (brief §5.6, retention step 8): a season pass or an event's milestone track.
//!
//! A standard pass fixes its tiers, points per tier, tracks, per-tier rewards and its point sources. Points come only
//! from the sources it lists (a quest set's claim, Daily Boss participation), read off settled receipts, so Gems,
//! ads and purchases never buy points. Tier skips are tokens (Deluxe's ten).
//!
//! - **Tracks:** a free track is open to everyone; a paid track (premium, deluxe) opens when the caller says the
//!   player owns its entitlement for the period (one entitlement per season id, so the store's `Owned` rule holds).
//! - **Claim:** pays every reached, unclaimed tier of every open track in one receipt, so buying premium late pays
//!   every tier already reached.
//! - **Period end:** a new period refuses every call with `Unsettled` until `settle` has paid the ended period's
//!   reached, unclaimed tiers (to mail). Nothing earned is lost silently.
//! - **Holes:** a reward line with no id (an outfit, a frame) is filled by the period's content, one id per hole in
//!   order (track, then tier, then line).
//!
//! State is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md) and written only after the
//! grant succeeds.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const calendar = @import("calendar.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const Pass = schema.Pass;
const max_tracks = schema.max_pass_tracks;

pub const Error = types.Error || error{
    NothingToClaim,
    /// The stored period has ended: `settle` it first.
    Unsettled,
    /// `settle` on a period that is still running.
    NotEnded,
    /// A `per_event` or `per_season` pass with no event or season running (scope key 0).
    NotRunning,
    /// The fills do not match the pass's holes.
    InvalidFill,
    /// A skip past the last tier (skips never buy overflow chests).
    SkipPastEnd,
};

pub fn find(passes: *const schema.Passes, id: []const u8) ?usize {
    for (passes.list, 0..) |p, i| if (std.mem.eql(u8, p.id, id)) return i;
    return null;
}

/// The number of holes the period's content fills.
pub fn holes(p: *const Pass) usize {
    var n: usize = 0;
    for (p.tracks) |t| for (t.rewards) |r| for (r.reward) |l| {
        n += @intFromBool(l.id == null);
    };
    return n;
}

/// The tier `points` reaches, 0..tiers.
pub fn tierAt(p: *const Pass, points: u32) u16 {
    return @intCast(@min(p.tiers, points / p.points_per_tier));
}

/// Points a settled receipt earns on this pass: its source must be one the pass lists (0 for anything else), times
/// `paid`, the payments it holds (`quests.claim`'s return, owed milestones included; 1 for Daily Boss participation).
pub fn pointsFor(p: *const Pass, quests: *const schema.Quests, src: types.Source, paid: u32) u32 {
    for (p.sources) |s| switch (s.from) {
        .quest => if (src.tag == .quest and src.ref < quests.sets.len and std.mem.eql(u8, quests.sets[src.ref].id, s.set.?)) return s.points *| paid,
        .daily_boss => if (src.tag == .daily_boss) return s.points *| paid,
    };
    return 0;
}

pub const Facts = struct {
    now: i64,
    scope: calendar.Scope = .{},
    /// Bit k: the player owns paid track k's entitlement for the period (for `settle`, the ended period). Free
    /// tracks ignore it.
    owned: u8 = 0,
    /// The running period's start and length (the season row, the event window), for `catch_up`'s even curve; null
    /// gives no catch-up bonus.
    period: ?struct { start: i64, days: u16 } = null,
};

pub const State = struct {
    period: ?i64 = null,
    points: u32 = 0,
    /// Per track, the tiers claimed (bit t-1 for tier t).
    claimed: [max_tracks]u64 = @splat(0),
    /// Overflow chests claimed.
    chests: u32 = 0,
};

/// The state aligned to the running period, or `Unsettled` when its period has ended.
fn begin(p: *const Pass, st: State, f: Facts) Error!State {
    const per = calendar.period(p.reset, f.now, f.scope).?; // validate() allows per_season, per_event, once
    if (p.reset != .once and per == 0) return error.NotRunning;
    if (st.period) |cur| {
        if (cur != per) return error.Unsettled;
        return st;
    }
    var next = st;
    next.period = per;
    return next;
}

/// Adds points from a listed source (`pointsFor` of a settled receipt). Commit the state in the same save as the
/// source receipt: the pass keeps no receipt ids, so a crash between them loses or doubles points. Settle an ended
/// period before granting anything whose points belong to the new one.
pub fn addPoints(p: *const Pass, st: *State, amount: u32, f: Facts) Error!void {
    var next = try begin(p, st.*, f);
    next.points = withCatchUp(p, next.points, amount, f);
    st.* = next;
}

/// The even season curve's tier at `f.now`: tiers × elapsed / length.
pub fn curveTier(p: *const Pass, f: Facts) u16 {
    const per = f.period orelse return 0;
    if (per.days == 0 or f.now <= per.start) return 0;
    const total: u64 = @as(u64, per.days) * 86_400;
    const elapsed: u64 = @min(total, @as(u64, @intCast(f.now - per.start)));
    return @intCast(@as(u64, p.tiers) * elapsed / total);
}

/// `points + amount`, plus the catch-up bonus while the player is more than `behind_tiers` below the curve; the bonus
/// never lifts the total past the curve's points.
fn withCatchUp(p: *const Pass, points: u32, amount: u32, f: Facts) u32 {
    const base = points +| amount;
    const c = p.catch_up orelse return base;
    const curve = curveTier(p, f);
    if (@as(u32, tierAt(p, points)) + c.behind_tiers >= curve) return base;
    const bonus: u32 = @intCast(@as(u64, amount) * c.bonus_permille / 1000);
    const ceiling = @as(u32, curve) * p.points_per_tier; // schema: tiers × points_per_tier fits u32
    return @max(base, @min(base +| bonus, ceiling));
}

/// Pays every reached, unclaimed tier of every open track, and any overflow chests.
pub fn claim(p: *const Pass, index: usize, st: *State, f: Facts, fills: []const u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    var next = try begin(p, st.*, f);
    var lines: [types.max_receipt_lines]Line = undefined;
    const n = try due(p, &next, f.owned, fills, &lines);
    if (n == 0) return error.NothingToClaim;
    try grant.apply(acct, ctx, lines[0..n], .{ .tag = .pass, .ref = index }, out);
    st.* = next;
}

/// Pays the ended period's reached, unclaimed tiers (`f.owned` is the ended period's ownership; the caller mails the
/// receipt) and clears the state for the next period. With nothing due it writes no receipt.
pub fn settle(p: *const Pass, index: usize, st: *State, f: Facts, fills: []const u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    const ended = st.period orelse return;
    if (ended == calendar.period(p.reset, f.now, f.scope).?) return error.NotEnded;
    var next = st.*;
    var lines: [types.max_receipt_lines]Line = undefined;
    const n = try due(p, &next, f.owned, fills, &lines);
    if (n > 0) try grant.apply(acct, ctx, lines[0..n], .{ .tag = .pass, .ref = index }, out);
    st.* = .{};
}

/// Spends `count` skip tokens for `count` tiers. `SkipPastEnd` when that would pass the last tier, so the only points
/// past it are the player's own remainder within the tier.
pub fn skip(p: *const Pass, index: usize, st: *State, f: Facts, token: u32, count: u16, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    std.debug.assert(count > 0);
    var next = try begin(p, st.*, f);
    if (@as(u32, tierAt(p, next.points)) + count > p.tiers) return error.SkipPastEnd;
    next.points +|= @as(u32, count) * p.points_per_tier; // schema: tiers × points_per_tier fits u32
    try grant.spend(acct, ctx, &.{.{ .kind = .token, .id = token, .amount = count }}, .{ .tag = .pass, .ref = index }, out);
    st.* = next;
}

/// Lines due in `st` (marked claimed there): counted lines merged per (kind, id), flag and hole lines one each.
fn due(p: *const Pass, st: *State, owned: u8, fills: []const u32, lines: *[types.max_receipt_lines]Line) Error!usize {
    if (fills.len != holes(p)) return error.InvalidFill;
    const t = tierAt(p, st.points);
    const reached: u64 = if (t == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(t)) - 1;
    var n: usize = 0;
    var hole: usize = 0;
    for (p.tracks, 0..) |tr, k| {
        const open = !tr.paid or owned & (@as(u8, 1) << @intCast(k)) != 0;
        const now_due = if (open) reached & ~st.claimed[k] else 0;
        for (tr.rewards) |r| for (r.reward) |l| {
            const id = l.id orelse blk: {
                hole += 1;
                break :blk fills[hole - 1];
            };
            if (now_due & (@as(u64, 1) << @intCast(r.tier - 1)) == 0) continue;
            n = try add(lines, n, .{ .kind = l.kind, .id = id, .amount = l.amount });
        };
        st.claimed[k] |= now_due;
    }
    if (p.overflow) |o| {
        const end = @as(u32, p.tiers) * p.points_per_tier;
        const earned = if (st.points > end) (st.points - end) / o.points else 0;
        if (earned > st.chests) {
            const times: i64 = earned - st.chests;
            for (o.reward) |l| {
                const amount = std.math.mul(i64, l.amount, times) catch return error.Overflow;
                n = try add(lines, n, .{ .kind = l.kind, .id = l.id.?, .amount = amount });
            }
            st.chests = earned;
        }
    }
    return n;
}

fn add(lines: []Line, n: usize, l: Line) Error!usize {
    const h = types.holding(l.kind);
    if (h == .wallet or h == .stack) for (lines[0..n]) |*x| if (x.kind == l.kind and x.id == l.id) {
        x.amount = std.math.add(i64, x.amount, l.amount) catch return error.Overflow;
        return n;
    };
    if (n == lines.len) return error.TooManyLines;
    lines[n] = l;
    return n + 1;
}
