# Retention layer: agreed design

**Status: agreed by both design sessions (resss03-6d, idle-001-ca) on 2026-11-25.** Steps 6–12 continue the brief's
API order. The state these systems keep is persisted, so it joins [save-proposal.md](save-proposal.md) and ships only
after the owner signs off; until then it is in memory, like `Account`. Each system gets its own doc when it lands.

Evidence: `reports/F2P studio meta progression patterns.md` (111%, Habby, SayGames, 2019–2026). The package owns the
systems that move value (grant path, banner, Forge, Inn, store). Every studio's 2023–2026 titles also share the
systems that decide **when players come back and what is waiting**. Brief §5 already planned quests and achievements
(§5.7), passes (§5.6) and duel leagues (§5.10); this design fills them in and adds the rest.

## Rules both games have decided

The standard never contradicts these (dsq DESIGN §13 and §10, resss02 §11.3):

- **No energy or stamina.** Nothing gates runs on a meter. Resource modes have no refills or energy costs.
- **No monthly or lifetime cards, no daily Gem drip, no subscription, no VIP, no cumulative top-up ladder.**
- **No paid or ad refill on any scored mode**, the Daily Boss included (the store's "no token buys a scored
  attempt").
- **The free budget holds.** Pass, quest, comeback and catch-up income counts inside the existing ≈30
  Scroll-equivalent a week; the target is not raised. A new free source fits inside it or is paid for by cutting
  another. The model counts it, and the dsq check still passes. dsq's free season track pays no Scrolls or Gems.
- **Nothing earned is lost silently:** leftovers convert or go to mail.

Energy meters, stipends, login calendars and wheels stay package primitives that a future game may opt into. Neither
game adopts them at v1, and v1 sets no default for them.

## Principles

- **The package owns time and claim rules; the game owns the meta's identity.** Which power verticals exist, the
  core loop, themes and calendars are content. Reward values are standard keys, overridable per game.
- **Pure functions over small state, with `now` from `GameClock`.** Every reward goes through the grant path in one
  receipt with its own `SourceTag`, so the server verifier replays it.
- **Every system is optional.** A game that never calls it pays nothing.
- **Periods are shared.** One period set (`per_day`, `per_week`, `per_month`, `per_season`, `per_event`, `once`) is
  used by store limits, quest resets, allowances and passes.

## Systems

### Step 6: season calendar, `per_season`, daily allowances

Built: [calendar.md](calendar.md), as `Calendar.at`, `Allowance{ free, ad, period, scored }` and state `{ period,
free_used, ad_used, last_attempt }` (an entry is spent once per attempt). Quick Nap keeps its own counter. The agreed
text follows.


- **Season calendar is content**, not a standard key: season rows `{ id, start (UTC) }`, ascending, each running
  until the next one starts. Both games run 56-day (8-week) seasons; 7-day sub-rotations are fine. `seasonAt(now)`
  returns the current row.
- **`Limit.per_season`** is appended to the limit tags and keyed by the season id, like `per_event` by the event id.
- **Allowance meter (daily-refill only):** a count per period, `{ per_period, period }`, with state `{ period_id,
  used }`. It refills at the period boundary; there is no timed regen, no overcap, and no Gem refill ladder.
  - An optional `ad_extra` adds entries bought with a rewarded ad, counted against `ads.daily_cap`. A scored
    allowance may not have one (bake check).
  - dsq users: two free entries per resource mode a day, one ad extra shared across the two resource modes, three
    scored Daily Boss attempts a day, Quick Nap's free claim. resss02: Quick Nap's free claim, Daily Boss attempts,
    the free gift.

### Step 7: quests, achievements, activity track, task lists (brief §5.7)

Built: [quests.md](quests.md). Rewards are standard values (idle-001-ca's request), so the model reads them. A set
holds tasks worth points and milestones at point thresholds, so dsq's "any three of four" is one milestone at 3
points. dsq's opening orders and opening contract are a lifetime `opening` bonus on the set's milestone, not a
separate task list (DESIGN §12: account-relative). Task progress is per task, not per counter. The agreed text
follows.

- **Counters:** a string-keyed registry (`banner_pulls`, `stage_clears`, `gems_spent`, `ads_watched`, game keys),
  baked to ids. A counter is lifetime or scoped to a period. The package's own systems emit their counters.
- **Quest rows:** `{ id, counter, target, reset: period, window?, unlock?, rewards, points }`. dsq's daily orders and
  weekly contract map onto them.
- **Activity track:** points per period unlock threshold chests.
- **Task list:** a quest set with a window in days since install (dsq's opening orders and opening contract), or
  since return (comeback). **A calendar reset never removes the opening completions or allows the opening contract
  twice.**
- **State:** counters by `(counter, period id)`, claimed bits per quest set and period.

### Step 7b: Daily Boss score tiers (brief §5.8)

Built: [daily-boss.md](daily-boss.md). Participation, tiers and the weekly title are standard values; thresholds
are cut from each day's verified scores at the close.


- Scored attempts from a step-6 allowance, a loaner loadout, and published score tiers set from the score
  percentile. Tiers need no rank bands.
- resss02's rule holds: scored attempts are equal for everyone.

### Step 8: pass engine; login calendar and wheel

Built: [pass.md](pass.md). Points come from sources the pass lists, read off settled receipts; a new season
refuses calls until the ended one is settled. v1's pass tables are dsq's unsigned proposal.


- **Pass:** `points_per_tier`, `tiers` (dsq: 40), tracks `{ free, premium, deluxe }` with a reward per tier, `reset:
  per_season | per_event | once`, an optional repeatable chest after the last tier. Reward values are standard, per
  tier or per week of season, never per season.
- **Premium is one entitlement per season id**, so the store's `Owned` rule and the "upgrade at the price difference"
  rule apply unchanged. Buying premium late pays every reached tier (like `claimFund`). Tier skips are the existing
  `token` kind; points come from quests and events, not from Gems.
- **Login calendar and wheel (opt-in, unused at v1):** a calendar of N days, one claim per UTC day, `cumulative` or
  `consecutive`; a wheel is a chance token opened through `grant.open` and shows its odds table.

### Step 9: event container; rank reward bands

Built: [event.md](event.md). Opt-in with no v1 values: neither game runs events at v1. The standard holds the band
rules, the shop cap and the Event Pass family.


- **Event:** `{ id, window, currency token, shop rows, milestone track (a pass), rank reward bands, leftover rule }`.
  Shop rows are exchanges priced in the event token with `per_event` limits; paid rows are store offers under the
  existing guardrails.
- **Leftover rule:** at the end, unspent event tokens convert to Gold or Materials at a rate, and the event's pass is
  settled (`pass.settle`, paid to mail). Nothing expires silently.
- **Rank reward bands:** `[{ to_rank | top_permille, reward }]`, shared by event leaderboards and duel seasons; Gold,
  Materials and cosmetics only, and a duel band follows `pvp.rewards` (resss02's PvP is cosmetic only). Weekly duel
  league rewards are a separate table (step 10).
- **The event's mechanic is content.**

### Step 10: ladders and guild goals (reward rules)

Built: [ladder.md](ladder.md). v1 holds dsq's signed Beacon Duels values (DESIGN §10); resss02 turns duels off until
its Q12 is decided. Brackets and guild goals are opt-in with no v1 values. The agreed text follows.


- **Weekly brackets are opt-in beside rating leagues**, not a replacement: bracket size, promote top N, demote bottom
  N. dsq keeps its rating leagues (brief §5.10): the same thresholds in every band and a soft reset to 1000 + half
  the distance.
- **Guild goals:** guild score thresholds open member chests for members above a minimum contribution. A guild shop
  priced in a guild token follows the store's guardrails. In dsq the guild is PvE only, with cosmetic rewards and
  nothing that buys rank or scored attempts.
- **The server owns membership, matchmaking and chat.** The package owns the reward rules and the pure payout.

### Step 11: upgrade tracks and catch-up rules

Built: [track.md](track.md). Heroes are a track over the signed `hero` block (adapter, no shape change); ranks take
any Shard and Essence split at one unit each; no v1 tracks, no v1 catch-up values; the package owns the level-up
spend; one item id space across heroes and track items, with a catalog collision check required before the first
non-hero track ships. Accepted by both sessions. The dsq model output is byte-identical. With no v1 comeback or catch-up values there is no such income to
count: the model refuses windowed quest sets and does not read `catch_up` yet, so a game that adopts either needs
that model support first (the free-budget rule above). The agreed text follows.


- **Upgrade track:** a level paid with a soft currency on a curve (Quadratic, like hero gold), stars paid with
  duplicate Shards, a level cap per star. Pets, mounts, artifacts and relics are content. Heroes become one track;
  **the dsq model output stays byte-identical.** resss02 has no pets, mounts or artifacts.
- **Vertical reset:** opt-in per track, off by default. Where enabled, it refunds at most what was paid, net of
  `transferred`, so the Transfer→Salvage gain stays closed. Both games enable it only for the hero skill tree, which
  already has a free respec outside a run.
- **Catch-up:** retroactive claims (funds, passes), pity carry across banners (already), a comeback task list, and a
  pass point bonus for a player behind the season curve. All of it counts in the model's free budget.

### Step 12: privileges (timed-entitlement primitive only)

Built: [privilege.md](privilege.md). The primitive only: no standard keys, no v1 values, no offer; its state joins the
blocked save proposal. The agreed text follows.

- A separate privilege table `{ entitlement, expires_at }`. Flag rows, the `Owned` rule and the per-season pass
  entitlement are unchanged.
- No stipend in v1. If one ever exists, a missed day is mailed, up to the card's end date.
- Comfort Club may become a permanent privilege with declared perk hooks and no stipend; its hooks already exist
  (`comfort_club_cap_hours`, `comfort_club_slots`).

## Contract decisions

1. **Ascension:** a reserved `ascension: u8` on the gear body, 0 stages in v1, separate from Tier I–V (a tier is
   depth; ascension is a growth stage). Values only after both owners sign; adding stages is a model-checked
   standard change, never a silent value tweak. It is a persisted field, so it waits on the save sign-off.
2. **Privileges in their own table:** agreed (step 12).
3. **`per_season` appended** to the limit tags: agreed (step 6).

## Still with the owner

- The ascension field, with the save sign-off.
- v1's freeze timing.
- Guild boss personal milestones: cosmetics only per dsq §10 Social, unless both owners amend it (normalized loadout or
  participation counter, inside the budget, no Gems).
