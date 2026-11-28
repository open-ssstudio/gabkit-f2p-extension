//! Duel ladder (brief §5.10, retention step 10): rating math and the pay-once duel rewards.
//!
//! The server owns matching, duel cards, replay and the once-a-day pair rule; only server-verified results reach this
//! file. Rewards are standard values (`economy.duels`, dsq DESIGN §10 Ward Duels):
//!
//! - **Daily wins:** the first `daily_wins.count` attack wins of a UTC day each pay `daily_wins.reward`. Defenses run
//!   unattended and never pay.
//! - **Weekly rollover:** at Monday 00:00 UTC the league held pays its `weekly` reward. Every rollover is a season
//!   checkpoint.
//! - **Season end:** the highest league held at any checkpoint, the season end included, pays its `frame`. The top
//!   ranks of each matchmaking band are a `duel` rank band (`event.payBand`, board = the season id, `State.banded`).
//!
//! State is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md) and written only after the
//! grant succeeds, so a retried job never pays twice.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const calendar = @import("calendar.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const Duels = schema.Duels;

pub const Error = types.Error || error{
    /// The game has no duels (`duels.enabled` false).
    Disabled,
    /// This result, week or season has already paid (or is older than one that has).
    AlreadyPaid,
    /// `seasonEnd` for a season while an earlier season's checkpoints are still unframed: seasons end in order.
    Unsettled,
    /// Season id 0: no season is running.
    NotRunning,
    /// The fills do not match the frame's holes.
    InvalidFill,
};

// ---- Rating ----

/// 10000 / (1 + 10^(25i / 400)): the weaker side's expected score at a gap of 25i points.
const expected_bp = [_]u16{ 5000, 4641, 4285, 3937, 3599, 3275, 2966, 2675, 2403, 2150, 1917, 1704, 1510, 1334, 1177, 1035, 909, 797, 698, 610, 532, 464, 405, 352, 307, 267, 232, 201, 175, 152, 132, 114, 99 };
const step = 25;
const max_gap = step * (expected_bp.len - 1);

/// The Elo expected score of a player rated `a` against `b`, in parts per 10,000: interpolated from a table, the gap
/// capped at 800. Integer math, so the client and the verifier agree.
pub fn expected(a: u32, b: u32) u16 {
    const gap: u32 = @min(if (a > b) a - b else b - a, max_gap);
    const i = gap / step;
    const lo: u32 = expected_bp[i];
    const weak: u32 = if (i + 1 == expected_bp.len) lo else lo - (lo - expected_bp[i + 1]) * (gap % step) / step;
    return @intCast(if (a >= b) 10_000 - weak else weak);
}

/// The rating after one duel: `rating + K × (won − expected)`, rounded half up, never below 0. Each side moves by
/// its own K (`k_attack` for the challenger, `k_defense` for the defender).
pub fn update(rating: u32, opponent: u32, won: bool, k: u16) u32 {
    const s: i64 = if (won) 10_000 else 0;
    const delta = @divFloor(@as(i64, k) * (s - expected(rating, opponent)) + 5_000, 10_000);
    return @intCast(@max(0, @as(i64, rating) + delta));
}

/// A new season's starting rating: start + (last − start) × carry / 1000, truncated toward the start.
pub fn seasonStart(d: *const Duels, last: u32) u32 {
    const start: i64 = d.start_rating;
    return @intCast(start + @divTrunc((@as(i64, last) - start) * d.carry_permille, 1000));
}

/// The league index for `rating`: the last league whose `min_rating` it reaches.
pub fn leagueOf(d: *const Duels, rating: u32) usize {
    std.debug.assert(d.leagues.len > 0 and d.leagues[0].min_rating == 0); // schema.validate
    var i: usize = 0;
    while (i + 1 < d.leagues.len and rating >= d.leagues[i + 1].min_rating) i += 1;
    return i;
}

// ---- Rewards ----

pub const State = struct {
    /// The last server result id `win` saw; ids increase per account.
    result: u64 = 0,
    /// The UTC day of `wins`.
    day: i64 = 0,
    wins: u8 = 0,
    /// The last week whose rollover paid.
    week: i64 = 0,
    /// The season the checkpoints below belong to; 0 for none.
    season: u32 = 0,
    /// The highest league index + 1 held at a checkpoint of `season`; 0 for none.
    best: u8 = 0,
    /// The last season whose frame paid.
    framed: u32 = 0,
    /// The last season board whose rank band paid (`event.payBand`).
    banded: u64 = 0,
};

/// Records server result `result` (an attack the player won) at `now`, the result's own server timestamp (not the
/// time of a retry). The first `daily_wins.count` of its UTC day each pay `daily_wins.reward` in one receipt
/// `{ .duel_win, result }`; returns whether it paid. The server applies a player's results strictly in id order and
/// retries a failed one before the next: a lower id than the last one seen is `AlreadyPaid`.
pub fn win(d: *const Duels, st: *State, result: u64, now: i64, acct: *Account, ctx: Ctx, out: *Receipt) Error!bool {
    if (!d.enabled) return error.Disabled;
    if (ctx.authority != .server) return error.ServerAuthoritative;
    if (result <= st.result) return error.AlreadyPaid;
    var next = st.*;
    next.result = result;
    const day = calendar.period(.per_day, now, .{}).?;
    if (next.day != day) {
        next.day = day;
        next.wins = 0;
    }
    const w = d.daily_wins;
    const pays = next.wins < w.count and w.reward.len > 0;
    if (pays) {
        var lines: [schema.max_milestone_lines]Line = undefined;
        try grant.apply(acct, ctx, fixedLines(w.reward, &lines), .{ .tag = .duel_win, .ref = result }, out);
        next.wins += 1;
    }
    st.* = next;
    return pays;
}

/// The Monday rollover ending `week` (`calendar.period(.per_week, t)` for any `t` in it), a week of `season`: pays the
/// league `rating` holds in one receipt `{ .duel_week, week }` (none when its `weekly` is empty) and records the
/// checkpoint. Weekly pay never waits on a frame: a rollover always pays, but counts as a checkpoint only while its
/// season is unframed and no other season's checkpoints await `seasonEnd`. Run a season's last rollover first.
pub fn rollover(d: *const Duels, st: *State, season: u32, week: i64, rating: u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    if (!d.enabled) return error.Disabled;
    if (ctx.authority != .server) return error.ServerAuthoritative;
    if (season == 0) return error.NotRunning;
    if (week <= st.week) return error.AlreadyPaid;
    const counts = season > st.framed and (st.season == 0 or st.season == season);
    const league = leagueOf(d, rating);
    var next = st.*;
    next.week = week;
    if (counts) {
        next.season = season;
        next.best = @max(next.best, @as(u8, @intCast(league + 1)));
    }
    const weekly = d.leagues[league].weekly;
    if (weekly.len > 0) {
        var lines: [schema.max_milestone_lines]Line = undefined;
        try grant.apply(acct, ctx, fixedLines(weekly, &lines), .{ .tag = .duel_week, .ref = @intCast(week) }, out);
    }
    st.* = next;
}

/// The frame holes of the league `seasonEnd` would pay.
pub fn frameHoles(d: *const Duels, st: *const State, season: u32, rating: u32) usize {
    if (!d.enabled) return 0;
    var h: usize = 0;
    for (d.leagues[frameLeague(d, st, season, rating)].frame) |l| h += @intFromBool(l.id == null);
    return h;
}

fn frameLeague(d: *const Duels, st: *const State, season: u32, rating: u32) usize {
    const held: usize = if (st.season == season and st.best > 0) st.best - 1 else 0;
    return @max(held, leagueOf(d, rating));
}

/// Ends `season` with the final `rating`: pays the frame of the highest league held at a checkpoint or now, in one
/// receipt `{ .duel_season, season }`, its holes filled from `fills` (`frameHoles`), and clears its checkpoints.
/// Seasons end in order; a season with no checkpoint (the next one's already began) pays on its final rating.
pub fn seasonEnd(d: *const Duels, st: *State, season: u32, rating: u32, fills: []const u32, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    if (!d.enabled) return error.Disabled;
    if (ctx.authority != .server) return error.ServerAuthoritative;
    if (season == 0) return error.NotRunning;
    if (season <= st.framed) return error.AlreadyPaid;
    if (st.season != 0 and st.season < season) return error.Unsettled;
    if (fills.len != frameHoles(d, st, season, rating)) return error.InvalidFill;
    const frame = d.leagues[frameLeague(d, st, season, rating)].frame;
    std.debug.assert(frame.len <= schema.max_milestone_lines); // schema.validate
    if (frame.len > 0) {
        var lines: [schema.max_milestone_lines]Line = undefined;
        var f: usize = 0;
        for (frame, 0..) |l, i| {
            const id = l.id orelse blk: {
                f += 1;
                break :blk fills[f - 1];
            };
            lines[i] = .{ .kind = l.kind, .id = id, .amount = l.amount };
        }
        try grant.apply(acct, ctx, lines[0..frame.len], .{ .tag = .duel_season, .ref = season }, out);
    }
    var next = st.*;
    if (next.season == season) {
        next.season = 0;
        next.best = 0;
    }
    next.framed = season;
    st.* = next;
}

/// Lines with fixed ids (schema.validate refuses holes in weekly and daily-win rewards).
fn fixedLines(src: []const schema.OfferLine, buf: *[schema.max_milestone_lines]Line) []const Line {
    std.debug.assert(src.len <= buf.len);
    for (src, 0..) |l, i| buf[i] = .{ .kind = l.kind, .id = l.id.?, .amount = l.amount };
    return buf[0..src.len];
}
