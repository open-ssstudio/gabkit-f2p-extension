//! Game content the package checks at bake time: heroes, gear slots and rarity rules, gear definitions, Forge affix
//! pools, unique powers and Imbue sets. The content file is the game's (`<game>.content.json`, `f2p-bake --content`);
//! stats, stat budgets and combat behavior stay in the game.
//!
//! Affix pools are per slot at Rare, Tier I. A slot × rarity × tier pool scales each `min` and `max` by the rarity
//! and tier permille and floors to a multiple of `round_to` (`scaledPool`); weights never scale. A unique power sits
//! in the item's own `power` field, outside the affixes, so no reroll can reach it.
//!
//! Affix, power and set ids share one u16 id space, and the check refuses an id used by two of them.

const std = @import("std");
const schema = @import("standard/schema.zig");
const gear = @import("econ/gear.zig");
const forge = @import("forge.zig");

const ItemRarity = gear.ItemRarity;
const AffixRoll = forge.AffixRoll;
const ByName = @import("json_enum.zig").ByName;

/// The most rows a slot pool may hold and the most Imbue sets, so callers size `scaledPool` and `eligibleSets`
/// buffers at compile time.
pub const max_pool_rows = 32;
pub const max_sets = 32;

pub const Status = enum {
    draft,
    signed,

    pub const jsonParse = ByName(@This()).jsonParse;
    pub const jsonParseFromValue = ByName(@This()).jsonParseFromValue;
};

pub const Access = enum {
    /// Owned at install.
    start,
    /// Granted at a story stage (`unlock` names it).
    stage,
    /// Granted at a chapter milestone (`unlock` names it); may also be in the recruit pools.
    milestone,
    /// Recruit only.
    recruit,

    pub const jsonParse = ByName(@This()).jsonParse;
    pub const jsonParseFromValue = ByName(@This()).jsonParseFromValue;
};

pub const Hero = struct {
    id: u32,
    name: []const u8,
    rarity: schema.RecruitRarity,
    access: Access,
    /// The stage or chapter that grants it, for display (`stage`, `milestone`).
    unlock: ?[]const u8 = null,
    /// In the recruit pools, so duplicates pay its Shards. A hero outside them ranks with Essence only.
    recruit: bool,
};

pub const Slot = struct { id: u8, name: []const u8 };

/// What one rarity allows on a piece.
pub const RarityRule = struct {
    affixes: u8,
    /// A unique power in the item's `power` field (dsq: Legendary and Mythic).
    unique: bool = false,
    sockets_min: u8,
    sockets_max: u8,
    /// May carry an Imbue set; must match `forge.imbue.min_rarity`.
    set: bool,
    /// Affix range scale, permille of the Rare value.
    range_permille: u16,
};

pub const GearDef = struct {
    id: u32,
    name: []const u8,
    slot: u8,
    rarity: ItemRarity,
    /// The unique power (a `powers` id) on rarities that carry one.
    power: ?u16 = null,
};

pub const AffixDef = struct { id: u16, name: []const u8 };

/// One slot's rolls at Rare, Tier I (drops and Forge Reroll draw from its scaled copy).
pub const SlotPool = struct { slot: u8, rolls: []const AffixRoll };

pub const Power = struct { id: u16, name: []const u8, slots: []const u8 };

pub const Set = struct { id: u16, name: []const u8, slots: []const u8 };

/// A tutorial piece with fixed affixes (each value inside its scaled pool range).
pub const Starter = struct { def: u32, tier: u8 = 1, affixes: []const gear.Affix };

pub const Content = struct {
    game: []const u8,
    /// `draft` until the design owner signs the values; the bake reports it.
    status: Status,
    heroes: []const Hero,
    slots: []const Slot,
    rarity: schema.RarityTable(RarityRule),
    /// Affix range scale per tier I..N, permille; its length is the tier count.
    tier_permille: []const u16,
    /// Scaled ranges floor to a multiple of this.
    round_to: u16 = 1,
    gear: []const GearDef = &.{},
    affixes: []const AffixDef = &.{},
    pools: []const SlotPool = &.{},
    powers: []const Power = &.{},
    sets: []const Set = &.{},
    starter_gear: []const Starter = &.{},
};

pub fn slotPool(c: *const Content, slot: u8) ?[]const AffixRoll {
    for (c.pools) |p| if (p.slot == slot) return p.rolls;
    return null;
}

/// The pool `slot` rolls at `rarity` and `tier` (1-based), written to `buf`: each range scaled and floored to
/// `round_to`, weights unchanged. Null when the slot has no pool or the tier is out of range. Pass it to
/// `forge.reroll` and to drop rolls. Content must have passed `validate` (`load` does both).
pub fn scaledPool(c: *const Content, slot: u8, rarity: ItemRarity, tier: u8, buf: *[max_pool_rows]AffixRoll) ?[]const AffixRoll {
    const rolls = slotPool(c, slot) orelse return null;
    if (tier == 0 or tier > c.tier_permille.len) return null;
    std.debug.assert(rolls.len <= max_pool_rows); // validate
    const m = scaleOf(c, rarity, tier);
    for (rolls, 0..) |r, i| buf[i] = .{ .id = r.id, .min = scale(r.min, m, c.round_to), .max = scale(r.max, m, c.round_to), .weight = r.weight };
    return buf[0..rolls.len];
}

fn scaleOf(c: *const Content, rarity: ItemRarity, tier: u8) i64 {
    return @as(i64, c.rarity.of(rarity).range_permille) * c.tier_permille[tier - 1];
}

/// ⌊v × m / 10⁶⌋ floored to a multiple of `round_to`; `validate` keeps every result inside i32.
fn scale(v: i32, m: i64, round_to: u16) i32 {
    const x = @divFloor(@as(i64, v) * m, 1_000_000);
    return @intCast(x - @mod(x, round_to));
}

/// The Imbue sets `slot` may take, written to `buf` (for `forge.imbue`'s `eligible_sets`).
pub fn eligibleSets(c: *const Content, slot: u8, buf: *[max_sets]u16) []const u16 {
    std.debug.assert(c.sets.len <= max_sets); // validate
    var n: usize = 0;
    for (c.sets) |s| if (std.mem.indexOfScalar(u8, s.slots, slot) != null) {
        buf[n] = s.id;
        n += 1;
    };
    return buf[0..n];
}

pub fn findGear(c: *const Content, id: u32) ?*const GearDef {
    for (c.gear) |*g| if (g.id == id) return g;
    return null;
}

/// Parses a content file and runs `validate` against the loaded economy: the run-time counterpart of the bake's
/// check, for a game that ships or receives the file. Allocates at load only.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8, e: *const schema.Economy, why: *[]const u8) (std.json.ParseError(std.json.Scanner) || error{InvalidContent})!std.json.Parsed(Content) {
    var p = try std.json.parseFromSlice(Content, gpa, bytes, .{ .allocate = .alloc_always });
    errdefer p.deinit();
    try validate(&p.value, e, why);
    return p;
}

/// A recruit rarity the standard can pay (odds above zero, or the ten-recruit floor) with no recruitable hero of
/// that rarity; null when every one has a hero. A draft may have gaps (the bake notes them); `validate` refuses them
/// once the content is signed.
pub fn recruitGap(c: *const Content, e: *const schema.Economy) ?[]const u8 {
    for (std.enums.values(schema.RecruitRarity)) |r| {
        const odds = switch (r) {
            inline else => |t| @field(e.banner.recruit.odds_bp, @tagName(t)),
        };
        if (odds == 0 and e.banner.recruit.ten_floor != r) continue;
        for (c.heroes) |h| {
            if (h.recruit and h.rarity == r) break;
        } else return switch (r) {
            .rare => "no recruitable Rare hero, but recruit can pay one",
            .epic => "no recruitable Epic hero, but recruit can pay one",
            .legendary => "no recruitable Legendary hero, but recruit can pay one",
        };
    }
    return null;
}

fn bad(why: *[]const u8, msg: []const u8) error{InvalidContent} {
    why.* = msg;
    return error.InvalidContent;
}

/// Bake checks over the content against the resolved economy. On failure `why` names the rule.
pub fn validate(c: *const Content, e: *const schema.Economy, why: *[]const u8) error{InvalidContent}!void {
    // Heroes.
    if (c.heroes.len == 0) return bad(why, "content needs at least one hero");
    for (c.heroes, 0..) |h, i| {
        for (c.heroes[0..i]) |o| {
            if (o.id == h.id) return bad(why, "two heroes share an id");
            if (std.mem.eql(u8, o.name, h.name)) return bad(why, "two heroes share a name");
        }
        if (h.access == .recruit and !h.recruit) return bad(why, "a recruit-only hero must be in the recruit pools");
        if ((h.access == .stage or h.access == .milestone) and h.unlock == null) return bad(why, "a stage or milestone hero names its unlock");
    }

    // Slots, tiers, rarity rules.
    if (c.slots.len == 0) return bad(why, "content needs at least one gear slot");
    for (c.slots, 0..) |s, i| for (c.slots[0..i]) |o| if (o.id == s.id) return bad(why, "two gear slots share an id");
    if (c.tier_permille.len == 0 or c.tier_permille.len > std.math.maxInt(u8)) return bad(why, "content needs 1..255 tiers");
    for (c.tier_permille) |t| if (t == 0) return bad(why, "a tier scale must be positive");
    if (c.round_to == 0) return bad(why, "round_to must be positive");
    for (e.banner.gear.tiers) |t| if (t.tier == 0 or t.tier > c.tier_permille.len) return bad(why, "the gear banner pulls a tier the content does not scale");
    var most_affixes: u8 = 0;
    for (std.enums.values(ItemRarity)) |r| {
        const rule = c.rarity.of(r);
        if (rule.affixes == 0 or rule.affixes > gear.max_affixes) return bad(why, "a rarity rolls 1..6 affixes");
        if (rule.sockets_min > rule.sockets_max or rule.sockets_max > gear.max_sockets) return bad(why, "a rarity's socket range is out of order or above the item's sockets");
        if (rule.range_permille == 0) return bad(why, "a rarity's range scale must be positive");
        const imbuable = @intFromEnum(r) >= @intFromEnum(e.forge.imbue.min_rarity);
        if (rule.set != imbuable) return bad(why, "rarities that carry sets must match forge.imbue.min_rarity");
        most_affixes = @max(most_affixes, rule.affixes);
    }

    if (c.status == .signed) if (recruitGap(c, e)) |msg| return bad(why, msg);

    // One id space for affixes, powers and sets.
    for (c.affixes, 0..) |a, i| for (c.affixes[0..i]) |o| if (o.id == a.id) return bad(why, "two affixes share an id");
    for (c.powers, 0..) |p, i| {
        for (c.powers[0..i]) |o| if (o.id == p.id) return bad(why, "two powers share an id");
        if (isAffix(c, p.id)) return bad(why, "a power id is also an affix id");
        try checkSlots(c, p.slots, why);
    }
    if (c.sets.len > max_sets) return bad(why, "content has more than max_sets sets");
    for (c.sets, 0..) |s, i| {
        for (c.sets[0..i]) |o| if (o.id == s.id) return bad(why, "two sets share an id");
        if (isAffix(c, s.id) or isPower(c, s.id)) return bad(why, "a set id is also an affix or power id");
        try checkSlots(c, s.slots, why);
    }

    // Slot pools: the Forge's own rules at every scale, known affixes, each once, and one row more than the most
    // affixes a piece rolls, so a full piece always has another affix to reroll into.
    var top_scale: i64 = 0;
    var low_scale: i64 = std.math.maxInt(i64);
    for (std.enums.values(ItemRarity)) |x| for (1..c.tier_permille.len + 1) |t| {
        const m = scaleOf(c, x, @intCast(t));
        top_scale = @max(top_scale, m);
        low_scale = @min(low_scale, m);
    };
    for (c.pools, 0..) |p, i| {
        for (c.pools[0..i]) |o| if (o.slot == p.slot) return bad(why, "two pools share a slot");
        if (!isSlot(c, p.slot)) return bad(why, "a pool names an unknown slot");
        if (p.rolls.len > max_pool_rows) return bad(why, "a slot pool has more than max_pool_rows rows");
        if (p.rolls.len < @as(usize, most_affixes) + 1) return bad(why, "a slot pool needs one row more than the most affixes a piece rolls");
        var total: u64 = 0;
        for (p.rolls, 0..) |r, j| {
            if (!isAffix(c, r.id)) return bad(why, "a pool rolls an unknown affix");
            for (p.rolls[0..j]) |o| if (o.id == r.id) return bad(why, "a pool names one affix twice");
            if (r.weight == 0 or r.min > r.max) return bad(why, "a pool roll needs a positive weight and min ≤ max");
            if (r.min < 0) return bad(why, "a pool roll's range must be non-negative");
            if (@divFloor(@as(i64, r.max) * top_scale, 1_000_000) > std.math.maxInt(i32)) return bad(why, "a pool roll overflows at the top scale");
            if (scale(r.min, low_scale, c.round_to) <= 0) return bad(why, "a pool roll scales to 0 at the lowest rarity and tier");
            total += r.weight;
        }
        if (total > std.math.maxInt(u32)) return bad(why, "a pool's total weight overflows");
    }
    for (c.slots) |s| if (slotPool(c, s.id) == null) return bad(why, "every gear slot needs a pool");

    // Gear definitions: known slot and a power exactly where the rarity has one.
    for (c.gear, 0..) |g, i| {
        for (c.gear[0..i]) |o| if (o.id == g.id) return bad(why, "two gear definitions share an id");
        if (!isSlot(c, g.slot)) return bad(why, "a gear definition names an unknown slot");
        const rule = c.rarity.of(g.rarity);
        if (g.power) |pid| {
            if (!rule.unique) return bad(why, "a gear definition has a power its rarity does not carry");
            const pw = for (c.powers) |*p| {
                if (p.id == pid) break p;
            } else return bad(why, "a gear definition names an unknown power");
            if (std.mem.indexOfScalar(u8, pw.slots, g.slot) == null) return bad(why, "a gear definition's power does not fit its slot");
        } else if (rule.unique) return bad(why, "a definition of a unique-power rarity needs its power");
    }

    // Starter pieces: the rarity's affix count, distinct affixes from the slot's pool, values inside the scaled range.
    for (c.starter_gear) |s| {
        const g = findGear(c, s.def) orelse return bad(why, "a starter piece names an unknown gear definition");
        if (s.tier == 0 or s.tier > c.tier_permille.len) return bad(why, "a starter piece's tier is out of range");
        if (s.affixes.len != c.rarity.of(g.rarity).affixes) return bad(why, "a starter piece needs its rarity's affix count");
        const rolls = slotPool(c, g.slot).?; // every slot has a pool (above)
        const m = scaleOf(c, g.rarity, s.tier);
        for (s.affixes, 0..) |a, j| {
            for (s.affixes[0..j]) |o| if (o.id == a.id) return bad(why, "a starter piece names one affix twice");
            const r = for (rolls) |r| {
                if (r.id == a.id) break r;
            } else return bad(why, "a starter affix is not in its slot's pool");
            if (a.value < scale(r.min, m, c.round_to) or a.value > scale(r.max, m, c.round_to)) return bad(why, "a starter affix is outside its scaled range");
        }
    }
}

fn isSlot(c: *const Content, id: u8) bool {
    for (c.slots) |s| if (s.id == id) return true;
    return false;
}

fn isAffix(c: *const Content, id: u16) bool {
    for (c.affixes) |a| if (a.id == id) return true;
    return false;
}

fn isPower(c: *const Content, id: u16) bool {
    for (c.powers) |p| if (p.id == id) return true;
    return false;
}

fn checkSlots(c: *const Content, slots: []const u8, why: *[]const u8) error{InvalidContent}!void {
    if (slots.len == 0) return bad(why, "a power or set needs at least one slot");
    for (slots, 0..) |s, i| {
        if (!isSlot(c, s)) return bad(why, "a power or set names an unknown slot");
        if (std.mem.indexOfScalar(u8, slots[0..i], s) != null) return bad(why, "a power or set names one slot twice");
    }
}
