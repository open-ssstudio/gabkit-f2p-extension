# Idle income and settlement

`f2p.idle` (`src/idle.zig`) and `f2p.settle` (`src/settle.zig`). Values are in `economy.inn`, `farm`, `quick_nap`,
`ads`, `settlement` and `expeditions` ([config.md](config.md)). Content supplies the progress→S table, boss
predicates, round groups, gate minutes, farm stages and their guaranteed rarity, and the Rune types. Agreed by both
design sessions on 2026-11-24.

## Shared rules

- **State is the caller's.** `Inn`, `Carry`, `Nap`, `Ads`, `Expeditions`, `Farm` and `Clock` are plain structs; their save
  module is proposed and blocked (the hub spec `product/save-proposal.md`). Every paying call grants first and writes
  its state only on success.
- **Clock:** `Clock.observe(wall_s)` keeps time monotonic and reports a backwards jump and the forward span for the
  host to log; timers clamp their own spans. Days start at 00:00 UTC, weeks on Monday 00:00 UTC.
- **One carry:** amounts are worked in 1e-4 units. `Carry` holds the fractions of Gold, Hero XP, Materials and
  Essence shared by the Inn, Quick Nap, expeditions and settlement; each payout is floor(total + carry).

## Inn

- Per hour at S: `inn.*_e4` (Gold 60 + 4S, XP 7 + 0.3S, Materials 1.5 + 0.04S, Essence 0.36 + 0.0045S). Cap 12 h,
  16 h with Comfort Club, counted over all unclaimed time.
- **Checkpoints:** call `Inn.checkpoint` before S, the bonus or Comfort Club changes, passing the club flag in
  force until then; the time so far is banked at the old rate and cap, so a new club pays nothing retroactively and
  a lapsed one keeps what it earned.
- **Bonus hook:** `Rate.bonus_pct` (resss02 Comfort, ⌊Comfort/50⌋ %) applies to Inn claims and Quick Nap, on all four
  resources, clamped to `inn.comfort_bonus_cap` (v1: 10 %, reached at 500 Comfort; 0 if a version leaves the key open). Not to expeditions, settlement,
  the farm basket or drop rolls.
- `claimInn`; `claimInnDouble` pays twice and spends one ad of the day, atomically.
- **Quick Nap:** `quick_nap.hours` of Inn income at the Inn's current rate, without touching the Inn timer. The day's free
  claims run anywhere; then `gem_prices` in order (the last repeats), which needs server authority.
- **Ads:** `Ads.left` / `Ads.take`, `ads.daily_cap` a day across every placement, Comfort Club's instant rewards
  included.

## Expeditions

- `startTrip(slot, hours, signal, comfort_club, S, rune_types, now, rng)`: lengths from `trip_hours`; slots `slots`
  (`comfort_club_slots`); each slot starts at most `daily_slot_hours` a day (a recall still counts).
- S is snapshot at start, and a `rune_trip_hours` trip (the Signal route included, being 8 h) rolls its Rune then (Offline stream, `rune_bp`, type uniform
  over content's list, level `rune_level`), so `preview` equals the claim.
- Each trip hour pays Materials and Essence of `1/inn_hour_den` Inn hours. The weekly Signal route (`signal`) pays
  `scrolls` instead of its Essence and keeps its Materials.
- `claimTrip` after the end; `recallTrip` is free and forfeits the trip.

## Settlement

- `settle(run)` pays one unit of play (a dsq stage, a resss02 floor) in one receipt, `Source{stage_settlement,
  attempt}`; an attempt at or below `Farm.last_attempt` is `AlreadySettled`.
- **First clear:** `settlement.first_clear` at S, ×`boss_k` on a boss unit, plus boss-only Essence; outside the cap,
  only on a clear. The caller derives "first" from career progress.
- **Pool:** the basket is `farm.repeat_clear_minutes` of Inn Gold, XP and Materials at S (no Essence), plus gate
  Gold, XP and Materials, which content gives in Inn minutes of each.
- **Back-loading:** content round groups (dsq 5/6/1 or 4/5/1, resss02 3/4/1) hold `farm.backload_permille`
  (20/40/40). A run earns each completed round's share of its group; complete groups are exact.
- **Keep:** `settlement.keep_permille` by end (clear and retreat 1000, wipe 700) multiplies the basket and gates.
  Other stackables are floored by it. Pieces keep ⌈n × keep⌉, best rarity first, then collection order (no RNG).
  A clear must finish the last round.
- **Farm cap:** `farm.daily_cap_inn_hours` a day, per resource, in Inn milli-minutes. Basket and gate currency are
  clipped to what is left, and the cap is charged only for what is paid. Essence, other loot and items never touch it.
- **Farm stage:** `farmDrop` says whether a chapter's farm stage pays a piece on a repeat clear: the day's first is
  guaranteed (no draw), later ones roll `farm.stage_drop_bp` while the cap has room. The caller rolls the piece and
  passes `run.farm_stage`, on clears only. resss02 leaves it unused.
- **Room for drops:** settlement refuses as a whole (`CapacityExceeded`, retryable) only when the inventory and
  the overflow box are both full. A game checks `Account.gearRoom().fits(max_drops)` before starting a run, an
  auto-farm loop or a gear-rolling claim, so a normal player never reaches that refusal.
- **Loot lines** are stack or wallet kinds only (unlocks and gear are refused; gear goes in `items`).
