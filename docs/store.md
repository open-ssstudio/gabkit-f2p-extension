# Store and offer catalog

`f2p.store` (`src/store.zig`). Values are in `economy.store` ([config.md](config.md)). Agreed by both design sessions
on 2026-11-24 (dsq DESIGN §13, resss02 design §11.2–11.3 and technical §8.5). The Vault ceiling, the quiet window
and the rebate tiers were signed by both owners on 2026-11-24 as tunable v1 starting values.

## Who owns what

- **The package:** the standard offer families, limit periods, the purchase check, bundle building, the Gem-ladder
  refund, value badges, Growth Fund payouts, Vault fill, the rebate table, pushed-offer rules and the catalog
  guardrails. Everything is pure, so the server decides, the client displays and the verifier replays.
- **The server:** purchase counts per `(account, offer_id, period)`, payment validation, the Vault balance, issued
  Moment instances, and the Gem ledger the rebate reads. It is the only authority that grants a purchase.
- **Content:** the catalog rows (SKU, tab, sort, art), hole fills, unlock predicates and windows, Moment kinds,
  Growth Fund milestone predicates and the event calendar.

## Standard offers

- `store.offers` holds the shared families: Comfort Club, Loadout Expansion, the Growth Fund entitlements, Starter,
  Adventurer, Founder, the daily free gifts, Forge S/L, Rank-up S/L, Hero Level-Up, the Featured Hero Pack and the
  season pass families (`season_pass`, `season_pass_deluxe`, `season_pass_deluxe_upgrade`; [pass.md](pass.md)) and
  the Event Pass (`event_pass`, unused until an event adopts it; [event.md](event.md)). The event daily packs wait with
  the other packs that have no quantities.
  Names map across games (resss02's Guild Founder is `founder`).
- A line with no `id` is a **hole**: the standard fixes its kind and amount, the catalog row names the id (the hero for
  Shards, the token, the decor, the gear definition, the entitlement).
- Families whose quantities neither design gives yet (daily, weekly and monthly packs, Chapter/Stratum Packs,
  Station, Hero Rank, Recruit S/L, Rune and Expedition bundles, Newcomer) join the standard
  when their values are agreed.
  Their quantities come from the economy model with spend cohorts (resss03-6d), reviewed by resss02.
- **No bundle wraps an entitlement the buyer may already own.** Because an owned flag refuses the whole bundle
  (`Owned`), a bigger tier is its own entitlement sold two ways: whole, or as an upgrade at the price difference for
  an owner of the smaller one. Example: `season_pass` (premium track) and `season_pass_deluxe` (the deluxe track, 10 tier
  skips and an animated frame), with Deluxe whole at $17.99 or as a $10.00 upgrade. An upgrade family names its base
  (`upgrade_of`); the bake refuses a base that is unknown, itself an upgrade, or sells no entitlement, and an upgrade
  that is free or has another limit. Its catalog row must name the base entitlement it requires (`requires`, a fill of
  a row of the base family), or the catalog bake refuses it, and `purchase` refuses a buyer who does not own it
  (`Locked`). The same applies to any bundle that would wrap
  Comfort Club or a fund.

## Purchases

- **`check(offer, facts)`:** `Locked` (content predicate or window), `OutsideWindow` (the standard's days from
  install), `OverLimit` (the period's one purchase is used). The quiet window never closes the store.
- **Periods (`period`):** `per_day` the UTC day, `per_week` from Monday 00:00 UTC, `per_month` the UTC calendar
  month, `per_event` the content event id, `per_season` the content season id ([calendar.md](calendar.md)), `once`
  per account. Every limit is one purchase per period.
- **`purchase`:** server authority only. Fills the holes (a gear hole names the definition; the line takes the uid of
  the next body of that definition), refuses a bundle granting a flag already owned (`Owned`), and grants one receipt
  `Source{ .offer, order }`.
- **Gem packs (`buyPack`):** the first purchase of each size pays double (`PackFirsts`, one bit per pack).
- **No money is lost (`refundGems`, `refund`):** the server refunds every paid transaction it cannot grant. It
  checks before selling: `check`, `refuseOwned` on the filled bundle, `Account.gearRoom().fits(gear lines)` for an
  offer with gear, and a non-empty Vault before selling its opening. A transaction that still fails to grant (past
  its limit, owned, `CapacityExceeded`, `VaultEmpty`) pays ⌊cents × gems / pack_cents⌋ of the best-rate pack at or below its price, without the double: $9.99 → 1,050,
  $14.99 → 1,575. There is no Gem value per line, so an owned bundle is never partly converted.
- **Refund clawback (store refund or chargeback):** the server takes the purchased Gems back, and its Gem balance may
  go negative. `grant.syncPremium` mirrors the negative balance, and every Gem spend is refused until it is positive
  again. Nothing else is taken: no items, heroes, entitlements or other currencies (resss02 owner decision,
  2026-11-24; the same as the package's server-authoritative Gems).
- **Value badge (`badgePercent`):** Gem and Scroll contents only (Scrolls at `free_budget.gems_per_scroll`), as a
  percentage of the refund Gems at the same price. Any other content has no badge.

## Growth Funds, Vault, Rebate

- **`claimFund`:** pays every reached, unclaimed milestone of each owned tier in one receipt
  (`Source{ .growth_fund, fund }`), merged per currency. Buying late pays what was already reached. Basic pays
  ⌊amount × `fund_basic_permille` / 1000⌋ of each Premium line. Claims are a bit mask per tier, written after the
  grant.
- **Vault:** `vaultFill` adds Gems from play only, up to `cap` and `daily_ceiling` a day. `vaultOpen` (after its
  purchase) grants the balance and empties it in one receipt.
- **Rebate:** `rebateScrolls(gems_spent)` is the highest tier reached in a rebate week. Every Gem sink counts,
  purchased and earned Gems alike. The server computes it from its ledger and grants it with `Source{ .rebate }`.

## Pushed offers (Moments and reminders)

- **`issue`:** refuses during a run (`InRun`), for a dismissed id (`Dismissed`, gone for good; the caller keeps the
  set), in the quiet window (`Quiet`) or over the day's count (`PushedCapReached`): at most one pushed offer a day across
  both kinds (bound B2, [bounds.md](bounds.md)). B2 pins each kind's `per_day` to 1. It returns the expiry
  (`lifetime_hours`).
- **Quiet window:** `setback` on a loss or failed Forge attempt, and `positive` on a clear, an upgrade success or a
  first. Quiet lasts at least `quiet_min_minutes`, then until a positive moment, at most `quiet_max_minutes`. Call
  `positive` before issuing the Moment it triggers.

## Catalog guardrails (`validateCatalog`, `f2p-bake --catalog`)

- Offer ids and SKUs are unique. A row names a standard family, with one fill per hole (no flag filled twice) and
  no price, contents or limit of its own, or `game`.
- A `game` row sells only cosmetics, decor and cosmetic entitlements, at a paid price.
- Every gear fill is a definition that drops in play; every hero or Shard id is recruitable in play.
- Premium decor names its free twin (a different piece that is itself free) and carries no more Comfort than it.
- No token buys a scored attempt, a duel entry or rating, or a duel-only item. No offer sells a chance token, for money
  or Gems (C8, [bounds.md](bounds.md)): paid chance is banners only. Every gear, hero or Shard a token opens to (its
  `choices`) is earnable in play.
- A row of an upgrade family (`upgrade_of`) names the base entitlement it requires (`requires`), one that a row of the
  base family sells; no other row sets `requires`. `purchase` refuses a buyer without it, and an upgrade passed
  without `requires`, with `Locked`.
