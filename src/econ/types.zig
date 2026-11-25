//! Receipt vocabulary shared by every system: a line is `{kind, id, amount}`, the same shape for loot, offers and
//! claims, on the client, the server verifier and the wire (`kind` as its snake_case tag name).
//!
//! Enum tags are part of the receipt and ledger contract: append new values, never reorder or reuse one.

const std = @import("std");
const gear = @import("gear.zig");
pub const GearItem = gear.GearItem;

pub const Kind = enum(u8) {
    currency = 0,
    hero_xp = 1,
    shards = 2,
    runes = 3,
    gear = 4,
    hero = 5,
    cosmetic = 6,
    token = 7,
    entitlement = 8,
    decor = 9,
};

/// How a kind is held.
pub const Holding = enum {
    /// One of the five account currencies; `id` is a `Currency`.
    wallet,
    /// A counted stack per content id (`hero_xp` uses id 0).
    stack,
    /// Owned or not; lines are +1 (grant) or -1 (revoke).
    flag,
    /// Per-instance state owned by a later system (gear: Forge, step 3).
    instance,
};

pub fn holding(k: Kind) Holding {
    return switch (k) {
        .currency => .wallet,
        .hero_xp, .shards, .runes, .token, .decor => .stack,
        .hero, .cosmetic, .entitlement => .flag,
        .gear => .instance,
    };
}

/// resss02's five account currencies, kept by dsq (DESIGN §12). Gems are server-authoritative.
pub const Currency = enum(u8) {
    gold = 0,
    materials = 1,
    essence = 2,
    scrolls = 3,
    gems = 4,
};
pub const currency_count = @typeInfo(Currency).@"enum".field_names.len;

pub const Outcome = enum(u8) {
    applied = 0,
    /// A flag grant for something already owned: delta 0. The caller converts it (Gems at the pack rate, duplicate
    /// Shards) before applying; see `grant.preview`.
    already_owned = 1,
    /// A flag revoke for something not owned: delta 0.
    not_owned = 2,
    /// A gear grant that found the item table full and went to the overflow box (loot is never lost). A purchase
    /// flow sees it in `preview` and refuses before checkout.
    overflowed = 3,
};

pub const Line = struct {
    kind: Kind,
    id: u32,
    amount: i64,

    pub fn currency(c: Currency, amount: i64) Line {
        return .{ .kind = .currency, .id = @intFromEnum(c), .amount = amount };
    }
};

/// Where a change came from. Tags below `game_first` are the package's; a game numbers its own from there.
pub const SourceTag = enum(u16) {
    tutorial = 1,
    stage_settlement = 2,
    first_clear = 3,
    inn_claim = 4,
    quick_nap = 5,
    expedition = 6,
    offer = 7,
    banner = 8,
    forge = 9,
    quest = 10,
    mail = 11,
    token_open = 12,
    server = 13,
    growth_fund = 14,
    vault = 15,
    rebate = 16,
    /// Daily Boss participation (the day's first completed scored attempt); `ref` is the UTC day.
    daily_boss = 17,
    /// Daily Boss tier and weekly title at the day's close; `ref` is the UTC day.
    daily_boss_tier = 18,
    /// A pass claim, season-end settlement or tier skip; `ref` is the pass index.
    pass = 19,
    /// A login calendar claim; `ref` is the calendar day count.
    login = 20,
    /// An event shop exchange; `ref` is the content event id.
    event_shop = 21,
    /// Unspent event tokens converted at the event's end; `ref` is the content event id.
    event_leftover = 22,
    /// A rank band paid at a board's close (an event leaderboard, a duel season); `ref` is the board's period key.
    rank_band = 23,
    /// A daily duel win (the first `daily_wins.count` attack wins of a UTC day); `ref` is the server result id.
    duel_win = 24,
    /// A weekly duel league reward at the Monday rollover; `ref` is the ended week's period key.
    duel_week = 25,
    /// A duel season's league frame; `ref` is the season id.
    duel_season = 26,
    /// A guild goal's member chests; `ref` is the goal index.
    guild_chest = 27,
    /// Track levels bought (`f2p.track.levelUp`); `ref` is the item id (a hero id for the hero track).
    track_level = 28,
    /// A track rank bought with Shards and/or Essence; `ref` is the item id.
    track_rank = 29,
    /// A track reset's refund; `ref` is the item id.
    track_reset = 30,
    _,

    pub const game_first: u16 = 1024;
};

pub const Source = struct {
    tag: SourceTag,
    /// Attempt, offer, claim or order id; 0 when there is none.
    ref: u64 = 0,
};

/// Which standard and resolved rules produced a receipt; travels in its header.
pub const RulesId = struct {
    standard: u16 = 0,
    hash: u64 = 0,
};

pub const Authority = enum {
    /// The game client: Gem lines are refused (the server owns the Gem balance).
    client,
    /// The server or its verifier, running the same code.
    server,
};

pub const Ctx = struct {
    authority: Authority,
    rules: RulesId = .{},
};

pub const ReceiptLine = struct {
    kind: Kind,
    id: u32,
    /// The change actually made: negative for a spend or revoke, 0 for `already_owned`/`not_owned`.
    amount: i64,
    outcome: Outcome = .applied,
};

pub const max_receipt_lines = 64;
/// Gear bodies one receipt can carry (a run settlement or a long offline claim).
pub const max_receipt_items = 32;

pub const Receipt = struct {
    source: Source = .{ .tag = .server },
    rules: RulesId = .{},
    /// Per-profile server number; 0 for a client-side receipt.
    server_seq: u64 = 0,
    buf: [max_receipt_lines]ReceiptLine = undefined,
    len: u8 = 0,
    /// Bodies of the gear granted by this receipt's `{gear, uid, +1}` lines, in line order.
    item_buf: [max_receipt_items]GearItem = undefined,
    items_len: u8 = 0,

    pub fn lines(self: *const Receipt) []const ReceiptLine {
        return self.buf[0..self.len];
    }

    pub fn items(self: *const Receipt) []const GearItem {
        return self.item_buf[0..self.items_len];
    }
};

pub const Error = error{
    /// Bad amount for its holding (zero, a stack grant <= 0, a flag line other than ±1), or a currency or `hero_xp`
    /// id out of range.
    InvalidLine,
    /// A spend below zero.
    Insufficient,
    Overflow,
    /// A Gem line under client authority.
    ServerAuthoritative,
    /// The account's stack or flag table is full.
    CapacityExceeded,
    /// A kind whose owning system has not landed. (Unused since gear landed; kept for the error contract.)
    Unsupported,
    /// A gear line with no matching body, a body with no line, a uid in the wrong range or already held, or more
    /// than `max_receipt_items` bodies.
    InvalidItem,
    /// More than `max_receipt_lines` lines.
    TooManyLines,
};

test "kind holdings cover every kind" {
    inline for (@typeInfo(Kind).@"enum".field_names) |n| _ = holding(@field(Kind, n));
    try std.testing.expectEqual(Holding.stack, holding(.decor));
}
