//! Shape of the standard economy, owned by the package. Values live in `standard/economy/v<N>.json`.
//!
//! Numbers are integers so client and server agree bit for bit and a displayed number is the rolled number:
//! `_e4` fields are in 1e-4 units, `_bp` in parts per 10,000, `_permille` in parts per 1,000. A field typed `?T`
//! whose standard value is `null` is an open key (see `open_keys`): a game fills it through its override file.
//!
//! Each system adds its section when it lands (banner: step 2; Forge: step 3; settlement and idle: step 4; store: step 5).
//! A key added after a version is frozen needs a default that reproduces the earlier behavior.

const std = @import("std");
pub const ItemRarity = @import("../econ/gear.zig").ItemRarity;
const types = @import("../econ/types.zig");
pub const Kind = types.Kind;

/// value(S) = base + per_s * S.
pub const Linear = struct {
    base: i64,
    per_s: i64,

    pub fn at(self: Linear, s: i64) i64 {
        return self.base + self.per_s * s;
    }
};

/// value(L) = base + floor(num * L² / den).
pub const Quadratic = struct {
    base: i64,
    num: i64,
    den: i64,

    pub fn at(self: Quadratic, l: i64) i64 {
        return self.base + @divFloor(self.num * l * l, self.den);
    }
};

pub const Hero = struct {
    max_level: u16,
    /// level cap = min(max_level, level_cap_per_rank * Rank + level_cap_offset)
    level_cap_per_rank: u16,
    level_cap_offset: u16,
    /// Hero XP for new Level L.
    level_xp: Quadratic,
    /// Gold for new Level L.
    level_gold: Quadratic,
    /// Shard-or-Essence units for new Ranks 2..10; one curve for every rarity.
    rank_units: []const u32,
};

pub const Inn = struct {
    /// Per Inn hour at progress index S.
    gold_e4: Linear,
    hero_xp_e4: Linear,
    materials_e4: Linear,
    essence_e4: Linear,
    cap_hours: u16,
    comfort_club_cap_hours: u16,
    /// Cap of the income multiplier hook, in percent (resss02 Comfort: ⌊Comfort/50⌋ %). v1: 10; `null` is an open key.
    comfort_bonus_cap: ?u16 = null,
};

pub const Farm = struct {
    /// Gold, XP and Materials a day across repeat clears and uncleared attempts, in Inn hours.
    daily_cap_inn_hours: u16,
    /// What one repeat clear pays, in Inn minutes.
    repeat_clear_minutes: u16,
    /// Share of a run's pool held by each round group, in order; sums to 1000. Group sizes are content.
    backload_permille: []const u16,
    /// Chance of a farm-stage piece on each repeat clear after the day's first (which is guaranteed), until the cap.
    stage_drop_bp: u16,
};

pub const Settlement = struct {
    /// First-clear payout at S, `boss_k` times on a boss unit (a content predicate); Essence on boss units only.
    first_clear: struct {
        gold_e4: Linear,
        hero_xp_e4: Linear,
        materials_e4: Linear,
        boss_essence_e4: Linear,
        boss_k: u8,
    },
    /// Share of the collected run loot kept, by how the run ended.
    keep_permille: struct { clear: u16, retreat: u16, wipe: u16 },
};

pub const Expeditions = struct {
    /// The trip lengths a player can start.
    trip_hours: []const u8,
    slots: u8,
    comfort_club_slots: u8,
    /// Trip hours each slot may start per day.
    daily_slot_hours: u8,
    /// Each trip hour pays Materials and Essence of 1/inn_hour_den Inn hours, at S when the trip starts.
    inn_hour_den: u8,
    /// Chance, on trips of `rune_trip_hours`, of one Rune at `rune_level` (type drawn from content).
    rune_bp: u16,
    rune_trip_hours: u8,
    rune_level: u8,
    /// The weekly Signal route: `per_week` trips of `trip_hours` pay `scrolls` in place of their Essence.
    signal: struct { per_week: u8, trip_hours: u8, scrolls: u16 },
};

/// Most expedition slots any configuration may have; state arrays are sized by it.
pub const max_expedition_slots = 8;
/// Most round groups in a unit of play.
pub const max_round_groups = 8;

pub const QuickNap = struct {
    hours: u16,
    /// Free claims a day, before the Gem prices apply.
    free_claims: u16,
    /// Gem price of each paid claim of the day, in order; the last repeats.
    gem_prices: []const u32,
};

pub const Ads = struct {
    /// Optional rewarded placements a day, across all placements.
    daily_cap: u16,
};

pub const FreeBudget = struct {
    /// Target free Recruit Scroll equivalent a week, met by each game's own sources.
    scrolls_per_week: u32,
    gems_per_scroll: u32,
};

pub const PvpRewards = enum { resources, cosmetic_only };

pub const Pvp = struct {
    rewards: PvpRewards,
};

pub const RecruitRarity = enum {
    rare,
    epic,
    legendary,

    // JSON names a rarity, never its number (a hero's 0 would otherwise read as Rare, a gear piece's as Common).
    pub const jsonParse = by_name.jsonParse;
    pub const jsonParseFromValue = by_name.jsonParseFromValue;
    const by_name = @import("../json_enum.zig").ByName(@This());
};
pub const GearRarity = enum { legendary, mythic };

/// A rarity row in parts per 10,000; the bands are drawn in field order and sum to exactly 10000.
pub const RecruitOdds = struct { rare: u16, epic: u16, legendary: u16 };
pub const GearOdds = struct { legendary: u16, mythic: u16 };

pub const Recruit = struct {
    cost_scrolls: struct { single: u32, ten: u32 },
    odds_bp: RecruitOdds,
    /// The pity-th recruit without a Legendary pays one.
    pity: u16,
    /// The 50:50: chance a Legendary is the featured hero; a lost roll guarantees the next one.
    featured_bp: u16,
    /// A ten-recruit with every result below this rarity turns its tenth result into this rarity (not Legendary).
    ten_floor: RecruitRarity,
    duplicate_shards: struct { rare: u32, epic: u32, legendary: u32 },
};

pub const GearTier = struct { tier: u8, odds_bp: GearOdds };

pub const GearBanner = struct {
    cost_gems: u32,
    /// Ascending, unique tiers. The game's content decides which tier a player pulls at.
    tiers: []const GearTier,
    pity: u16,
    featured_bp: u16,
};

pub const Banner = struct {
    recruit: Recruit,
    gear: GearBanner,
    cadence_days: u16,
};

/// One value per item rarity.
pub fn RarityTable(comptime T: type) type {
    return struct {
        common: T,
        uncommon: T,
        rare: T,
        epic: T,
        legendary: T,
        mythic: T,

        pub fn of(self: @This(), r: ItemRarity) T {
            return switch (r) {
                inline else => |tag| @field(self, @tagName(tag)),
            };
        }
    };
}

/// One Upgrade row at Rare prices: the attempt that targets the next level.
pub const UpgradeRow = struct { gold: u32, materials: u32, success_bp: u16, bonus_points: u16 };

pub const Forge = struct {
    /// Row i is the attempt from +i to +(i+1); the row count is the max level.
    upgrade: []const UpgradeRow,
    /// A failure adds its row's points, capped here; a full bar makes the next attempt succeed for `bonus_levels`.
    bonus_bar: u16,
    bonus_levels: u8,
    /// Gold and Materials are `ceil(base × m / 1000)` per attempt.
    rarity_permille: RarityTable(u32),
    /// Locked-affix reroll: `ceil(base × m × min(cap, 1000 + step × prior) / 10⁶)`.
    reroll: struct { gold: u32, materials: u32, step_permille: u32, cap_permille: u32 },
    /// Target level becomes `max(target, floor(source × level_bp / 10000))`. Free.
    transfer: struct { level_bp: u16, same_slot: bool },
    /// Materials: `base + floor(refund × nominal Materials of the rows above `transferred` and of past rerolls / 1000)`.
    salvage: struct { base_materials: RarityTable(u32), refund_permille: u16 },
    /// Player-chosen set, at `ceil(base × m / 1000)`; re-imbuing overwrites.
    imbue: struct { gold: u32, materials: u32, min_rarity: ItemRarity },
    /// `inputs` Runes of one type and level make one of the next level; `gold[i]` is the cost of a level i+2 result.
    /// Rune ids are `type << 8 | level`, levels 1..max_level; `gold[l - 1]` fuses level l into l + 1.
    rune_fusion: struct { inputs: u8, max_level: u8, gold: []const u32 },
};

/// A purchase limit: at most one purchase per period. `per_week` starts Monday 00:00 UTC, `per_month` on the UTC
/// calendar month, `per_event` per content event id, `per_season` per content season id; `once` is per account.
/// Tags are matched by name in JSON; append new ones.
pub const Limit = enum { none, once, per_day, per_week, per_month, per_event, per_season };

/// An offer or payout line. A null `id` is a content-filled hole: the standard fixes the kind and amount, content
/// names the hero, Rune, token, gear definition or entitlement. Currency and Hero XP lines always name their id.
pub const OfferLine = struct { kind: Kind, id: ?u32 = null, amount: i64 };

pub const GemPack = struct { usd_cents: u32, gems: u32 };

/// A standard offer family (DESIGN §13, resss02 §11.2). Content places it, names its SKU and fills its holes.
pub const Offer = struct {
    family: []const u8,
    /// 0 is a free offer (the daily gift).
    usd_cents: u32,
    contents: []const OfferLine,
    limit: Limit,
    /// On sale for this many days from install (the Newcomer offer).
    window_days: ?u16 = null,
    /// An upgrade sells the difference to an owner of this family's entitlement (Deluxe over premium). Its catalog
    /// row names that entitlement in `requires`, and `purchase` refuses a buyer without it.
    upgrade_of: ?[]const u8 = null,
};

pub const GrowthFund = struct {
    id: []const u8,
    /// The offer families that sell the Premium and Basic entitlements.
    premium_offer: []const u8,
    basic_offer: []const u8,
    /// Premium payout per milestone, in order; the milestone predicates are content. Basic pays
    /// ⌊amount × store.fund_basic_permille / 1000⌋ of each line. No holes.
    milestones: []const []const OfferLine,
};

pub const RebateTier = struct { gems_spent: u32, scrolls: u32 };

/// A quest set's reward step: reached when the set's completed tasks are worth `points` in the current period.
pub const QuestMilestone = struct {
    points: u16,
    /// Paid on claim. No holes; currency and stack lines only (claims merge per (kind, id)).
    reward: []const OfferLine,
    /// The first `count` claims of this milestone per account also pay `bonus` (dsq's seven opening orders and the
    /// opening contract). The count is lifetime: a calendar reset never restores it.
    opening: ?struct { count: u16, bonus: []const OfferLine } = null,
};

/// A cadence of tasks with point milestones: dsq's daily orders (any 3 of 4), the weekly contract, an activity
/// chest ladder, or a task list from install or from a return. The tasks are content; the rewards are standard values,
/// so the economy model sees them.
pub const QuestSet = struct {
    id: []const u8,
    /// When progress and claims start over: a period, or `once` (achievements, a task list).
    reset: Limit,
    /// Open for this many days from `window_from` (a task list); null is always open.
    window_days: ?u16 = null,
    /// What the window counts from. `return` is a comeback task list (step 11): it opens at a return, the first
    /// session after at least `return_gap_days` away, and each return is a new period. It needs `reset: once` and a
    /// window. The model does not count windowed sets: a game that adopts one models its rewards first.
    window_from: enum { install, @"return" } = .install,
    return_gap_days: ?u16 = null,
    /// Ascending points, 1..8 milestones.
    milestones: []const QuestMilestone,
};

pub const Quests = struct { sets: []const QuestSet = &.{} };

pub const max_quest_milestones = 8;
/// Most tasks content may give one set.
pub const max_quest_tasks = 16;

/// A Daily Boss score tier: the day's best `top_permille` scores reach it (Silver about the median, 500; Gold the
/// top quartile, 250). Thresholds come from that day's verified scores, so skill earns the tier, not power.
pub const BossTier = struct {
    id: []const u8,
    top_permille: u16,
    /// Paid at the day's close for the highest tier reached. Gold, Materials and cosmetics only: tiers never move
    /// pacing (dsq decision 11).
    reward: []const OfferLine,
};

/// Daily Boss rewards (brief §5.8). Attempts are a scored content allowance (calendar.md); the same seed and loaner
/// loadout for everyone. Empty means the game has no Daily Boss.
pub const DailyBoss = struct {
    /// Paid once a day, for the first completed scored attempt; counted in the free budget.
    participation: []const OfferLine = &.{},
    /// Ascending tiers with descending `top_permille`, 0..4.
    tiers: []const BossTier = &.{},
    /// Reaching tier index `tier` or higher on `days` days of one week pays the game's weekly title (a cosmetic).
    weekly: ?struct { tier: u8, days: u8 } = null,
};

pub const max_boss_tiers = 4;

/// One rank band row: ranks up to `to_rank`, or the best `top_permille` of the board. Exactly one is set; rank rows
/// come first, then permille rows, each widening.
pub const RankRow = struct {
    to_rank: ?u32 = null,
    top_permille: ?u16 = null,
    /// A line with no id is a cosmetic hole the board's content fills (a season's nameplate).
    reward: []const OfferLine,
};

/// Rank reward bands for a board (brief §5.10, retention step 9), shared by event leaderboards and duel seasons. A
/// `play` board ranks owned power, so it pays Gold, Materials and cosmetics only; a `duel` board also follows
/// `pvp.rewards` (`cosmetic_only` pays cosmetics only).
pub const Bands = struct {
    id: []const u8,
    scored_by: enum { play, duel },
    rows: []const RankRow,
};

/// Events (retention step 9). The event mechanic, window, token, shop and leftover rule are content
/// (`f2p.event.Event`); the standard holds the bands its boards may pay.
pub const Events = struct {
    bands: []const Bands = &.{},
};

pub const max_band_rows = 16;

/// A duel league: ratings at or above `min_rating` (the first league starts at 0). `weekly` pays at each Monday
/// rollover; `frame` at the season end for the highest league held at a checkpoint (a cosmetic hole per season).
pub const League = struct {
    id: []const u8,
    min_rating: u32,
    weekly: []const OfferLine = &.{},
    frame: []const OfferLine = &.{},
};

/// Async PvP duel ladder rewards and rating (brief §5.10, retention step 10; dsq DESIGN §10 Beacon Duels). Matching,
/// duel cards and replay are the server's. Duels never pay Essence, Hero XP, Materials or gear; under
/// `pvp.rewards: cosmetic_only` they pay cosmetics only. Off when `enabled` is false: nothing is checked or paid.
pub const Duels = struct {
    enabled: bool = false,
    start_rating: u32 = 0,
    /// A new season starts at start + (last − start) × carry / 1000.
    carry_permille: u16 = 0,
    k_attack: u16 = 0,
    k_defense: u16 = 0,
    /// A scored allowance: never bought, refilled or granted.
    entries: struct { daily: u8 = 0, revenge: u8 = 0 } = .{},
    leagues: []const League = &.{},
    /// The first `count` attack wins of a UTC day each pay `reward` (empty: none).
    daily_wins: struct { count: u8 = 0, reward: []const OfferLine = &.{} } = .{},
    /// A `duel` band in `events.bands` paid per matchmaking band at the season end.
    season_band: ?[]const u8 = null,
};

pub const max_leagues = 8;

/// Weekly brackets (opt-in beside rating leagues, step 10): groups of `size`, the top `promote` move up and the bottom
/// `demote` move down.
pub const Bracket = struct { id: []const u8, size: u16, promote: u16, demote: u16 };

pub const Ladders = struct { brackets: []const Bracket = &.{} };

/// A guild goal (step 10, phase 2): each threshold the guild's score reaches in a period opens a member chest for
/// members whose contribution is at least `min_contribution`. Cosmetics only: a guild never pays power or rank.
pub const GuildGoal = struct {
    id: []const u8,
    reset: Limit,
    min_contribution: u32,
    thresholds: []const struct { score: u64, reward: []const OfferLine },
};

pub const Guild = struct { goals: []const GuildGoal = &.{} };

pub const max_guild_thresholds = 16;

/// One currency a track level costs: `curve.at(L)` for new level L.
pub const TrackCost = struct { kind: Kind, id: u32 = 0, curve: Quadratic };

/// An upgrade track (step 11): levels paid on curves, ranks paid in the item's Shards and/or Essence, a level cap per
/// rank. Pets, mounts, artifacts and relics are content items on a track. Heroes are a track built from `hero`
/// (`f2p.track.hero`), so the signed block keeps its shape.
pub const Track = struct {
    id: []const u8,
    max_level: u16,
    /// level cap = min(max_level, level_cap_per_rank × rank + level_cap_offset)
    level_cap_per_rank: u16,
    level_cap_offset: u16,
    /// 1..4 costs per level: Gold, Materials, Essence or Hero XP; never Gems or Scrolls.
    level_cost: []const TrackCost,
    /// Units for new ranks 2..; one unit is one of the item's Shards or one Essence, as `rank_pays` allows.
    rank_units: []const u32,
    rank_pays: enum { shards, essence, either } = .either,
    /// Off (null) by default. Where set, a reset refunds `paid × refund_permille / 1000` of every cost, never more
    /// than was paid.
    reset_refund_permille: ?u16 = null,
};

pub const max_track_costs = 4;
pub const max_track_ranks = 16;

/// One tier's reward on one pass track. A line with no id is a hole the period's content fills (an outfit, a frame).
pub const PassTier = struct { tier: u16, reward: []const OfferLine };

pub const PassTrack = struct {
    id: []const u8,
    /// Unlocked by an entitlement (premium, deluxe) the caller checks for the period; a free track is open to all.
    paid: bool = false,
    /// Ascending, unique tiers in 1..`Pass.tiers`. Tiers without a row pay nothing on this track.
    rewards: []const PassTier,
};

/// Where pass points come from: a quest set's claim (`set` names it) or Daily Boss participation. Never Gems, ads
/// or purchases.
pub const PassSource = struct {
    from: enum { quest, daily_boss },
    set: ?[]const u8 = null,
    points: u32,
};

/// A points ladder (brief §5.6): a season pass, or an event's milestone track. Points come from content sources
/// (quests, events), never from Gems; tier skips are tokens.
pub const Pass = struct {
    id: []const u8,
    /// `per_season`, `per_event` or `once`.
    reset: Limit,
    tiers: u16,
    points_per_tier: u32,
    /// 1..8 sources, each listed once.
    sources: []const PassSource,
    /// 1..4 tracks.
    tracks: []const PassTrack,
    /// A repeatable chest every `points` after the last tier, on the free track. Counted lines, no holes.
    overflow: ?struct { points: u32, reward: []const OfferLine } = null,
    /// Catch-up (step 11): while the player's tier is more than `behind_tiers` below the even season curve, listed
    /// points earn `bonus_permille` more, never past the curve. A `per_season` or `per_event` pass only.
    catch_up: ?struct { behind_tiers: u16, bonus_permille: u16 } = null,
};

pub const Passes = struct { list: []const Pass = &.{} };

pub const max_pass_tiers = 64;
pub const max_pass_tracks = 4;

pub const Pushed = struct {
    per_day: u8,
    lifetime_hours: u8,
};

/// Most Growth Fund milestones (claims are a bit mask).
pub const max_fund_milestones = 64;
pub const max_milestone_lines = 8;

pub const Store = struct {
    /// Ascending in price and in Gems per cent.
    gem_packs: []const GemPack,
    /// The first purchase of each pack size pays its Gems twice.
    first_purchase_double: bool,
    offers: []const Offer,
    growth_funds: []const GrowthFund,
    fund_basic_permille: u16,
    /// Opening the Vault is an offer at `usd_cents`; it fills only from play, at most `daily_ceiling` Gems a day.
    vault: struct { usd_cents: u32, cap: u32, daily_ceiling: u32 },
    reminders: Pushed,
    moments: Pushed,
    /// After a loss or a failed Forge attempt, pushed offers wait at least `quiet_min_minutes` and then until the
    /// next positive moment, but never more than `quiet_max_minutes`. The store itself stays open.
    quiet_min_minutes: u16,
    quiet_max_minutes: u16,
    /// Scrolls for the Gems spent in a rebate week (every Gem sink, from the server ledger): the highest tier
    /// reached pays. Ascending. Rebate weeks are calendar content.
    rebate: struct { tiers: []const RebateTier },
};

pub const Economy = struct {
    hero: Hero,
    inn: Inn,
    farm: Farm,
    quick_nap: QuickNap,
    ads: Ads,
    free_budget: FreeBudget,
    pvp: Pvp,
    banner: Banner,
    forge: Forge,
    settlement: Settlement,
    expeditions: Expeditions,
    store: Store,
    quests: Quests = .{},
    daily_boss: DailyBoss = .{},
    passes: Passes = .{},
    events: Events = .{},
    duels: Duels = .{},
    ladders: Ladders = .{},
    guild: Guild = .{},
    tracks: []const Track = &.{},
};

/// Optional integration points a game's content manifest declares in `hooks`.
pub const hooks = [_][]const u8{"inn.income_multiplier"};

pub const OpenKey = struct { key: []const u8, hook: []const u8 };

/// Every key that is `null` in the standard, and the hook that needs it filled.
pub const open_keys = [_]OpenKey{
    .{ .key = "inn.comfort_bonus_cap", .hook = "inn.income_multiplier" },
};

comptime {
    for (open_keys) |ok| {
        var found = false;
        for (hooks) |h| found = found or std.mem.eql(u8, h, ok.hook);
        if (!found) @compileError("open key names an unknown hook: " ++ ok.key);
    }
}

/// Value checks the JSON shape can't express. On failure `why` names the broken rule.
pub fn validate(e: *const Economy, why: *[]const u8) error{InvalidValue}!void {
    try check(Economy, e.*, why);
    for (e.passes.list) |ps| for (ps.sources) |s| switch (s.from) {
        .quest => {
            for (e.quests.sets) |q| {
                if (std.mem.eql(u8, q.id, s.set.?)) break;
            } else return fail(why, "a pass point source names an unknown quest set");
        },
        .daily_boss => if (e.daily_boss.participation.len == 0) return fail(why, "a pass counts Daily Boss points, but the standard has no Daily Boss"),
    };
    for (e.events.bands) |b| if (b.scored_by == .duel) {
        for (b.rows) |r| for (r.reward) |l| {
            if (e.pvp.rewards == .cosmetic_only and l.kind != .cosmetic) return fail(why, "a duel band pays cosmetics only under pvp.rewards cosmetic_only");
            // Duels never pay Essence, Hero XP, Materials or gear (dsq DESIGN §10); bands already refuse the rest.
            if (l.kind == .currency and l.id.? != @intFromEnum(types.Currency.gold)) return fail(why, "a duel band pays Gold and cosmetics only");
        };
    };
    var hero_buf: [2]TrackCost = undefined;
    const hero_track = heroTrack(&e.hero, &hero_buf);
    try checkTrack(&hero_track, why);
    const d = e.duels;
    if (d.enabled) {
        if (d.season_band) |id| {
            for (e.events.bands) |b| {
                if (std.mem.eql(u8, b.id, id)) {
                    if (b.scored_by != .duel) return fail(why, "duels.season_band must name a duel band");
                    break;
                }
            } else return fail(why, "duels.season_band names unknown bands");
        }
        if (e.pvp.rewards == .cosmetic_only) {
            for (d.leagues) |lg| for (lg.weekly) |l| if (l.kind != .cosmetic) return fail(why, "duel rewards are cosmetics only under pvp.rewards cosmetic_only");
            for (d.daily_wins.reward) |l| if (l.kind != .cosmetic) return fail(why, "duel rewards are cosmetics only under pvp.rewards cosmetic_only");
        }
    }
    // Player-protection bounds, after every shape rule above.
    try @import("bounds.zig").check(e, why);
}

/// The hero track over the signed `hero` block: Hero XP and Gold per level, ranks in Shards or Essence, no reset.
/// `buf` holds the two costs and must outlive the track (`f2p.track.hero`).
pub fn heroTrack(h: *const Hero, buf: *[2]TrackCost) Track {
    buf.* = .{
        .{ .kind = .hero_xp, .id = 0, .curve = h.level_xp },
        .{ .kind = .currency, .id = @intFromEnum(types.Currency.gold), .curve = h.level_gold },
    };
    return .{
        .id = "hero",
        .max_level = h.max_level,
        .level_cap_per_rank = h.level_cap_per_rank,
        .level_cap_offset = h.level_cap_offset,
        .level_cost = buf,
        .rank_units = h.rank_units,
        .rank_pays = .either,
    };
}

/// Shared by standard tracks and the hero track (`validate` checks both).
pub fn checkTrack(t: *const Track, why: *[]const u8) error{InvalidValue}!void {
    if (t.max_level < 2) return fail(why, "a track needs max_level ≥ 2");
    if (t.level_cap_per_rank == 0) return fail(why, "a track needs a positive level_cap_per_rank");
    if (t.level_cost.len == 0 or t.level_cost.len > max_track_costs) return fail(why, "a track needs 1..4 level costs");
    // Every level costs something, so every level-up writes a receipt the server replays.
    for (t.level_cost) |c| {
        if (c.curve.base >= 1) break;
    } else return fail(why, "a track level must cost at least 1 of some cost (a base ≥ 1)");
    for (t.level_cost, 0..) |c, k| {
        for (t.level_cost[0..k]) |o| if (o.kind == c.kind and o.id == c.id) return fail(why, "a track names one level cost twice");
        const ok = switch (c.kind) {
            .hero_xp => c.id == 0,
            .currency => c.id < types.currency_count and switch (@as(types.Currency, @enumFromInt(c.id))) {
                .gold, .materials, .essence => true,
                .gems, .scrolls => false,
            },
            else => false,
        };
        if (!ok) return fail(why, "a track level costs Gold, Materials, Essence or Hero XP");
        if (c.curve.den <= 0) return fail(why, "a track curve needs a positive denominator");
        // The whole climb must fit i64 and never pay to level.
        const top: i64 = t.max_level;
        const sq = std.math.mul(i64, c.curve.num, top * top) catch return fail(why, "a track curve overflows at max_level");
        const last = std.math.add(i64, c.curve.base, @divFloor(sq, c.curve.den)) catch std.math.maxInt(i64);
        if (c.curve.base < 0 or c.curve.num < 0 or last > @divTrunc(std.math.maxInt(i64), top))
            return fail(why, "a track curve must be non-negative and fit at max_level");
    }
    if (t.rank_units.len == 0 or t.rank_units.len + 1 > max_track_ranks) return fail(why, "a track needs 1..15 rank costs");
    for (t.rank_units) |u| if (u == 0) return fail(why, "a track rank costs at least one unit");
    const top_cap = @as(u32, t.level_cap_per_rank) * (t.rank_units.len + 1) + t.level_cap_offset;
    if (top_cap < t.max_level) return fail(why, "a track's top rank must reach max_level");
    if (t.reset_refund_permille) |r| if (r == 0 or r > 1000) return fail(why, "a track reset refunds 1..1000 permille of what was paid");
}

/// A duel reward line: Gold, Scrolls, Gems or a cosmetic (a hole only for a cosmetic). Never Essence, Hero XP,
/// Materials or gear (dsq DESIGN §10).
fn checkDuelLine(l: OfferLine, why: *[]const u8) error{InvalidValue}!void {
    const ok = switch (l.kind) {
        .currency => l.id != null and l.id.? < types.currency_count and switch (@as(types.Currency, @enumFromInt(l.id.?))) {
            .gold, .scrolls, .gems => true,
            .materials, .essence => false,
        },
        .cosmetic => true,
        else => false,
    };
    if (!ok) return fail(why, "duels pay Gold, Scrolls, Gems and cosmetics only");
    try checkOfferLine(l, why);
}

fn fail(why: *[]const u8, msg: []const u8) error{InvalidValue} {
    why.* = msg;
    return error.InvalidValue;
}

fn oddsSum(odds: anytype) u32 {
    var sum: u32 = 0;
    inline for (@typeInfo(@TypeOf(odds)).@"struct".field_names) |n| sum += @field(odds, n);
    return sum;
}

fn check(comptime T: type, v: T, why: *[]const u8) error{InvalidValue}!void {
    if (T == Quadratic) {
        if (v.den <= 0) return fail(why, "a formula denominator is not positive");
        return;
    }
    if (T == RecruitOdds or T == GearOdds) {
        if (oddsSum(v) != 10000) return fail(why, "a banner odds row does not sum to 10000");
        return;
    }
    if (T == Recruit) {
        if (v.pity < 1) return fail(why, "banner.recruit.pity must be at least 1");
        if (v.featured_bp > 10000) return fail(why, "banner.recruit.featured_bp is above 10000");
        if (v.ten_floor == .legendary) return fail(why, "banner.recruit.ten_floor cannot be legendary");
    }
    if (T == Forge) {
        if (v.upgrade.len == 0 or v.upgrade.len > 255) return fail(why, "forge.upgrade needs 1..255 rows");
        if (v.bonus_bar < 1 or v.bonus_levels < 1) return fail(why, "forge.bonus_bar and bonus_levels must be at least 1");
        for (v.upgrade) |r| {
            if (r.success_bp < 1 or r.success_bp > 10000) return fail(why, "forge.upgrade success_bp must be in 1..10000");
            if (r.bonus_points < 1 or r.bonus_points > v.bonus_bar) return fail(why, "forge.upgrade bonus_points must be in 1..bonus_bar");
        }
        inline for (@typeInfo(RarityTable(u32)).@"struct".field_names) |n| {
            if (@field(v.rarity_permille, n) == 0) return fail(why, "forge.rarity_permille must be positive");
        }
        if (v.reroll.cap_permille < 1000) return fail(why, "forge.reroll.cap_permille must be at least 1000");
        if (v.transfer.level_bp > 10000) return fail(why, "forge.transfer.level_bp is above 10000");
        if (v.salvage.refund_permille > 1000) return fail(why, "forge.salvage.refund_permille is above 1000");
        if (v.rune_fusion.inputs < 2) return fail(why, "forge.rune_fusion.inputs must be at least 2");
        if (v.rune_fusion.max_level < 2) return fail(why, "forge.rune_fusion.max_level must be at least 2");
        if (v.rune_fusion.gold.len != v.rune_fusion.max_level - 1) return fail(why, "forge.rune_fusion.gold needs one price per level below max_level");
        return;
    }
    if (T == Economy) {
        // Cross-section rules, then each section.
        const x = v.expeditions;
        if (x.rune_level < 1 or x.rune_level > v.forge.rune_fusion.max_level) return fail(why, "expeditions.rune_level is outside the Rune levels");
        if (v.inn.cap_hours < 1 or v.inn.comfort_club_cap_hours < v.inn.cap_hours) return fail(why, "inn cap hours must be at least 1, Comfort Club at least the base");
        if (v.quick_nap.gem_prices.len == 0) return fail(why, "quick_nap.gem_prices is empty");
        inline for (@typeInfo(Economy).@"struct".field_names) |n| try check(@TypeOf(@field(v, n)), @field(v, n), why);
        return;
    }
    if (T == Store) {
        if (v.gem_packs.len == 0 or v.gem_packs.len > 64) return fail(why, "store.gem_packs needs 1..64 packs");
        for (v.gem_packs, 0..) |g, i| {
            if (g.usd_cents == 0 or g.gems == 0) return fail(why, "store.gem_packs prices and Gems must be positive");
            if (i == 0) continue;
            const p = v.gem_packs[i - 1];
            if (g.usd_cents <= p.usd_cents) return fail(why, "store.gem_packs must ascend in price");
            // Gems per cent never falls, so the largest pack at or below a price is also the best rate there.
            if (@as(u64, g.gems) * p.usd_cents < @as(u64, p.gems) * g.usd_cents) return fail(why, "store.gem_packs Gems per cent must not fall");
        }
        for (v.offers, 0..) |o, i| {
            for (v.offers[0..i]) |q| if (std.mem.eql(u8, o.family, q.family)) return fail(why, "store.offers repeats a family");
            if (o.usd_cents != 0 and o.usd_cents < v.gem_packs[0].usd_cents) return fail(why, "a paid store offer is cheaper than the smallest Gem pack");
            if (o.contents.len == 0) return fail(why, "a store offer has no contents");
            for (o.contents) |l| try checkOfferLine(l, why);
            if (o.window_days != null and o.limit != .once) return fail(why, "a store offer window needs limit once");
        }
        for (v.offers) |*o| if (o.upgrade_of) |base_id| {
            const base = findOffer(v.offers, base_id) orelse return fail(why, "an upgrade names an unknown offer");
            if (base == o or base.upgrade_of != null) return fail(why, "an upgrade must name a plain offer");
            if (!hasEntitlement(base.*) or !hasEntitlement(o.*)) return fail(why, "an upgrade and its base must each sell an entitlement");
            if (o.usd_cents == 0 or o.limit != base.limit) return fail(why, "an upgrade must be paid and share its base's limit");
        };
        for (v.growth_funds) |f| {
            if (f.milestones.len == 0 or f.milestones.len > max_fund_milestones) return fail(why, "a growth fund needs 1..64 milestones");
            for ([_][]const u8{ f.premium_offer, f.basic_offer }) |name| {
                const o = findOffer(v.offers, name) orelse return fail(why, "a growth fund names an unknown offer");
                if (o.limit != .once) return fail(why, "a growth fund offer must be limit once");
            }
            for (f.milestones) |m| {
                if (m.len == 0 or m.len > max_milestone_lines) return fail(why, "a growth fund milestone needs 1..8 lines");
                for (m) |l| {
                    if (l.id == null) return fail(why, "a growth fund line cannot be a hole");
                    // Milestones merge per (kind, id) when several are claimed at once: counted kinds only.
                    if (types.holding(l.kind) != .wallet and types.holding(l.kind) != .stack) return fail(why, "a growth fund line must be a currency or a stack");
                    try checkOfferLine(l, why);
                }
            }
        }
        if (v.fund_basic_permille > 1000) return fail(why, "store.fund_basic_permille is above 1000");
        const vt = v.vault;
        if (vt.usd_cents < v.gem_packs[0].usd_cents or vt.cap == 0 or vt.daily_ceiling == 0 or vt.daily_ceiling > vt.cap) return fail(why, "store.vault needs a paid price and 1 <= daily_ceiling <= cap");
        for ([_]Pushed{ v.reminders, v.moments }) |p| if (p.per_day == 0 or p.lifetime_hours == 0) return fail(why, "store reminders and moments need per_day and lifetime_hours of at least 1");
        if (v.quiet_min_minutes > v.quiet_max_minutes) return fail(why, "store.quiet_min_minutes is above quiet_max_minutes");
        for (v.rebate.tiers, 0..) |t, i| {
            if (t.gems_spent == 0 or t.scrolls == 0) return fail(why, "store.rebate tiers must be positive");
            if (i > 0 and (t.gems_spent <= v.rebate.tiers[i - 1].gems_spent or t.scrolls <= v.rebate.tiers[i - 1].scrolls)) return fail(why, "store.rebate tiers must ascend");
        }
        return;
    }
    if (T == Quests) {
        for (v.sets, 0..) |q, i| {
            for (v.sets[0..i]) |o| if (std.mem.eql(u8, q.id, o.id)) return fail(why, "quests.sets repeats an id");
            if (q.reset == .none) return fail(why, "a quest set needs a reset period or once");
            if ((q.window_from == .@"return") != (q.return_gap_days != null)) return fail(why, "a comeback set (window_from return) names return_gap_days; others name none");
            if (q.window_from == .@"return" and (q.reset != .once or q.window_days == null or q.return_gap_days.? == 0)) return fail(why, "a comeback set needs reset once, a window and a positive return gap");
            if (q.milestones.len == 0 or q.milestones.len > max_quest_milestones) return fail(why, "a quest set needs 1..8 milestones");
            for (q.milestones, 0..) |m, k| {
                if (m.points == 0 or (k > 0 and m.points <= q.milestones[k - 1].points)) return fail(why, "quest milestone points must be positive and ascending");
                try checkCountedLines(m.reward, why);
                if (m.opening) |op| {
                    if (op.count == 0) return fail(why, "a quest opening bonus needs a count of at least 1");
                    try checkCountedLines(op.bonus, why);
                }
            }
            // A claim pays every milestone at once in one receipt: its distinct (kind, id) lines must fit.
            var keys: [max_quest_milestones * 2 * max_milestone_lines]struct { Kind, u32 } = undefined;
            var nk: usize = 0;
            for (q.milestones) |m| {
                const bonus: []const OfferLine = if (m.opening) |op| op.bonus else &.{};
                for ([_][]const OfferLine{ m.reward, bonus }) |ls| for (ls) |l| {
                    const k = .{ l.kind, l.id.? };
                    for (keys[0..nk]) |x| {
                        if (x[0] == k[0] and x[1] == k[1]) break;
                    } else {
                        keys[nk] = k;
                        nk += 1;
                    }
                };
            }
            if (nk > types.max_receipt_lines) return fail(why, "a quest set pays more distinct lines than one receipt holds");
        }
        return;
    }
    if (T == Passes) {
        for (v.list, 0..) |ps, i| {
            for (v.list[0..i]) |o| if (std.mem.eql(u8, ps.id, o.id)) return fail(why, "passes.list repeats an id");
            if (ps.reset != .per_season and ps.reset != .per_event and ps.reset != .once) return fail(why, "a pass resets per_season, per_event or once");
            if (ps.tiers == 0 or ps.tiers > max_pass_tiers) return fail(why, "a pass needs 1..64 tiers");
            if (ps.points_per_tier == 0) return fail(why, "a pass needs positive points_per_tier");
            if (ps.catch_up) |c| if (ps.reset == .once or c.bonus_permille == 0 or c.bonus_permille > 1000 or c.behind_tiers >= ps.tiers)
                return fail(why, "a pass catch-up needs a per_season or per_event pass, bonus_permille 1..1000 and behind_tiers below tiers");
            if (@as(u64, ps.tiers) * ps.points_per_tier > std.math.maxInt(u32)) return fail(why, "a pass's tiers × points_per_tier must fit u32");
            if (ps.tracks.len == 0 or ps.tracks.len > max_pass_tracks) return fail(why, "a pass needs 1..4 tracks");
            if (ps.sources.len == 0 or ps.sources.len > 8) return fail(why, "a pass needs 1..8 point sources");
            for (ps.sources, 0..) |s, k| {
                if (s.points == 0) return fail(why, "a pass point source needs positive points");
                if ((s.from == .quest) != (s.set != null)) return fail(why, "a quest point source names its set; others name none");
                for (ps.sources[0..k]) |o| if (o.from == s.from and (s.set == null or std.mem.eql(u8, o.set.?, s.set.?))) return fail(why, "a pass lists a point source twice");
            }
            // One claim can pay every tier of every track: distinct counted (kind, id) pairs plus flag and hole lines
            // must fit one receipt.
            var keys: [types.max_receipt_lines]struct { Kind, u32 } = undefined;
            var nk: usize = 0;
            var singles: usize = 0;
            for (ps.tracks, 0..) |t, ti| {
                for (ps.tracks[0..ti]) |o| if (std.mem.eql(u8, t.id, o.id)) return fail(why, "a pass repeats a track id");
                for (t.rewards, 0..) |r, k| {
                    if (r.tier == 0 or r.tier > ps.tiers) return fail(why, "a pass reward tier is outside 1..tiers");
                    if (k > 0 and r.tier <= t.rewards[k - 1].tier) return fail(why, "a pass track's tiers must ascend");
                    if (r.reward.len == 0 or r.reward.len > max_milestone_lines) return fail(why, "a reward needs 1..8 lines");
                    for (r.reward) |l| {
                        try checkPassLine(l, why);
                        const counted = l.id != null and (types.holding(l.kind) == .wallet or types.holding(l.kind) == .stack);
                        if (!counted) {
                            singles += 1;
                            continue;
                        }
                        for (keys[0..nk]) |x| {
                            if (x[0] == l.kind and x[1] == l.id.?) break;
                        } else {
                            if (nk == keys.len) return fail(why, "a pass pays more distinct lines than one receipt holds");
                            keys[nk] = .{ l.kind, l.id.? };
                            nk += 1;
                        }
                    }
                }
            }
            if (ps.overflow) |o| {
                if (o.points == 0) return fail(why, "a pass overflow chest needs positive points");
                try checkCountedLines(o.reward, why);
                for (o.reward) |l| {
                    for (keys[0..nk]) |x| {
                        if (x[0] == l.kind and x[1] == l.id.?) break;
                    } else {
                        if (nk == keys.len) return fail(why, "a pass pays more distinct lines than one receipt holds");
                        keys[nk] = .{ l.kind, l.id.? };
                        nk += 1;
                    }
                }
            }
            if (nk + singles > types.max_receipt_lines) return fail(why, "a pass pays more distinct lines than one receipt holds");
        }
        return;
    }
    if (T == Events) {
        for (v.bands, 0..) |b, i| {
            for (v.bands[0..i]) |o| if (std.mem.eql(u8, b.id, o.id)) return fail(why, "events.bands repeats an id");
            if (b.rows.len == 0 or b.rows.len > max_band_rows) return fail(why, "a band needs 1..16 rows");
            var last_rank: u32 = 0;
            var last_permille: u16 = 0;
            for (b.rows) |r| {
                if ((r.to_rank == null) == (r.top_permille == null)) return fail(why, "a band row needs exactly one of to_rank or top_permille");
                if (r.to_rank) |t| {
                    if (last_permille != 0) return fail(why, "a band's rank rows come before its permille rows");
                    if (t <= last_rank) return fail(why, "a band's to_rank must ascend from 1");
                    last_rank = t;
                } else {
                    const p = r.top_permille.?;
                    if (p == 0 or p > 1000 or p <= last_permille) return fail(why, "a band's top_permille must ascend within 1..1000");
                    last_permille = p;
                }
                if (r.reward.len == 0 or r.reward.len > max_milestone_lines) return fail(why, "a reward needs 1..8 lines");
                for (r.reward) |l| {
                    const ok = switch (l.kind) {
                        .currency => l.id != null and (l.id.? == @intFromEnum(types.Currency.gold) or l.id.? == @intFromEnum(types.Currency.materials)),
                        .cosmetic => true,
                        else => false,
                    };
                    if (!ok) return fail(why, "a band pays Gold, Materials and cosmetics only");
                    try checkOfferLine(l, why);
                }
            }
        }
        return;
    }
    if (T == Duels) {
        if (!v.enabled) return;
        if (v.start_rating == 0 or v.carry_permille > 1000 or v.k_attack == 0 or v.k_defense == 0) return fail(why, "duels need a start rating, carry_permille ≤ 1000 and positive K");
        if (v.entries.daily == 0) return fail(why, "duels need daily entries");
        if (v.leagues.len == 0 or v.leagues.len > max_leagues) return fail(why, "duels need 1..8 leagues");
        for (v.leagues, 0..) |lg, i| {
            for (v.leagues[0..i]) |o| if (std.mem.eql(u8, lg.id, o.id)) return fail(why, "duels.leagues repeats an id");
            if (i == 0 and lg.min_rating != 0) return fail(why, "the first league starts at rating 0");
            if (i > 0 and lg.min_rating <= v.leagues[i - 1].min_rating) return fail(why, "league min_rating must ascend");
            if (lg.weekly.len > max_milestone_lines or lg.frame.len > max_milestone_lines) return fail(why, "a league reward has over 8 lines");
            for (lg.weekly) |l| {
                if (l.id == null) return fail(why, "a weekly league reward cannot be a hole");
                try checkDuelLine(l, why);
            }
            for (lg.frame) |l| {
                if (l.kind != .cosmetic) return fail(why, "a league frame is a cosmetic");
                try checkOfferLine(l, why);
            }
        }
        const w = v.daily_wins;
        if (w.reward.len > max_milestone_lines) return fail(why, "a reward has over 8 lines");
        if (w.reward.len > 0 and (w.count == 0 or w.count > @as(u16, v.entries.daily) + v.entries.revenge)) return fail(why, "daily_wins.count must be 1..entries");
        for (w.reward) |l| {
            if (l.id == null) return fail(why, "a daily win reward cannot be a hole");
            try checkDuelLine(l, why);
        }
        return;
    }
    if (T == []const Track) {
        for (v, 0..) |t, i| {
            for (v[0..i]) |o| if (std.mem.eql(u8, t.id, o.id)) return fail(why, "tracks repeats an id");
            try checkTrack(&t, why);
        }
        return;
    }
    if (T == Ladders) {
        for (v.brackets, 0..) |b, i| {
            for (v.brackets[0..i]) |o| if (std.mem.eql(u8, b.id, o.id)) return fail(why, "ladders.brackets repeats an id");
            if (b.size < 2 or @as(u32, b.promote) + b.demote > b.size) return fail(why, "a bracket needs size ≥ 2 and promote + demote ≤ size");
        }
        return;
    }
    if (T == Guild) {
        for (v.goals, 0..) |g, i| {
            for (v.goals[0..i]) |o| if (std.mem.eql(u8, g.id, o.id)) return fail(why, "guild.goals repeats an id");
            if (g.reset != .per_week and g.reset != .per_season and g.reset != .per_event) return fail(why, "a guild goal resets per_week, per_season or per_event");
            if (g.thresholds.len == 0 or g.thresholds.len > max_guild_thresholds) return fail(why, "a guild goal needs 1..16 thresholds");
            var lines: usize = 0;
            for (g.thresholds) |t| lines += t.reward.len;
            if (lines > types.max_receipt_lines) return fail(why, "a guild goal has more lines than one receipt holds");
            for (g.thresholds, 0..) |t, k| {
                if (t.score == 0 or (k > 0 and t.score <= g.thresholds[k - 1].score)) return fail(why, "guild thresholds must ascend from a positive score");
                if (t.reward.len == 0 or t.reward.len > max_milestone_lines) return fail(why, "a reward needs 1..8 lines");
                for (t.reward) |l| {
                    if (l.kind != .cosmetic) return fail(why, "a guild chest pays cosmetics only");
                    try checkOfferLine(l, why);
                }
            }
        }
        return;
    }
    if (T == DailyBoss) {
        if (v.participation.len > 0) try checkCountedLines(v.participation, why);
        if (v.tiers.len > max_boss_tiers) return fail(why, "daily_boss needs 0..4 tiers");
        if (v.tiers.len > 0 and v.participation.len == 0) return fail(why, "daily_boss tiers need a participation reward");
        for (v.tiers, 0..) |t, i| {
            for (v.tiers[0..i]) |o| if (std.mem.eql(u8, t.id, o.id)) return fail(why, "daily_boss.tiers repeats an id");
            if (t.top_permille == 0 or t.top_permille > 1000) return fail(why, "a daily_boss tier needs top_permille in 1..1000");
            if (i > 0 and t.top_permille >= v.tiers[i - 1].top_permille) return fail(why, "daily_boss tiers must narrow: top_permille descends");
            if (t.reward.len == 0 or t.reward.len > max_milestone_lines) return fail(why, "a reward needs 1..8 lines");
            for (t.reward) |l| {
                if (l.id == null) return fail(why, "a reward line cannot be a hole");
                const pacing_free = switch (l.kind) {
                    .currency => l.id.? == @intFromEnum(types.Currency.gold) or l.id.? == @intFromEnum(types.Currency.materials),
                    .cosmetic => true,
                    else => false,
                };
                if (!pacing_free) return fail(why, "a daily_boss tier pays Gold, Materials and cosmetics only");
                try checkOfferLine(l, why);
            }
        }
        if (v.weekly) |w| if (w.tier >= v.tiers.len or w.days == 0 or w.days > 7) return fail(why, "daily_boss.weekly needs a tier index and 1..7 days");
        return;
    }
    if (T == Farm) {
        if (v.daily_cap_inn_hours < 1 or v.repeat_clear_minutes < 1) return fail(why, "farm cap and repeat clear minutes must be at least 1");
        if (v.backload_permille.len == 0 or v.backload_permille.len > max_round_groups) return fail(why, "farm.backload_permille needs 1..8 groups");
        var sum: u32 = 0;
        for (v.backload_permille) |p| sum += p;
        if (sum != 1000) return fail(why, "farm.backload_permille does not sum to 1000");
        if (v.stage_drop_bp > 10000) return fail(why, "farm.stage_drop_bp is above 10000");
        return;
    }
    if (T == Settlement) {
        if (v.first_clear.boss_k < 1) return fail(why, "settlement.first_clear.boss_k must be at least 1");
        const k = v.keep_permille;
        if (k.clear > 1000 or k.retreat > 1000 or k.wipe > 1000) return fail(why, "settlement.keep_permille is above 1000");
        return;
    }
    if (T == Expeditions) {
        if (v.slots < 1 or v.comfort_club_slots < v.slots or v.comfort_club_slots > max_expedition_slots) return fail(why, "expeditions slots must be 1..8, Comfort Club at least the base");
        if (v.trip_hours.len == 0) return fail(why, "expeditions.trip_hours is empty");
        for (v.trip_hours) |h| if (h < 1 or h > v.daily_slot_hours) return fail(why, "expeditions trip hours must be in 1..daily_slot_hours");
        if (v.inn_hour_den < 1) return fail(why, "expeditions.inn_hour_den must be at least 1");
        if (v.rune_bp > 10000) return fail(why, "expeditions.rune_bp is above 10000");
        if (std.mem.indexOfScalar(u8, v.trip_hours, v.signal.trip_hours) == null) return fail(why, "expeditions.signal.trip_hours is not a trip length");
        return;
    }
    if (T == GearBanner) {
        if (v.pity < 1) return fail(why, "banner.gear.pity must be at least 1");
        if (v.featured_bp > 10000) return fail(why, "banner.gear.featured_bp is above 10000");
        if (v.tiers.len == 0) return fail(why, "banner.gear.tiers is empty");
        for (v.tiers[1..], v.tiers[0 .. v.tiers.len - 1]) |t, prev| {
            if (t.tier <= prev.tier) return fail(why, "banner.gear.tiers must be ascending and unique");
        }
        for (v.tiers) |t| try check(GearOdds, t.odds_bp, why);
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.field_names) |n| try check(@TypeOf(@field(v, n)), @field(v, n), why),
        .optional => if (v) |x| try check(@TypeOf(x), x, why),
        else => {},
    }
}

fn hasEntitlement(o: Offer) bool {
    for (o.contents) |l| if (l.kind == .entitlement) return true;
    return false;
}

pub fn findOffer(offers: []const Offer, family: []const u8) ?*const Offer {
    for (offers) |*o| if (std.mem.eql(u8, o.family, family)) return o;
    return null;
}

/// Lines merged per (kind, id) on claim: 1..8 lines, no holes, currency or stack kinds.
fn checkCountedLines(lines: []const OfferLine, why: *[]const u8) error{InvalidValue}!void {
    if (lines.len == 0 or lines.len > max_milestone_lines) return fail(why, "a reward needs 1..8 lines");
    for (lines) |l| {
        if (l.id == null) return fail(why, "a reward line cannot be a hole");
        if (types.holding(l.kind) != .wallet and types.holding(l.kind) != .stack) return fail(why, "a reward line must be a currency or a stack");
        try checkOfferLine(l, why);
    }
}

/// A pass line: a counted currency or stack (decor included), a cosmetic flag, or a hole of a stack or cosmetic kind
/// (content fills it per period). Never gear, heroes or entitlements: a pass sells no purchased rights.
fn checkPassLine(l: OfferLine, why: *[]const u8) error{InvalidValue}!void {
    switch (l.kind) {
        .gear, .hero, .entitlement => return fail(why, "a pass pays no gear, heroes or entitlements"),
        .currency, .hero_xp => if (l.id == null) return fail(why, "a pass currency line cannot be a hole"),
        // A token chosen per period would bypass the content token checks (scored attempts, duel entries).
        .token => if (l.id == null) return fail(why, "a pass token line cannot be a hole"),
        else => {},
    }
    try checkOfferLine(l, why);
}

fn checkOfferLine(l: OfferLine, why: *[]const u8) error{InvalidValue}!void {
    switch (l.kind) {
        .currency => if (l.id == null or l.id.? >= types.currency_count) return fail(why, "a store currency line needs a currency id"),
        .hero_xp => if (l.id != 0) return fail(why, "a store hero_xp line needs id 0"),
        else => {},
    }
    if (l.amount < 1) return fail(why, "a store line amount must be positive");
    if (types.holding(l.kind) != .stack and types.holding(l.kind) != .wallet and l.amount != 1) return fail(why, "a store flag or gear line must be 1");
}

test "formulas" {
    const xp: Quadratic = .{ .base = 12, .num = 2, .den = 5 };
    try std.testing.expectEqual(@as(i64, 12 + 1440), xp.at(60));
    const gold: Linear = .{ .base = 600_000, .per_s = 40_000 };
    try std.testing.expectEqual(@as(i64, 5_400_000), gold.at(120));
}
