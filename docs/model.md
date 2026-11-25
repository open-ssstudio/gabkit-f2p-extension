# Economy model

`f2p-model` (`tools/f2p-model/`) is a port of resss03's `tools/economy_model.py` (dsq DESIGN §6, §8, §10, §12, §14).
Since 2026-11-24 this tool is the source of truth, and value changes happen here. The golden is
`tests/fixtures/dsq.model.md`. `zig build test` fails on any difference, so a deliberate retune regenerates the golden
in the same change.

Up to step 7b the Python file was the byte-identical reference behind the golden. From step 8 (2026-11-25) the dsq
content counts the standard pass at its points pace, which the Python file does not model. The golden is now this
tool's own output, held to the same assertions; the clear days and assertions did not move at the switch.

```bash
zig build model-check      # every game's assertions; a stub game prints UNCHECKED
f2p-model --economy <resolved.json> --content <model.json> [--check] [--allow-stub]
```

## Inputs

- **Standard values** come from the resolved economy (the bake's output, with the game's overrides applied):
  - hero curves and rank units;
  - the Inn per-hour rates;
  - first-clear settlement;
  - the farm cap;
  - expedition slots and the signal;
  - the Forge table, rarity multipliers, reroll and Salvage;
  - banner odds and pity;
  - the cadence;
  - the Growth Fund's Essence milestones;
  - the rebate tiers;
  - the Forge L pack.

  Integers convert at load: e4 ÷ 10,000, bp ÷ 10,000 and permille ÷ 1,000 give the same floats the reference
  writes as literals. Forge prices stay exact integer ceilings, so 330 never becomes 331.
- **Content** (`<game>.model.json`) holds everything game-specific:
  - threat lists and target slope;
  - power-index weights, party size and gear slots;
  - heroes, roster, squads and profiles;
  - the content floor (`min_gap`);
  - the income sources: the season week, tutorial, resource-stage tiers, first-clear rarities, tower;
  - the standard pass whose free track it counts (`income.pass: { id, season_days, pace }`). `points` (dsq's
    setting) pays each tier on the day the reference player's points reach it: every listed daily set each day, every
    weekly set every seventh day, Daily Boss participation daily from the first chapter boss, resetting every
    `season_days`. `even` spreads the season total over its weeks, paid every seventh day, and needs a total that
    splits over whole weeks. A pass with an overflow chest, not exactly one free track, a free line the model does not
    count (anything but Gold, Hero XP, Materials, Essence or a cosmetic), or a quest source that is not daily or weekly
    exits 2;
  - whether to count the standard's Daily Boss participation (`income.daily_boss`), every day from the first chapter
    boss. Tiers are not counted. A game that sets it while the standard has no participation exits 2;
  - the standard quest sets the game uses (`income.quest_sets`). Their Gold, Hero XP, Materials and Essence come from
    the standard at full completion: `per_day` sets every day, `per_week` sets every seventh day. Scrolls and Gems are left to the recruit cohorts,
    and opening bonuses to the opening allocation. An unknown set, another reset, a set with a window, or an opening
    bonus paying anything but Scrolls or Gems exits 2;
  - the Growth Fund the $10 cohort owns (`income.growth_fund`: its standard `id` and the chapter boss that reaches
    each milestone, `milestone_chapters`);
  - recruit cohorts;
  - the optional rebate calendar;
  - the Forge seed and trial count;
  - `max_days` for the clear-day search (default 400).

- **Exit codes:** 0 pass, 1 a failed assertion, 2 an input error (unreadable file, shape mismatch, unknown fund, a
  chapter never affordable within `max_days`), 3 a stub. A `status` other than `"ready"` makes the file a stub: the
  tool prints `UNCHECKED` and its pending inputs, runs no assertion and exits 3, or 0 with `--allow-stub`.

## Parity rules

- Float operations follow the reference's order. Where the reference calls `sum()` on floats, the port uses
  CPython's compensated (Neumaier) sum; its plain `+=` loops stay plain. `**` uses libm's `pow`, as CPython does.
- The Forge spread uses an MT19937 port of Python's `random.Random(seed).random()`.
- Formatting rounds the exact binary value, ties to even, as Python's format spec does.
- If a value ever differs after rounding, report the cases to both design sessions instead of retuning.

## Assertions (`--check`, exit 1 on any failure)

- Salvaging every spare piece moves no clear day. This is an upper bound: base Materials plus
  `salvage.refund_permille` of all expected Forge Materials.
- Each chapter's sample index reaches its median target.
- Catch-ahead: on a cohort's clear day, the best index its income affords stays below the next chapter's target.
  The search fills empty slots with spare pieces and tries every rank vector up to +3, with sunk heroes at their peaks.
- The $10 cohort is never slower than free.
- Bound B6 ([bounds.md](bounds.md)): the first recruit cohort with neither duels nor rebate Gems has a free featured
  share of at least 40% (dsq: 47.6%).

## Rebate weeks (new in the port)

`rebate_calendar: { "cycle_weeks": N, "weeks": [...] }` is content (the event calendar). A cohort with
`rebate_gems_per_week` adds `rebateScrolls(gems) × weeks / cycle_weeks` to its weekly free Scrolls in the recruit
table. dsq's fixture has no calendar yet.

## Duels (new in the port)

When the standard's duels are enabled, the output gains `### Duels`: each league's weekly reward and its
Scroll-equivalent a week with every paid daily win, Gems at `gems_per_scroll`, Gold and cosmetics not counted. Duel
income stays outside the free budget and moves no clear day (duels pay no binding resource). A recruit cohort with
`duel_league` adds that league's income to its `weekly_scrolls`; a name that is not a league of enabled duels exits 2.
dsq's Shoal and Admiral cohorts are 29.7 plus their league, which reproduces DESIGN §12's 33.7 and 37.7.

## Games

| Game | Content | Status |
|---|---|---|
| dsq | `tests/fixtures/dsq.model.json`, overrides `tests/fixtures/dsq.overrides.json` (none) | checked, all assertions pass |
| resss02 | `tests/fixtures/resss02.model.json` | stub: idle-001-ca supplies the roster, party of 4, 24 slots, floor→S table, pacing targets, income-source set and power index |

The content shape is dsq's. Party size, gear slots, the power-index weights and the chapter count are already
parameters. resss02's checkpoints are its five stratum bosses (floors 20/40/60/80/100, 5 chapters of 20 floors).
Its income set keeps the Daily Boss, expeditions and Comfort and has no resource stages, tower, Weekly Waves or
Heat, so those sources become optional when its inputs arrive. Until then, no standard change may claim both games pass.
