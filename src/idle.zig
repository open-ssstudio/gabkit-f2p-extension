//! Idle income: the host clock, the shared fractional carry, the Inn with its checkpoints, Quick Nap, the daily ad
//! cap and expeditions.
//!
//! State structs here are owned by the caller (a proposed save module, blocked; see hub spec product/save-proposal.md). Every
//! paying call is atomic: it works out the payout and the next state, grants through `grant`, and writes the state
//! only once the grant succeeds. Amounts are worked in `_e4` units; the carry turns them into whole units.

const std = @import("std");
const Rng = @import("gk_rng").Rng;
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Source = types.Source;
const Receipt = types.Receipt;
const GearItem = types.GearItem;
const Economy = schema.Economy;

pub const Error = types.Error || error{
    /// The daily ad cap is spent.
    AdCapReached,
    InvalidSlot,
    SlotBusy,
    SlotIdle,
    /// Not one of the standard trip lengths, or not the Signal route's length.
    InvalidHours,
    /// The slot has started its trip hours for the day.
    DailyHoursUsed,
    /// The week's Signal route is taken.
    SignalUsed,
    /// An 8-hour trip needs content Rune types to draw from.
    EmptyPool,
    NotReady,
};

pub const day_s: i64 = 86_400;
pub const week_s: i64 = 7 * day_s;

/// Days start at 00:00 UTC.
pub fn day(now: i64) i64 {
    return @divFloor(now, day_s);
}

/// Weeks start on Monday 00:00 UTC (1970-01-01 was a Thursday).
pub fn week(now: i64) i64 {
    return @divFloor(now + 3 * day_s, week_s);
}

/// The host clock, made monotonic. Timers clamp their own spans (the Inn to its cap), so a forward jump only needs
/// logging.
pub const Clock = struct {
    last: i64 = 0,

    pub const Observed = struct {
        now: i64,
        /// Seconds the wall clock went back (now is held at the last time); 0 normally. The host logs it.
        backwards_s: i64,
        /// Seconds since the last observation; the host logs a jump past the Inn cap.
        forward_s: i64,
    };

    pub fn observe(self: *Clock, wall_s: i64) Observed {
        if (wall_s < self.last) return .{ .now = self.last, .backwards_s = self.last - wall_s, .forward_s = 0 };
        const fwd = wall_s - self.last;
        self.last = wall_s;
        return .{ .now = wall_s, .backwards_s = 0, .forward_s = fwd };
    }
};

/// The resources idle income and settlement pay, in carry order.
pub const Res = enum(u2) { gold, hero_xp, materials, essence };
pub const Amounts = [4]u64;

/// Fractions below one unit, in 1e-4, shared by the Inn, expeditions and settlement, so no source rounds away
/// income: a payout is floor(total + carry) and keeps the remainder.
pub const Carry = struct {
    e4: [4]u16 = .{ 0, 0, 0, 0 },

    /// Whole units for `amounts_e4`, and the carry after them.
    pub fn split(self: Carry, amounts_e4: Amounts) struct { whole: Amounts, next: Carry } {
        var whole: Amounts = undefined;
        var next: Carry = .{};
        for (0..4) |i| {
            const t = amounts_e4[i] + self.e4[i];
            whole[i] = t / 10_000;
            next.e4[i] = @intCast(t % 10_000);
        }
        return .{ .whole = whole, .next = next };
    }
};

/// Grants `amounts_e4` through the carry, after `cost` and with `extra` lines and gear bodies, in one receipt.
/// Writes `carry` only if the grant succeeds.
pub fn pay(acct: *Account, ctx: Ctx, carry: *Carry, amounts_e4: Amounts, cost: []const Line, extra: []const Line, items: []const GearItem, src: Source, out: *Receipt) types.Error!void {
    const s = carry.split(amounts_e4);
    var lines: [types.max_receipt_lines]Line = undefined;
    var n: usize = 0;
    for (s.whole, 0..) |w, i| if (w > 0) {
        lines[n] = resLine(@enumFromInt(i), w);
        n += 1;
    };
    if (n + extra.len > lines.len) return error.TooManyLines;
    @memcpy(lines[n..][0..extra.len], extra);
    n += extra.len;
    if (n == 0 and cost.len == 0) {
        out.* = .{ .source = src, .rules = ctx.rules };
    } else try grant.exchangeItems(acct, ctx, cost, lines[0..n], items, src, out);
    carry.* = s.next;
}

fn resLine(r: Res, amount: u64) Line {
    const a: i64 = @intCast(amount);
    return switch (r) {
        .gold => .currency(.gold, a),
        .hero_xp => .{ .kind = .hero_xp, .id = 0, .amount = a },
        .materials => .currency(.materials, a),
        .essence => .currency(.essence, a),
    };
}

/// Inn rate per hour at S, in e4: Gold, Hero XP, Materials, Essence.
pub fn innRate(cfg: *const schema.Inn, s: u32) [4]u64 {
    var r: [4]u64 = undefined;
    inline for (.{ cfg.gold_e4, cfg.hero_xp_e4, cfg.materials_e4, cfg.essence_e4 }, 0..) |f, i| {
        r[i] = @intCast(@max(0, f.at(s)));
    }
    return r;
}

/// What the Inn's rate depends on: S, and the income-multiplier hook's bonus (resss02 Comfort, ⌊Comfort/50⌋ %),
/// clamped to `inn.comfort_bonus_cap` (0 while that key is open). A change to either is a `checkpoint`.
pub const Rate = struct { s: u32, bonus_pct: u16 = 0 };

fn bonusPct(cfg: *const schema.Inn, rate: Rate) u64 {
    return @min(rate.bonus_pct, cfg.comfort_bonus_cap orelse 0);
}

/// `seconds` of Inn income at `rate`, with the bonus, in e4.
fn innAmount(cfg: *const schema.Inn, rate: Rate, seconds: u64) Amounts {
    const per_hour = innRate(cfg, rate.s);
    const pct = 100 + bonusPct(cfg, rate);
    var out: Amounts = undefined;
    for (per_hour, 0..) |p, i| out[i] = @intCast(@as(u128, p) * seconds * pct / (3600 * 100));
    return out;
}

pub fn innCapSeconds(cfg: *const schema.Inn, comfort_club: bool) u32 {
    return @as(u32, if (comfort_club) cfg.comfort_club_cap_hours else cfg.cap_hours) * 3600;
}

/// Unclaimed Inn time. Time before the last checkpoint is banked at the rate it accrued at; the cap counts all of it.
pub const Inn = struct {
    /// Start of the current segment (the last claim or checkpoint), accruing at `rate`.
    mark: i64 = 0,
    rate: Rate = .{ .s = 0 },
    banked_e4: Amounts = .{ 0, 0, 0, 0 },
    banked_s: u32 = 0,

    pub fn start(now: i64, rate: Rate) Inn {
        return .{ .mark = now, .rate = rate };
    }

    fn segmentSeconds(self: Inn, cap_s: u32, now: i64) u32 {
        const room = cap_s -| self.banked_s;
        return @intCast(@min(@as(i64, room), @max(0, now - self.mark)));
    }

    /// Banks the time since the last mark at the old rate and continues at `rate`. Call it before S, the bonus or
    /// Comfort Club changes, passing the club flag in force until now: the cap then applies per segment.
    pub fn checkpoint(self: *Inn, cfg: *const schema.Inn, comfort_club: bool, now: i64, rate: Rate) void {
        const secs = self.segmentSeconds(innCapSeconds(cfg, comfort_club), now);
        const seg = innAmount(cfg, self.rate, secs);
        for (&self.banked_e4, seg) |*b, x| b.* += x;
        self.banked_s += secs;
        self.mark = @max(self.mark, now);
        self.rate = rate;
    }

    /// What a claim now would pay, in e4 (before the carry).
    pub fn preview(self: Inn, cfg: *const schema.Inn, comfort_club: bool, now: i64) Amounts {
        const seg = innAmount(cfg, self.rate, self.segmentSeconds(innCapSeconds(cfg, comfort_club), now));
        var t = self.banked_e4;
        for (&t, seg) |*a, x| a.* += x;
        return t;
    }

    /// Seconds of unclaimed time, up to the cap.
    pub fn accrued(self: Inn, cfg: *const schema.Inn, comfort_club: bool, now: i64) u32 {
        return self.banked_s + self.segmentSeconds(innCapSeconds(cfg, comfort_club), now);
    }
};

/// Claims the Inn. Restarts the timer at `now`, keeping the rate.
pub fn claimInn(econ: *const Economy, inn: *Inn, carry: *Carry, comfort_club: bool, acct: *Account, ctx: Ctx, now: i64, out: *Receipt) Error!void {
    try pay(acct, ctx, carry, inn.preview(&econ.inn, comfort_club, now), &.{}, &.{}, &.{}, .{ .tag = .inn_claim }, out);
    inn.* = .start(now, inn.rate);
}

/// The optional doubled claim through a rewarded ad; spends one of the day's ads with the claim.
pub fn claimInnDouble(econ: *const Economy, inn: *Inn, carry: *Carry, ads: *Ads, comfort_club: bool, acct: *Account, ctx: Ctx, now: i64, out: *Receipt) Error!void {
    var next_ads = ads.*;
    try next_ads.take(&econ.ads, now);
    var t = inn.preview(&econ.inn, comfort_club, now);
    for (&t) |*a| a.* *= 2;
    try pay(acct, ctx, carry, t, &.{}, &.{}, &.{}, .{ .tag = .inn_claim }, out);
    inn.* = .start(now, inn.rate);
    ads.* = next_ads;
}

/// Quick Nap claims of the day.
pub const Nap = struct {
    day: i64 = 0,
    used: u16 = 0,

    fn usedOn(self: Nap, d: i64) u16 {
        return if (self.day == d) self.used else 0;
    }

    /// Gem price of the next claim today; 0 while free claims remain.
    pub fn price(self: Nap, cfg: *const schema.QuickNap, now: i64) u32 {
        const u = self.usedOn(day(now));
        if (u < cfg.free_claims) return 0;
        const i = @min(u - cfg.free_claims, cfg.gem_prices.len - 1);
        return cfg.gem_prices[i];
    }
};

/// Grants `quick_nap.hours` of Inn income at the Inn's current rate (with the bonus) without touching its timer.
/// Free claims run anywhere; a Gem-priced claim needs server authority (`ServerAuthoritative` on the client).
pub fn quickNap(econ: *const Economy, nap: *Nap, carry: *Carry, inn: *const Inn, acct: *Account, ctx: Ctx, now: i64, out: *Receipt) Error!void {
    const rate = inn.rate;
    const gems = nap.price(&econ.quick_nap, now);
    if (gems > 0 and ctx.authority != .server) return error.ServerAuthoritative;
    const cost: []const Line = if (gems > 0) &.{.currency(.gems, gems)} else &.{};
    const amount = innAmount(&econ.inn, rate, @as(u64, econ.quick_nap.hours) * 3600);
    try pay(acct, ctx, carry, amount, cost, &.{}, &.{}, .{ .tag = .quick_nap }, out);
    const d = day(now);
    nap.* = .{ .day = d, .used = nap.usedOn(d) + 1 };
}

/// Optional rewarded ads of the day, across every placement (Comfort Club's instant rewards included).
pub const Ads = struct {
    day: i64 = 0,
    used: u16 = 0,

    pub fn left(self: Ads, cfg: *const schema.Ads, now: i64) u16 {
        const u = if (self.day == day(now)) self.used else 0;
        return cfg.daily_cap -| u;
    }

    /// Spends one. A placement that grants calls this only after its grant succeeds (or works on a copy first).
    pub fn take(self: *Ads, cfg: *const schema.Ads, now: i64) error{AdCapReached}!void {
        if (self.left(cfg, now) == 0) return error.AdCapReached;
        const d = day(now);
        self.used = if (self.day == d) self.used + 1 else 1;
        self.day = d;
    }
};

pub const Trip = struct {
    active: bool = false,
    start: i64 = 0,
    hours: u8 = 0,
    /// S when the trip started; the pay uses this rate.
    s: u32 = 0,
    signal: bool = false,
    /// Rolled at start, so the preview equals the claim.
    rune: ?u32 = null,
};

pub const TripPay = struct { amounts_e4: Amounts, scrolls: u16, rune: ?u32, ready_at: i64 };

pub const Expeditions = struct {
    trips: [schema.max_expedition_slots]Trip = @splat(.{}),
    /// Trip hours each slot started on `day`.
    day: i64 = 0,
    hours_started: [schema.max_expedition_slots]u8 = @splat(0),
    signal_week: i64 = 0,
    signal_used: u8 = 0,

    pub fn slotCount(cfg: *const schema.Expeditions, comfort_club: bool) u8 {
        return if (comfort_club) cfg.comfort_club_slots else cfg.slots;
    }

    /// What the trip in `slot` pays when it ends.
    pub fn preview(self: *const Expeditions, econ: *const Economy, slot: u8) Error!TripPay {
        if (slot >= schema.max_expedition_slots) return error.InvalidSlot;
        const t = self.trips[slot];
        if (!t.active) return error.SlotIdle;
        return tripPay(econ, t);
    }
};

fn tripPay(econ: *const Economy, t: Trip) TripPay {
    const x = &econ.expeditions;
    const rate = innRate(&econ.inn, t.s);
    var a: Amounts = .{ 0, 0, 0, 0 };
    a[@intFromEnum(Res.materials)] = rate[@intFromEnum(Res.materials)] * t.hours / x.inn_hour_den;
    if (!t.signal) a[@intFromEnum(Res.essence)] = rate[@intFromEnum(Res.essence)] * t.hours / x.inn_hour_den;
    return .{
        .amounts_e4 = a,
        .scrolls = if (t.signal) x.signal.scrolls else 0,
        .rune = t.rune,
        .ready_at = t.start + @as(i64, t.hours) * 3600,
    };
}

/// Starts a trip in `slot` at the player's S. A `rune_trip_hours` trip rolls its Rune now from `rng` (the Offline
/// stream), with the type drawn uniformly from content's `rune_types`. Nothing is drawn on a refusal.
pub fn startTrip(econ: *const Economy, ex: *Expeditions, slot: u8, hours: u8, signal: bool, comfort_club: bool, s: u32, rune_types: []const u16, now: i64, rng: *Rng) Error!void {
    const x = &econ.expeditions;
    if (slot >= Expeditions.slotCount(x, comfort_club)) return error.InvalidSlot;
    if (ex.trips[slot].active) return error.SlotBusy;
    if (std.mem.indexOfScalar(u8, x.trip_hours, hours) == null) return error.InvalidHours;
    if (signal and hours != x.signal.trip_hours) return error.InvalidHours;
    const d = day(now);
    const started: u8 = if (ex.day == d) ex.hours_started[slot] else 0;
    if (@as(u16, started) + hours > x.daily_slot_hours) return error.DailyHoursUsed;
    const w = week(now);
    const signals: u8 = if (ex.signal_week == w) ex.signal_used else 0;
    if (signal and signals >= x.signal.per_week) return error.SignalUsed;
    const rolls = hours == x.rune_trip_hours;
    if (rolls and rune_types.len == 0) return error.EmptyPool;

    var rune: ?u32 = null;
    if (rolls and rng.below(10_000) < x.rune_bp) {
        const t = rune_types[rng.below(@intCast(rune_types.len))];
        rune = @as(u32, t) << 8 | x.rune_level; // forge.RuneId layout
    }
    if (ex.day != d) {
        ex.day = d;
        ex.hours_started = @splat(0);
    }
    ex.hours_started[slot] = started + hours;
    if (signal) {
        ex.signal_week = w;
        ex.signal_used = signals + 1;
    }
    ex.trips[slot] = .{ .active = true, .start = now, .hours = hours, .s = s, .signal = signal, .rune = rune };
}

/// Pays a finished trip and frees the slot.
pub fn claimTrip(econ: *const Economy, ex: *Expeditions, carry: *Carry, slot: u8, acct: *Account, ctx: Ctx, now: i64, out: *Receipt) Error!TripPay {
    const p = try ex.preview(econ, slot);
    if (now < p.ready_at) return error.NotReady;
    var extra: [2]Line = undefined;
    var n: usize = 0;
    if (p.scrolls > 0) {
        extra[n] = .currency(.scrolls, p.scrolls);
        n += 1;
    }
    if (p.rune) |r| {
        extra[n] = .{ .kind = .runes, .id = r, .amount = 1 };
        n += 1;
    }
    try pay(acct, ctx, carry, p.amounts_e4, &.{}, extra[0..n], &.{}, .{ .tag = .expedition }, out);
    ex.trips[slot] = .{};
    return p;
}

/// Ends a trip early for nothing. Free; the hours it started still count for the day.
pub fn recallTrip(ex: *Expeditions, slot: u8) Error!void {
    if (slot >= schema.max_expedition_slots) return error.InvalidSlot;
    if (!ex.trips[slot].active) return error.SlotIdle;
    ex.trips[slot] = .{};
}
