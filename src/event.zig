//! Events (retention step 9): a content event's token shop, leftover conversion and rank band payout.
//!
//! An event is content: its mechanic, window, token, shop rows and leftover rule. It may use a standard pass with
//! `reset: per_event` as its milestone track (`f2p.pass`, fed from the event's own content counter) and standard
//! rank bands for its leaderboard. Neither game runs events at v1, and the standard sets no event values.
//!
//! - **Shop:** rows are exchanges priced in the event token, each with a per-event count limit, open inside the
//!   window. They never sell Gems, Scrolls, entitlements, gear (only gear tokens), the event's own token, Shards or
//!   heroes outside the recruit pool, or anything toward a scored attempt or a duel.
//! - **End:** `close` converts every unspent token to the leftover currency, rounding up, so nothing is lost silently.
//!   The caller also settles the event's pass (`pass.settle`) and pays its board (`payBand`).
//!
//! State is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md) and written only after the
//! grant succeeds.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const store = @import("store.zig");
const daily_boss = @import("daily_boss.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;

pub const max_shop_rows = 32;

pub const Error = types.Error || error{
    /// Outside the event's window (`buy` before start or after end).
    OutsideWindow,
    /// `close` while the event is running.
    NotEnded,
    /// The row's per-event limit is used up.
    OverLimit,
    /// The event is already closed and no tokens are left to convert.
    Closed,
    /// The row grants a flag (a hero, a cosmetic) the player already owns.
    Owned,
    /// The board already paid this player.
    AlreadyPaid,
    /// The state belongs to another event that has not closed.
    Unsettled,
    /// The fills do not match the row's holes.
    InvalidFill,
};

// ---- Content ----

pub const ShopRow = struct {
    /// Event tokens per purchase.
    cost: u32,
    gain: []const Line,
    /// Purchases allowed per event.
    limit: u16,
};

pub const Leftover = struct {
    /// Gold or Materials.
    currency: types.Currency,
    /// Tokens per unit of the currency (the cheapest shop row's Gold value, by default).
    tokens_per_unit: u32,
};

pub const Event = struct {
    /// The content event id, the `per_event` scope key: never 0.
    id: u32,
    start: i64,
    end: i64,
    token: u32,
    /// A standard pass with `reset: per_event`, or null.
    pass: ?[]const u8 = null,
    /// Standard bands for the event's leaderboard, or null.
    bands: ?[]const u8 = null,
    shop: []const ShopRow = &.{},
    leftover: Leftover,

    /// The content bake's check against the resolved standard and the store content pools.
    pub fn validate(self: Event, e: *const schema.Economy, pools: *const store.Content, why: *[]const u8) error{InvalidEvent}!void {
        if (self.id == 0) return bad(why, "an event id must not be 0 (the no-event scope)");
        if (self.end <= self.start) return bad(why, "an event window must end after it starts");
        if (self.pass) |id| {
            const i = @import("pass.zig").find(&e.passes, id) orelse return bad(why, "an event names an unknown pass");
            if (e.passes.list[i].reset != .per_event) return bad(why, "an event's pass must reset per_event");
        }
        if (self.bands) |id| _ = findBands(&e.events, id) orelse return bad(why, "an event names unknown bands");
        if (self.leftover.currency != .gold and self.leftover.currency != .materials) return bad(why, "an event's leftover converts to Gold or Materials");
        if (self.leftover.tokens_per_unit == 0) return bad(why, "an event's leftover rate must be positive");
        if (self.shop.len > max_shop_rows) return bad(why, "an event shop has over 32 rows");
        for (self.shop) |r| {
            if (r.cost == 0 or r.limit == 0) return bad(why, "an event shop row needs a positive cost and limit");
            if (r.gain.len == 0 or r.gain.len > schema.max_milestone_lines) return bad(why, "an event shop row needs 1..8 lines");
            for (r.gain, 0..) |l, j| {
                try checkShopLine(self, l, pools, why);
                for (r.gain[0..j]) |q| if (q.kind == l.kind and q.id == l.id) return bad(why, "an event shop row names one item twice");
            }
        }
    }
};

fn checkShopLine(ev: Event, l: Line, pools: *const store.Content, why: *[]const u8) error{InvalidEvent}!void {
    if (l.amount < 1) return bad(why, "an event shop line amount must be positive");
    switch (l.kind) {
        .currency => {
            if (l.id >= types.currency_count) return bad(why, "an event shop currency line needs a currency id");
            switch (@as(types.Currency, @enumFromInt(l.id))) {
                .gems, .scrolls => return bad(why, "an event shop sells no Gems or Scrolls"),
                else => {},
            }
        },
        .hero_xp => if (l.id != 0) return bad(why, "an event shop hero_xp line needs id 0"),
        .entitlement => return bad(why, "an event shop sells no entitlements"),
        .hero, .shards => if (!contains(pools.hero_pool, l.id)) return bad(why, "an event shop sells a hero (or its Shards) not recruitable in play"),
        // Gear needs an item instance per grant; an event shop sells it as a gear token opened in play instead.
        .gear => return bad(why, "an event shop sells no gear directly"),
        .decor => {
            for (pools.decor) |d| {
                if (d.id == l.id) break;
            } else return bad(why, "an event shop sells unknown decor");
        },
        .token => {
            if (l.id == ev.token) return bad(why, "an event shop sells its own token");
            if (store.tokenProblem(pools, l.id)) |msg| return bad(why, msg);
        },
        else => {},
    }
    if (types.holding(l.kind) == .flag and l.amount != 1) return bad(why, "an event shop flag or hero line must be 1");
}

fn bad(why: *[]const u8, msg: []const u8) error{InvalidEvent} {
    why.* = msg;
    return error.InvalidEvent;
}

fn contains(xs: []const u32, x: u32) bool {
    return std.mem.indexOfScalar(u32, xs, x) != null;
}

pub fn findBands(events: *const schema.Events, id: []const u8) ?*const schema.Bands {
    for (events.bands) |*b| if (std.mem.eql(u8, b.id, id)) return b;
    return null;
}

// ---- State ----

pub const State = struct {
    event: ?u32 = null,
    bought: [max_shop_rows]u16 = @splat(0),
    closed: bool = false,
    /// The last event board that paid this player (`payBand(..., ev.id, &state.banded, ...)`); 0 for none. Kept
    /// across events, so a band paid before or after `close` never pays twice.
    banded: u64 = 0,
};

/// The state for `ev`: fresh when it held a closed earlier event (keeping `banded`), `Unsettled` when that event
/// never closed.
fn begin(ev: *const Event, st: State) Error!State {
    if (st.event) |id| {
        if (id == ev.id) return st;
        if (!st.closed) return error.Unsettled;
    }
    return .{ .event = ev.id, .banded = st.banded };
}

/// Buys shop row `row` once: spends its cost in event tokens and grants its lines in one receipt.
pub fn buy(ev: *const Event, row: usize, st: *State, now: i64, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    std.debug.assert(row < ev.shop.len and ev.shop.len <= max_shop_rows); // Event.validate
    var next = try begin(ev, st.*);
    if (next.closed) return error.Closed;
    if (now < ev.start or now >= ev.end) return error.OutsideWindow;
    const r = ev.shop[row];
    if (next.bought[row] >= r.limit) return error.OverLimit;
    // An owned flag would charge tokens for nothing (grant treats it as a no-op).
    for (r.gain) |l| if (types.holding(l.kind) == .flag and acct.owns(l.kind, l.id)) return error.Owned;
    const cost = [_]Line{.{ .kind = .token, .id = ev.token, .amount = r.cost }};
    try grant.exchange(acct, ctx, &cost, r.gain, .{ .tag = .event_shop, .ref = ev.id }, out);
    next.bought[row] += 1;
    st.* = next;
}

/// Closes the event once its window has ended: converts every unspent token to the leftover currency, ⌈tokens ÷
/// rate⌉. With no tokens left it writes no receipt. Called again on a closed event, it converts tokens credited since
/// (a run that settled after the end), and returns `Closed` only when none are left.
pub fn close(ev: *const Event, st: *State, now: i64, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    var next = try begin(ev, st.*);
    if (now < ev.end) return error.NotEnded;
    const left = acct.balance(.token, ev.token);
    if (next.closed and left <= 0) return error.Closed;
    if (left > 0) {
        const rate: i64 = ev.leftover.tokens_per_unit;
        std.debug.assert(rate > 0); // Event.validate
        const cost = [_]Line{.{ .kind = .token, .id = ev.token, .amount = left }};
        const gain = [_]Line{Line.currency(ev.leftover.currency, @divFloor(left - 1, rate) + 1)};
        try grant.exchange(acct, ctx, &cost, &gain, .{ .tag = .event_leftover, .ref = ev.id }, out);
    }
    next.closed = true;
    st.* = next;
}

// ---- Rank bands ----

/// The band row a player at `rank` (1-based) of `n` ranked players reaches, or null. Rank rows match first; a
/// permille row covers ranks up to ⌈n × permille / 1000⌉ (at least 1).
pub fn bandOf(b: *const schema.Bands, rank: u64, n: u64) ?usize {
    std.debug.assert(rank >= 1 and rank <= n);
    for (b.rows, 0..) |r, i| {
        if (r.to_rank) |t| {
            if (rank <= t) return i;
        } else if (rank <= daily_boss.cutRank(n, r.top_permille.?)) return i;
    }
    return null;
}

/// The cosmetic holes in row `row`, which `payBand` fills in order.
pub fn bandHoles(b: *const schema.Bands, row: usize) usize {
    var h: usize = 0;
    for (b.rows[row].reward) |l| h += @intFromBool(l.id == null);
    return h;
}

/// Pays band row `row` to one player at a board's close (server authority), in one receipt `{ .rank_band, board }`,
/// where `board` is the board's nonzero period key (the event id, or the duel season id). `paid` is the last board
/// that paid this player (`State.banded` for events): `AlreadyPaid` when it equals `board`; written only after the
/// grant, so a retried job never pays twice. Boards of one kind close in order.
pub fn payBand(b: *const schema.Bands, row: usize, fills: []const u32, board: u64, paid: *u64, acct: *Account, ctx: Ctx, out: *Receipt) Error!void {
    std.debug.assert(board != 0 and row < b.rows.len and b.rows[row].reward.len <= schema.max_milestone_lines); // schema.validate
    if (ctx.authority != .server) return error.ServerAuthoritative;
    if (paid.* == board) return error.AlreadyPaid;
    if (fills.len != bandHoles(b, row)) return error.InvalidFill;
    var lines: [schema.max_milestone_lines]Line = undefined;
    var f: usize = 0;
    for (b.rows[row].reward, 0..) |l, i| {
        const id = l.id orelse blk: {
            f += 1;
            break :blk fills[f - 1];
        };
        lines[i] = .{ .kind = l.kind, .id = id, .amount = l.amount };
    }
    try grant.apply(acct, ctx, lines[0..b.rows[row].reward.len], .{ .tag = .rank_band, .ref = board }, out);
    paid.* = board;
}
