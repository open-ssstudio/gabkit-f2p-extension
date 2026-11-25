//! Banner service: hero recruits and the Gear Banner, with pity, the 50:50 rule and a carried guarantee.
//!
//! Every call is pure. It takes the pity state and the stream RNG by value and returns the rolled results with the
//! next state and RNG. The caller commits those only once the matching `grant.exchange` (cost plus prizes) succeeds,
//! so a refused purchase leaves pity and the stream untouched.
//!
//! Per pull: one rarity draw `below(10000)` over the odds bands in rarity order, forced to the top rarity on the
//! pity-th pull. A top result from a pull resets `since`. If the banner features an item there, the guarantee pays it
//! (and clears); otherwise a `below(10000) < featured_bp` roll decides, and a loss sets the guarantee. A lost roll
//! never pays the featured item. Last comes a uniform item draw from the pool.

const std = @import("std");
const Rng = @import("gk_rng").Rng;
const schema = @import("standard/schema.zig");

pub const Pity = struct {
    /// Pulls since the last top-rarity result from a pull.
    since: u16 = 0,
    /// The next top-rarity result is the featured item.
    guaranteed: bool = false,
};

/// Recruit and gear keep separate counters; each carries across banners (and, for gear, slots and tiers).
pub const State = struct {
    recruit: Pity = .{},
    gear: Pity = .{},
};

pub const Error = error{
    /// Recruit count is not 1 or 10.
    InvalidCount,
    /// `out` is shorter than the count.
    OutputTooSmall,
    /// A pool the pull can draw from is empty, or a lost 50:50 has no item besides the featured one.
    EmptyPool,
    /// The featured item is not in its pool.
    FeaturedNotInPool,
    /// The gear tier is not in the standard's tier list.
    UnknownTier,
    /// `freeFeatured` was given a slot with no featured entry.
    SlotNotFeatured,
};

/// Content: the published recruit pool by rarity, as hero ids.
pub const RecruitPools = struct {
    rare: []const u32,
    epic: []const u32,
    legendary: []const u32,

    fn of(self: RecruitPools, r: schema.RecruitRarity) []const u32 {
        return switch (r) {
            .rare => self.rare,
            .epic => self.epic,
            .legendary => self.legendary,
        };
    }
};

/// Content: the gear pool for one slot at one tier, as item ids.
pub const GearPool = struct {
    legendary: []const u32,
    mythic: []const u32,
};

pub const RecruitPull = struct { rarity: schema.RecruitRarity, hero: u32, featured: bool };
pub const GearPull = struct { rarity: schema.GearRarity, item: u32, featured: bool };

pub const RecruitResult = struct { pulls: []RecruitPull, pity: Pity, rng: Rng };
pub const GearResult = struct { pull: GearPull, pity: Pity, rng: Rng };

/// Live-ops: one featured Mythic for a slot. A banner may feature several slots.
pub const FeaturedGear = struct { slot: u8, item: u32 };

/// The featured item for `slot`, or null when that slot features nothing.
pub fn featuredFor(featured: []const FeaturedGear, slot: u8) ?u32 {
    for (featured) |f| if (f.slot == slot) return f.item;
    return null;
}

/// Live-config validation: a featured item must be in its pool exactly once, and the pool must hold another item
/// for a lost 50:50. (The drop-at-or-before-unlock check joins this when content predicates land.)
pub fn checkFeatured(pool: []const u32, featured: u32) Error!void {
    if (std.mem.count(u32, pool, &.{featured}) != 1) return error.FeaturedNotInPool;
    if (pool.len < 2) return error.EmptyPool;
}

/// Hero recruits: `count` is 1 or 10. `featured` is the live featured hero, or null for a banner without one (then a
/// Legendary comes from the pool and the guarantee is left as it is).
pub fn recruit(
    cfg: *const schema.Recruit,
    pools: RecruitPools,
    featured: ?u32,
    pity_in: Pity,
    rng_in: Rng,
    count: u8,
    out: []RecruitPull,
) Error!RecruitResult {
    if (count != 1 and count != 10) return error.InvalidCount;
    if (out.len < count) return error.OutputTooSmall;
    inline for (.{ pools.rare, pools.epic, pools.legendary }) |p| if (p.len == 0) return error.EmptyPool;
    if (featured) |f| try checkFeatured(pools.legendary, f);

    var pity = pity_in;
    var rng = rng_in;
    const bands = [_]u16{ cfg.odds_bp.rare, cfg.odds_bp.epic, cfg.odds_bp.legendary };
    for (out[0..count]) |*o| {
        var rarity: schema.RecruitRarity = @enumFromInt(band(&bands, rng.below(10000)));
        if (pity.since >= cfg.pity - 1) rarity = .legendary; // pity >= 1 is validated; no overflow on a saved since
        if (rarity == .legendary) {
            pity.since = 0;
            const t = top(&pity, &rng, cfg.featured_bp, pools.legendary, featured);
            o.* = .{ .rarity = .legendary, .hero = t.item, .featured = t.featured };
        } else {
            pity.since += 1;
            o.* = .{ .rarity = rarity, .hero = draw(&rng, pools.of(rarity), null), .featured = false };
        }
    }
    if (count == 10) {
        const floor = @intFromEnum(cfg.ten_floor);
        for (out[0..10]) |o| {
            if (@intFromEnum(o.rarity) >= floor) break;
        } else {
            out[9] = .{ .rarity = cfg.ten_floor, .hero = draw(&rng, pools.of(cfg.ten_floor), null), .featured = false };
        }
    }
    return .{ .pulls = out[0..count], .pity = pity, .rng = rng };
}

/// One Gear Banner pull at `tier` into the slot whose pool is `pool`. `featured` is that slot's live featured Mythic
/// (`featuredFor`), or null: a pull in a slot without one pays from the pool and leaves the guarantee as it is.
pub fn gear(cfg: *const schema.GearBanner, tier: u8, pool: GearPool, featured: ?u32, pity_in: Pity, rng_in: Rng) Error!GearResult {
    const odds = for (cfg.tiers) |t| {
        if (t.tier == tier) break t.odds_bp;
    } else return error.UnknownTier;
    if (pool.legendary.len == 0 or pool.mythic.len == 0) return error.EmptyPool;
    if (featured) |f| try checkFeatured(pool.mythic, f);

    var pity = pity_in;
    var rng = rng_in;
    const bands = [_]u16{ odds.legendary, odds.mythic };
    var mythic = band(&bands, rng.below(10000)) == 1;
    if (pity.since >= cfg.pity - 1) mythic = true;
    const pull: GearPull = if (mythic) blk: {
        pity.since = 0;
        const t = top(&pity, &rng, cfg.featured_bp, pool.mythic, featured);
        break :blk .{ .rarity = .mythic, .item = t.item, .featured = t.featured };
    } else blk: {
        pity.since += 1;
        break :blk .{ .rarity = .legendary, .item = draw(&rng, pool.legendary, null), .featured = false };
    };
    return .{ .pull = pull, .pity = pity, .rng = rng };
}

/// A free Mythic outside the banner (dsq's Weekly Waves, resss02's Endless Kennel), granted in `slot`, which must
/// have a featured entry. It uses the 50:50 roll or the guarantee and leaves `since` unchanged.
pub fn freeFeatured(
    cfg: *const schema.GearBanner,
    featured: []const FeaturedGear,
    slot: u8,
    mythic_pool: []const u32,
    pity_in: Pity,
    rng_in: Rng,
) Error!GearResult {
    const f = featuredFor(featured, slot) orelse return error.SlotNotFeatured;
    try checkFeatured(mythic_pool, f);
    var pity = pity_in;
    var rng = rng_in;
    const t = top(&pity, &rng, cfg.featured_bp, mythic_pool, f);
    return .{ .pull = .{ .rarity = .mythic, .item = t.item, .featured = t.featured }, .pity = pity, .rng = rng };
}

pub fn duplicateShards(cfg: *const schema.Recruit, rarity: schema.RecruitRarity) u32 {
    return switch (rarity) {
        .rare => cfg.duplicate_shards.rare,
        .epic => cfg.duplicate_shards.epic,
        .legendary => cfg.duplicate_shards.legendary,
    };
}

/// Index of the band holding `r`; bands sum to 10000 (validated), so the last band catches the rest.
fn band(bands: []const u16, r: u32) usize {
    var acc: u32 = 0;
    for (bands[0 .. bands.len - 1], 0..) |b, i| {
        acc += b;
        if (r < acc) return i;
    }
    return bands.len - 1;
}

const Top = struct { item: u32, featured: bool };

/// Resolves a top-rarity result: the guarantee, else the 50:50, else the pool without the featured item.
fn top(pity: *Pity, rng: *Rng, featured_bp: u16, pool: []const u32, featured: ?u32) Top {
    const f = featured orelse return .{ .item = draw(rng, pool, null), .featured = false };
    if (pity.guaranteed or rng.below(10000) < featured_bp) {
        pity.guaranteed = false;
        return .{ .item = f, .featured = true };
    }
    pity.guaranteed = true;
    return .{ .item = draw(rng, pool, f), .featured = false };
}

/// Uniform draw from `pool`, skipping `exclude` (which the caller checked is present, with another item beside it).
fn draw(rng: *Rng, pool: []const u32, exclude: ?u32) u32 {
    const x = exclude orelse return pool[rng.below(@intCast(pool.len))];
    var k = rng.below(@intCast(pool.len - 1));
    for (pool) |item| {
        if (item == x) continue;
        if (k == 0) return item;
        k -= 1;
    }
    unreachable;
}
