# Daily Boss rewards

`f2p.daily_boss` (`src/daily_boss.zig`). Brief §5.8, step 7b of the retention layer
([meta-layer-proposal.md](meta-layer-proposal.md)).

## Who owns what

- **The standard** (`economy.daily_boss`): the participation reward, the score tiers and the weekly title rule.
  Participation counts in the free budget, so the economy model reads it. The tiers are left out of the budget (dsq
  DESIGN §12), so they may pay only Gold, Materials and cosmetics, which do not bind pacing (dsq decision 11). Decor is
  refused: it carries Comfort, which is offline income in resss02.
- **Content:** the boss, its seed rotation, the scored attempt allowance (`calendar.Allowance`, `scored = true`: three
  a day in dsq, no paid or ad refill), the unscored practice entry (an ad allowance), and the weekly title's cosmetic.
- **The server:** issues the seeds, verifies each attempt with the normalized loaner loadout, and runs every call
  here. Participation pays Gems, and the tiers read every player's verified score.

## v1 values (dsq DESIGN §12)

| | Reaches it | Pays |
| --- | --- | --- |
| Participation | the day's first completed scored attempt | 200 Gold, 50 Hero XP, 10 Materials, 2 Essence, 10 Gems |
| `silver` | the day's best 500‰ of scores (about the median) | 300 Gold, 15 Materials |
| `gold` | the day's best 250‰ (about the top quartile) | 600 Gold, 30 Materials |
| Weekly title | `gold` on 5 days of one week (Monday 00:00 UTC) | the game's title cosmetic |

The highest tier reached pays; tiers do not stack (a Gold day pays 600 Gold and 30 Materials on top of
participation).

## Tiers from the percentile

- **Thresholds come from the day's own verified scores**, cut at the day's close (00:00 UTC). Everyone plays the same
  seed with the same loaner loadout, so a percentile of that day is fair, and a hard or easy seed moves every
  threshold with it.
- **An attempt counts for its seed's day.** A run started before 00:00 UTC and verified after counts for the old
  day. The close waits until every seed issued for the day has a verdict or has expired (the seed's `expires`, set by
  the server when it issues it).
- **Only players with a completed scored attempt are in the distribution,** each once, at their best verified score.
  A player who never finishes an attempt has no participation and is not counted.
- **`cutRank(n, permille)`** = ceil(n × permille / 1000), at least 1 when anyone played. **`thresholds(cfg,
  sorted_desc, out)`** reads the score at each tier's rank from the day's best scores, sorted descending (one per
  player with a completed scored attempt). A server with a histogram cuts at the same rank.
- **Ties at a cut all reach the tier** (`best >= threshold`). A lone player reaches the top tier.
- **`tierOf(cfg, thresholds, best)`** is the highest tier reached, or null. The UI may show a live estimate from the
  scores so far, labelled provisional; only the close pays.

## Calls

- **`participate(cfg, state, day, acct, ctx, out)`**: pays participation for `day` (the UTC day the attempt's seed
  belongs to, `dayOf`), once. `AlreadyPaid` for a later attempt that day. A verdict that lands after a newer day has
  paid still pays, up to `participation_window` (8) days behind the newest; older is `Stale`. Source
  `{ .daily_boss, day }`.
- **`close(cfg, state, day, best, thresholds, title, acct, ctx, out)`**: run once per player who played `day`, after
  the close. It pays the highest tier reached, counts the day toward the week, and adds `title` on the day that
  completes the week's count. Source `{ .daily_boss_tier, day }`. Days close in order: `AlreadyPaid` for the day last
  closed, so a retried job never pays twice, and `Stale` for an earlier day. A job runner must surface `Stale`, never
  read it as success: it means a day was skipped. With nothing due it writes no receipt.
- **State is written only after the grant succeeds.** A title the player already owns grants nothing (a flag
  no-op), so a repeat week is harmless.

## State

`{ participated, closed, week, week_days, titled }`, one per player, on the server. It is proposed with the other
modules in [save-proposal.md](save-proposal.md).
