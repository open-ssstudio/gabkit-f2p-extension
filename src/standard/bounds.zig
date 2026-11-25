//! Player-protection bounds (brief v1.4 §3, docs/bounds.md): rules of the system, not preset values. They hold on
//! both routes (override file and game-owned config), at load and through live config, and no game can override
//! them. Changing one needs both design sessions.

const std = @import("std");
const schema = @import("schema.zig");

/// B1: pushed offers wait at least this long after a loss or a failed Forge attempt.
pub const quiet_min_minutes: u16 = 30;
/// B2: pushed offers a day, reminders and Moments together (`store.issue` enforces the combined count).
pub const pushed_per_day: u8 = 1;
/// B3: a pushed card's lifetime. It is not an offer window: the card shows no countdown.
pub const pushed_lifetime_hours: u8 = 24;
/// B4: hard pity ceilings, in pulls.
pub const recruit_pity_max: u16 = 60;
pub const gear_pity_max: u16 = 40;
/// B4b: worst-case Gems to a guaranteed featured top result (two pity runs at the cheapest pull price). Recruits
/// count Scrolls at the fixed `scroll_gems`, never the config's own rate, so the bound can't be moved by retuning it.
pub const guarantee_gems_max: u64 = 36_000;
pub const scroll_gems: u64 = 50;
/// B5: the featured roll is at least a 50:50.
pub const featured_bp_min: u16 = 5000;
/// B6: the free featured share of hero banners on expectation, from the declared free budget.
pub const featured_share_min_permille: u32 = 400;
/// B7: failed Forge attempts that fill the Bonus bar, at most.
pub const bonus_fails_max: u32 = 8;
/// B8: optional ads a day, at most.
pub const ads_daily_cap_max: u16 = 10;

fn fail(why: *[]const u8, msg: []const u8) error{InvalidValue} {
    why.* = msg;
    return error.InvalidValue;
}

/// Cheapest recruit price in Scrolls ×10 (a single or a tenth of a ten-recruit).
fn recruitPriceX10(r: schema.Recruit) u64 {
    return @min(@as(u64, r.cost_scrolls.single) * 10, r.cost_scrolls.ten);
}

/// Expected recruits to a top result under hard pity: Σ_{k<pity} (1 − rate)^k.
fn drawsToPityHit(rate_bp: u16, pity: u16) f64 {
    const q = 1.0 - @as(f64, @floatFromInt(rate_bp)) / 10_000.0;
    var sum: f64 = 0;
    var p: f64 = 1;
    for (0..pity) |_| {
        sum += p;
        p *= q;
    }
    return sum;
}

/// The free featured share of hero banners for `scrolls_per_week` free Scrolls: Scrolls over a banner's run divided by
/// the expected Scrolls per featured hero ((2 − featured) draws per top result at the cheapest price).
pub fn featuredShare(e: *const schema.Economy, scrolls_per_week: f64) f64 {
    const r = e.banner.recruit;
    const draws = (2.0 - @as(f64, @floatFromInt(r.featured_bp)) / 10_000.0) * drawsToPityHit(r.odds_bp.legendary, r.pity);
    const cost = draws * @as(f64, @floatFromInt(recruitPriceX10(r))) / 10.0;
    if (cost <= 0) return std.math.inf(f64);
    return scrolls_per_week * @as(f64, @floatFromInt(e.banner.cadence_days)) / 7.0 / cost;
}

/// B6 at bake and load, on the declared free budget. The model checks the same share on its base cohort's income.
pub fn featuredSharePermille(e: *const schema.Economy) u32 {
    return @intFromFloat(@min(featuredShare(e, @floatFromInt(e.free_budget.scrolls_per_week)) * 1000.0, 1e9));
}

/// Worst-case Gems to a guaranteed featured recruit and gear result (B4b).
pub fn guaranteeGems(e: *const schema.Economy) struct { recruit: u64, gear: u64 } {
    const r = e.banner.recruit;
    const g = e.banner.gear;
    return .{
        .recruit = 2 * @as(u64, r.pity) * recruitPriceX10(r) * scroll_gems / 10,
        .gear = 2 * @as(u64, g.pity) * g.cost_gems,
    };
}

pub fn check(e: *const schema.Economy, why: *[]const u8) error{InvalidValue}!void {
    const s = e.store;
    if (s.quiet_min_minutes < quiet_min_minutes) return fail(why, "bound: store.quiet_min_minutes must be at least 30 (B1)");
    for ([_]schema.Pushed{ s.reminders, s.moments }) |p| {
        if (p.per_day > pushed_per_day) return fail(why, "bound: at most 1 pushed offer a day, reminders and moments together (B2)");
        if (p.lifetime_hours > pushed_lifetime_hours) return fail(why, "bound: a pushed offer lasts at most 24 hours (B3)");
    }
    const b = e.banner;
    if (b.recruit.pity > recruit_pity_max) return fail(why, "bound: banner.recruit.pity must be at most 60 (B4)");
    if (b.gear.pity > gear_pity_max) return fail(why, "bound: banner.gear.pity must be at most 40 (B4)");
    const gg = guaranteeGems(e);
    if (gg.recruit > guarantee_gems_max or gg.gear > guarantee_gems_max) return fail(why, "bound: a guaranteed featured top result costs at most 36,000 Gems (B4b)");
    if (b.recruit.featured_bp < featured_bp_min or b.gear.featured_bp < featured_bp_min) return fail(why, "bound: featured_bp must be at least 5000, a 50:50 (B5)");
    if (featuredSharePermille(e) < featured_share_min_permille) return fail(why, "bound: the free featured share of hero banners must be at least 40% (B6)");
    // ceil(bar / points) > 8 without dividing, so a hand-built economy with 0 points fails instead of trapping.
    for (e.forge.upgrade) |row| if (@as(u64, e.forge.bonus_bar) > @as(u64, bonus_fails_max) * row.bonus_points)
        return fail(why, "bound: the Bonus bar fills within 8 failed attempts (B7)");
    if (e.ads.daily_cap > ads_daily_cap_max) return fail(why, "bound: ads.daily_cap must be at most 10 (B8)");
}
