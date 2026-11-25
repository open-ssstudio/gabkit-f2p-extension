# Player-protection bounds

Code: `src/standard/bounds.zig`. **Status:** built. Agreed by resss03-6d and idle-001-ca on 2026-11-25 (brief v1.4
§3). The owner set the B4 pity ceilings and the B6 floor.

Bounds are rules of the system, not preset values. They hold on both routes (override file and game-owned config),
at load and through live config. No game can override them. Changing one needs both design sessions. There are four
kinds:

1. **Numeric bounds:** checked in `schema.validate`, so they run at bake, at `standard.load` and in
   `live.applyLive`.
2. **Structural rules:** true in code. No config value can turn them off.
3. **Catalog and content checks:** mandatory for anything a game ships.
4. **Display duties:** the package supplies the numbers, and the game shows them.

## 1. Numeric bounds

A failure is `TypeMismatch` at bake with the message `bound: <rule> (B<n>)` (`InvalidStandard` when the preset itself
breaks one), `CorruptData` at load, and `OutOfBounds` from `live.applyLive`.

**Changing a bound:** every published standard version must still pass it, since bounds run on the preset at bake and
on every shipped resolved file at load. A bound that a published version breaks can't tighten in place.

| # | Key | Bound | v1 |
| --- | --- | --- | --- |
| B1 | `store.quiet_min_minutes` | ≥ 30 | 30 |
| B2 | pushed offers a day, reminders and Moments together | ≤ 1: each `per_day` ≤ 1, and `store.issue` refuses a second push of either kind on the same day | 1 |
| B3 | `store.reminders.lifetime_hours`, `store.moments.lifetime_hours` | ≤ 24 | 24 |
| B4 | `banner.recruit.pity`, `banner.gear.pity` | ≤ 60 recruits, ≤ 40 gear pulls | 40, 20 |
| B4b | worst case to a guaranteed featured top result: 2 × `pity` × the cheapest pull price; recruit Scrolls count at a fixed 50 Gems, never the config's own rate | ≤ 36,000 Gems | 18,000, 14,000 |
| B5 | `banner.recruit.featured_bp`, `banner.gear.featured_bp` | ≥ 5000 (a 50:50) | 5000 |
| B6 | free featured share of hero banners | ≥ 40% | 48.1% declared, 47.6% measured |
| B7 | ceil(`forge.bonus_bar` ÷ each row's `bonus_points`) | ≤ 8 failed attempts | 8 |
| B8 | `ads.daily_cap`, also through live config | ≤ 10 | 10 |

**B6, two checks (`bounds.featuredShare`):**
- **Declared budget:** at bake and load, the share is `free_budget.scrolls_per_week` × `cadence_days` ÷ 7,
  divided by the expected Scrolls per featured hero: (2 − `featured_bp`/10⁴) × the expected recruits to a pity hit ×
  the cheapest recruit price. Live config can move only `ads.daily_cap` today (B8); a live key that moves anything
  B6 reads joins the `applyLive` check when it lands.
- **Measured income:** `f2p-model --check` asserts the same share on the first recruit cohort with neither duels nor
  rebate Gems (dsq: 29.7 a week, 47.6%). Model content with no such cohort fails the check. A game without a model
  fixture is UNCHECKED, never passed.

## 2. Structural rules

| # | Rule | Where |
| --- | --- | --- |
| S1 | The Forge never destroys or downgrades an item, a level or a slot. A failure only adds Bonus progress | `forge.upgrade` |
| S2 | A lost 50:50 sets the guarantee, which carries across banners. Any top result resets pity | `banner` |
| S3 | Pass points never come from Gems, ads or purchases; skips are capped tokens. Buying a pass late pays every tier already reached | `pass.add`, `pass.skip`, `pass.claim` |
| S4 | The Gem Vault fills only from play, never from spending, up to `daily_ceiling` | `store` Vault |
| S5 | A paid purchase the server can't grant is refunded as Gems at the best pack rate. A clawback takes only Gems: the balance may go negative, and every Gem spend is refused until it is positive again | `store.refund`, `grant.syncPremium` |
| S6 | No pushed offer during a run, for a dismissed id (gone for good), or inside the quiet window. A pushed offer is an existing catalog row at its normal price; pushed offers have no price field | `store.issue` |
| S7 | Scored allowances (Daily Boss attempts, duel entries) are never bought, refilled or granted | calendar allowances, `validateRewardTokens` |
| S8 | Daily Boss tiers pay only Gold, Materials and cosmetics. Gem lines on quests, passes, events and the Daily Boss need server authority and count in the free budget, which the model checks. There is no per-line Gem cap (brief v1.4 §3); S4 is the Vault's ceiling | `schema.validate`, grant authority |

## 3. Catalog and content checks

These checks hold only on the files the bake is given. Until a check can run, the bake prints a note:
- an economy with store offers and no `--catalog`: "store guardrails unchecked";
- an economy with `ads.daily_cap` > 0: "ad guardrails unchecked". This note stays until the ad placement content check
  lands.

A game ships no offers without a checked catalog. A live catalog update runs the same checks server-side.

| # | Rule | Check |
| --- | --- | --- |
| C1 | No purchase or ad directly grants a scored attempt, a rating or rank, or a duel or guild token or reward. An ad may grant an unscored practice attempt. The rule is per grant: dsq Duels use full owned power (owner-approved), and resss02 keeps cosmetic-only duels through `pvp.rewards` | `validateRewardTokens`, the duel entry rule. Ad rewards join when the ad placement shape lands; that shape tells scored from unscored |
| C2 | An offer whose contents the economy doesn't define (catalog `family: game`) sells only cosmetics, decor and cosmetic entitlements, at a paid price. Any offer that sells resources, heroes or gear is an economy offer family, checked and hashed | `validateCatalog` |
| C3 | If paid decor is sold, each piece names its free twin and carries no more Comfort than the twin | `validateCatalog` |
| C4 | Everything sold is earnable in play: gear drops, heroes and Shards are recruitable, and a token's choices are earnable | `validateCatalog` |
| C5 | A shipped selector token's choice set never changes | planned: content bake against the previous manifest |
| C6 | Timers appear only on daily, weekly, event and newcomer offers. A banner-tied offer counts as an event offer (dsq's Featured Hero Pack). A purchase limit is not a timer. A pushed card's 24-hour lifetime (B3) is not an offer window: the bundle stays in the store at the same price | Standard offers: `window_days` counts only from install, so it is always a newcomer window; the other countdowns are limit resets and calendar periods. Catalog `unlock` windows are content predicates the package can't see: the game keeps D3 for them. Planned: a window kind on catalog rows that `validateCatalog` checks |
| C7 | If an ad-free unlock is sold, it is permanent and complete, and no consumable is sold later for the same perk | planned: lands with the ad-free entitlement shape (a flag, never a consumable) |
| C8 | A chance token is only earned: no offer sells one, for money or for Gems. Paid chance exists only as a banner (B4, B4b, B5, D1). An earned chance token (a boss chest) still shows its odds table | `validateCatalog`; `tokenProblem` for the odds table |

## 4. Display duties

| # | Duty | Numbers from |
| --- | --- | --- |
| D1 | Exact odds and guarantee state before every chance action: recruits, gear pulls, Forge upgrade, sockets, reroll | `banner` state, `success_bp`, `forge.rerollOdds` |
| D2 | A value badge comes only from the Gem-pack baseline | `store.badgePercent` |
| D3 | A countdown shows only where C6 allows a window. A pushed card never shows one | the offer row |

## Not bounds

- No subscription, daily Gem drip or VIP ladder: resss02 policy, kept through its catalog.
- Duel power rules: set per game (`pvp.rewards`, `duels.enabled`).
- `quiet_max_minutes`: a longer quiet window only protects the player more.
