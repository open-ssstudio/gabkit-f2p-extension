# Periods, seasons and allowances

`f2p.calendar` (`src/calendar.zig`). Step 6 of the retention layer ([meta-layer-proposal.md](meta-layer-proposal.md)),
agreed by both design sessions on 2026-11-25. Nothing here is a standard key: the calendar and the allowances are
content.

## Periods

`period(limit, now, scope)` is the one period key for store limits, allowances, and later quests and passes. It
returns null for `none`.

| Limit | Period |
| --- | --- |
| `once` | a single period (0) |
| `per_day` | the UTC day |
| `per_week` | from Monday 00:00 UTC |
| `per_month` | the UTC calendar month |
| `per_event` | `scope.event`, the content event id |
| `per_season` | `scope.season`, the content season id from `Calendar.at` |

`store.period` and `store.month` are the same functions.

## Season calendar

- **Content rows `{ id, start }`:** ascending starts and unique ids (`validate`, `InvalidCalendar`). A season runs
  until the next row starts, so the last one runs on until content schedules the next. Both games run 56-day
  (8-week) seasons.
- **`at(now)`:** the running season, null before the first. **`untilNext(now)`:** seconds to the next start, null
  when none is scheduled.

## Allowances

A fixed number of entries per period, refilled at the period boundary: dsq's two free entries per resource mode a
day, three scored Daily Boss attempts a day, resss02's Daily Boss attempts and its one unscored practice attempt (an
ad entry). There is no timed regen and no Gem refill; neither game has energy. Quick Nap keeps its own counter
(`idle.Nap`, with its Gem ladder).

- **Config (content):** `{ free, ad = 0, period = per_day, scored = false }`.
- **`validate`** is the content bake's check: `InvalidAllowance` for no entries or period `none`, and
  `ScoredRefill` for ad entries on a scored allowance. No paid or ad refill applies to any scored mode.
- **`AllowanceState.take(cfg, now, scope, attempt)`** spends a free entry when the attempt starts, win or lose
  (`AllowanceUsed` when none is left). **An entry is spent once per attempt:** the state keeps the last attempt id,
  so starting the same attempt again (a resend after a disconnect, a reconnect after 00:00 UTC) spends nothing. An
  attempt started before 00:00 UTC keeps its day through settlement; settlement never touches the allowance.
- **`takeAd(..., attempt)`** spends an ad entry and one of the day's `ads.daily_cap`, both or neither: `FreeLeft`
  while a free entry remains, `AllowanceUsed`, or `AdCapReached`, and a no-op for the same attempt. An ad entry
  shared by several modes (dsq's one extra entry across the two resource modes) is its own allowance with `free = 0,
  ad = 1`. `FreeLeft` cannot see the other allowances, so **the caller checks any other condition**: in dsq, both
  free entries of that mode used and the selected tier cleared (DESIGN §10).
- **Scored allowances are server-checked.** Scored modes (Daily Boss, Ranked Heat) run on server-issued attempt
  seeds, so the server spends the entry when it issues the seed. The client's copy only displays, and a local save
  edit adds no attempts.
- **State** `{ period, free_used, ad_used, last_attempt }` reads as unused in a new period (keeping
  `last_attempt`). It is caller-owned and persisted later (save sign-off pending).
