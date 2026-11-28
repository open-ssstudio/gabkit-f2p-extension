//! Shared time: limit periods (store limits, allowances, later quests and passes), the content season calendar and
//! daily-refill allowances (free entries, scored attempts, free claims).
//!
//! Allowance state is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md). There is no timed
//! regen and no Gem refill: both games rule out energy (hub spec product/meta-layer-proposal.md).

const std = @import("std");
const schema = @import("standard/schema.zig");
const idle = @import("idle.zig");

pub const Limit = schema.Limit;

/// The content ids a period may be keyed by.
pub const Scope = struct {
    /// The running content event (`per_event`).
    event: u32 = 0,
    /// The current season (`per_season`), from `Calendar.at`.
    season: u32 = 0,
};

/// The period `now` falls in, as a key for per-period counts; null for `none`. `once` is a single period (0).
pub fn period(limit: Limit, now: i64, scope: Scope) ?i64 {
    return switch (limit) {
        .none => null,
        .once => 0,
        .per_day => idle.day(now),
        .per_week => idle.week(now),
        .per_month => month(now),
        .per_event => scope.event,
        .per_season => scope.season,
    };
}

/// UTC calendar month as `year * 12 + month_index`.
pub fn month(now: i64) i64 {
    const d: u47 = @intCast(@max(0, idle.day(now)));
    const yd = (std.time.epoch.EpochDay{ .day = d }).calculateYearDay();
    const md = yd.calculateMonthDay();
    return @as(i64, yd.year) * 12 + (md.month.numeric() - 1);
}

// ---- Season calendar (content) ----

/// A season runs from `start` (UTC seconds) until the next row's start. Both games run 56-day seasons; the length is
/// content, not a standard key.
pub const Season = struct { id: u32, start: i64 };

pub const Calendar = struct {
    /// Ascending by start, unique ids. The last season runs until content adds the next.
    seasons: []const Season,

    pub fn validate(self: Calendar) error{InvalidCalendar}!void {
        for (self.seasons, 0..) |s, i| {
            if (s.id == 0) return error.InvalidCalendar; // 0 is the no-season scope key
            if (i > 0 and s.start <= self.seasons[i - 1].start) return error.InvalidCalendar;
            for (self.seasons[0..i]) |p| if (p.id == s.id) return error.InvalidCalendar;
        }
    }

    /// The season running at `now`; null before the first one starts.
    pub fn at(self: Calendar, now: i64) ?Season {
        var found: ?Season = null;
        for (self.seasons) |s| {
            if (s.start > now) break;
            found = s;
        }
        return found;
    }

    /// Seconds until the season after `now`'s starts; null when content has not scheduled it.
    pub fn untilNext(self: Calendar, now: i64) ?i64 {
        for (self.seasons) |s| if (s.start > now) return s.start - now;
        return null;
    }
};

// ---- Allowances ----

/// A fixed count of entries per period, refilled at the period boundary. Content config per mode: dsq's two free
/// entries per resource mode a day, three scored Daily Boss attempts. Quick Nap keeps `idle.Nap`.
pub const Allowance = struct {
    /// Free entries per period.
    free: u16,
    /// Extra entries per period bought with a rewarded ad (each also spends one of the day's `ads.daily_cap`).
    ad: u16 = 0,
    period: Limit = .per_day,
    /// A scored mode: equal attempts for everyone, so no ad or paid entries. The server spends a scored entry when it
    /// issues the attempt's seed; the client's copy only displays.
    scored: bool = false,

    pub const Invalid = error{
        /// No entries at all, or `period` is `none`.
        InvalidAllowance,
        /// A scored allowance with ad entries (no paid or ad refill on any scored mode).
        ScoredRefill,
    };

    /// The content bake runs this for every allowance row.
    pub fn validate(self: Allowance) Invalid!void {
        if (self.period == .none or self.free +| self.ad == 0) return error.InvalidAllowance;
        if (self.scored and self.ad > 0) return error.ScoredRefill;
    }
};

pub const Left = struct { free: u16, ad: u16 };

/// Entries used in the current period. A new period reads as unused.
pub const AllowanceState = struct {
    period: ?i64 = null,
    free_used: u16 = 0,
    ad_used: u16 = 0,
    /// The attempt that spent the last entry. Starting it again (a resend after a disconnect, or a reconnect after
    /// 00:00 UTC) spends nothing.
    last_attempt: u64 = 0,

    pub fn left(self: AllowanceState, cfg: Allowance, now: i64, scope: Scope) Left {
        const cur = self.current(cfg, now, scope);
        return .{ .free = cfg.free -| cur.free_used, .ad = cfg.ad -| cur.ad_used };
    }

    /// Spends a free entry for `attempt` (non-zero) when the attempt starts, win or lose. The same attempt again is a
    /// no-op that succeeds, even across the period boundary, so a retry never spends a second entry.
    pub fn take(self: *AllowanceState, cfg: Allowance, now: i64, scope: Scope, attempt: u64) error{AllowanceUsed}!void {
        std.debug.assert(attempt != 0);
        if (attempt == self.last_attempt) return;
        var next = self.current(cfg, now, scope);
        if (next.free_used >= cfg.free) return error.AllowanceUsed;
        next.free_used += 1;
        next.last_attempt = attempt;
        self.* = next;
    }

    /// Spends an ad entry and one of the day's ads for `attempt`, both or neither; the same attempt again is a no-op.
    /// Free entries go first, so an ad entry while one is free is `FreeLeft`. Any other condition on the offer (dsq:
    /// both free entries of that mode used and the tier cleared) is the caller's check.
    pub fn takeAd(self: *AllowanceState, cfg: Allowance, ads: *idle.Ads, ads_cfg: *const schema.Ads, now: i64, scope: Scope, attempt: u64) error{ AllowanceUsed, FreeLeft, AdCapReached }!void {
        std.debug.assert(attempt != 0);
        std.debug.assert(!cfg.scored or cfg.ad == 0); // validate() refuses ad entries on scored modes
        if (attempt == self.last_attempt) return;
        var next = self.current(cfg, now, scope);
        if (next.free_used < cfg.free) return error.FreeLeft;
        if (next.ad_used >= cfg.ad) return error.AllowanceUsed;
        var next_ads = ads.*;
        try next_ads.take(ads_cfg, now);
        next.ad_used += 1;
        next.last_attempt = attempt;
        self.* = next;
        ads.* = next_ads;
    }

    fn current(self: AllowanceState, cfg: Allowance, now: i64, scope: Scope) AllowanceState {
        const p = period(cfg.period, now, scope).?; // validate() refuses `none`
        if (self.period != null and self.period.? == p) return self;
        return .{ .period = p, .last_attempt = self.last_attempt };
    }
};
