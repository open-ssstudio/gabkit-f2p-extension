//! f2p-model: the economy model over a game's resolved economy and its content shape. A port of resss03's
//! `tools/economy_model.py` (dsq DESIGN §6, §8, §10, §12, §14); the reference until this port reproduces its output.
//!
//!   f2p-model --economy <resolved.json> --content <model.json> [--check] [--allow-stub]
//!
//! Standard values come from the resolved economy (integers in e4, bp and permille, converted to the same floats
//! the reference writes as literals); everything game-specific (threat, power index, roster, squads, profiles,
//! income sources) comes from the content file. Float operations follow the reference's order so the tables match
//! digit for digit. Forge prices stay exact integers (ceilings of rationals).
//!
//! Exit codes: 0 every assertion passed; 1 an assertion failed; 2 usage or input error; 3 the game's content is a
//! stub, so nothing was checked (a standard change cannot claim this game passes). `--allow-stub` exits 0 for a stub,
//! still printing UNCHECKED, so a check over several games can run while one is pending.

const std = @import("std");
const f2p = @import("f2p");
const schema = f2p.standard.schema;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Rarity = f2p.econ.ItemRarity;
const HeroRarity = schema.RecruitRarity;
const Economy = schema.Economy;

const gear_order = [_]Rarity{ .common, .uncommon, .rare, .epic, .legendary, .mythic };
const n_rar = gear_order.len;

// ---------------------------------------------------------------- content shape

const PerHeroRarity = struct { rare: f64, epic: f64, legendary: f64 };
const PerGearRarity = struct { common: f64, uncommon: f64, rare: f64, epic: f64, legendary: f64, mythic: f64 };

const GearCount = struct { count: u32, rarity: Rarity, up: u8 };
const Profile = struct { level: u16, ranks: []const u8, gear: []const GearCount };
const TierRarity = struct { lo: Rarity, p: f64, hi: Rarity };

const Content = struct {
    game: []const u8,
    status: []const u8,
    source: []const u8 = "",
    chapters: u8,
    threat: struct { boss_hp: []const f64, boss_pw: []const f64, hp_weight: f64, pw_weight: f64, target_slope: f64 },
    power: struct {
        level_w: f64,
        point_w: f64,
        rank_w: PerHeroRarity,
        rarity_base: PerHeroRarity,
        gear_base: PerGearRarity,
        gear_up_w: f64,
        levels_per_skill_point: u16,
        skill_point_cap: u16,
        gear_slots: u32,
        squad_size: u8,
    },
    heroes: []const struct { name: []const u8, rarity: HeroRarity },
    roster: struct { rare: u32, epic: u32, legendary: u32 },
    squads: []const []const []const u8,
    profiles: []const Profile,
    min_gap: []const u32,
    income: struct {
        stages_per_chapter: u32,
        inn_hours_per_day: u32,
        expedition_open_stage: u32,
        /// Standard quest sets the game's content uses (`per_day` or `per_week`), counted at full completion.
        quest_sets: []const []const u8 = &.{},
        /// Count the standard's Daily Boss participation every day from the first chapter boss (tiers are not counted).
        daily_boss: bool = false,
        /// The standard pass whose free track the model counts. `even` spreads its season total over the season's
        /// weeks, paid every seventh day; `points` pays each tier on the day the reference player's points reach it.
        pass: ?struct { id: []const u8, season_days: u32, pace: enum { even, points } = .even } = null,
        tutorial: [2]i64,
        tutorial_gear: u32,
        stage_clears_per_day: u32,
        tier_xp: []const i64,
        tier_materials: []const i64,
        tier_unlock_bosses: []const u32,
        tier_rarity: []const TierRarity,
        first_clear_rarity: []const Rarity,
        first_clear_gear_choices: u32,
        farm_items_per_day: u32,
        tower: struct { floors_per_chapter: u32, gold: [2]i64, hero_xp: [2]i64, materials_base: i64, materials_floors_per_unit: i64 },
        /// The standard fund the $10 cohort owns, and the chapter boss that reaches each of its milestones.
        growth_fund: struct { id: []const u8, milestone_chapters: []const u8 },
    },
    recruit_cohorts: []const Cohort,
    /// Which weeks of a repeating cycle run the Gem Rebate (content: the event calendar). Absent means none.
    rebate_calendar: ?RebateCalendar = null,
    forge_trials: u32,
    forge_seed: u32,
    /// The clear-day search gives up past this day.
    max_days: u32 = 400,
};

/// A recruit cohort's free Scroll-equivalent per week. `rebate_gems_per_week` is the Gems it spends in a rebate week;
/// the rebate's Scrolls, averaged over the calendar's cycle, join its free budget. `duel_league` names the standard
/// duel league it holds every week; that league's duel income (`duelWeekly`) is added on top of the free budget.
const Cohort = struct { label: []const u8, weekly_scrolls: f64, rebate_gems_per_week: ?u32 = null, duel_league: ?[]const u8 = null };
const RebateCalendar = struct { cycle_weeks: u16, weeks: []const u16 };

/// The cohort's weekly Scrolls with the rebate averaged in: tier Scrolls × rebate weeks / cycle weeks.
fn cohortScrolls(e: *const schema.Economy, cal: ?RebateCalendar, co: Cohort) f64 {
    var sc = co.weekly_scrolls;
    if (co.duel_league) |id| sc += duelWeekly(e, findLeague(&e.duels, id).?); // validate()
    const gems = co.rebate_gems_per_week orelse return sc;
    const k = cal.?;
    const per: f64 = @floatFromInt(f2p.store.rebateScrolls(&e.store, gems));
    return sc + per * @as(f64, @floatFromInt(k.weeks.len)) / @as(f64, @floatFromInt(k.cycle_weeks));
}

fn findLeague(d: *const schema.Duels, id: []const u8) ?usize {
    if (!d.enabled) return null;
    for (d.leagues, 0..) |lg, i| if (std.mem.eql(u8, lg.id, id)) return i;
    return null;
}

/// Duel income a week in Scroll-equivalent for a player who holds league `i` and takes every paid daily win: the
/// weekly reward plus seven days of daily wins, Gems at `gems_per_scroll`. Gold and cosmetics are not counted.
fn duelWeekly(e: *const schema.Economy, i: usize) f64 {
    const d = &e.duels;
    const daily = scrollEq(e, d.daily_wins.reward) * @as(f64, @floatFromInt(d.daily_wins.count)) * 7;
    return scrollEq(e, d.leagues[i].weekly) + daily;
}

fn scrollEq(e: *const schema.Economy, lines: []const schema.OfferLine) f64 {
    const gps: f64 = @floatFromInt(e.free_budget.gems_per_scroll);
    return currencyIn(lines, .scrolls) + currencyIn(lines, .gems) / gps;
}

const Header = struct { game: []const u8, status: []const u8, pending: []const []const u8 = &.{} };

fn heroW(t: PerHeroRarity, r: HeroRarity) f64 {
    return switch (r) {
        inline else => |tag| @field(t, @tagName(tag)),
    };
}

fn gearW(t: PerGearRarity, r: Rarity) f64 {
    return switch (r) {
        inline else => |tag| @field(t, @tagName(tag)),
    };
}

fn rarityName(r: Rarity) []const u8 {
    return switch (r) {
        .common => "Common",
        .uncommon => "Uncommon",
        .rare => "Rare",
        .epic => "Epic",
        .legendary => "Legendary",
        .mythic => "Mythic",
    };
}

fn ri(r: Rarity) usize {
    return @intFromEnum(r);
}

// ---------------------------------------------------------------- Python's random.Random (MT19937)

const Mt = struct {
    mt: [624]u32 = undefined,
    i: usize = 624,

    fn initGenrand(self: *Mt, s: u32) void {
        self.mt[0] = s;
        for (1..624) |k| self.mt[k] = 1812433253 *% (self.mt[k - 1] ^ (self.mt[k - 1] >> 30)) +% @as(u32, @intCast(k));
        self.i = 624;
    }

    /// `random.seed(n)` for 0 <= n < 2^32: `init_by_array([n])`.
    fn seed(n: u32) Mt {
        var m: Mt = .{};
        m.initGenrand(19650218);
        const key = [_]u32{n};
        var i: usize = 1;
        var j: usize = 0;
        var k: usize = @max(624, key.len);
        while (k > 0) : (k -= 1) {
            m.mt[i] = (m.mt[i] ^ ((m.mt[i - 1] ^ (m.mt[i - 1] >> 30)) *% 1664525)) +% key[j] +% @as(u32, @intCast(j));
            i += 1;
            j += 1;
            if (i >= 624) {
                m.mt[0] = m.mt[623];
                i = 1;
            }
            if (j >= key.len) j = 0;
        }
        k = 623;
        while (k > 0) : (k -= 1) {
            m.mt[i] = (m.mt[i] ^ ((m.mt[i - 1] ^ (m.mt[i - 1] >> 30)) *% 1566083941)) -% @as(u32, @intCast(i));
            i += 1;
            if (i >= 624) {
                m.mt[0] = m.mt[623];
                i = 1;
            }
        }
        m.mt[0] = 0x80000000;
        m.i = 624;
        return m;
    }

    fn next(self: *Mt) u32 {
        if (self.i >= 624) {
            for (0..624) |k| {
                const y = (self.mt[k] & 0x80000000) | (self.mt[(k + 1) % 624] & 0x7fffffff);
                self.mt[k] = self.mt[(k + 397) % 624] ^ (y >> 1) ^ (if (y & 1 != 0) @as(u32, 0x9908b0df) else 0);
            }
            self.i = 0;
        }
        var y = self.mt[self.i];
        self.i += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= y >> 18;
        return y;
    }

    /// `random.random()`: 53 bits from two draws.
    fn random(self: *Mt) f64 {
        const a: f64 = @floatFromInt(self.next() >> 5);
        const b: f64 = @floatFromInt(self.next() >> 6);
        return (a * 67108864.0 + b) * (1.0 / 9007199254740992.0);
    }
};

// ---------------------------------------------------------------- the model

const Member = struct { rar: HeroRarity, lv: u16, rk: u8 };
const max_squad = 8;
const max_chapters = 32;
const max_heroes = 64;
const max_gear_groups = 16;

const Income = struct {
    gold: f64 = 0,
    xp: f64 = 0,
    materials: f64 = 0,
    essence: f64 = 0,
    items: [n_rar]f64 = @splat(0),
    stage_xp: f64 = 0,
    stage_mat: f64 = 0,

    fn add(self: *Income, g: f64, x: f64, m: f64, e: f64) void {
        self.gold += g;
        self.xp += x;
        self.materials += m;
        self.essence += e;
    }

    fn addInts(self: *Income, v: [4]i64) void {
        self.add(@floatFromInt(v[0]), @floatFromInt(v[1]), @floatFromInt(v[2]), @floatFromInt(v[3]));
    }
};

const Job = struct { start: u8, target: u8, rar: Rarity };

const Model = struct {
    e: *const Economy,
    c: *const Content,
    a: Allocator,
    hero_index: std.StringHashMapUnmanaged(usize) = .empty,
    /// Per chapter: cumulative expected Forge Gold and Materials of the reference gear path (pure, so cached).
    forge: [max_chapters][2]f64 = undefined,
    /// Essence per fund milestone (from the standard), paired with `income.growth_fund.milestone_chapters`.
    fund_essence: []const i64 = &.{},
    /// Gold, Hero XP, Materials and Essence of the content's quest sets, per day and per week (from the standard).
    quests_day: [4]i64 = @splat(0),
    quests_week: [4]i64 = @splat(0),
    /// Gold, Hero XP, Materials and Essence of the standard's Daily Boss participation, when the content counts it.
    boss_day: [4]i64 = @splat(0),
    /// The counted pass's free track: per week (`even`), or per tier with the points it earns a day, a week and per
    /// Daily Boss day (`points`).
    pass_week: [4]i64 = @splat(0),
    pass_tiers: [f2p.standard.schema.max_pass_tiers][4]i64 = @splat(@splat(0)),
    pass_n: u16 = 0,
    pass_ppt: u32 = 1,
    pass_pts: struct { day: u32 = 0, week: u32 = 0, boss: u32 = 0 } = .{},

    fn chapters(self: *const Model) usize {
        return self.c.chapters;
    }

    // ---- threat
    fn target(self: *const Model, ch: usize) f64 {
        const t = self.c.threat;
        const load = t.hp_weight * t.boss_hp[ch - 1] + t.pw_weight * t.boss_pw[ch - 1];
        return 100 + t.target_slope * (load - 100);
    }

    // ---- hero costs (standard)
    // Heroes are the package's hero track (`f2p.track.hero`), so the model and the spend share one cost function.
    fn levelCap(self: *const Model, rank: u8) u16 {
        var buf: [2]schema.TrackCost = undefined;
        const t = f2p.track.hero(&self.e.hero, &buf);
        return f2p.track.cap(&t, rank);
    }

    /// Hero XP and Gold from level a to level b.
    fn levelCost(self: *const Model, a: u16, b: u16) [2]i64 {
        if (a >= b) return .{ 0, 0 };
        var buf: [2]schema.TrackCost = undefined;
        const t = f2p.track.hero(&self.e.hero, &buf);
        const s = f2p.track.levelCost(&t, a, b);
        return .{ s[0], s[1] };
    }

    /// Units from rank a to rank b.
    fn rankUnits(self: *const Model, a: u8, b: u8) i64 {
        if (a >= b) return 0;
        var buf: [2]schema.TrackCost = undefined;
        const t = f2p.track.hero(&self.e.hero, &buf);
        return f2p.track.rankUnits(&t, a, b);
    }

    // ---- power index (content)
    fn skillPoints(self: *const Model, level: u16) u16 {
        return f2p.track.skillPoints(level, self.c.power.levels_per_skill_point, self.c.power.skill_point_cap);
    }

    fn gearValue(self: *const Model, r: Rarity, up: u8) f64 {
        return gearW(self.c.power.gear_base, r) * (1 + self.c.power.gear_up_w * @as(f64, @floatFromInt(up)));
    }

    fn powerIndex(self: *const Model, squad: []const Member, gear: []const GearCount) f64 {
        const p = self.c.power;
        var total: f64 = 0;
        for (squad) |m| {
            const lv: f64 = @floatFromInt(m.lv);
            const rk: f64 = @floatFromInt(m.rk);
            total += p.level_w * (lv - 1) + heroW(p.rank_w, m.rar) * (rk - 1) + heroW(p.rarity_base, m.rar) + p.point_w * @as(f64, @floatFromInt(self.skillPoints(m.lv)));
        }
        var gs: PySum = .{};
        for (gear) |g| gs.add(@as(f64, @floatFromInt(g.count)) * self.gearValue(g.rarity, g.up));
        return 100 + total / @as(f64, @floatFromInt(p.squad_size)) + gs.result() / @as(f64, @floatFromInt(p.gear_slots));
    }

    // ---- Forge (standard)
    fn rows(self: *const Model) usize {
        return self.e.forge.upgrade.len;
    }

    fn attemptCost(self: *const Model, level: usize, r: Rarity) [2]u64 {
        const row = self.e.forge.upgrade[level];
        const pm: u64 = self.e.forge.rarity_permille.of(r);
        return .{ ceilDiv(row.gold * pm, 1000), ceilDiv(row.materials * pm, 1000) };
    }

    fn rerollCost(self: *const Model, r: Rarity, prior: u64) [2]u64 {
        const rr = self.e.forge.reroll;
        const pm: u64 = self.e.forge.rarity_permille.of(r);
        const k = @min(@as(u64, rr.cap_permille), 1000 + rr.step_permille * prior);
        return .{ ceilDiv(rr.gold * pm * k, 1_000_000), ceilDiv(rr.materials * pm * k, 1_000_000) };
    }

    /// Expected (Gold, Materials) for one item from +start with an empty bar to +target.
    fn forgeExpected(self: *const Model, start: u8, tgt: u8, r: Rarity) ![2]f64 {
        const bar_n: usize = self.e.forge.bonus_bar + 1;
        var out: [2]f64 = undefined;
        for (0..2) |res| {
            const memo = try self.a.alloc(?f64, (self.rows() + 1) * bar_n);
            defer self.a.free(memo);
            @memset(memo, null);
            out[res] = self.forgeF(memo, bar_n, start, 0, tgt, r, res);
        }
        return out;
    }

    fn forgeF(self: *const Model, memo: []?f64, bar_n: usize, level: usize, bar: u16, tgt: u8, r: Rarity, res: usize) f64 {
        if (level >= tgt) return 0.0;
        const key = level * bar_n + bar;
        if (memo[key]) |v| return v;
        const row = self.e.forge.upgrade[level];
        const p = bp(row.success_bp);
        const cst: f64 = @floatFromInt(self.attemptCost(level, r)[res]);
        const f = self.e.forge;
        const v = if (bar >= f.bonus_bar)
            cst + self.forgeF(memo, bar_n, @min(self.rows(), level + f.bonus_levels), 0, tgt, r, res)
        else
            cst + p * self.forgeF(memo, bar_n, level + 1, bar, tgt, r, res) + (1 - p) * self.forgeF(memo, bar_n, level, @min(f.bonus_bar, bar + row.bonus_points), tgt, r, res);
        memo[key] = v;
        return v;
    }

    fn forgeDraw(self: *const Model, job: Job, rng: *Mt) [2]f64 {
        const f = self.e.forge;
        var level: usize = job.start;
        var bar: u16 = 0;
        var g: f64 = 0;
        var m: f64 = 0;
        while (level < job.target) {
            const row = f.upgrade[level];
            const cst = self.attemptCost(level, job.rar);
            g += @floatFromInt(cst[0]);
            m += @floatFromInt(cst[1]);
            if (bar >= f.bonus_bar) {
                level = @min(self.rows(), level + f.bonus_levels);
                bar = 0;
            } else if (rng.random() < bp(row.success_bp)) {
                level += 1;
            } else {
                bar = @min(f.bonus_bar, bar + row.bonus_points);
            }
        }
        return .{ g, m };
    }

    // ---- income (standard rates, content sources)
    fn innHour(self: *const Model, s: i64) [4]f64 {
        const inn = self.e.inn;
        return .{ lin(inn.gold_e4, s), lin(inn.hero_xp_e4, s), lin(inn.materials_e4, s), lin(inn.essence_e4, s) };
    }

    fn stageSettlement(self: *const Model, s: i64) [4]f64 {
        const f = self.e.settlement.first_clear;
        const boss = @mod(s, @as(i64, self.c.income.stages_per_chapter)) == 0;
        const k: f64 = if (boss) @floatFromInt(f.boss_k) else 1;
        return .{ lin(f.gold_e4, s) * k, lin(f.hero_xp_e4, s) * k, lin(f.materials_e4, s) * k, if (boss) lin(f.boss_essence_e4, s) else 0.0 };
    }

    fn tierIndex(self: *const Model, bosses: u32) ?usize {
        var t: ?usize = null;
        for (self.c.income.tier_unlock_bosses, 0..) |need, i| if (bosses >= need) {
            t = i;
        };
        return t;
    }

    fn income(self: *const Model, day: u32, boss_days: []const u32, chapter: usize, gf: bool) Income {
        const in = &self.c.income;
        const x = self.e.expeditions;
        var acc: Income = .{};
        const farm_h: f64 = @floatFromInt(self.e.farm.daily_cap_inn_hours);
        const exp_h = @as(f64, @floatFromInt(@as(u32, x.slots) * x.daily_slot_hours)) / @as(f64, @floatFromInt(x.inn_hour_den));
        const signal_h = @as(f64, @floatFromInt(@as(u32, x.signal.per_week) * x.signal.trip_hours)) / @as(f64, @floatFromInt(x.inn_hour_den));
        const inn_h: f64 = @floatFromInt(in.inn_hours_per_day);
        const clears: i64 = in.stage_clears_per_day;
        var pts: u32 = 0;
        var paid: u16 = 0;
        var d: u32 = 1;
        while (d < day) : (d += 1) {
            var b: u32 = 0;
            for (boss_days[0 .. chapter - 1]) |bd| b += @intFromBool(bd < d);
            const s: i64 = @as(i64, in.stages_per_chapter) * b;
            const r = self.innHour(s);
            acc.add(inn_h * r[0], inn_h * r[1], inn_h * r[2], inn_h * r[3]);
            acc.add(farm_h * r[0], farm_h * r[1], farm_h * r[2], 0);
            acc.addInts(self.quests_day);
            if (s >= in.expedition_open_stage) acc.add(0, 0, exp_h * r[2], exp_h * r[3]);
            if (b >= 1) {
                acc.addInts(self.boss_day);
                const t = self.tierIndex(b).?;
                const sx = clears * in.tier_xp[t];
                const sm = clears * in.tier_materials[t];
                acc.addInts(.{ 0, sx, sm, 0 });
                acc.stage_xp += @floatFromInt(sx);
                acc.stage_mat += @floatFromInt(sm);
                const tr = in.tier_rarity[t];
                const n: f64 = @floatFromInt(clears);
                acc.items[ri(tr.lo)] += n * tr.p;
                acc.items[ri(tr.hi)] += n * (1 - tr.p);
            }
            if (b >= 1) acc.items[ri(in.first_clear_rarity[b - 1])] += @floatFromInt(in.farm_items_per_day);
            if (in.pass) |pc| if (pc.pace == .points) {
                if ((d - 1) % pc.season_days == 0) {
                    pts = 0;
                    paid = 0;
                }
                pts += self.pass_pts.day + (if (b >= 1) self.pass_pts.boss else 0) + (if (d % 7 == 0) self.pass_pts.week else 0);
                const t: u16 = @intCast(@min(self.pass_n, pts / self.pass_ppt));
                while (paid < t) : (paid += 1) acc.addInts(self.pass_tiers[paid]);
            };
            if (d % 7 == 0) {
                acc.addInts(self.pass_week);
                acc.addInts(self.quests_week);
                if (s >= in.expedition_open_stage) acc.add(0, 0, 0, -signal_h * r[3]);
            }
        }
        var s: i64 = 1;
        while (s < @as(i64, in.stages_per_chapter) * @as(i64, @intCast(chapter))) : (s += 1) {
            const v = self.stageSettlement(s);
            acc.add(v[0], v[1], v[2], v[3]);
        }
        acc.addInts(.{ in.tutorial[0], in.tutorial[1], 0, 0 });
        var fl: i64 = 1;
        const tw = in.tower;
        while (fl < @as(i64, tw.floors_per_chapter) * @as(i64, @intCast(chapter))) : (fl += 1) {
            acc.addInts(.{ tw.gold[0] + tw.gold[1] * fl, tw.hero_xp[0] + tw.hero_xp[1] * fl, tw.materials_base + @divFloor(fl, tw.materials_floors_per_unit), 0 });
        }
        acc.items[ri(.common)] += @floatFromInt(in.tutorial_gear);
        for (1..chapter + 1) |c| acc.items[ri(in.first_clear_rarity[c - 1])] += @floatFromInt(in.first_clear_gear_choices);
        if (gf) {
            var sum: i64 = 0;
            for (self.fund_essence, self.c.income.growth_fund.milestone_chapters) |v, at| {
                if (at < chapter) sum += v;
            }
            acc.essence += @floatFromInt(sum);
        }
        return acc;
    }

    // ---- reference path (content)
    fn squadOf(self: *const Model, ch: usize, prof: []const Profile, out: []Member) []Member {
        const pr = prof[ch - 1];
        const sq = self.c.squads[ch - 1];
        for (sq, pr.ranks, 0..) |h, r, i| {
            out[i] = .{ .rar = self.c.heroes[self.hero_index.get(h).?].rarity, .lv = @min(pr.level, self.levelCap(r)), .rk = r };
        }
        return out[0..sq.len];
    }

    const Peak = struct { set: bool = false, lv: u16 = 1, rk: u8 = 1 };

    fn heroSpend(self: *const Model, ch: usize, prof: []const Profile) [3]i64 {
        var pk: [max_heroes]Peak = @splat(.{});
        // First-seen order, as the reference's dict iterates.
        var order: [max_heroes]usize = undefined;
        var n: usize = 0;
        for (1..ch + 1) |c| {
            var buf: [max_squad]Member = undefined;
            for (self.c.squads[c - 1], self.squadOf(c, prof, &buf)) |h, m| {
                const hi = self.hero_index.get(h).?;
                if (!pk[hi].set) {
                    pk[hi].set = true;
                    order[n] = hi;
                    n += 1;
                }
                pk[hi].lv = @max(pk[hi].lv, m.lv);
                pk[hi].rk = @max(pk[hi].rk, m.rk);
            }
        }
        var xs: i64 = 0;
        var gs: i64 = 0;
        var es: i64 = 0;
        for (order[0..n]) |hi| {
            const lc = self.levelCost(1, pk[hi].lv);
            xs += lc[0];
            gs += lc[1];
            es += self.rankUnits(1, pk[hi].rk);
        }
        return .{ xs, gs, es };
    }

    fn gearPath(self: *const Model, ch: usize, jobs: *std.ArrayList(Job)) !void {
        jobs.clearRetainingCapacity();
        var owned: [n_rar][2]u32 = @splat(.{ 0, 0 });
        for (1..ch + 1) |c| {
            for (self.c.profiles[c - 1].gear) |g| {
                const o = owned[ri(g.rarity)];
                for (0..g.count) |i| {
                    const start: u32 = if (i < o[0]) o[1] else 0;
                    if (g.up > start) try jobs.append(self.a, .{ .start = @intCast(start), .target = g.up, .rar = g.rarity });
                }
                owned[ri(g.rarity)] = .{ @max(g.count, o[0]), @max(g.up, o[1]) };
            }
        }
    }

    fn forgeSpend(self: *Model, ch: usize) ![2]f64 {
        var jobs: std.ArrayList(Job) = .empty;
        defer jobs.deinit(self.a);
        try self.gearPath(ch, &jobs);
        var g: f64 = 0;
        var m: f64 = 0;
        for (jobs.items) |j| {
            const v = try self.forgeExpected(j.start, j.target, j.rar);
            g += v[0];
            m += v[1];
        }
        return .{ g, m };
    }

    fn have(inc: *const Income, rar: Rarity) f64 {
        var h: PySum = .{};
        for (gear_order) |r| if (ri(r) >= ri(rar)) h.add(inc.items[ri(r)]);
        return h.result();
    }

    fn piecesShort(self: *const Model, ch: usize, inc: *const Income) f64 {
        var short: f64 = 0;
        for (self.c.profiles[ch - 1].gear) |g| short += @max(0.0, @as(f64, @floatFromInt(g.count)) - have(inc, g.rarity));
        return short;
    }

    fn used(self: *const Model, ch: usize) [n_rar]u32 {
        var u: [n_rar]u32 = @splat(0);
        for (self.c.profiles[ch - 1].gear) |g| u[ri(g.rarity)] += g.count;
        return u;
    }

    /// Upper bound on Salvage Materials at the chapter check: every piece beyond the profile's count of its rarity
    /// is salvaged, and the refund counts all expected Forge Materials.
    fn salvageBound(self: *const Model, ch: usize, inc: *const Income, fm: f64) f64 {
        const u = self.used(ch);
        var base: PySum = .{};
        for (gear_order) |r| {
            const spare = @max(0.0, inc.items[ri(r)] - @as(f64, @floatFromInt(u[ri(r)])));
            base.add(spare * @as(f64, @floatFromInt(self.e.forge.salvage.base_materials.of(r))));
        }
        return base.result() + permille(self.e.forge.salvage.refund_permille) * fm;
    }

    const Ok = struct {
        essence: bool,
        xp: bool,
        gold: bool,
        materials: bool,
        gear: bool,

        fn all(o: Ok) bool {
            return o.essence and o.xp and o.gold and o.materials and o.gear;
        }
    };

    fn checks(self: *const Model, ch: usize, day: u32, boss_days: []const u32, gf: bool, salvage: bool) Ok {
        var inc = self.income(day, boss_days, ch, gf);
        const s = self.heroSpend(ch, self.c.profiles);
        const fg = self.forge[ch][0];
        const fm = self.forge[ch][1];
        if (salvage) inc.materials += self.salvageBound(ch, &inc, fm);
        return .{
            .essence = inc.essence >= @as(f64, @floatFromInt(s[2])),
            .xp = inc.xp >= @as(f64, @floatFromInt(s[0])),
            .gold = inc.gold >= @as(f64, @floatFromInt(s[1])) + fg,
            .materials = inc.materials >= fm,
            .gear = self.piecesShort(ch, &inc) <= 1e-9,
        };
    }

    fn deriveDays(self: *const Model, gf: bool, salvage: bool, out: []u32) !void {
        var tmp: [max_chapters]u32 = undefined;
        for (1..self.chapters() + 1) |ch| {
            var d: u32 = (if (ch > 1) out[ch - 2] else 0) + self.c.min_gap[ch - 1];
            while (true) {
                @memcpy(tmp[0 .. ch - 1], out[0 .. ch - 1]);
                tmp[ch - 1] = d;
                if (self.checks(ch, d, tmp[0..ch], gf, salvage).all()) break;
                d += 1;
                if (d > self.c.max_days) return error.NeverAffordable;
            }
            out[ch - 1] = d;
        }
    }

    fn binding(self: *const Model, ch: usize, days: []const u32, gf: bool, buf: []u8) ![]const u8 {
        const d = days[ch - 1];
        const floor = (if (ch > 1) days[ch - 2] else 0) + self.c.min_gap[ch - 1];
        if (d == floor) return "content floor";
        var tmp: [max_chapters]u32 = undefined;
        @memcpy(tmp[0 .. ch - 1], days[0 .. ch - 1]);
        tmp[ch - 1] = d - 1;
        const ok = self.checks(ch, d - 1, tmp[0..ch], gf, false);
        var w: Io.Writer = .fixed(buf);
        var first = true;
        inline for (.{ .{ "essence", "Essence" }, .{ "xp", "Hero XP" }, .{ "gold", "Gold" }, .{ "materials", "Materials" }, .{ "gear", "gear count" } }) |kv| {
            if (!@field(ok, kv[0])) {
                if (!first) try w.writeAll(", ");
                try w.writeAll(kv[1]);
                first = false;
            }
        }
        return w.buffered();
    }

    /// The gear sample plus owned spare pieces at +0 in its empty slots, best rarity first.
    fn spareGear(self: *const Model, ch: usize, inc: *const Income, out: []GearCount) []GearCount {
        const sample = self.c.profiles[ch - 1].gear;
        @memcpy(out[0..sample.len], sample);
        var n = sample.len;
        var u: [n_rar]u32 = @splat(0);
        var taken: u32 = 0;
        for (sample) |g| {
            u[ri(g.rarity)] = g.count; // the reference keeps the last group per rarity
            taken += g.count;
        }
        var free_slots: i64 = @as(i64, self.c.power.gear_slots) - taken;
        var k: usize = n_rar;
        while (k > 0) {
            k -= 1;
            const r = gear_order[k];
            const spare = @max(0.0, @floor(inc.items[ri(r)] - @as(f64, @floatFromInt(u[ri(r)]))));
            const got: i64 = @min(free_slots, @as(i64, @intFromFloat(spare)));
            if (got != 0) {
                out[n] = .{ .count = @intCast(got), .rarity = r, .up = 0 };
                n += 1;
                free_slots -= got;
            }
        }
        return out[0..n];
    }

    /// Highest index the cohort can afford on `day` with the same heroes (catch-ahead check): spare pieces fill
    /// empty slots, and every rank vector up to three ranks above the profile is tried, each hero at its rank's
    /// level cap or a lower uniform level ceiling. Sunk heroes stay at their peaks.
    fn bestIndex(self: *const Model, ch: usize, day: u32, days: []const u32, gf: bool) !f64 {
        const inc = self.income(day, days, ch, gf);
        const fg = self.forge[ch][0];
        const p0 = self.c.profiles[ch - 1];
        var gbuf: [max_gear_groups + n_rar]GearCount = undefined;
        const gear = self.spareGear(ch, &inc, &gbuf);
        var sq: [max_squad]Member = undefined;
        var best = self.powerIndex(self.squadOf(ch, self.c.profiles, &sq), gear);

        const trial = try self.a.dupe(Profile, self.c.profiles);
        defer self.a.free(trial);
        var rv: [max_squad]u8 = undefined;
        const nr = p0.ranks.len;
        @memcpy(rv[0..nr], p0.ranks);
        while (true) {
            var l: u16 = self.e.hero.max_level;
            while (l > 0) : (l -= 1) {
                trial[ch - 1] = .{ .level = l, .ranks = rv[0..nr], .gear = gear };
                const s = self.heroSpend(ch, trial);
                if (@as(f64, @floatFromInt(s[2])) > inc.essence) break;
                if (@as(f64, @floatFromInt(s[0])) <= inc.xp and @as(f64, @floatFromInt(s[1])) + fg <= inc.gold) {
                    best = @max(best, self.powerIndex(self.squadOf(ch, trial, &sq), gear));
                    break;
                }
            }
            // Next rank vector, odometer style, each in [rank, min(max rank, rank + 3)].
            const max_rank: u8 = @intCast(self.e.hero.rank_units.len + 1);
            var i: usize = nr;
            while (i > 0) {
                i -= 1;
                const hi = @min(max_rank, p0.ranks[i] + 3);
                if (rv[i] < hi) {
                    rv[i] += 1;
                    break;
                }
                rv[i] = p0.ranks[i];
            } else break;
        }
        return best;
    }
};

/// CPython's `sum()` over floats (3.12+): Neumaier-compensated. Used wherever the reference calls `sum` on floats;
/// its plain `+=` loops stay plain.
const PySum = struct {
    s: f64 = 0,
    c: f64 = 0,

    fn add(self: *PySum, x: f64) void {
        const t = self.s + x;
        if (@abs(self.s) >= @abs(x)) self.c += (self.s - t) + x else self.c += (x - t) + self.s;
        self.s = t;
    }

    fn result(self: PySum) f64 {
        return if (self.c != 0 and std.math.isFinite(self.c)) self.s + self.c else self.s;
    }
};

fn ceilDiv(a: u64, b: u64) u64 {
    return (a + b - 1) / b;
}

fn bp(v: u16) f64 {
    return @as(f64, @floatFromInt(v)) / 10000.0;
}

fn permille(v: u16) f64 {
    return @as(f64, @floatFromInt(v)) / 1000.0;
}

/// An e4 `Linear` as the reference writes it: base + per_s × S, each converted from e4.
fn lin(l: schema.Linear, s: i64) f64 {
    const base = @as(f64, @floatFromInt(l.base)) / 10000.0;
    const per = @as(f64, @floatFromInt(l.per_s)) / 10000.0;
    return base + per * @as(f64, @floatFromInt(s));
}

/// libm's `pow`, which CPython's float `**` calls; `std.math.pow` differs in the last bits.
extern "c" fn pow(x: f64, y: f64) f64;

fn drawsToPityHit(rate: f64, pity: u16) f64 {
    var s: PySum = .{};
    for (0..pity) |k| s.add(pow(1 - rate, @floatFromInt(k)));
    return s.result();
}

fn drawsPerFeatured(rate: f64, pity: u16, featured_bp: u16) f64 {
    // A won roll costs one top result, a lost one two (the miss guarantees the next): 2 - p per featured.
    return (2 - bp(featured_bp)) * drawsToPityHit(rate, pity);
}

// ---------------------------------------------------------------- formatting (Python's format spec)

const Fmt = struct {
    buf: [64]u8 = undefined,

    /// `{x:,.Nf}`: rounds the exact binary value, ties to even, as Python does. Zig's `{d:.N}` rounds the shortest
    /// decimal instead (110.175 → 110.18 where Python prints 110.17). x × 10^N is exact in f128 for N ≤ 3.
    fn f(self: *Fmt, x: f64, comptime prec: u8, commas: bool) []const u8 {
        comptime std.debug.assert(prec <= 3);
        const scale: u128 = comptime std.math.pow(u128, 10, prec);
        const y = @abs(@as(f128, x) * @as(f128, @floatFromInt(scale)));
        var n: u128 = @intFromFloat(@floor(y));
        const frac = y - @floor(y);
        if (frac > 0.5 or (frac == 0.5 and n % 2 == 1)) n += 1;
        var raw: [64]u8 = undefined;
        const s = if (prec == 0)
            std.fmt.bufPrint(&raw, "{s}{d}", .{ if (x < 0) "-" else "", n }) catch unreachable
        else
            std.fmt.bufPrint(&raw, "{s}{d}.{d:0>" ++ std.fmt.comptimePrint("{d}", .{prec}) ++ "}", .{ if (x < 0) "-" else "", n / scale, n % scale }) catch unreachable;
        return if (commas) self.group(s) else blk: {
            @memcpy(self.buf[0..s.len], s);
            break :blk self.buf[0..s.len];
        };
    }

    fn i(self: *Fmt, x: i64) []const u8 {
        var raw: [32]u8 = undefined;
        return self.group(std.fmt.bufPrint(&raw, "{d}", .{x}) catch unreachable);
    }

    fn group(self: *Fmt, s: []const u8) []const u8 {
        const neg = s.len > 0 and s[0] == '-';
        const body = if (neg) s[1..] else s;
        const dot = std.mem.indexOfScalar(u8, body, '.') orelse body.len;
        var n: usize = 0;
        if (neg) {
            self.buf[0] = '-';
            n = 1;
        }
        for (body[0..dot], 0..) |ch, k| {
            if (k > 0 and (dot - k) % 3 == 0) {
                self.buf[n] = ',';
                n += 1;
            }
            self.buf[n] = ch;
            n += 1;
        }
        @memcpy(self.buf[n..][0 .. body.len - dot], body[dot..]);
        return self.buf[0 .. n + body.len - dot];
    }
};

fn ordinalSuffix(n: u64) []const u8 {
    if (n % 100 >= 11 and n % 100 <= 13) return "th";
    return switch (n % 10) {
        1 => "st",
        2 => "nd",
        3 => "rd",
        else => "th",
    };
}

/// A bp rate as a percentage: no decimals when whole, as the reference prints, else two.
fn pct(f: *Fmt, v: u16) []const u8 {
    const x = bp(v) * 100;
    return if (v % 100 == 0) f.f(x, 0, false) else f.f(x, 2, false);
}

/// The featured split as "won:lost" percent, e.g. 5000 bp → "50:50".
fn split(f: *Fmt, featured_bp: u16) []const u8 {
    return std.fmt.bufPrint(&f.buf, "{d}:{d}", .{ featured_bp / 100, (10000 - featured_bp) / 100 }) catch unreachable;
}

fn currencyIn(lines: []const schema.OfferLine, cur: f2p.econ.Currency) f64 {
    var n: i64 = 0;
    for (lines) |l| if (l.kind == .currency and l.id == @intFromEnum(cur)) {
        n += l.amount;
    };
    return @floatFromInt(n);
}

/// "1 Scroll", "20 Gems", "300 Gold", "1 cosmetic".
fn lineName(f: *Fmt, l: schema.OfferLine) []const u8 {
    const name: [2][]const u8 = switch (l.kind) {
        .currency => switch (@as(f2p.econ.Currency, @enumFromInt(l.id.?))) {
            .gold => .{ "Gold", "Gold" },
            .scrolls => .{ "Scroll", "Scrolls" },
            .gems => .{ "Gem", "Gems" },
            .essence => .{ "Essence", "Essence" },
            .materials => .{ "Materials", "Materials" },
        },
        else => .{ @tagName(l.kind), @tagName(l.kind) },
    };
    var raw: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&raw, "{d} {s}", .{ l.amount, name[@intFromBool(l.amount != 1)] }) catch unreachable;
    @memcpy(f.buf[0..s.len], s);
    return f.buf[0..s.len];
}

fn ceilI(x: f64) i64 {
    return @intFromFloat(@ceil(x));
}

fn roman(n: u8) []const u8 {
    const t = [_][]const u8{ "", "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X" };
    return if (n < t.len) t[n] else "?";
}

// ---------------------------------------------------------------- report

const Report = struct {
    out: *Io.Writer,
    failures: std.ArrayList([]const u8) = .empty,
    a: Allocator,

    fn check(self: *Report, cond: bool, comptime fmt: []const u8, args: anytype) !void {
        if (!cond) try self.failures.append(self.a, try std.fmt.allocPrint(self.a, fmt, args));
    }
};

fn run(m: *Model, w: *Io.Writer, check_only: bool, a: Allocator) !Report {
    const c = m.c;
    const nch = m.chapters();
    var rep: Report = .{ .out = w, .a = a };
    var sink: Io.Writer.Discarding = .init(&.{});
    const p: *Io.Writer = if (check_only) &sink.writer else w;
    var fa: Fmt = .{};
    var fb: Fmt = .{};
    var fc: Fmt = .{};
    var fd: Fmt = .{};

    var free: [max_chapters]u32 = undefined;
    var paid: [max_chapters]u32 = undefined;
    var free_s: [max_chapters]u32 = undefined;
    var paid_s: [max_chapters]u32 = undefined;
    try m.deriveDays(false, false, free[0..nch]);
    try m.deriveDays(true, false, paid[0..nch]);
    try m.deriveDays(false, true, free_s[0..nch]);
    try m.deriveDays(true, true, paid_s[0..nch]);
    try rep.check(std.mem.eql(u32, free_s[0..nch], free[0..nch]) and std.mem.eql(u32, paid_s[0..nch], paid[0..nch]), "salvaging every spare piece moves a clear day earlier", .{});

    try p.writeAll("### Campaign checkpoints\n\n");
    try p.print("| Chapter boss | Free clear day | $10 clear day | Ranks ({s}", .{c.squads[0][0]});
    for (2..c.power.squad_size + 1) |k| try p.print("/{d}{s}", .{ k, ordinalSuffix(k) });
    try p.writeAll(") | Levels | Gear sample | Median target | Sample index | Free day set by |\n");
    try p.writeAll("| ---: | ---: | ---: | --- | --- | --- | ---: | ---: | --- |\n");
    for (1..nch + 1) |ch| {
        const pr = c.profiles[ch - 1];
        var sq: [max_squad]Member = undefined;
        const squad = m.squadOf(ch, c.profiles, &sq);
        const idx = m.powerIndex(squad, pr.gear);
        const tgt = m.target(ch);
        try rep.check(idx >= tgt, "ch{d}: sample index {s} is below the median target {s}", .{ ch, fa.f(idx, 2, false), fb.f(tgt, 2, false) });
        try p.print("| {d} | {d} | {d} | ", .{ ch, free[ch - 1], paid[ch - 1] });
        for (pr.ranks, 0..) |r, k| try p.print("{s}{d}", .{ if (k > 0) "/" else "", r });
        try p.writeAll(" | ");
        for (squad, 0..) |s, k| try p.print("{s}{d}", .{ if (k > 0) "/" else "", s.lv });
        try p.writeAll(" | ");
        for (pr.gear, 0..) |g, k| try p.print("{s}{d} × {s} × +{d}", .{ if (k > 0) "; " else "", g.count, rarityName(g.rarity), g.up });
        var bb: [128]u8 = undefined;
        // The reference rounds the median target half up: floor(t + 0.5).
        try p.print(" | {d} | {s} | {s} |\n", .{ @as(i64, @intFromFloat(@floor(tgt + 0.5))), fb.f(idx, 2, false), try m.binding(ch, free[0..nch], false, &bb) });
    }

    try p.writeAll("\n### Spend and income at the reference clear day\n\n");
    try p.writeAll("| Ch | Hero XP / Gold / Essence spent | Expected Forge Gold / Materials | Free income XP / Gold / Essence / Materials | $10 income XP / Gold / Essence / Materials |\n");
    try p.writeAll("| ---: | --- | --- | --- | --- |\n");
    const Row = struct { s: [3]i64, fg: f64, fm: f64, fi: Income, pi: Income };
    var rows: [max_chapters]Row = undefined;
    for (1..nch + 1) |ch| {
        const s = m.heroSpend(ch, c.profiles);
        const fg = m.forge[ch][0];
        const fm = m.forge[ch][1];
        const fi = m.income(free[ch - 1], free[0..nch], ch, false);
        const pi = m.income(paid[ch - 1], paid[0..nch], ch, true);
        rows[ch - 1] = .{ .s = s, .fg = fg, .fm = fm, .fi = fi, .pi = pi };
        try p.print("| {d} | {s} / ", .{ ch, fa.i(s[0]) });
        try p.print("{s} / {s} | ", .{ fa.i(s[1]), fb.i(s[2]) });
        try p.print("{s} / {s} | ", .{ fa.i(ceilI(fg)), fb.i(ceilI(fm)) });
        for ([_]*const Income{ &fi, &pi }, 0..) |inc, k| {
            try p.print("{s} / {s} / ", .{ fa.f(inc.xp, 0, true), fb.f(inc.gold, 0, true) });
            try p.print("{s} / {s}{s}", .{ fc.f(inc.essence, 0, true), fd.f(inc.materials, 0, true), if (k == 0) " | " else " |\n" });
        }
    }

    try p.writeAll("\n### Headroom and catch-ahead check at each cohort's clear day\n\n");
    try p.writeAll("| Ch | Free headroom Gold / Materials / Essence / XP | $10 headroom Gold / Materials / Essence / XP | Best affordable index, free / $10 | Next chapter's target (unrounded) |\n");
    try p.writeAll("| ---: | --- | --- | --- | ---: |\n");
    for (1..nch + 1) |ch| {
        const r = rows[ch - 1];
        try p.print("| {d} | ", .{ch});
        for ([_]*const Income{ &r.fi, &r.pi }) |inc| {
            try p.print("{s} / {s} / ", .{ fa.f(inc.gold - @as(f64, @floatFromInt(r.s[1])) - r.fg, 0, true), fb.f(inc.materials - r.fm, 0, true) });
            try p.print("{s} / {s} | ", .{ fa.f(inc.essence - @as(f64, @floatFromInt(r.s[2])), 0, true), fb.f(inc.xp - @as(f64, @floatFromInt(r.s[0])), 0, true) });
        }
        const bf = try m.bestIndex(ch, free[ch - 1], free[0..nch], false);
        const bpi = try m.bestIndex(ch, paid[ch - 1], paid[0..nch], true);
        if (ch < nch) {
            const nxt = m.target(ch + 1);
            try rep.check(bf < nxt, "ch{d}: free income on day {d} already affords the next target", .{ ch, free[ch - 1] });
            try rep.check(bpi < nxt, "ch{d}: $10 income on day {d} already affords the next target", .{ ch, paid[ch - 1] });
            try p.print("{s} / {s} | {s} |\n", .{ fa.f(bf, 1, false), fb.f(bpi, 1, false), fc.f(nxt, 2, false) });
        } else try p.print("{s} / {s} | — |\n", .{ fa.f(bf, 1, false), fb.f(bpi, 1, false) });
    }

    try p.writeAll("\n### Daily resource stages and gear drops (cumulative at the clear day)\n\n");
    try p.writeAll("| Ch | Free stage XP / Materials | $10 stage XP / Materials | Free pieces at sample rarity or better |\n");
    try p.writeAll("| ---: | --- | --- | --- |\n");
    for (1..nch + 1) |ch| {
        const r = rows[ch - 1];
        const g0 = c.profiles[ch - 1].gear[0];
        try p.print("| {d} | {s} / {s} | ", .{ ch, fa.f(r.fi.stage_xp, 0, true), fb.f(r.fi.stage_mat, 0, true) });
        try p.print("{s} / {s} | ", .{ fa.f(r.pi.stage_xp, 0, true), fb.f(r.pi.stage_mat, 0, true) });
        try p.print("{s} of {d} {s}+ |\n", .{ fa.f(Model.have(&r.fi, g0.rarity), 0, false), g0.count, rarityName(g0.rarity) });
    }

    // Forge spread: seeded runs of the reference gear path, cumulative per chapter.
    const trials = c.forge_trials;
    const cum = try a.alloc([2]f64, trials * nch);
    var rng = Mt.seed(c.forge_seed);
    var jobs: std.ArrayList(Job) = .empty;
    for (0..trials) |t| {
        var tg: f64 = 0;
        var tm: f64 = 0;
        var done: usize = 0;
        for (1..nch + 1) |ch| {
            try m.gearPath(ch, &jobs);
            for (jobs.items[done..]) |j| {
                const v = m.forgeDraw(j, &rng);
                tg += v[0];
                tm += v[1];
            }
            done = jobs.items.len;
            cum[t * nch + ch - 1] = .{ tg, tm };
        }
    }
    try p.print("\n### Forge spread ({s} seeded runs of the reference gear path)\n\n", .{fa.i(trials)});
    try p.writeAll("| Ch | Expected Gold / Materials | p90 Gold / Materials | Free Gold / Materials headroom at p90 |\n");
    try p.writeAll("| ---: | --- | --- | --- |\n");
    const col = try a.alloc(f64, trials);
    const p90 = (trials * 9) / 10 - 1;
    for (1..nch + 1) |ch| {
        const r = rows[ch - 1];
        var q: [2]f64 = undefined;
        for (0..2) |res| {
            for (0..trials) |t| col[t] = cum[t * nch + ch - 1][res];
            std.mem.sort(f64, col, {}, std.sort.asc(f64));
            q[res] = col[p90];
        }
        try p.print("| {d} | {s} / {s} | ", .{ ch, fa.i(ceilI(r.fg)), fb.i(ceilI(r.fm)) });
        try p.print("{s} / {s} | ", .{ fa.i(ceilI(q[0])), fb.i(ceilI(q[1])) });
        try p.print("{s} / {s} |\n", .{ fa.f(r.fi.gold - @as(f64, @floatFromInt(r.s[1])) - q[0], 0, true), fb.f(r.fi.materials - q[1], 0, true) });
    }

    const top: u8 = @intCast(m.rows());
    try p.print("\n### Forge per item, +0 to +{d} (expected), and reroll prices\n\n", .{top});
    const rr = m.e.forge.reroll;
    // The first reroll whose price reaches the cap: prior rerolls k with 1000 + step × k >= cap.
    const cap_prior: u64 = if (rr.cap_permille <= 1000) 0 else if (rr.step_permille == 0) 0 else ceilDiv(rr.cap_permille - 1000, rr.step_permille);
    if (rr.step_permille == 0 or rr.cap_permille <= 1000) {
        try p.writeAll("| Rarity | Gold | Materials | First three rerolls | Every reroll |\n");
    } else try p.print("| Rarity | Gold | Materials | First three rerolls | {d}{s} and later |\n", .{ cap_prior + 1, ordinalSuffix(cap_prior + 1) });
    try p.writeAll("| --- | ---: | ---: | --- | --- |\n");
    for (gear_order) |r| {
        const v = try m.forgeExpected(0, top, r);
        try p.print("| {s} | {s} | {s} | ", .{ rarityName(r), fa.i(ceilI(v[0])), fb.i(ceilI(v[1])) });
        for (0..3) |k| {
            const rc = m.rerollCost(r, k);
            try p.print("{s}{s}/{d}", .{ if (k > 0) ", " else "", fa.i(@intCast(rc[0])), rc[1] });
        }
        const capc = m.rerollCost(r, cap_prior);
        try p.print(" | {s}/{d} |\n", .{ fa.i(@intCast(capc[0])), capc[1] });
    }

    const rec = m.e.banner.recruit;
    const leg_rate = bp(rec.odds_bp.legendary);
    // The cheapest recruit price, as bound B6 counts it.
    const per_recruit = @as(f64, @floatFromInt(@min(@as(u64, rec.cost_scrolls.single) * 10, rec.cost_scrolls.ten))) / 10.0;
    const leg = drawsToPityHit(leg_rate, rec.pity);
    const ep = drawsPerFeatured(leg_rate, rec.pity, rec.featured_bp);
    const worst = 2 * @as(f64, @floatFromInt(rec.pity)) * per_recruit;
    const weeks = @as(f64, @floatFromInt(m.e.banner.cadence_days)) / 7.0;
    try p.print("\n### Recruit\n\nLegendary at {s}% with {d}-recruit pity: {s} recruits on average. ", .{ pct(&fa, rec.odds_bp.legendary), rec.pity, fb.f(leg, 1, false) });
    try p.print("Under the {s} rule", .{split(&fd, rec.featured_bp)});
    const price_name = if (@as(u64, rec.cost_scrolls.single) * 10 < rec.cost_scrolls.ten) "single" else "ten";
    try p.print(" a featured hero takes {s} recruits, or {s} Scrolls at {s}-recruit prices, and at most {s} Scrolls.\n\n", .{ fa.f(ep, 1, false), fb.f(ep * per_recruit, 0, false), price_name, fc.f(worst, 0, false) });
    try p.writeAll("| Weekly Scroll-equivalent (free, plus duels for a duelist) | Featured share on expectation | Worst case |\n");
    try p.writeAll("| --- | ---: | ---: |\n");
    for (c.recruit_cohorts) |co| {
        const sc = cohortScrolls(m.e, c.rebate_calendar, co);
        try p.print("| {s} | {s}% | {s}% |\n", .{ co.label, fa.f(sc * weeks / (ep * per_recruit) * 100, 1, false), fb.f(sc * weeks / worst * 100, 1, false) });
    }
    if (c.rebate_calendar) |k| {
        try p.print("\nGem Rebate weeks: {d} of every {d} (content calendar). ", .{ k.weeks.len, k.cycle_weeks });
        try p.writeAll("A cohort with rebate Gems adds the tier's Scrolls averaged over the cycle:");
        for (c.recruit_cohorts) |co| if (co.rebate_gems_per_week) |g| {
            try p.print(" {s} spends {s} Gems in a rebate week for {d} Scrolls;", .{ co.label, fa.i(g), f2p.store.rebateScrolls(&m.e.store, g) });
        };
        try p.writeAll("\n");
    }

    const du = &m.e.duels;
    if (du.enabled and du.leagues.len > 0) {
        try p.print("\n### Duels\n\nCounted apart from the free budget: the weekly league reward plus the first {d} attack wins of every day. ", .{du.daily_wins.count});
        try p.writeAll("Duels pay no Essence, Hero XP, Materials or gear, so the clear days do not move.\n\n");
        try p.print("| League | Rating | Weekly reward | Scroll-equivalent a week with {d} daily wins |\n| --- | ---: | --- | ---: |\n", .{du.daily_wins.count});
        for (du.leagues, 0..) |lg, i| {
            if (i == 0) {
                try p.print("| {s} | below {s} | ", .{ lg.id, fa.i(if (du.leagues.len > 1) du.leagues[1].min_rating else 0) });
            } else try p.print("| {s} | {s} | ", .{ lg.id, fa.i(lg.min_rating) });
            for (lg.weekly, 0..) |l, k| try p.print("{s}{s}", .{ if (k > 0) " + " else "", lineName(&fb, l) });
            if (lg.weekly.len == 0) try p.writeAll("none");
            try p.print(" | {s} |\n", .{fc.f(duelWeekly(m.e, i), 1, false)});
        }
    }

    const gb = m.e.banner.gear;
    try p.writeAll("\n### Gear Banner\n\n| Tier | Mythic rate | Pulls to a Mythic | Gems | Pulls to the featured Mythic | Gems |\n");
    try p.writeAll("| --- | ---: | ---: | ---: | ---: | ---: |\n");
    const gems: f64 = @floatFromInt(gb.cost_gems);
    for (gb.tiers) |t| {
        const rate = bp(t.odds_bp.mythic);
        const mm = drawsToPityHit(rate, gb.pity);
        const ff = drawsPerFeatured(rate, gb.pity, gb.featured_bp);
        try p.print("| Tier {s} | {s}% | {s} | {s} | ", .{ roman(t.tier), pct(&fa, t.odds_bp.mythic), fb.f(mm, 2, false), fc.f(mm * gems, 0, true) });
        try p.print("{s} | {s} |\n", .{ fa.f(ff, 2, false), fb.f(ff * gems, 0, true) });
    }

    var units: i64 = 0;
    const rs = m.rankUnits(1, @intCast(m.e.hero.rank_units.len + 1));
    units = rs * @as(i64, c.roster.rare + c.roster.epic + c.roster.legendary);
    const lc = m.levelCost(1, m.e.hero.max_level);
    try p.print("\n### Spending depth inputs\n\nRank units to max all {d} heroes: {s}. ", .{ c.roster.rare + c.roster.epic + c.roster.legendary, fa.i(units) });
    try p.print("Level 1 to {d} per hero: {s} Hero XP and {s} Gold.\n", .{ m.e.hero.max_level, fa.i(lc[0]), fb.i(lc[1]) });
    const forge_l = schema.findOffer(m.e.store.offers, "forge_l");
    for (gear_order[2..]) |r| {
        const v = try m.forgeExpected(0, top, r);
        const slots: f64 = @floatFromInt(c.power.gear_slots);
        try p.print("- {d} × {s} from +0 to +{d}: {s} Gold and {s} Materials", .{ c.power.gear_slots, rarityName(r), top, fa.i(ceilI(slots * v[0])), fb.i(ceilI(slots * v[1])) });
        const pg = if (forge_l) |o| currencyIn(o.contents, .gold) else 0;
        const pm = if (forge_l) |o| currencyIn(o.contents, .materials) else 0;
        if (pg > 0 and pm > 0) {
            try p.print(", {d} Forge L packs.\n", .{ceilI(@max(slots * v[0] / pg, slots * v[1] / pm))});
        } else try p.writeAll(".\n");
    }

    for (0..nch) |k| try rep.check(paid[k] <= free[k], "ch{d}: the $10 cohort is slower than free", .{k + 1});
    // B6 on measured income: the first cohort with neither duels nor rebate Gems is the free baseline.
    const bounds = f2p.standard.bounds;
    for (c.recruit_cohorts) |co| if (co.duel_league == null and co.rebate_gems_per_week == null) {
        const share = bounds.featuredShare(m.e, cohortScrolls(m.e, c.rebate_calendar, co));
        try rep.check(share * 1000.0 >= bounds.featured_share_min_permille, "cohort '{s}': free featured share {d:.1}% is below the 40% bound (B6)", .{ co.label, share * 100.0 });
        break;
    } else try rep.check(false, "no recruit cohort has neither duels nor rebate Gems, so the B6 share was not measured", .{});
    if (check_only) {
        try w.print("{s}: free days: {any}\n{s}: $10 days:  {any}\n", .{ c.game, free[0..nch], c.game, paid[0..nch] });
    }
    return rep;
}

const usage = "usage: f2p-model --economy <resolved.json> --content <model.json> [--check] [--allow-stub]\n";

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var err_buf: [1024]u8 = undefined;
    var errw = Io.File.stderr().writer(io, &err_buf);
    const err = &errw.interface;
    defer err.flush() catch {};
    var out_buf: [4096]u8 = undefined;
    var outw = Io.File.stdout().writer(io, &out_buf);
    const out = &outw.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var economy: ?[]const u8 = null;
    var content: ?[]const u8 = null;
    var check_only = false;
    var allow_stub = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, a, "--allow-stub")) {
            allow_stub = true;
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--economy")) {
            economy = args[i + 1];
            i += 1;
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--content")) {
            content = args[i + 1];
            i += 1;
        } else {
            try err.writeAll(usage);
            return 2;
        }
    }
    if (economy == null or content == null) {
        try err.writeAll(usage);
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cwd = Io.Dir.cwd();
    const limit: Io.Limit = .limited(16 << 20);
    const content_bytes = cwd.readFileAlloc(io, content.?, a, limit) catch |e| {
        try err.print("f2p-model: {s}: cannot read ({s})\n", .{ content.?, @errorName(e) });
        return 2;
    };

    const head = std.json.parseFromSliceLeaky(Header, a, content_bytes, .{ .ignore_unknown_fields = true }) catch {
        try err.print("f2p-model: {s}: needs \"game\" and \"status\"\n", .{content.?});
        return 2;
    };
    if (!std.mem.eql(u8, head.status, "ready")) {
        try out.print("{s}: UNCHECKED (content status '{s}'): no assertion ran, so a standard change cannot claim {s} passes.\n", .{ head.game, head.status, head.game });
        for (head.pending) |pnd| try out.print("  pending: {s}\n", .{pnd});
        return if (allow_stub) 0 else 3;
    }
    const cont = std.json.parseFromSliceLeaky(Content, a, content_bytes, .{ .ignore_unknown_fields = false }) catch |e| {
        try err.print("f2p-model: {s}: content does not match the model shape ({s})\n", .{ content.?, @errorName(e) });
        return 2;
    };

    const econ_bytes = cwd.readFileAlloc(io, economy.?, a, limit) catch |e| {
        try err.print("f2p-model: {s}: cannot read ({s})\n", .{ economy.?, @errorName(e) });
        return 2;
    };
    var loaded = f2p.standard.load(gpa, econ_bytes) catch |e| {
        try err.print("f2p-model: {s}: not a resolved economy ({s})\n", .{ economy.?, @errorName(e) });
        return 2;
    };
    defer loaded.deinit();

    var m: Model = .{ .e = loaded.economy(), .c = &cont, .a = a };
    if (validate(&m)) |msg| {
        try err.print("f2p-model: {s}: {s}\n", .{ content.?, msg });
        return 2;
    }
    for (cont.heroes, 0..) |h, k| try m.hero_index.put(a, h.name, k);
    for (cont.squads) |sq| for (sq) |h| if (m.hero_index.get(h) == null) {
        try err.print("f2p-model: {s}: squad names unknown hero '{s}'\n", .{ content.?, h });
        return 2;
    };
    // Growth Fund Essence per milestone, from the standard's fund.
    const gfc = cont.income.growth_fund;
    const fund = for (m.e.store.growth_funds) |gf| {
        if (std.mem.eql(u8, gf.id, gfc.id)) break gf;
    } else {
        try err.print("f2p-model: {s}: income.growth_fund names '{s}', which the standard does not have\n", .{ content.?, gfc.id });
        return 2;
    };
    if (gfc.milestone_chapters.len != fund.milestones.len) {
        try err.print("f2p-model: {s}: income.growth_fund.milestone_chapters needs one chapter per milestone ({d})\n", .{ content.?, fund.milestones.len });
        return 2;
    }
    const fe = try a.alloc(i64, fund.milestones.len);
    var any_essence = false;
    for (fund.milestones, fe) |ms, *ess| {
        ess.* = 0;
        for (ms) |l| if (l.kind == .currency and l.id == @intFromEnum(f2p.econ.Currency.essence)) {
            ess.* += l.amount;
            any_essence = true;
        };
    }
    if (!any_essence) {
        try err.print("f2p-model: {s}: growth fund '{s}' pays no Essence\n", .{ content.?, gfc.id });
        return 2;
    }
    m.fund_essence = fe;
    // Quest income per day and week, from the standard's sets.
    for (cont.income.quest_sets) |name| {
        const q = f2p.quests.find(&m.e.quests, name) orelse {
            try err.print("f2p-model: {s}: income.quest_sets names '{s}', which the standard does not have\n", .{ content.?, name });
            return 2;
        };
        if (q.window_days != null) {
            try err.print("f2p-model: {s}: quest set '{s}' has a window; the model counts only recurring sets\n", .{ content.?, name });
            return 2;
        }
        for (q.milestones) |ms| if (ms.opening) |op| for (op.bonus) |l| {
            if (l.kind != .currency or (l.id.? != @intFromEnum(f2p.econ.Currency.scrolls) and l.id.? != @intFromEnum(f2p.econ.Currency.gems))) {
                try err.print("f2p-model: {s}: quest set '{s}' has an opening bonus other than Scrolls or Gems, which the model does not count\n", .{ content.?, name });
                return 2;
            }
        };
        const sum = switch (q.reset) {
            .per_day => &m.quests_day,
            .per_week => &m.quests_week,
            else => {
                try err.print("f2p-model: {s}: quest set '{s}' resets {s}; the model counts per_day and per_week sets\n", .{ content.?, name, @tagName(q.reset) });
                return 2;
            },
        };
        for (q.milestones) |ms| for (ms.reward) |l| addIncome(sum, l);
    }
    if (cont.income.daily_boss) {
        const db = &m.e.daily_boss;
        if (db.participation.len == 0) {
            try err.print("f2p-model: {s}: income.daily_boss is set, but the standard has no Daily Boss participation\n", .{content.?});
            return 2;
        }
        for (db.participation) |l| addIncome(&m.boss_day, l);
    }
    if (cont.income.pass) |pc| {
        const pi = f2p.pass.find(&m.e.passes, pc.id) orelse {
            try err.print("f2p-model: {s}: income.pass names '{s}', which the standard does not have\n", .{ content.?, pc.id });
            return 2;
        };
        const ps = &m.e.passes.list[pi];
        if (pc.season_days == 0 or pc.season_days % 7 != 0) {
            try err.print("f2p-model: {s}: income.pass.season_days must be whole weeks\n", .{content.?});
            return 2;
        }
        // The free track: the one track that is not paid.
        var free_n: usize = 0;
        for (ps.tracks) |t| free_n += @intFromBool(!t.paid);
        if (free_n != 1) {
            try err.print("f2p-model: {s}: pass '{s}' needs exactly one free track\n", .{ content.?, pc.id });
            return 2;
        }
        const free = for (ps.tracks) |t| {
            if (!t.paid) break t;
        } else unreachable;
        // Every free line must be income the model counts, or a cosmetic.
        for (free.rewards) |r| for (r.reward) |l| if (l.kind != .cosmetic and !counted(l)) {
            try err.print("f2p-model: {s}: pass '{s}' free track pays a line the model does not count (tier {d})\n", .{ content.?, pc.id, r.tier });
            return 2;
        };
        if (ps.overflow != null) {
            try err.print("f2p-model: {s}: pass '{s}' has an overflow chest, which the model does not count\n", .{ content.?, pc.id });
            return 2;
        }
        var total: [4]i64 = @splat(0);
        for (free.rewards) |r| for (r.reward) |l| if (l.id != null) {
            addIncome(&m.pass_tiers[r.tier - 1], l);
            addIncome(&total, l);
        };
        const weeks: i64 = pc.season_days / 7;
        for (total, &m.pass_week) |t, *w| {
            if (pc.pace == .even and @mod(t, weeks) != 0) {
                try err.print("f2p-model: {s}: pass '{s}' free track does not split evenly over {d} weeks\n", .{ content.?, pc.id, weeks });
                return 2;
            }
            // The points pace pays per tier instead.
            w.* = if (pc.pace == .even) @divExact(t, weeks) else 0;
        }
        m.pass_n = ps.tiers;
        m.pass_ppt = ps.points_per_tier;
        for (ps.sources) |s| switch (s.from) {
            .daily_boss => m.pass_pts.boss += s.points,
            .quest => switch (f2p.quests.find(&m.e.quests, s.set.?).?.reset) {
                .per_day => m.pass_pts.day += s.points,
                .per_week => m.pass_pts.week += s.points,
                else => {
                    try err.print("f2p-model: {s}: pass '{s}' counts a quest set that is not per_day or per_week\n", .{ content.?, pc.id });
                    return 2;
                },
            },
        };
        if (m.pass_pts.boss > 0 and !cont.income.daily_boss) {
            try err.print("f2p-model: {s}: pass '{s}' counts Daily Boss points, but income.daily_boss is off\n", .{ content.?, pc.id });
            return 2;
        }
    }
    for (1..cont.chapters + 1) |ch| m.forge[ch] = try m.forgeSpend(ch);

    const rep = run(&m, out, check_only, a) catch |e| switch (e) {
        error.NeverAffordable => {
            try out.flush();
            try err.print("f2p-model: {s}: a chapter is never affordable within max_days ({d})\n", .{ content.?, cont.max_days });
            return 2;
        },
        else => return e,
    };
    try out.flush();
    for (rep.failures.items) |f| try err.print("FAIL: {s}: {s}\n", .{ cont.game, f });
    if (check_only and rep.failures.items.len == 0) try out.print("{s}: all assertions pass\n", .{cont.game});
    return if (rep.failures.items.len > 0) 1 else 0;
}

/// Adds a standard reward line to a (Gold, Hero XP, Materials, Essence) income tuple. Scrolls and Gems are left out:
/// recruit income is the cohorts' weekly Scrolls.
/// Whether `addIncome` counts the line (Gold, Hero XP, Materials, Essence with an id).
fn counted(l: schema.OfferLine) bool {
    if (l.id == null) return false;
    return switch (l.kind) {
        .hero_xp => true,
        .currency => switch (@as(f2p.econ.Currency, @enumFromInt(l.id.?))) {
            .gold, .materials, .essence => true,
            .scrolls, .gems => false,
        },
        else => false,
    };
}

fn addIncome(sum: *[4]i64, l: schema.OfferLine) void {
    const slot: ?usize = switch (l.kind) {
        .hero_xp => 1,
        .currency => switch (@as(f2p.econ.Currency, @enumFromInt(l.id.?))) {
            .gold => 0,
            .materials => 2,
            .essence => 3,
            .scrolls, .gems => null,
        },
        else => null,
    };
    if (slot) |k| sum[k] += l.amount;
}

fn validate(m: *const Model) ?[]const u8 {
    const c = m.c;
    if (c.chapters < 1 or c.chapters >= max_chapters) return "chapters must be 1..31";
    if (c.threat.boss_hp.len != c.chapters or c.threat.boss_pw.len != c.chapters) return "threat needs one boss_hp and boss_pw per chapter";
    if (c.squads.len != c.chapters or c.profiles.len != c.chapters or c.min_gap.len != c.chapters) return "squads, profiles and min_gap need one row per chapter";
    if (c.income.first_clear_rarity.len < c.chapters) return "income.first_clear_rarity needs one rarity per chapter";
    if (c.heroes.len > max_heroes) return "too many heroes";
    if (c.power.squad_size == 0 or c.power.squad_size > max_squad or c.power.levels_per_skill_point == 0 or c.power.gear_slots == 0) return "power needs squad_size 1..8, levels_per_skill_point and gear_slots";
    for (c.squads, c.profiles) |sq, pr| {
        if (sq.len != c.power.squad_size or pr.ranks.len != sq.len) return "each squad and profile rank list needs squad_size heroes";
        if (pr.gear.len == 0 or pr.gear.len > max_gear_groups) return "each profile needs 1..16 gear groups";
        for (pr.ranks) |r| if (r < 1 or r > m.e.hero.rank_units.len + 1) return "a profile rank is outside the standard's ranks";
        var pieces: u64 = 0;
        for (pr.gear) |g| {
            if (g.up > m.e.forge.upgrade.len) return "a profile gear level is above the Forge's max";
            pieces += g.count;
        }
        if (pieces > c.power.gear_slots) return "a profile's gear sample needs more pieces than power.gear_slots";
    }
    const in = c.income;
    if (in.tier_xp.len != in.tier_unlock_bosses.len or in.tier_materials.len != in.tier_unlock_bosses.len or in.tier_rarity.len != in.tier_unlock_bosses.len) return "income tier tables need one row per tier";
    if (in.tier_unlock_bosses.len == 0 or in.tier_unlock_bosses[0] != 1) return "income.tier_unlock_bosses must open a tier at the first boss";
    if (in.stages_per_chapter == 0 or in.tower.materials_floors_per_unit <= 0) return "income.stages_per_chapter and tower.materials_floors_per_unit must be positive";
    if (c.forge_trials < 10 or c.forge_trials > 1_000_000) return "forge_trials must be 10..1,000,000";
    for (in.growth_fund.milestone_chapters) |ch| if (ch < 1 or ch > c.chapters) return "a growth_fund milestone chapter is outside 1..chapters";
    if (c.rebate_calendar) |k| {
        if (k.cycle_weeks == 0 or k.weeks.len == 0 or k.weeks.len > k.cycle_weeks) return "rebate_calendar needs 1..cycle_weeks weeks";
        for (k.weeks, 0..) |w, j| {
            if (w < 1 or w > k.cycle_weeks) return "a rebate_calendar week is outside 1..cycle_weeks";
            for (k.weeks[0..j]) |v| if (v == w) return "a rebate_calendar week repeats";
        }
    }
    for (c.recruit_cohorts) |co| if (co.rebate_gems_per_week != null and c.rebate_calendar == null) return "a cohort with rebate_gems_per_week needs a rebate_calendar";
    for (c.recruit_cohorts) |co| if (co.duel_league) |id| if (findLeague(&m.e.duels, id) == null) return "a cohort's duel_league names no league of the standard's enabled duels";
    return null;
}

test "rebate weeks join a cohort's free Scrolls, averaged over the calendar" {
    const tiers = [_]schema.RebateTier{ .{ .gems_spent = 1000, .scrolls = 2 }, .{ .gems_spent = 3000, .scrolls = 7 } };
    var e: schema.Economy = undefined;
    e.store.rebate = .{ .tiers = &tiers };
    e.duels = .{};
    const cal: RebateCalendar = .{ .cycle_weeks = 8, .weeks = &.{ 3, 7 } };
    try std.testing.expectEqual(@as(f64, 29.7), cohortScrolls(&e, null, .{ .label = "", .weekly_scrolls = 29.7 }));
    // 3,000 Gems reaches the 7-Scroll tier; two weeks in eight: + 1.75 a week.
    try std.testing.expectEqual(@as(f64, 29.7 + 1.75), cohortScrolls(&e, cal, .{ .label = "", .weekly_scrolls = 29.7, .rebate_gems_per_week = 3000 }));
    // Below the first tier pays nothing.
    try std.testing.expectEqual(@as(f64, 29.7), cohortScrolls(&e, cal, .{ .label = "", .weekly_scrolls = 29.7, .rebate_gems_per_week = 999 }));
}

test "duel income: the weekly league reward plus seven days of daily wins" {
    const shoal = [_]schema.OfferLine{ .{ .kind = .currency, .id = 3, .amount = 2 }, .{ .kind = .currency, .id = 4, .amount = 30 } };
    const win = [_]schema.OfferLine{ .{ .kind = .currency, .id = 4, .amount = 5 }, .{ .kind = .currency, .id = 0, .amount = 300 } };
    var e: schema.Economy = undefined;
    e.free_budget.gems_per_scroll = 50;
    e.duels = .{ .enabled = true, .leagues = &.{ .{ .id = "tide", .min_rating = 0 }, .{ .id = "shoal", .min_rating = 1100, .weekly = &shoal } }, .daily_wins = .{ .count = 2, .reward = &win } };
    // DESIGN §10: 2 + 30/50 + 2 × 7 × 5/50 = 4.0; Gold is not counted.
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), duelWeekly(&e, 1), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.4), duelWeekly(&e, 0), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 29.7 + 4.0), cohortScrolls(&e, null, .{ .label = "", .weekly_scrolls = 29.7, .duel_league = "shoal" }), 1e-9);
}

test "Python random.Random(seed).random() parity" {
    // random.Random(20261123).random() for the first three draws, from CPython.
    var r = Mt.seed(20261123);
    const want = [_]f64{ 0.7548469049910241, 0.8974816498515421, 0.6549820415218462 };
    for (want) |w| try std.testing.expectEqual(w, r.random());
}

test "pity draws match CPython bit for bit" {
    try std.testing.expectEqual(@as(f64, 27.71497980245244), drawsToPityHit(0.02, 40));
    try std.testing.expectEqual(@as(f64, 12.83028155182915), drawsToPityHit(0.05, 20));
    try std.testing.expectEqual(@as(f64, 6.408269792769904), drawsToPityHit(0.15, 20));
}

test "format rounds the exact binary value, ties to even" {
    var f: Fmt = .{};
    try std.testing.expectEqualStrings("110.17", f.f(110.175, 2, false));
    try std.testing.expectEqualStrings("2", f.f(2.5, 0, false));
    try std.testing.expectEqualStrings("4", f.f(3.5, 0, false));
    try std.testing.expectEqualStrings("-1,234.6", f.f(-1234.56, 1, true));
    try std.testing.expectEqualStrings("1,050", f.f(1050.0, 0, true));
}
