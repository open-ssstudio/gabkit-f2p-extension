# Events and rank bands

`f2p.event` (`src/event.zig`). Retention step 9 ([meta-layer-proposal.md](meta-layer-proposal.md)), brief §5.10.

**Opt-in, no v1 values.** Neither game runs events at v1: dsq's signed design has no limited-event mode, and resss02
lists events as "Later". The package ships the shape and the rules; a game that designs an event mode brings its
values, cadence and budget share to both owners first (agreed by resss03-6d and idle-001-ca, 2026-11-25).

## Who owns what

- **The standard:**
  - `economy.events.bands`: rank reward bands, shared by event leaderboards and duel seasons (step 10);
  - the rules below;
  - the Event Pass family `event_pass` ($4.99, an entitlement hole, `per_event`; signed price, dsq DESIGN §13).
    Unused until an event adopts it.
- **Content, per event** (`event.Event`): id (the `per_event` scope key, never 0), window, token, an optional
  standard pass with `reset: per_event` as its milestone track, optional standard bands for its leaderboard, shop rows
  and the leftover rule.
- **The game:** the event mechanic, the token sources, and the content counter that feeds the event pass.

## Rules

- **Points:** an event pass's points come from the event's own content counter, not the standard sources, so bands
  and passes stay independent of quests and Daily Boss. A game that also gives quest or Daily Boss points puts them
  in the model.
- **Shop:** each row is an exchange priced in the event token, with a per-event count limit, open inside the window.
  `buy` returns `OutsideWindow`, `OverLimit`, `Closed`, `Insufficient` when the player lacks tokens, or `Owned` when a
  row grants a hero or cosmetic the player already owns, before any token is spent. A row never names one item twice.
  Source `{ .event_shop, event id }`.
- **What a shop may sell:** beyond the store guardrails, a shop never sells:
  - Gems or Scrolls, which would move the free budget with no model input covering them;
  - entitlements, or its own token;
  - Shards or heroes outside the recruit pool;
  - gear directly (gear tokens only, whose `choices` must all drop in play);
  - anything toward a scored attempt, a duel entry or rating, or a chance token without an odds table.

  The only paid path to tokens is a store offer under the store limits; no shop row sells tokens for Gems. Comfort
  decor bought with tokens counts as earned Comfort, inside the cap, and the model must count it if it moves a player
  toward the cap.
- **Leftovers:** every event declares one. `close` (after the window) converts every unspent token to Gold or
  Materials at `tokens_per_unit`, rounding up. Called again, it converts tokens credited since (a run that settled
  after the end) and returns `Closed` only when none are left. By default the rate is the
  cheapest shop row's Gold value. Source `{ .event_leftover, event id }`. The caller also settles the event's pass
  (`pass.settle`) and pays its board, so nothing is lost silently.
- **State** `{ event, bought[32], closed, banded }` is written only after the grant succeeds. A state that still holds
  an unclosed earlier event refuses with `Unsettled`. `banded` is the last event board that paid the player, kept
  across events.

## Rank bands

`{ id, scored_by: play | duel, rows: [{ to_rank | top_permille, reward }] }`, up to 16 rows. Rank rows come first,
ascending from 1, then permille rows, ascending within 1..1000.

- **`bandOf(bands, rank, n)`** returns the first row the rank reaches. A permille row covers ranks up to
  ⌈n × permille / 1000⌉, at least 1, the same cut as the Daily Boss tiers. It returns null past the last row.
- **`payBand(bands, row, fills, board, &paid, ...)`** runs on the server. It pays one row in one receipt
  (`{ .rank_band, board }`, where board is the nonzero event id or duel season id) and fills cosmetic holes in order.
  `paid` is the last board that paid the player (`State.banded` for events): `AlreadyPaid` when it equals `board`,
  written only after the grant. Boards of one kind close in order, before or after the event's `close`.
- **Rewards:** a band pays only Gold, Materials and cosmetics; a `duel` band only Gold and cosmetics (duels never pay
  Materials). Rank on a play board tracks owned power,
  and money speeds up power, so a power reward would let money buy rank (resss02 §11.3). A `duel` band also follows
  `pvp.rewards`: under `cosmetic_only` (resss02) it pays only cosmetics.
- **Duel leagues:** weekly duel rewards are league thresholds by rating, a separate table in step 10. They are not
  bands.

## Bake checks

**Standard:**
- a repeated band id;
- 0 or over 16 rows;
- a row with both or neither of `to_rank` and `top_permille`;
- a rank row after a permille row;
- `to_rank` not ascending from 1;
- `top_permille` outside 1..1000 or not ascending;
- a reward with 0 or over 8 lines, or a line other than Gold, Materials or a cosmetic (a duel band: Gold or a
  cosmetic);
- a duel band with a non-cosmetic line under `pvp.rewards: cosmetic_only`.

**Content** (`Event.validate`):
- event id 0;
- a window that does not end after it starts;
- an unknown pass, or one that does not reset `per_event`;
- unknown bands;
- a leftover currency other than Gold or Materials, or a zero rate;
- over 32 shop rows;
- a row with zero cost or limit, 0 or over 8 lines, or one item named twice;
- any line the shop rule above refuses.
