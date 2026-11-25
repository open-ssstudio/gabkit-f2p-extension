# Passes, login calendar and wheel

`f2p.pass` (`src/pass.zig`) and `f2p.login` (`src/login.zig`). Brief §5.6, step 8 of the retention layer
([meta-layer-proposal.md](meta-layer-proposal.md)).

## Who owns what

- **The standard** (`economy.passes.list`): each pass's tiers, points per tier, point sources, tracks and per-tier
  rewards. The free track counts in the free budget, so the economy model reads it. The store families that sell the
  paid tracks are standard offers ([store.md](store.md)).
- **Content:** the season calendar, the ids that fill each season's holes (outfits, frames, free cosmetics), and the
  catalog rows naming each season's entitlements and skip token.
- **The game:** feeds points from settled receipts (`pointsFor`), checks which paid tracks the player owns for the
  period, and mails what `settle` pays.

## The v1 season pass (unsigned)

v1 holds dsq's proposal (resss03-6d, 2026-11-25), listed under `unsigned` until the dsq owner and resss02 sign.
DESIGN §10 fixes only the season totals and prices; resss02 inherits the pass when it adopts one.

- **40 tiers, 100 points each**, reset `per_season` (56 days in both games).
- **Points:** each daily orders milestone paid 50, each weekly contract milestone paid 200, Daily Boss participation
  20. A fully active player earns 690 a week and reaches tier 40 around day 41.
- **The free track is back-loaded** in four bands of ten tiers, so a player at the points pace earns no faster than
  the even weekly spread the economy model was tuned on (dsq clear days and assertions unchanged). Cosmetic holes at
  tiers 10, 25 and 40.

| Free tiers | Gold | Hero XP | Materials | Essence |
| --- | --- | --- | --- | --- |
| 1–10 | 200 | 25 | 5 | 1 |
| 11–20 | 300 | 35 | 7 | 1 |
| 21–30 | 500 | 65 | 13 | 3 |
| 31–40 | 600 | 75 | 15 | 3 |
| Season | 16,000 | 2,000 | 400 | 80 |

| Paid track | Every tier | Also | Season total |
| --- | --- | --- | --- |
| `premium` (paid) | 25 Gems, 6 Essence | 3 Scrolls every 4th tier; outfit holes at 20 and 40 | 1,000 Gems, 30 Scrolls, 240 Essence |
| `deluxe` (paid) | 20 Gems | the animated frame hole at tier 1 | 800 Gems |

- **Store** (signed, DESIGN §10): `season_pass` $7.99; `season_pass_deluxe` $17.99 whole (both entitlements and 10
  skip tokens); `season_pass_deluxe_upgrade` $10.00 for a premium owner (the deluxe entitlement and 10 skip tokens).
  All `per_season`. A premium owner buying the whole Deluxe is refused by `Owned`, so nobody pays for premium twice.
  The upgrade (`upgrade_of: "season_pass"`) is locked to owners of that season's premium entitlement: its catalog row
  names it in `requires`, the catalog bake refuses a row without it, and `purchase` refuses a non-owner
  ([store.md](store.md)).
  Ten skips are a quarter of the tiers; both games use 10.
- **No overflow chest** at v1: a reward past tier 40 would add free income outside the budget. It stays opt-in.

## Rules

- **Points come only from the sources a pass lists:** `pointsFor(pass, quests, receipt.source, paid)` returns the
  source's points times `paid`, the payments the receipt holds (`quests.claim` returns it, owed milestones included;
  1 for Daily Boss participation), and 0 for anything else. Gems, ads and purchases never buy points; skips are tokens.
- **Feeding points:** the pass keeps no receipt ids, so commit `addPoints` in the same save as its source receipt; a
  crash between them would lose or double points. Settle an ended period before granting anything whose points belong
  to the new one. A `per_event` or `per_season` pass with no event or season running (scope key 0) is `NotRunning`.
- **Tracks:** a free track is open to everyone. A paid track opens when the caller sets its bit in `Facts.owned`: the
  player owns that track's entitlement for the period (one entitlement per season id).
- **`claim`** pays every reached, unclaimed tier of every open track, and any overflow chests, in one receipt
  (`Source{ .pass, index }`): buying premium late pays every tier already reached. Wallet and stack lines (decor
  included) merge per (kind, id); cosmetic flags and holes are one line each. `NothingToClaim` when nothing is due. A
  claim or settle that pays a Gem track needs server authority (`ServerAuthoritative` on the client).
- **`skip(..., token, count)`** spends `count` skip tokens and adds `count` tiers of points. `SkipPastEnd` when the
  skips would pass the last tier, so skips never buy overflow chests; the player's own points within the tier stay.
- **Period end:** in a new period every call returns `Unsettled` until **`settle`** has paid the ended period's
  reached, unclaimed tiers of the tracks the player owned then (the caller mails the receipt) and cleared the state.
  `settle` on a running period is `NotEnded`. Nothing earned is lost silently.
- **Holes:** `holes(pass)` counts them; every call that pays takes the period's fills, one id per hole in order
  (track, tier, line). A hole may be a stack (decor included, never a token) or a cosmetic; a pass never pays gear, heroes or
  entitlements.
- **State** `{ period, points, claimed[4], chests }` is written only after the grant succeeds.

- **Catch-up** (opt-in, no v1 values): `catch_up: { behind_tiers, bonus_permille }` adds the bonus to listed points
  while the player is behind the even curve (`Facts.period`: start and days), never past it. See
  [track.md](track.md#catch-up).

## Bake checks

A repeated pass id; a reset other than `per_season`, `per_event` or `once`; 0 or over 64 tiers; zero
`points_per_tier`, or `tiers × points_per_tier` past u32; 0 or over 4 tracks or a repeated track id; 0 or over 8 point sources, a source listed twice, a
quest source without a set, or one naming a set the standard does not have; a reward tier outside 1..tiers or out of
order; a reward with 0 or over 8 lines; a gear, hero or entitlement line, or a currency, Hero XP or token hole (a per-season token fill would escape the
content token check); an overflow chest with
zero points or uncounted lines; more distinct lines than one receipt holds.

## Login calendar (opt-in, unused at v1)

Content `{ days: 1..31 rewards, mode = cumulative | consecutive, repeat = false }`. `claim` pays once per UTC day
(`AlreadyClaimed`); `cumulative` advances one day per claim whenever it comes, `consecutive` starts over after a
missed day, and a calendar without `repeat` returns `Finished` when done (a missed day does not restart it). Source `{ .login, count }`. A game that
adopts one counts it in the free budget first.
The content bake, `Config.validate(content)`, refuses a day that grants a scored, duel or non-earnable token.

## Wheel (opt-in, unused at v1)

A chance token opened through `grant.open`, its odds table shown before the spin. Nothing else is needed.
