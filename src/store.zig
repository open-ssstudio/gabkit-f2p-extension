//! Store rules shared by both games: offer checks and limit periods, purchase bundles, Gem packs and the
//! over-limit refund, value badges, Growth Fund claims, the Gem Vault, the Gem Rebate, pushed offers (Moments and
//! reminders) and the content catalog's bake guardrails.
//!
//! The server decides: it runs `check` against its own purchase counts and grants every purchase. The client runs
//! the same calls to display the store. State structs here are caller-owned (server state; see
//! hub spec product/save-proposal.md) and are written only after the grant succeeds.

const std = @import("std");
const schema = @import("standard/schema.zig");
const bounds = @import("standard/bounds.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const gear = @import("econ/gear.zig");
const idle = @import("idle.zig");
const calendar = @import("calendar.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const GearItem = gear.GearItem;
const Store = schema.Store;
const Offer = schema.Offer;
const OfferLine = schema.OfferLine;
const Limit = schema.Limit;

pub const Error = types.Error || error{
    /// The offer's content unlock predicate (or content window) does not hold.
    Locked,
    /// Outside the standard window (the Newcomer offer's days from install).
    OutsideWindow,
    /// The offer's limit for this period is used.
    OverLimit,
    /// The bundle grants a flag the account already owns; the store sheet does not open.
    Owned,
    /// Fills that don't match the offer's holes, or a gear fill with no matching body.
    InvalidFill,
    UnknownPack,
    UnknownFund,
    /// The account does not own the fund tier, or nothing reached is unclaimed.
    NothingToClaim,
    VaultEmpty,
    /// Pushed offers: during a run, dismissed for good, in the quiet window, or over the daily count.
    InRun,
    Dismissed,
    Quiet,
    PushedCapReached,
};

// ---- Limits and checks ----

/// The period a purchase counts in, for the server's `(account, offer, period)` count; null for `none`.
pub const period = calendar.period;
pub const month = calendar.month;
pub const Scope = calendar.Scope;

pub const Facts = struct {
    now: i64,
    install_at: i64,
    /// The row's content unlock predicate and content window hold (true when it has none).
    unlocked: bool = true,
    /// Purchases of this offer in its current `period`, from the server's counts.
    bought: u32 = 0,
};

/// Whether `offer` can be bought now. The server's answer, against its own counts, decides; the client's only
/// displays. The quiet window never applies here: it holds back pushed offers, not the store.
pub fn check(offer: *const Offer, f: Facts) Error!void {
    if (!f.unlocked) return error.Locked;
    if (offer.window_days) |d| {
        if (f.now < f.install_at or f.now >= f.install_at + @as(i64, d) * idle.day_s) return error.OutsideWindow;
    }
    if (offer.limit != .none and f.bought >= 1) return error.OverLimit;
}

// ---- Bundles and purchases ----

pub fn holes(offer: *const Offer) usize {
    var n: usize = 0;
    for (offer.contents) |l| n += @intFromBool(l.id == null);
    return n;
}

/// The offer's grant lines with its holes filled in order (`fills`: one content id per hole; a gear hole names the
/// item definition, and its line takes the uid of the next body in `items` of that definition).
pub fn bundle(offer: *const Offer, fills: []const u32, items: []const GearItem, out: []Line) Error![]Line {
    if (fills.len != holes(offer) or offer.contents.len > out.len) return error.InvalidFill;
    var f: usize = 0;
    var g: usize = 0;
    for (offer.contents, 0..) |l, i| {
        var id = l.id orelse blk: {
            f += 1;
            break :blk fills[f - 1];
        };
        if (l.kind == .gear) {
            if (g == items.len or items[g].def != id) return error.InvalidFill;
            id = items[g].uid;
            g += 1;
        }
        out[i] = .{ .kind = l.kind, .id = id, .amount = l.amount };
    }
    if (g != items.len) return error.InvalidFill;
    return out[0..offer.contents.len];
}

/// Refuses a bundle that grants a flag the account already owns. There is no Gem value per line (an invented anchor
/// price), so the sheet does not open; a transaction that still arrives gets `refundGems` of the whole price.
pub fn refuseOwned(acct: *const Account, lines: []const Line) Error!void {
    for (lines, 0..) |l, i| if (types.holding(l.kind) == .flag) {
        if (acct.owns(l.kind, l.id)) return error.Owned;
        // A flag named twice would sell its second line for nothing.
        for (lines[0..i]) |q| if (q.kind == l.kind and q.id == l.id) return error.InvalidFill;
    };
}

/// Grants a purchased offer (server authority) in one receipt, `Source{ .offer, order }`. `requires` is the catalog
/// row's: an upgrade is `Locked` unless the buyer owns that base entitlement.
pub fn purchase(offer: *const Offer, fills: []const u32, requires: ?u32, items: []const GearItem, acct: *Account, ctx: Ctx, order: u64, out: *Receipt) Error!void {
    // validateCatalog pairs them; a caller that drops `requires` on an upgrade fails closed.
    if (offer.upgrade_of != null and requires == null) return error.Locked;
    std.debug.assert(offer.upgrade_of != null or requires == null);
    if (ctx.authority != .server) return error.ServerAuthoritative;
    if (requires) |id| if (!acct.owns(.entitlement, id)) return error.Locked;
    var buf: [types.max_receipt_lines]Line = undefined;
    const lines = try bundle(offer, fills, items, &buf);
    try refuseOwned(acct, lines);
    try grant.applyItems(acct, ctx, lines, items, .{ .tag = .offer, .ref = order }, out);
}

/// Gems at the Gem-ladder rate for a price: ⌊cents × gems / pack_cents⌋ of the best rate among packs priced at or
/// below it, without the first-purchase double; 0 below the smallest pack. Used for a purchase that arrives past
/// its limit or for an owned bundle, so no money is lost.
pub fn refundGems(store: *const Store, cents: u32) u32 {
    var best: u64 = 0;
    for (store.gem_packs) |p| if (p.usd_cents <= cents) {
        best = @max(best, @as(u64, cents) * p.gems / p.usd_cents);
    };
    return @intCast(@min(best, std.math.maxInt(u32)));
}

/// Grants `refundGems(cents)` (server authority).
pub fn refund(store: *const Store, cents: u32, acct: *Account, ctx: Ctx, order: u64, out: *Receipt) Error!u32 {
    const gems = refundGems(store, cents);
    if (gems == 0) {
        out.* = .{ .source = .{ .tag = .offer, .ref = order }, .rules = ctx.rules };
        return 0;
    }
    try grant.apply(acct, ctx, &.{.currency(.gems, gems)}, .{ .tag = .offer, .ref = order }, out);
    return gems;
}

/// First-time doubles taken, one bit per Gem pack index.
pub const PackFirsts = struct { mask: u64 = 0 };

pub fn packGems(store: *const Store, index: usize, firsts: PackFirsts) Error!u32 {
    if (index >= store.gem_packs.len) return error.UnknownPack;
    const g = store.gem_packs[index].gems;
    const first = store.first_purchase_double and firsts.mask & (@as(u64, 1) << @intCast(index)) == 0;
    return if (first) g * 2 else g;
}

/// Grants a Gem pack, doubling the first purchase of its size, and records the double.
pub fn buyPack(store: *const Store, index: usize, firsts: *PackFirsts, acct: *Account, ctx: Ctx, order: u64, out: *Receipt) Error!u32 {
    const gems = try packGems(store, index, firsts.*);
    try grant.apply(acct, ctx, &.{.currency(.gems, gems)}, .{ .tag = .offer, .ref = order }, out);
    firsts.mask |= @as(u64, 1) << @intCast(index);
    return gems;
}

/// Value badge in percent of the Gem-pack baseline at the same price (e.g. 250 for "2.5×"). Only bundles of Gems
/// and Scrolls get one (Scrolls at `gems_per_scroll`); any other content has no Gem value, so no badge (null).
pub fn badgePercent(store: *const Store, gems_per_scroll: u32, cents: u32, lines: []const OfferLine) ?u32 {
    const base = refundGems(store, cents);
    if (base == 0) return null;
    var value: u64 = 0;
    for (lines) |l| {
        if (l.kind != .currency) return null;
        const c: types.Currency = @enumFromInt(l.id orelse return null);
        const a: u64 = @intCast(l.amount);
        value += switch (c) {
            .gems => a,
            .scrolls => a * gems_per_scroll,
            else => return null,
        };
    }
    return @intCast(value * 100 / base);
}

// ---- Growth Funds ----

pub const FundTier = enum { premium, basic };

/// Milestones claimed, per tier (bit per milestone).
pub const FundClaims = struct { premium: u64 = 0, basic: u64 = 0 };

pub const FundOwned = struct { premium: bool = false, basic: bool = false };

/// One tier's lines for one milestone into `out`; Basic floors each line and drops zeros.
pub fn fundLines(store: *const Store, fund: *const schema.GrowthFund, tier: FundTier, milestone: usize, out: []Line) []Line {
    var n: usize = 0;
    for (fund.milestones[milestone]) |l| {
        const a = if (tier == .premium) l.amount else @divFloor(l.amount * store.fund_basic_permille, 1000);
        if (a == 0) continue;
        out[n] = .{ .kind = l.kind, .id = l.id.?, .amount = a };
        n += 1;
    }
    return out[0..n];
}

/// Pays every reached, unclaimed milestone of each owned tier in one receipt (`Source{ .growth_fund, fund }`):
/// buying late pays what was already reached. `reached` is the content predicate per milestone, as a bit mask.
pub fn claimFund(store: *const Store, fund: usize, owned: FundOwned, reached: u64, claims: *FundClaims, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    if (fund >= store.growth_funds.len) return error.UnknownFund;
    const f = &store.growth_funds[fund];
    const all: u64 = if (f.milestones.len == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(f.milestones.len)) - 1;
    var next = claims.*;
    var lines: [types.max_receipt_lines]Line = undefined;
    var n: usize = 0;
    inline for (.{ FundTier.premium, FundTier.basic }) |tier| {
        const mask = &@field(next, @tagName(tier));
        const due = if (@field(owned, @tagName(tier))) reached & all & ~mask.* else 0;
        var m: u64 = due;
        while (m != 0) : (m &= m - 1) {
            var tmp: [schema.max_milestone_lines]Line = undefined;
            for (fundLines(store, f, tier, @ctz(m), &tmp)) |l| n = try merge(&lines, n, l);
        }
        mask.* |= due;
    }
    if (n == 0) return error.NothingToClaim;
    try grant.apply(acct, ctx, lines[0..n], .{ .tag = .growth_fund, .ref = fund }, out);
    claims.* = next;
}

fn merge(lines: []Line, n: usize, l: Line) Error!usize {
    for (lines[0..n]) |*x| if (x.kind == l.kind and x.id == l.id) {
        x.amount = std.math.add(i64, x.amount, l.amount) catch return error.Overflow;
        return n;
    };
    if (n == lines.len) return error.TooManyLines;
    lines[n] = l;
    return n + 1;
}

// ---- Gem Vault and Rebate ----

pub const Vault = struct {
    gems: u32 = 0,
    day: i64 = 0,
    filled_today: u32 = 0,
};

/// Adds Gems earned in play (never from spending), up to the cap and the daily ceiling; returns what was added.
pub fn vaultFill(store: *const Store, v: *Vault, gems: u32, now: i64) u32 {
    const d = idle.day(now);
    if (v.day != d) {
        v.day = d;
        v.filled_today = 0;
    }
    const add = @min(gems, store.vault.cap -| v.gems, store.vault.daily_ceiling -| v.filled_today);
    v.gems += add;
    v.filled_today += add;
    return add;
}

/// Opens the Vault (after its purchase): grants the stored Gems and empties it, in one receipt.
pub fn vaultOpen(v: *Vault, acct: *Account, ctx: Ctx, order: u64, out: *Receipt) Error!u32 {
    if (v.gems == 0) return error.VaultEmpty;
    const gems = v.gems;
    try grant.apply(acct, ctx, &.{.currency(.gems, gems)}, .{ .tag = .vault, .ref = order }, out);
    v.gems = 0;
    return gems;
}

/// Scrolls for a rebate week's Gems spent: the highest tier reached, or 0.
pub fn rebateScrolls(store: *const Store, gems_spent: u64) u32 {
    var s: u32 = 0;
    for (store.rebate.tiers) |t| if (gems_spent >= t.gems_spent) {
        s = t.scrolls;
    };
    return s;
}

// ---- Pushed offers ----

pub const PushKind = enum(u1) { moment, reminder };

/// Pushed-offer state: the day's counts and the quiet window after a setback.
pub const Pushed = struct {
    day: i64 = 0,
    shown: [2]u8 = .{ 0, 0 },
    /// When the last loss or failed Forge attempt happened; null when none is pending.
    quiet_from: ?i64 = null,
    /// A positive moment (a clear, an upgrade success, a first) happened since `quiet_from`.
    positive_since: bool = false,

    pub fn setback(self: *Pushed, now: i64) void {
        self.quiet_from = now;
        self.positive_since = false;
    }

    pub fn positive(self: *Pushed) void {
        if (self.quiet_from != null) self.positive_since = true;
    }

    /// At least `quiet_min_minutes` after a setback, then until a positive moment, at most `quiet_max_minutes`.
    pub fn quiet(self: Pushed, store: *const Store, now: i64) bool {
        const from = self.quiet_from orelse return false;
        const el = now - from;
        if (el < @as(i64, store.quiet_min_minutes) * 60) return true;
        if (el >= @as(i64, store.quiet_max_minutes) * 60) return false;
        return !self.positive_since;
    }
};

/// Issues a Moment offer or reminder (call `positive` first for the moment that triggers it). Returns its expiry.
/// `dismissed`: this offer or reminder id was dismissed, which hides it for good (the caller keeps the set).
pub fn issue(store: *const Store, p: *Pushed, kind: PushKind, now: i64, in_run: bool, dismissed: bool) Error!i64 {
    if (in_run) return error.InRun;
    if (dismissed) return error.Dismissed;
    if (p.quiet(store, now)) return error.Quiet;
    const cfg = if (kind == .moment) store.moments else store.reminders;
    const d = idle.day(now);
    var shown = if (p.day == d) p.shown else .{ 0, 0 };
    if (shown[@intFromEnum(kind)] >= cfg.per_day) return error.PushedCapReached;
    // B2: one pushed offer a day across both kinds (docs/bounds.md).
    if (@as(u16, shown[0]) + shown[1] >= bounds.pushed_per_day) return error.PushedCapReached;
    shown[@intFromEnum(kind)] += 1;
    p.day = d;
    p.shown = shown;
    return now + @as(i64, cfg.lifetime_hours) * 3600;
}

// ---- Content catalog and its bake guardrails ----

/// One content store row (resss02 technical §8.5). `family` names a standard offer, or `game` for a game's own
/// cosmetic offer with its own price, contents and limit.
pub const CatalogRow = struct {
    /// Stable, never reused.
    offer_id: u32,
    sku: []const u8,
    family: []const u8,
    /// A standard family: one content id per hole, in order.
    fills: []const u32 = &.{},
    /// A `game` row only.
    usd_cents: u32 = 0,
    contents: []const OfferLine = &.{},
    /// A `game` row only (none when absent); a standard row takes its family's limit.
    limit: ?Limit = null,
    tab: []const u8 = "",
    sort: u16 = 0,
    unlock: ?[]const u8 = null,
    moment: ?[]const u8 = null,
    /// An upgrade family's row only: the base entitlement the buyer must own (a fill of a row of the base family).
    requires: ?u32 = null,
};

pub const Decor = struct {
    id: u32,
    comfort: u32,
    /// A premium decor names the free piece it is a cosmetic variant of.
    free_twin: ?u32 = null,
};

pub const Token = struct {
    id: u32,
    /// Buys a scored attempt, a duel entry or rating.
    scored: bool = false,
    duel_only: bool = false,
    /// Opens to a chance-based result.
    chance: bool = false,
    /// The odds table the store displays for a chance token.
    odds_table: ?[]const u8 = null,
    /// What a selector or box opens to (`grant.open`'s choice set). Gear, hero and Shard choices must be earnable in
    /// play, so a token never routes around the pools.
    choices: []const Choice = &.{},
};

pub const Choice = struct { kind: types.Kind, id: u32 };

/// Why `id` may not be sold (by an offer or an event shop) as a token, or null when it may.
pub fn tokenProblem(c: *const Content, id: u32) ?[]const u8 {
    const t = for (c.tokens) |*t| {
        if (t.id == id) break t;
    } else return "sells an unknown token";
    if (t.scored or t.duel_only) return "sells a scored attempt, duel entry or duel-only item";
    if (t.chance and t.odds_table == null) return "sells a chance token with no odds table";
    for (t.choices) |ch| switch (ch.kind) {
        .gear => if (!contains(c.gear_pool, ch.id)) return "sells a token that opens to gear that does not drop in play",
        .hero, .shards => if (!contains(c.hero_pool, ch.id)) return "sells a token that opens to a hero (or its Shards) not recruitable in play",
        // One level only: a token choice must be a plain token, never a scored, duel or nested selector.
        .token => {
            const inner = for (c.tokens) |*x| {
                if (x.id == ch.id) break x;
            } else return "sells a token that opens to an unknown token";
            if (inner.scored or inner.duel_only) return "sells a token that opens to a scored attempt, duel entry or duel-only item";
            if (inner.choices.len > 0 or inner.chance) return "sells a token that opens to another selector or chance token";
        },
        else => {},
    };
    return null;
}

/// What the content says about the ids an offer may sell.
pub const Content = struct {
    /// Gear definitions that drop in play.
    gear_pool: []const u32 = &.{},
    /// Heroes recruitable in play (also the only Shard ids an offer may sell).
    hero_pool: []const u32 = &.{},
    decor: []const Decor = &.{},
    tokens: []const Token = &.{},
    /// Entitlements that are cosmetic (a `game` row may sell only these).
    cosmetic_entitlements: []const u32 = &.{},
};

pub const Catalog = struct {
    offers: []const CatalogRow,
    content: Content = .{},
};

pub const game_family = "game";

/// The bake's check that no standard reward line names a token the store could not sell: a quest, pass, Growth Fund or
/// Daily Boss line paying a scored attempt, a duel entry or a duel-only item (dsq DESIGN §10: entries "cannot be bought
/// or granted by optional rewards"), or a selector that opens outside the play pools. Run with the game's content.
pub fn validateRewardTokens(e: *const schema.Economy, c: *const Content, why: *[]const u8) error{InvalidCatalog}!void {
    for (e.quests.sets) |s| for (s.milestones) |m| {
        try rewardTokens(c, m.reward, why);
        if (m.opening) |op| try rewardTokens(c, op.bonus, why);
    };
    for (e.passes.list) |p| {
        for (p.tracks) |t| for (t.rewards) |r| try rewardTokens(c, r.reward, why);
        if (p.overflow) |o| try rewardTokens(c, o.reward, why);
    }
    for (e.store.growth_funds) |f| for (f.milestones) |m| try rewardTokens(c, m, why);
    try rewardTokens(c, e.daily_boss.participation, why);
}

fn rewardTokens(c: *const Content, lines: []const schema.OfferLine, why: *[]const u8) error{InvalidCatalog}!void {
    for (lines) |l| if (l.kind == .token) {
        // schema.validate refuses token holes in these sections.
        if (tokenProblem(c, l.id.?)) |msg| return bad(why, msg);
    };
}

/// Bake guardrails over a game's catalog: unique offer ids, known families with matching fills, `game` rows selling
/// cosmetics only, premium decor no better than its free twin, every gear or hero line earnable in play, no scored or
/// duel-only or chance token. On failure `why` names the rule.
pub fn validateCatalog(store: *const Store, cat: *const Catalog, why: *[]const u8) error{InvalidCatalog}!void {
    const c = &cat.content;
    for (cat.offers, 0..) |r, i| {
        for (cat.offers[0..i]) |q| {
            if (q.offer_id == r.offer_id) return bad(why, "two catalog rows share an offer_id");
            if (std.mem.eql(u8, q.sku, r.sku)) return bad(why, "two catalog rows share a sku");
        }
        if (std.mem.eql(u8, r.family, game_family)) {
            if (r.contents.len == 0) return bad(why, "a game offer has no contents");
            if (r.usd_cents < store.gem_packs[0].usd_cents) return bad(why, "a game offer is cheaper than the smallest Gem pack");
            if (r.fills.len != 0) return bad(why, "a game offer has fills");
            if (r.requires != null) return bad(why, "only an upgrade row may require an entitlement");
            for (r.contents, 0..) |l, j| {
                const id = l.id orelse return bad(why, "a game offer line has no id");
                for (r.contents[0..j]) |q| if (q.kind == l.kind and q.id == l.id) return bad(why, "a game offer names one item twice");
                const cosmetic = switch (l.kind) {
                    .cosmetic, .decor => true,
                    .entitlement => contains(c.cosmetic_entitlements, id),
                    else => false,
                };
                if (!cosmetic) return bad(why, "a game offer may sell only cosmetics, decor and cosmetic entitlements");
                if (l.amount < 1 or (l.kind != .decor and l.amount != 1)) return bad(why, "a game offer line amount is invalid");
                try checkId(c, l.kind, id, why);
            }
        } else {
            const o = schema.findOffer(store.offers, r.family) orelse return bad(why, "a catalog row names an unknown standard family");
            if (r.contents.len != 0 or r.usd_cents != 0 or r.limit != null) return bad(why, "a standard-family row cannot set its own price, contents or limit");
            if (o.upgrade_of) |base| {
                const need = r.requires orelse return bad(why, "an upgrade row must name the base entitlement it requires");
                if (!sellsEntitlement(store, cat, base, need)) return bad(why, "an upgrade row requires an entitlement no row of its base family sells");
            } else if (r.requires != null) return bad(why, "only an upgrade row may require an entitlement");
            if (r.fills.len != holes(o)) return bad(why, "a catalog row's fills do not match its family's holes");
            var f: usize = 0;
            for (o.contents) |l| if (l.id == null) {
                try checkId(c, l.kind, r.fills[f], why);
                // Two holes of one flag kind filled alike would sell the second for nothing.
                if (types.holding(l.kind) == .flag) {
                    var g: usize = 0;
                    for (o.contents) |m| if (m.id == null) {
                        if (g < f and m.kind == l.kind and r.fills[g] == r.fills[f]) return bad(why, "a catalog row fills one flag twice");
                        g += 1;
                    };
                }
                f += 1;
            };
        }
    }
}

/// Whether a catalog row of standard family `family` sells entitlement `id` (by id or by fill).
fn sellsEntitlement(store: *const Store, cat: *const Catalog, family: []const u8, id: u32) bool {
    const o = schema.findOffer(store.offers, family).?; // schema: upgrade_of names a known family
    for (cat.offers) |r| if (std.mem.eql(u8, r.family, family) and r.fills.len == holes(o)) {
        var f: usize = 0;
        for (o.contents) |l| {
            const lid = l.id orelse blk: {
                f += 1;
                break :blk r.fills[f - 1];
            };
            if (l.kind == .entitlement and lid == id) return true;
        }
    };
    return false;
}

fn checkId(c: *const Content, kind: types.Kind, id: u32, why: *[]const u8) error{InvalidCatalog}!void {
    switch (kind) {
        .gear => if (!contains(c.gear_pool, id)) return bad(why, "an offer sells gear that does not drop in play"),
        .hero, .shards => if (!contains(c.hero_pool, id)) return bad(why, "an offer sells a hero (or its Shards) not recruitable in play"),
        .decor => {
            const d = findDecor(c.decor, id) orelse return bad(why, "an offer sells unknown decor");
            const twin = findDecor(c.decor, d.free_twin orelse return bad(why, "premium decor must name its free twin")) orelse return bad(why, "premium decor names an unknown free twin");
            if (twin.id == d.id or twin.free_twin != null) return bad(why, "premium decor's free twin must be a different, free piece");
            if (d.comfort > twin.comfort) return bad(why, "premium decor carries more Comfort than its free twin");
        },
        .token => {
            // C8 (docs/bounds.md): a chance token is earned, never sold for money or Gems; paid chance is banners only.
            if (findToken(c, id)) |t| if (t.chance) return bad(why, "an offer sells a chance token (paid chance is banners only)");
            if (tokenProblem(c, id)) |msg| return bad(why, msg);
        },
        else => {},
    }
}

fn findToken(c: *const Content, id: u32) ?*const Token {
    for (c.tokens) |*t| if (t.id == id) return t;
    return null;
}

fn findDecor(ds: []const Decor, id: u32) ?*const Decor {
    for (ds) |*d| if (d.id == id) return d;
    return null;
}

fn contains(xs: []const u32, x: u32) bool {
    return std.mem.indexOfScalar(u32, xs, x) != null;
}

fn bad(why: *[]const u8, msg: []const u8) error{InvalidCatalog} {
    why.* = msg;
    return error.InvalidCatalog;
}
