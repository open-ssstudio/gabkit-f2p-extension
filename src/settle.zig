//! Settlement of one unit of play (a dsq stage, a resss02 floor) on clear, retreat or wipe, with the first-clear
//! payout, back-loaded round loot and the daily farm cap.
//!
//! The run's pool is the farm basket (`farm.repeat_clear_minutes` of Inn income at S) plus gate loot. Round groups
//! (content) hold `farm.backload_permille` of the basket; a run pays the share of the rounds it completed, times
//! `settlement.keep_permille` for how it ended. Gold, Hero XP and Materials from the basket and from gates draw on
//! the daily cap, counted per resource in Inn milli-minutes, and the cap is charged only for what is paid. The
//! first clear, Essence, other loot lines and items never touch the cap. One retry-safe receipt per attempt.

const std = @import("std");
const Rng = @import("gk_rng").Rng;
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const gear = @import("econ/gear.zig");
const idle = @import("idle.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const GearItem = gear.GearItem;
const Economy = schema.Economy;
const Amounts = idle.Amounts;

pub const Error = types.Error || error{
    /// The attempt id is not above the last settled one: already settled (a retry), nothing changed.
    AlreadySettled,
    /// Round groups that don't match `farm.backload_permille`, more rounds than the groups hold, a clear short of the
    /// last round, or a first clear on a run that did not clear.
    InvalidRun,
};

pub const End = enum(u8) { clear = 0, retreat = 1, wipe = 2 };

/// The farm cap of the day and the settlement idempotency key.
pub const Farm = struct {
    day: i64 = 0,
    /// Gold, Hero XP and Materials paid today from baskets and gates, in Inn milli-minutes.
    used_mmin: [3]u32 = .{ 0, 0, 0 },
    /// Chapters whose farm stage paid its guaranteed piece today (bit per chapter).
    stage_mask: u64 = 0,
    /// The last settled attempt id.
    last_attempt: u64 = 0,

    fn on(self: Farm, d: i64) Farm {
        return if (self.day == d) self else .{ .day = d, .last_attempt = self.last_attempt };
    }

    pub fn capMilliMinutes(cfg: *const schema.Farm) u32 {
        return @as(u32, cfg.daily_cap_inn_hours) * 60_000;
    }

    /// Whether any of Gold, XP and Materials has cap left today.
    pub fn hasRoom(self: Farm, cfg: *const schema.Farm, now: i64) bool {
        const f = self.on(idle.day(now));
        for (f.used_mmin) |u| if (u < capMilliMinutes(cfg)) return true;
        return false;
    }
};

pub const Run = struct {
    /// Above `Farm.last_attempt`; also the receipt's `Source.ref`.
    attempt: u64,
    /// The progress index at settlement.
    s: u32,
    end: End,
    /// The unit's first clear (pays only on `.clear`; the caller derives it from career progress).
    first_clear: bool = false,
    /// The unit is a boss unit (content predicate): first clear ×`boss_k`, plus Essence.
    boss: bool = false,
    /// Content round groups, one size per `backload_permille` entry (dsq 12 rounds: 5, 6, 1; resss02 rooms: 3, 4, 1).
    groups: []const u8,
    rounds_done: u8,
    /// Gate Gold, XP and Materials collected, in Inn milli-minutes of each (content gives gates in Inn minutes).
    gate_mmin: [3]u32 = .{ 0, 0, 0 },
    /// Other collected stackables (Runes, Shards, Scrolls, tokens): always pay; floored by `keep`. Not gear.
    loot: []const Line = &.{},
    /// Collected pieces in collection order. Settlement reorders the slice (even when refused): the kept items first.
    items: []GearItem = &.{},
    /// This unit is its chapter's farm stage (bit index), on a repeat clear: marks the day's guaranteed piece used.
    /// Clears only (`InvalidRun` otherwise).
    farm_stage: ?u6 = null,
};

pub const Settled = struct {
    /// Items kept and granted: `run.items[0..kept]`.
    kept: usize,
    /// Cap charged, per Gold, XP, Materials, in Inn milli-minutes.
    charged_mmin: [3]u32,
};

/// The share of the basket a run earned, in parts per million: each completed round of group i holds
/// `backload[i] / size[i]`; complete groups are exact.
pub fn sharePpm(cfg: *const schema.Farm, groups: []const u8, rounds_done: u8) Error!u32 {
    if (groups.len != cfg.backload_permille.len) return error.InvalidRun;
    var left: u32 = rounds_done;
    var ppm: u64 = 0;
    for (groups, cfg.backload_permille) |size, p| {
        if (size == 0) return error.InvalidRun;
        const done = @min(left, size);
        ppm += @as(u64, p) * 1000 * done / size;
        left -= done;
    }
    if (left > 0) return error.InvalidRun;
    return @intCast(ppm);
}

pub fn keepPermille(cfg: *const schema.Settlement, end: End) u16 {
    return switch (end) {
        .clear => cfg.keep_permille.clear,
        .retreat => cfg.keep_permille.retreat,
        .wipe => cfg.keep_permille.wipe,
    };
}

/// First-clear payout at S, in e4.
pub fn firstClear(cfg: *const schema.Settlement, s: u32, boss: bool) Amounts {
    const f = cfg.first_clear;
    const k: i64 = if (boss) f.boss_k else 1;
    const e: i64 = if (boss) f.boss_essence_e4.at(s) else 0;
    return .{
        @intCast(@max(0, f.gold_e4.at(s) * k)),
        @intCast(@max(0, f.hero_xp_e4.at(s) * k)),
        @intCast(@max(0, f.materials_e4.at(s) * k)),
        @intCast(@max(0, e)),
    };
}

/// Orders `items` so the kept ones come first and returns how many: ⌈n × keep / 1000⌉, best rarity first, then
/// collection order. No RNG, so the preview shows exactly what is kept.
pub fn keepItems(items: []GearItem, keep_permille: u16) usize {
    // Stable insertion sort by rarity, best first; n is at most a receipt's worth.
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and @intFromEnum(items[j - 1].rarity) < @intFromEnum(x.rarity)) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
    return (items.len * keep_permille + 999) / 1000;
}

/// Whether this repeat clear of a chapter's farm stage pays a piece: the day's first is guaranteed (no draw), later
/// ones roll `farm.stage_drop_bp` on the Loot stream while the cap has room. The caller rolls the piece at the
/// chapter's guaranteed rarity, adds it to `run.items` and sets `run.farm_stage`.
pub fn farmDrop(cfg: *const schema.Farm, farm: Farm, chapter: u6, now: i64, rng: *Rng) bool {
    const f = farm.on(idle.day(now));
    if (f.stage_mask & (@as(u64, 1) << chapter) == 0) return true;
    if (!f.hasRoom(cfg, now)) return false;
    return rng.below(10_000) < cfg.stage_drop_bp;
}

/// Settles a run in one receipt (`Source{ .stage_settlement, attempt }`). Writes `farm` and `carry` only if the
/// grant succeeds.
pub fn settle(econ: *const Economy, farm: *Farm, carry: *idle.Carry, run: Run, acct: *Account, ctx: Ctx, now: i64, out: *Receipt) Error!Settled {
    if (run.attempt <= farm.last_attempt) return error.AlreadySettled;
    const share = try sharePpm(&econ.farm, run.groups, run.rounds_done);
    if (run.end == .clear and share != 1_000_000) return error.InvalidRun;
    if ((run.first_clear or run.farm_stage != null) and run.end != .clear) return error.InvalidRun;
    const keep: u64 = keepPermille(&econ.settlement, run.end);

    var f = farm.on(idle.day(now));
    const cap = Farm.capMilliMinutes(&econ.farm);
    const basket: u64 = @as(u64, econ.farm.repeat_clear_minutes) * 1000 * share * keep / 1_000_000_000;
    const rate = idle.innRate(&econ.inn, run.s);
    var amounts: Amounts = if (run.first_clear) firstClear(&econ.settlement, run.s, run.boss) else .{ 0, 0, 0, 0 };
    var charged: [3]u32 = undefined;
    for (0..3) |r| {
        const want = basket + @as(u64, run.gate_mmin[r]) * keep / 1000;
        const paid: u32 = @intCast(@min(want, cap -| f.used_mmin[r]));
        charged[r] = paid;
        f.used_mmin[r] += paid;
        amounts[r] += rate[r] * paid / 60_000;
    }
    if (run.farm_stage) |c| f.stage_mask |= @as(u64, 1) << c;
    f.last_attempt = run.attempt;

    var extra: [types.max_receipt_lines]Line = undefined;
    var n: usize = 0;
    for (run.loot) |l| {
        switch (types.holding(l.kind)) {
            .stack, .wallet => {},
            .flag, .instance => return error.InvalidLine, // unlocks and gear are not floored; gear goes in `items`
        }
        if (l.amount <= 0) return error.InvalidLine;
        const a: i64 = std.math.mul(i64, l.amount, @intCast(keep)) catch return error.Overflow;
        const kept_amount = @divFloor(a, 1000);
        if (kept_amount == 0) continue;
        if (n == extra.len) return error.TooManyLines;
        extra[n] = .{ .kind = l.kind, .id = l.id, .amount = kept_amount };
        n += 1;
    }
    const kept = keepItems(run.items, @intCast(keep));
    for (run.items[0..kept]) |it| {
        if (n == extra.len) return error.TooManyLines;
        extra[n] = .{ .kind = .gear, .id = it.uid, .amount = 1 };
        n += 1;
    }
    var c = carry.*;
    try idle.pay(acct, ctx, &c, amounts, &.{}, extra[0..n], run.items[0..kept], .{ .tag = .stage_settlement, .ref = run.attempt }, out);
    carry.* = c;
    farm.* = f;
    return .{ .kept = kept, .charged_mmin = charged };
}
