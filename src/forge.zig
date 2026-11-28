//! Forge: Upgrade with the failure-only Bonus guarantee, locked-affix Reroll, Transfer, Salvage, Imbue, Rune fusion,
//! sockets and equip. Nothing breaks or downgrades an item, and no action destroys one except Salvage.
//!
//! Each paid action is one atomic step: the cost goes through `grant` (which refuses or commits as a whole), and
//! only then does the action draw from the Forge stream and change the item. A refused spend changes nothing and
//! draws nothing. Prices come from `economy.forge`; pools and eligible sets are content.

const std = @import("std");
const Rng = @import("gk_rng").Rng;
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const gear = @import("econ/gear.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Source = types.Source;
const Receipt = types.Receipt;
const GearItem = gear.GearItem;
const ItemRarity = gear.ItemRarity;
const Cfg = schema.Forge;

pub const Error = types.Error || error{
    /// No inventory item with that uid (overflow-box items must be claimed first, except for Salvage).
    NotFound,
    MaxLevel,
    /// The reroll pool has no eligible affix once the item's other affixes are excluded.
    EmptyPool,
    /// A content pool entry with weight 0, `min > max`, or totals out of range.
    InvalidPool,
    InvalidIndex,
    /// Transfer would not raise the target.
    NoGain,
    SlotMismatch,
    SameItem,
    Equipped,
    Socketed,
    Locked,
    RarityTooLow,
    NotEligible,
    NoChange,
    InvalidLevel,
    SocketFull,
    SocketEmpty,
};

pub const Cost = struct { gold: u64, materials: u64 };

/// `ceil(base × m / 1000)`.
pub fn scaled(base: u32, m: u32) u64 {
    return ceilDiv(@as(u128, base) * m, 1000);
}

/// Price of the attempt from `level` to `level + 1`. `level` must be below the row count (`upgrade` refuses
/// `MaxLevel` first).
pub fn upgradeCost(cfg: *const Cfg, rarity: ItemRarity, level: u8) Cost {
    std.debug.assert(level < cfg.upgrade.len);
    const row = cfg.upgrade[level];
    const m = cfg.rarity_permille.of(rarity);
    return .{ .gold = scaled(row.gold, m), .materials = scaled(row.materials, m) };
}

/// Price of a reroll after `prior` completed rerolls: one rounding of base × rarity × step factor.
pub fn rerollCost(cfg: *const Cfg, rarity: ItemRarity, prior: u16) Cost {
    const r = cfg.reroll;
    const m: u128 = cfg.rarity_permille.of(rarity);
    const step: u128 = @min(@as(u128, r.cap_permille), 1000 + @as(u128, r.step_permille) * prior);
    return .{ .gold = ceilDiv(r.gold * m * step, 1_000_000), .materials = ceilDiv(r.materials * m * step, 1_000_000) };
}

pub fn imbueCost(cfg: *const Cfg, rarity: ItemRarity) Cost {
    const m = cfg.rarity_permille.of(rarity);
    return .{ .gold = scaled(cfg.imbue.gold, m), .materials = scaled(cfg.imbue.materials, m) };
}

/// Materials Salvage pays: the rarity base plus `refund_permille` of the nominal Materials of the rows upgraded on
/// this item above `transferred` and of its completed rerolls. Nominal, so failed attempts are not refunded. Also the
/// auto-salvage value of a fresh drop.
pub fn salvageValue(cfg: *const Cfg, item: *const GearItem) u64 {
    const m = cfg.rarity_permille.of(item.rarity);
    var nominal: u64 = 0;
    var l: usize = item.transferred;
    while (l < @min(item.level, cfg.upgrade.len)) : (l += 1) nominal += scaled(cfg.upgrade[l].materials, m);
    var p: u16 = 0;
    while (p < item.rerolls) : (p += 1) nominal += rerollCost(cfg, item.rarity, p).materials;
    return cfg.salvage.base_materials.of(item.rarity) + nominal * cfg.salvage.refund_permille / 1000;
}

pub const UpgradeResult = struct { success: bool, levels: u8, bonus: u16 };

/// One Upgrade attempt. A full bar succeeds for `bonus_levels` (capped at max) with no roll and empties the bar;
/// otherwise a `below(10000) < success_bp` roll adds one level (bar unchanged) or fills the bar by the row's points.
pub fn upgrade(cfg: *const Cfg, acct: *Account, ctx: Ctx, uid: u32, rng: *Rng, src: Source, out: *Receipt) Error!UpgradeResult {
    const it = acct.item(uid) orelse return error.NotFound;
    if (it.level >= cfg.upgrade.len) return error.MaxLevel;
    var buf: [2]Line = undefined;
    try grant.spend(acct, ctx, costLines(upgradeCost(cfg, it.rarity, it.level), &buf), src, out);

    const row = cfg.upgrade[it.level];
    const max: u8 = @intCast(cfg.upgrade.len);
    if (it.bonus >= cfg.bonus_bar) {
        const gained = @min(cfg.bonus_levels, max - it.level);
        it.level += gained;
        it.bonus = 0;
        return .{ .success = true, .levels = gained, .bonus = 0 };
    }
    if (rng.below(10000) < row.success_bp) {
        it.level += 1;
        return .{ .success = true, .levels = 1, .bonus = it.bonus };
    }
    it.bonus = @min(cfg.bonus_bar, it.bonus +| row.bonus_points);
    return .{ .success = false, .levels = 0, .bonus = it.bonus };
}

/// Content: one affix a slot and rarity can roll, with its integer value range and optional weight.
pub const AffixRoll = struct { id: u16, min: i32, max: i32, weight: u32 = 1 };

/// Rerolls affix `index`, keeping the others locked. The new affix is drawn by weight from `pool` minus the item's
/// other affixes (the rerolled one may return with a new value); its value is uniform in its range. Refused before
/// the spend if nothing is eligible. The displayed odds are the same weights (`rerollOdds`).
pub fn reroll(cfg: *const Cfg, acct: *Account, ctx: Ctx, uid: u32, index: u8, pool: []const AffixRoll, rng: *Rng, src: Source, out: *Receipt) Error!gear.Affix {
    const it = acct.item(uid) orelse return error.NotFound;
    if (index >= it.affix_len) return error.InvalidIndex;
    const total = try eligibleWeight(it, index, pool);
    var buf: [2]Line = undefined;
    try grant.spend(acct, ctx, costLines(rerollCost(cfg, it.rarity, it.rerolls), &buf), src, out);

    var r: u64 = rng.below(@intCast(total));
    const pick = for (pool) |e| {
        if (!eligible(it, index, e.id)) continue;
        if (r < e.weight) break e;
        r -= e.weight;
    } else unreachable;
    const span: u64 = @intCast(@as(i64, pick.max) - pick.min + 1);
    const value: i32 = @intCast(@as(i64, pick.min) + rng.below(@intCast(span)));
    it.affixes[index] = .{ .id = pick.id, .value = value };
    it.rerolls +|= 1;
    return it.affixes[index];
}

/// The total eligible weight for a reroll of `index`: the denominator of the displayed odds.
pub fn rerollOdds(item: *const GearItem, index: u8, pool: []const AffixRoll) Error!u32 {
    if (index >= item.affix_len) return error.InvalidIndex;
    return eligibleWeight(item, index, pool);
}

/// Moves upgrade levels from `source_uid` to `target_uid`: the target becomes `max(target, floor(source × level_bp
/// / 10000))` and records that level in `transferred`; the source stays in the inventory at +0 with an empty bar.
/// Free. Refused if it would not raise the target.
pub fn transfer(cfg: *const Cfg, acct: *Account, source_uid: u32, target_uid: u32) Error!u8 {
    if (source_uid == target_uid) return error.SameItem;
    const s = acct.item(source_uid) orelse return error.NotFound;
    const t = acct.item(target_uid) orelse return error.NotFound;
    if (cfg.transfer.same_slot and s.slot != t.slot) return error.SlotMismatch;
    const moved: u8 = @intCast(@min(cfg.upgrade.len, @as(u32, s.level) * cfg.transfer.level_bp / 10000));
    if (moved <= t.level) return error.NoGain;
    t.level = moved;
    t.transferred = moved;
    s.level = 0;
    s.bonus = 0;
    s.transferred = 0;
    return moved;
}

/// Turns an item (in the inventory or the overflow box) into Materials (`salvageValue`). Refuses an equipped,
/// socketed (remove the Runes first) or locked item. Returns the Materials paid.
pub fn salvage(cfg: *const Cfg, acct: *Account, ctx: Ctx, uid: u32, src: Source, out: *Receipt) Error!u64 {
    const it: *const GearItem = if (acct.findGear(uid)) |i| &acct.gear[i] else if (acct.findOverflow(uid)) |i| &acct.overflow[i] else return error.NotFound;
    if (it.hero != null) return error.Equipped;
    if (it.socketed()) return error.Socketed;
    if (it.locked) return error.Locked;
    const value = salvageValue(cfg, it);
    var lines: [2]Line = undefined;
    var n: usize = 0;
    if (value > 0) {
        lines[n] = .currency(.materials, @intCast(value));
        n += 1;
    }
    lines[n] = .{ .kind = .gear, .id = uid, .amount = -1 };
    n += 1;
    try grant.apply(acct, ctx, lines[0..n], src, out);
    return value;
}

/// Sets the item's set to `set`, one of the content sets `eligible` for its slot. Epic+ (`min_rarity`); re-imbuing
/// overwrites at the same price.
pub fn imbue(cfg: *const Cfg, acct: *Account, ctx: Ctx, uid: u32, set: u16, eligible_sets: []const u16, src: Source, out: *Receipt) Error!void {
    const it = acct.item(uid) orelse return error.NotFound;
    if (@intFromEnum(it.rarity) < @intFromEnum(cfg.imbue.min_rarity)) return error.RarityTooLow;
    if (std.mem.indexOfScalar(u16, eligible_sets, set) == null) return error.NotEligible;
    if (it.set == set) return error.NoChange;
    var buf: [2]Line = undefined;
    try grant.spend(acct, ctx, costLines(imbueCost(cfg, it.rarity), &buf), src, out);
    it.set = set;
}

/// A Rune holding id: `type << 8 | level`, levels 1..`rune_fusion.max_level`. Content names the types and their
/// stats; the package owns the layout so fusion derives its target. Persisted (see hub spec product/save-proposal.md).
pub const RuneId = struct {
    type: u16,
    level: u8,

    pub fn pack(r: RuneId) u32 {
        return @as(u32, r.type) << 8 | r.level;
    }

    /// Null for an id outside the layout (bits above 24, or level 0) or above `max_level`.
    pub fn unpack(id: u32, max_level: u8) ?RuneId {
        const level: u8 = @truncate(id);
        if (id >> 24 != 0 or level == 0 or level > max_level) return null;
        return .{ .type = @intCast(id >> 8), .level = level };
    }
};

/// Fuses `inputs` Runes of one type and level into one of the next level, for `gold[level - 1]`. The target is
/// derived, never named by the caller. Returns the new Rune's id.
pub fn fuse(cfg: *const Cfg, acct: *Account, ctx: Ctx, from: u32, src: Source, out: *Receipt) Error!u32 {
    const f = cfg.rune_fusion;
    const r = RuneId.unpack(from, f.max_level) orelse return error.InvalidLevel;
    if (r.level == f.max_level) return error.MaxLevel;
    const to = (RuneId{ .type = r.type, .level = r.level + 1 }).pack();
    var cost: [2]Line = undefined;
    cost[0] = .{ .kind = .runes, .id = from, .amount = f.inputs };
    var n: usize = 1;
    const gold = f.gold[r.level - 1];
    if (gold > 0) {
        cost[1] = .currency(.gold, gold);
        n = 2;
    }
    try grant.exchange(acct, ctx, cost[0..n], &.{.{ .kind = .runes, .id = to, .amount = 1 }}, src, out);
    return to;
}

/// Moves one `rune` from its stack into socket `index` of the item.
pub fn socket(cfg: *const Cfg, acct: *Account, ctx: Ctx, uid: u32, index: u8, rune: u32, src: Source, out: *Receipt) Error!void {
    if (RuneId.unpack(rune, cfg.rune_fusion.max_level) == null) return error.InvalidLevel;
    const it = acct.item(uid) orelse return error.NotFound;
    if (index >= it.socket_count) return error.InvalidIndex;
    if (it.sockets[index] != null) return error.SocketFull;
    try grant.spend(acct, ctx, &.{.{ .kind = .runes, .id = rune, .amount = 1 }}, src, out);
    it.sockets[index] = rune;
}

/// Returns the rune in socket `index` to its stack. Free.
pub fn unsocket(acct: *Account, ctx: Ctx, uid: u32, index: u8, src: Source, out: *Receipt) Error!void {
    const it = acct.item(uid) orelse return error.NotFound;
    if (index >= it.socket_count) return error.InvalidIndex;
    const rune = it.sockets[index] orelse return error.SocketEmpty;
    try grant.apply(acct, ctx, &.{.{ .kind = .runes, .id = rune, .amount = 1 }}, src, out);
    it.sockets[index] = null;
}

/// Equips the item on `hero` (null unequips). The hero's other item in the same slot comes off; its uid is returned.
pub fn equip(acct: *Account, uid: u32, hero: ?u32) Error!?u32 {
    const it = acct.item(uid) orelse return error.NotFound;
    var displaced: ?u32 = null;
    if (hero) |h| for (acct.gear[0..acct.gear_len]) |*other| {
        if (other.uid != uid and other.hero == h and other.slot == it.slot) {
            other.hero = null;
            displaced = other.uid;
        }
    };
    it.hero = hero;
    return displaced;
}

/// Moves an item from the overflow box into the inventory. `CapacityExceeded` while the inventory is full.
pub fn claimOverflow(acct: *Account, uid: u32) Error!void {
    if (acct.findOverflow(uid) == null) return error.NotFound;
    if (acct.gear_len >= acct.gear.len) return error.CapacityExceeded;
    const body = acct.removeGear(uid);
    acct.insertGear(body, false);
}

/// Auto-salvage at grant, the duplicates pattern: before `applyItems`, swap each `{gear, uid, +1}` line whose body
/// matches `rarities` (bit `1 << rarity`) and is not locked for its Materials, and drop the body. A game's own filter
/// (an element tag) runs the same way by removing bodies first. Pure; returns the new lengths.
pub fn autoSalvage(cfg: *const Cfg, rarities: u8, lines: []Line, items: []GearItem) struct { lines: usize, items: usize } {
    for (items) |b| std.debug.assert(b.uid != 0); // 0 is never minted; it marks a dropped body below
    var nl: usize = 0;
    for (lines) |l| {
        var keep = l;
        if (l.kind == .gear and l.amount == 1) {
            if (indexOfUid(items, l.id)) |bi| {
                const body = items[bi];
                if (!body.locked and rarities & (@as(u8, 1) << @as(u3, @intCast(@intFromEnum(body.rarity)))) != 0) {
                    const v = salvageValue(cfg, &body);
                    keep = .currency(.materials, @intCast(v));
                    items[bi].uid = 0; // mark dropped
                    if (v == 0) continue;
                }
            }
        }
        lines[nl] = keep;
        nl += 1;
    }
    var ni: usize = 0;
    for (items) |b| if (b.uid != 0) {
        items[ni] = b;
        ni += 1;
    };
    return .{ .lines = nl, .items = ni };
}

fn indexOfUid(items: []const GearItem, uid: u32) ?usize {
    for (items, 0..) |b, i| if (b.uid == uid) return i;
    return null;
}

fn eligible(item: *const GearItem, index: u8, id: u16) bool {
    for (item.affixes[0..item.affix_len], 0..) |a, i| if (i != index and a.id == id) return false;
    return true;
}

fn eligibleWeight(item: *const GearItem, index: u8, pool: []const AffixRoll) Error!u32 {
    var total: u64 = 0;
    for (pool) |e| {
        if (e.weight == 0 or e.min > e.max) return error.InvalidPool;
        if (@as(i64, e.max) - e.min + 1 > std.math.maxInt(u32)) return error.InvalidPool;
        if (eligible(item, index, e.id)) total += e.weight;
    }
    if (total == 0) return error.EmptyPool;
    if (total > std.math.maxInt(u32)) return error.InvalidPool;
    return @intCast(total);
}

fn costLines(c: Cost, buf: *[2]Line) []const Line {
    var n: usize = 0;
    if (c.gold > 0) {
        buf[n] = .currency(.gold, @intCast(c.gold));
        n += 1;
    }
    if (c.materials > 0) {
        buf[n] = .currency(.materials, @intCast(c.materials));
        n += 1;
    }
    return buf[0..n];
}

fn ceilDiv(n: u128, d: u128) u64 {
    return @intCast((n + d - 1) / d);
}
