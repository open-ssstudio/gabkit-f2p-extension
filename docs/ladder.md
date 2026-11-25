# Duels, brackets and guild goals

Retention step 10 (brief §5.10): reward rules and pure payouts. The server owns matching, duel cards, replay,
bracket grouping, guild membership, contribution and chat. Code: `src/duel.zig`, `src/ladder.zig`. Standard keys:
`economy.duels`, `economy.ladders`, `economy.guild`.

## Duel ladder (`duels`)

v1 holds dsq's Beacon Duels (DESIGN §10, signed):

| Key | v1 |
| --- | --- |
| `enabled` | `true` (resss02 overrides it to `false`: PvP is phase 2 or cut, its design Q12) |
| `start_rating`, `carry_permille` | 1000, 500: a season starts at 1000 + half the distance from 1000 |
| `k_attack`, `k_defense` | 32, 16 |
| `entries` | 5 a day plus 1 revenge: a scored allowance, never bought, refilled or granted |
| `daily_wins` | the first 2 attack wins of a UTC day each pay 5 Gems + 300 Gold |
| `season_band` | `duel_season` in `events.bands`: the top 100 of each matchmaking band, a nameplate |

| League | `min_rating` | Weekly reward | Season end |
| --- | ---: | --- | --- |
| tide | 0 | 1 Scroll + 20 Gems | frame (cosmetic hole) |
| shoal | 1,100 | 2 Scrolls + 30 Gems | frame |
| beacon | 1,250 | 3 Scrolls + 40 Gems | frame |
| lighthouse | 1,400 | 4 Scrolls + 60 Gems | frame |
| admiral | 1,550 | 5 Scrolls + 80 Gems | frame |

The leagues are the same in every matchmaking band, so spending into a higher band brings stronger opponents but no
larger reward.

### Rating

- `expected(a, b)`: Elo, in parts per 10,000, from a table at 25-point steps with linear interpolation, the gap capped
  at 800. Integer, so the client and the verifier agree.
- `update(rating, opponent, won, k)`: `rating + K × (won − expected)`, rounded half up, never below 0. The challenger
  moves by `k_attack`, the defender by `k_defense`. The once-a-day pair rule stays on the server.
- `seasonStart(last)`, `leagueOf(rating)`.

### Payouts

All need server authority (only verified results reach them). State is written only after the grant.

- **`win(result, now)`:** one attack win, by the server's increasing result id, at the result's own server timestamp
  (not a retry's). The first `daily_wins.count` of the UTC day pay, `{ .duel_win, result }`; later wins return false.
  A result id at or below the last one is `AlreadyPaid`, so the server applies a player's results in id order and
  retries a failed one before the next. Defenses never pay: they run unattended, and paying them would let two accounts farm each other.
- **`rollover(season, week, rating)`:** at Monday 00:00 UTC, the league held pays its `weekly`, `{ .duel_week,
  week }`, once per week. A rollover is a season checkpoint while its season is unframed and no other season's
  checkpoints await `seasonEnd`; weekly pay never waits on a frame.
- **`seasonEnd(season, rating, fills)`:** pays the frame of the highest league held at any checkpoint or at the end,
  `{ .duel_season, season }`, once per season. A player whom defenses drop a league in the last days keeps the frame
  they held, and a spike between rollovers never counts. Seasons end in order (`Unsettled` otherwise). Run the
  season's last rollover first; one run after still pays its weekly reward but no longer counts. A season with no
  checkpoint, ended after the next one began, pays on its final rating.
- **Season band:** `event.payBand` on `season_band`, board = the season id, `State.banded`.

### Bake checks

- Leagues: 1..8, unique ids, the first at 0, `min_rating` ascending; weekly and daily-win lines are Gold, Scrolls, Gems
  or cosmetics with fixed ids (never Essence, Hero XP, Materials or gear); a frame is cosmetics of amount 1. A duel
  rank band pays Gold and cosmetics only.
- A start rating, `carry_permille` ≤ 1000, positive K, daily entries, and `daily_wins.count` within the entries.
- `season_band` names a `duel` band.
- Under `pvp.rewards: cosmetic_only`, every weekly and daily-win line is a cosmetic. resss02 turns duels off instead;
  if duels ship in phase 2, it overrides `duels.leagues[*].weekly` and `duels.daily_wins.reward` to `[]`, and keeps the
  standard ratings, thresholds, entries, frames and nameplate.
- With content (the catalog step): no quest, pass, Growth Fund or Daily Boss line names a scored or duel-only token
  (`store.validateRewardTokens`), nor does a login calendar day (`login.Config.validate`), so optional rewards never
  grant a duel entry. A selector token opening to a token opens only to a plain one (no scored, duel, chance or
  nested selector).
- Model: duel income is its own table (`### Duels`), outside the ≈30 Scroll-equivalent budget. A recruit cohort with
  `duel_league` adds that league's income; see [model.md](model.md).

## Weekly brackets (`ladders.brackets`)

Opt-in beside rating leagues, never instead of them; no v1 values. A bracket `{ id, size, promote, demote }` groups
`size` players; `placement(rank, n)` returns promote, stay or demote. Promotion wins when a small bracket would
overlap. Bake: unique ids, `size` ≥ 2, `promote + demote` ≤ `size`.

## Guild goals (`guild.goals`)

Opt-in, no v1 values (both games plan a phase-2 PvE guild boss). A goal `{ id, reset, min_contribution, thresholds }`
opens a chest at each threshold the guild's score reaches in a period, for every member whose contribution is at
least the minimum.

- `payChests(goal, index, period, score, contribution, fills)`: server authority; pays every reached, unpaid
  threshold in one receipt `{ .guild_chest, index }`. A new period starts over; an older one is `Stale`. The server
  pays the period's chests at its close, so nothing reached is lost.
- Bake: unique ids; reset `per_week`, `per_season` or `per_event`; 1..16 thresholds ascending from a positive score;
  rewards of 1..8 lines, all of a goal's lines within one receipt, **cosmetics only**, so a guild never pays power, rank or scored attempts.
- A guild shop priced in a guild token is an event-style shop under the store's guardrails ([event.md](event.md)).

### The shared guild boss (phase 2)

Its attempts are a scored allowance with no paid or ad refill; its guild rank rewards are a `play` band; its goal
chests are the chests above. **Personal milestones are cosmetics only** (dsq DESIGN §10 Social, signed: "PvE only,
with cosmetic rewards"). Damage scales with owned power, which can be bought, so any resource paid on absolute damage
would let spending raise rewards in a scored mode. Resource milestones need both owners to amend that text, and then
one of: (a) damage measured on a normalized loaner loadout (the Daily Boss pattern), or (b) a participation counter
with the same ceiling for everyone; either pays inside the free budget, never Gems. A quest set carries the
milestones; content tags none as guild, so this is a design rule, not a bake check.
