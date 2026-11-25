# Upgrade tracks and catch-up

Retention step 11. Code: `src/track.zig`; catch-up in `src/pass.zig` and `src/quests.zig`. Standard keys:
`economy.tracks`, `Pass.catch_up`, `QuestSet.window_from`/`return_gap_days`. Agreed by both sessions on 2026-11-25.

## Tracks

A track `{ id, max_level, level_cap_per_rank, level_cap_offset, level_cost, rank_units, rank_pays,
reset_refund_permille }`:

- **Levels:** each new level L costs `curve.at(L)` of each `level_cost` entry (1..4 of Gold, Materials, Essence or
  Hero XP; never Gems or Scrolls). The level cap is `min(max_level, level_cap_per_rank × rank + level_cap_offset)`.
- **Ranks:** new rank r + 1 costs `rank_units[r − 1]` units. A unit is one of the item's Shards or one Essence, as
  `rank_pays` (`shards`, `essence`, `either`) allows. The player chooses the split; the UI may suggest Shards first.
- **Item ids:** one id space across heroes and every track's items. A Shards stack's id and a receipt's `ref` are
  the item id, so a pet must never share an id with a hero. Agreed by both sessions (2026-11-25): a content rule
  for now; before the first non-hero track ships, the catalog bake must refuse a track item id that collides with a
  hero id or another track's.
- **Reset:** off unless `reset_refund_permille` (1..1000) is set; then it refunds ⌊paid × permille / 1000⌋ of every level cost
  and of the Shards and Essence the ranks took, never more than was paid, and returns the item to level 1, rank 1.
  `paid` lives in the item's state, so a future transfer moves it with the levels and the refund stays net of it.

**Heroes are a track** built from the signed `hero` block: `loaded.heroTrack()` (built at load, lives with the economy) or `track.hero(&e.hero, &buf)`: Hero XP and Gold per
level, `rank_units` paid in Shards or Essence at one unit each (dsq DESIGN §12 "equal units", resss02 §6.3), no
reset. The block keeps its shape, hash and override keys. dsq's Kez ranks with Essence only because content gives Kez
no Shard source; the rule is the same. The economy model computes hero costs through the same functions, and its
output is byte-identical.

v1 has no standard `tracks`: neither game has pets, mounts or artifacts.

### Operations

All are client operations the server verifies by replaying receipts; state `{ level, rank, paid[4], shards_paid,
essence_paid }` per item is written only after the grant.

| Call | Does | Errors |
| --- | --- | --- |
| `levelUp(item, to)` | spends every level cost from the current level to `to`, `{ .track_level, item }` | `NothingToDo`, `AtCap`, `Insufficient` |
| `rankUp(item, to, shards, essence)` | spends the split for every rank up to `to`, `{ .track_rank, item }` | `NothingToDo`, `MaxRank`, `BadSplit`, `Insufficient` |
| `reset(item)` | refunds and returns to level 1, rank 1, `{ .track_reset, item }` | `ResetOff`, `NothingToDo` (nothing to refund) |

Both upgrades are keyed by their target, so a retried call is `NothingToDo`, never a second purchase. Every
operation that changes state writes a receipt: every level costs something (bake check), and a reset that would
refund nothing is refused.

Pure: `cap`, `maxRank`, `levelCost(from, to)`, `rankUnits(a, b)`, and `skillPoints(level, levels_per_point,
max_points)`. The skill tree is not a currency track: content sets the points per level (dsq and resss02: one each
fourth level, 15 at level 60), and its respec is free outside a run and refunds nothing.

### Bake checks

Unique track ids; `max_level` ≥ 2; a positive `level_cap_per_rank`; 1..4 level costs, each named once, of the allowed
kinds, with a positive denominator, non-negative, and the whole climb fitting i64; at least one cost with a base ≥ 1;
1..15 rank costs of at least one unit; a top rank whose cap reaches `max_level`; a reset refund of 1..1000 permille.
The signed `hero` block passes the same checks as the hero track, so an override cannot bake a hero the track
functions refuse.

## Catch-up

Already built: retroactive Growth Fund and pass claims, and pity that carries across banners. Both additions are
opt-in with no v1 values. A game that adopts one models its extra income first.

- **Pass catch-up** `catch_up: { behind_tiers, bonus_permille }` on a `per_season` or `per_event` pass: while the
  player's tier is more than `behind_tiers` below the even curve (tiers × elapsed ÷ length, from `Facts.period`, the
  running period's start and days; null gives no bonus), listed points earn `bonus_permille` more, up to 1000 (double). The bonus never lifts the total
  past the curve, so the full pass, which the model already counts, stays the ceiling. Bake: not on a `once` pass,
  `bonus_permille` 1..1000, `behind_tiers` below `tiers`.
- **Comeback task list:** a quest set with `window_from: return`, `return_gap_days`, `window_days` and `reset:
  once`. `quests.isReturn(set, last_session, now)` says whether a session is a return; the game stores it as
  `Facts.returned_at`. The set opens for `window_days` from the return, and each later return is a new period, so the list
  pays again after a later absence; a `returned_at` at or before the current period never reopens it, and milestones
  reached but unclaimed at one return are owed at the next. The model refuses windowed sets in its income, so its rewards stay uncounted
  until a game models them.
- resss02 §11.4's "catch-up rewards kick in if a cohort stalls" is a live-ops lever on these two, inside the free
  budget.
