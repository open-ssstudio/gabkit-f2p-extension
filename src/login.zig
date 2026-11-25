//! Login calendar (retention step 8): an opt-in primitive. Neither game adopts it at v1, and the standard sets no
//! default, so the calendar and its rewards are content. A game that adopts one counts its rewards in the free
//! budget (the model must see them before it ships).
//!
//! One claim per UTC day. `cumulative` advances one day per claim, whenever it comes; `consecutive` starts over
//! after a missed day. A finished calendar either repeats or stops. A wheel needs nothing here: it is a chance
//! token opened through `grant.open`, with its odds table shown before the spin.

const std = @import("std");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const store = @import("store.zig");
const calendar = @import("calendar.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;

pub const Error = types.Error || error{ AlreadyClaimed, Finished };

pub const Config = struct {
    /// One reward per calendar day, 1..31 days of 1..8 lines.
    days: []const []const Line,
    mode: enum { cumulative, consecutive } = .cumulative,
    repeat: bool = false,

    /// The content bake's check against the game's content: no day may grant a scored, duel or non-earnable token
    /// (`store.tokenProblem`), so optional rewards never grant a duel entry.
    pub fn validate(self: Config, pools: *const store.Content) error{InvalidLogin}!void {
        if (self.days.len == 0 or self.days.len > 31) return error.InvalidLogin;
        for (self.days) |d| {
            if (d.len == 0 or d.len > 8) return error.InvalidLogin;
            for (d) |l| if (l.kind == .token and store.tokenProblem(pools, l.id) != null) return error.InvalidLogin;
        }
    }
};

pub const State = struct {
    last_day: ?i64 = null,
    /// Claims so far (the next reward is `days[count]`, modulo the length when it repeats).
    count: u16 = 0,
};

/// Claims today's reward. `AlreadyClaimed` the same UTC day; `Finished` when a calendar without repeat is done.
pub fn claim(cfg: *const Config, st: *State, now: i64, acct: *Account, ctx: types.Ctx, out: *types.Receipt) Error!void {
    const today = calendar.period(.per_day, now, .{}).?;
    var next = st.*;
    if (next.last_day) |d| if (d >= today) return error.AlreadyClaimed;
    if (next.count >= cfg.days.len and !cfg.repeat) return error.Finished;
    if (next.last_day) |d| if (cfg.mode == .consecutive and d != today - 1) {
        next.count = 0;
    };
    const reward = cfg.days[next.count % cfg.days.len];
    try grant.apply(acct, ctx, reward, .{ .tag = .login, .ref = next.count }, out);
    next.count +|= 1;
    next.last_day = today;
    st.* = next;
}
