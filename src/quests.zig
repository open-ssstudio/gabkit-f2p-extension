//! Quests, achievements, activity tracks and task lists (brief §5.7, retention step 7).
//!
//! A standard quest set (`economy.quests.sets`) fixes the cadence and the milestone rewards; content gives each set
//! its tasks, each a target on a named counter worth some points. dsq's daily orders are four 1-point tasks with one
//! milestone at 3 points ("any three of four"); an activity chest ladder is one set with several milestones.
//!
//! The caller records progress from settled receipts or unique attempt records, so a retried settlement never counts
//! twice. Set state is caller-owned (a proposed save module, blocked; see hub spec product/save-proposal.md) and is written only
//! after the claim's grant succeeds.

const std = @import("std");
const schema = @import("standard/schema.zig");
const types = @import("econ/types.zig");
const grant = @import("econ/grant.zig");
const calendar = @import("calendar.zig");
const idle = @import("idle.zig");
const Account = @import("econ/account.zig").Account;

const Line = types.Line;
const Ctx = types.Ctx;
const Receipt = types.Receipt;
const QuestSet = schema.QuestSet;
const max_tasks = schema.max_quest_tasks;
const max_milestones = schema.max_quest_milestones;

pub const Error = types.Error || error{NothingToClaim};

// ---- Content ----

/// A named counter the game increments (`stage_clears`, `inn_claims`, `elite_defeats`). `paid` marks purchases and
/// Gem spend, which no task may count.
pub const Counter = struct { name: []const u8, paid: bool = false };

pub const Task = struct {
    /// Index into the content counters.
    counter: u16,
    target: u32,
    points: u16 = 1,
};

/// One standard set's tasks.
pub const SetTasks = struct { set: []const u8, tasks: []const Task };

pub const Content = struct {
    counters: []const Counter,
    sets: []const SetTasks,

    /// The content bake's check: each row names a standard set once, has 1..16 tasks on known, unpaid counters with
    /// positive targets and points, and can reach the set's last milestone.
    pub fn validate(self: Content, quests: *const schema.Quests, why: *[]const u8) error{InvalidQuests}!void {
        for (self.sets, 0..) |row, i| {
            for (self.sets[0..i]) |o| if (std.mem.eql(u8, o.set, row.set)) return fail(why, "quest content repeats a set");
            const q = find(quests, row.set) orelse return fail(why, "quest content names an unknown set");
            if (row.tasks.len == 0 or row.tasks.len > max_tasks) return fail(why, "a quest set needs 1..16 tasks");
            var total: u32 = 0;
            for (row.tasks) |t| {
                if (t.counter >= self.counters.len) return fail(why, "a quest task names an unknown counter");
                if (self.counters[t.counter].paid) return fail(why, "a quest task counts a purchase or Gem spend");
                if (t.target == 0 or t.points == 0) return fail(why, "a quest task needs a positive target and points");
                total += t.points;
            }
            if (total < q.milestones[q.milestones.len - 1].points) return fail(why, "a quest set's tasks cannot reach its last milestone");
        }
    }
};

fn fail(why: *[]const u8, msg: []const u8) error{InvalidQuests} {
    why.* = msg;
    return error.InvalidQuests;
}

pub fn find(quests: *const schema.Quests, id: []const u8) ?*const QuestSet {
    for (quests.sets) |*q| if (std.mem.eql(u8, q.id, id)) return q;
    return null;
}

// ---- State ----

pub const Facts = struct {
    now: i64,
    install_at: i64,
    /// The player's latest return (`isReturn`), for comeback sets; null when they never left.
    returned_at: ?i64 = null,
    scope: calendar.Scope = .{},
    /// The set's content unlock predicate holds (true when it has none).
    unlocked: bool = true,
};

/// Whether a session at `now` is a return for a comeback set: at least `gap_days` since the last session. The game
/// stores `now` as `Facts.returned_at` when it is.
pub fn isReturn(q: *const QuestSet, last_session: i64, now: i64) bool {
    const gap = q.return_gap_days orelse return false;
    return now - last_session >= @as(i64, gap) * idle.day_s;
}

/// Progress and claims of one set.
pub const SetState = struct {
    period: ?i64 = null,
    progress: [max_tasks]u32 = @splat(0),
    /// Milestones claimed in `period`.
    claimed: u8 = 0,
    /// Milestones reached but unclaimed in ended periods, paid by the next claim (nothing earned is lost).
    owed: [max_milestones]u16 = @splat(0),
    /// Lifetime claims per milestone, for the opening bonus. Never reset.
    claims: [max_milestones]u16 = @splat(0),

    /// Whether progress counts now: unlocked, and inside the set's window (from install or the latest return).
    pub fn open(q: *const QuestSet, f: Facts) bool {
        if (!f.unlocked) return false;
        const from = switch (q.window_from) {
            .install => f.install_at,
            .@"return" => f.returned_at orelse return false,
        };
        if (q.window_days) |d| return f.now >= from and f.now < from + @as(i64, d) * idle.day_s;
        return true;
    }

    /// Adds `amount` to every task of the set on `counter`, capped at its target. Returns whether anything moved.
    pub fn record(self: *SetState, q: *const QuestSet, tasks: []const Task, counter: u16, amount: u32, f: Facts) bool {
        std.debug.assert(tasks.len <= max_tasks);
        if (!open(q, f)) return false;
        var next = self.current(q, tasks, f);
        var moved = false;
        for (tasks, 0..) |t, i| {
            if (t.counter != counter or next.progress[i] >= t.target) continue;
            next.progress[i] = @min(t.target, next.progress[i] +| amount);
            moved = true;
        }
        self.* = next;
        return moved;
    }

    pub fn points(self: SetState, q: *const QuestSet, tasks: []const Task, f: Facts) u32 {
        return self.current(q, tasks, f).pointsNow(tasks);
    }

    /// Milestones reached and unclaimed in the current period, as a bit mask. It does not include `owed`; the claim
    /// button reads `due`.
    pub fn claimable(self: SetState, q: *const QuestSet, tasks: []const Task, f: Facts) u8 {
        const cur = self.current(q, tasks, f);
        return cur.reached(q, tasks) & ~cur.claimed;
    }

    /// How many times `claim` would pay each milestone now: owed from ended periods (an ended period that has not
    /// rolled over yet included) plus the current period's reached, unclaimed ones.
    pub fn due(self: SetState, q: *const QuestSet, tasks: []const Task, f: Facts) [max_milestones]u32 {
        const cur = self.current(q, tasks, f);
        const now_due = cur.reached(q, tasks) & ~cur.claimed;
        var out: [max_milestones]u32 = @splat(0);
        for (0..q.milestones.len) |k| out[k] = @as(u32, cur.owed[k]) + @intFromBool(now_due & (@as(u8, 1) << @intCast(k)) != 0);
        return out;
    }

    pub fn hasClaim(self: SetState, q: *const QuestSet, tasks: []const Task, f: Facts) bool {
        for (self.due(q, tasks, f)) |n| if (n > 0) return true;
        return false;
    }

    fn pointsNow(self: SetState, tasks: []const Task) u32 {
        var p: u32 = 0;
        for (tasks, 0..) |t, i| {
            if (self.progress[i] >= t.target) p += t.points;
        }
        return p;
    }

    fn reached(self: SetState, q: *const QuestSet, tasks: []const Task) u8 {
        const p = self.pointsNow(tasks);
        var m: u8 = 0;
        for (q.milestones, 0..) |ms, k| {
            if (p >= ms.points) m |= @as(u8, 1) << @intCast(k);
        }
        return m;
    }

    /// The state as of `f.now`: an ended period's reached, unclaimed milestones move to `owed`.
    fn current(self: SetState, q: *const QuestSet, tasks: []const Task, f: Facts) SetState {
        std.debug.assert(tasks.len <= max_tasks and q.milestones.len <= max_milestones); // Content.validate, schema
        // A comeback set is `once` per return: only a later return starts a new period, so a stale or rolled-back
        // `returned_at` never reopens claimed milestones.
        const p = if (q.window_from == .@"return") blk: {
            const r = f.returned_at orelse return self;
            if (self.period) |cur| if (r <= cur) return self;
            break :blk r;
        } else calendar.period(q.reset, f.now, f.scope).?; // validate() refuses `none`
        if (self.period != null and self.period.? == p) return self;
        var next: SetState = .{ .period = p, .owed = self.owed, .claims = self.claims };
        if (self.period != null) {
            var left = self.reached(q, tasks) & ~self.claimed;
            while (left != 0) : (left &= left - 1) {
                const k = @ctz(left);
                next.owed[k] +|= 1;
            }
        }
        return next;
    }
};

/// Pays every owed milestone and every reached, unclaimed one of the current period in one receipt
/// (`Source{ .quest, set }`, the set's index: sets are append-only within a standard line), merged per (kind, id),
/// with the opening bonus while a milestone's lifetime claims are below its count. A reward with Gems needs server
/// authority (`ServerAuthoritative` on the client). Returns how many milestone payments the receipt holds (owed ones
/// included), which is what pass points count.
pub fn claim(quests: *const schema.Quests, set: usize, tasks: []const Task, st: *SetState, f: Facts, acct: *Account, ctx: Ctx, out: *Receipt) Error!u32 {
    std.debug.assert(set < quests.sets.len);
    const q = &quests.sets[set];
    var next = st.current(q, tasks, f);
    const now_due = next.reached(q, tasks) & ~next.claimed;
    var lines: [types.max_receipt_lines]Line = undefined;
    var n: usize = 0;
    var paid: u32 = 0;
    for (q.milestones, 0..) |m, k| {
        const bit = @as(u8, 1) << @intCast(k);
        const times: u32 = @as(u32, next.owed[k]) + @intFromBool(now_due & bit != 0);
        var t: u32 = 0;
        while (t < times) : (t += 1) {
            for (m.reward) |l| n = try merge(&lines, n, l);
            if (m.opening) |op| {
                if (next.claims[k] < op.count) for (op.bonus) |l| {
                    n = try merge(&lines, n, l);
                };
            }
            next.claims[k] +|= 1;
            paid += 1;
        }
        next.owed[k] = 0;
    }
    if (paid == 0) return error.NothingToClaim;
    next.claimed |= now_due;
    try grant.apply(acct, ctx, lines[0..n], .{ .tag = .quest, .ref = set }, out);
    st.* = next;
    return paid;
}

fn merge(lines: []Line, n: usize, l: schema.OfferLine) Error!usize {
    const id = l.id.?; // validate() refuses holes
    for (lines[0..n]) |*x| if (x.kind == l.kind and x.id == id) {
        x.amount = std.math.add(i64, x.amount, l.amount) catch return error.Overflow;
        return n;
    };
    if (n == lines.len) return error.TooManyLines;
    lines[n] = .{ .kind = l.kind, .id = id, .amount = l.amount };
    return n + 1;
}
