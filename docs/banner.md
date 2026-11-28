# Banner service

`f2p.banner` (`src/banner.zig`): hero recruits and the Gear Banner. Values are in `economy.banner`
([config.md](config.md)); pools and unlock predicates are game content; the featured items are live-ops.

## State

`Pity{ since, guaranteed }`, once for recruit and once for gear (`banner.State`). Each carries across banners, and the
gear one across slots and tiers. Its saved shape is in the hub spec `product/save-proposal.md`, which is blocked.

## Calls

```zig
banner.recruit(cfg, pools, featured: ?u32, pity, rng, count: 1|10, out) Error!RecruitResult // {pulls, pity, rng}
banner.gear(cfg, tier, pool, featured: ?u32, pity, rng) Error!GearResult                    // {pull, pity, rng}
banner.freeFeatured(cfg, live_featured, slot, mythic_pool, pity, rng) Error!GearResult
banner.featuredFor(live_featured, slot) ?u32
banner.checkFeatured(pool, item) Error!void      // live-config validation
banner.duplicateShards(cfg, rarity) u32
```

- **Pure:** each call takes the pity state and the stream RNG (`Stream.recruit`, `Stream.gear_banner`) by value and
  returns the next ones. The caller commits them only after the matching `grant.exchange` succeeds, so a refused
  purchase leaves pity and the stream untouched.
- **Purchase flow:** roll, build the prize lines, run `grant.preview`, swap each `already_owned` hero for
  `duplicateShards` of its rarity (lines are evaluated in order, so a second copy inside one ten converts too), then
  one `grant.exchange` with the cost. Gear prizes wait for instance holdings (Forge, step 3).
- **Milestone and named grants** (Kez) never call the banner, so they leave pity unchanged.

## Rules

- **Per pull:** one rarity draw `below(10000)` over the odds bands in rarity order, forced to the top rarity on the
  `pity`-th pull without one. A top result from a pull resets `since`. Then the item draw from the pool.
- **The 50:50:** when the pull's banner or slot has a featured item, a top result pays it if `guaranteed` is set
  (clearing it) or if `below(10000) < featured_bp`. A lost roll pays the pool without the featured item and sets
  `guaranteed`.
- **No featured item** (a gear slot with no entry in the live `featured` map, or a recruit banner without a featured
  hero): the top result comes from the pool, with no 50:50 roll, and `guaranteed` is left as it is. `since` still
  resets, so gear pity is shared across slots.
- **Ten-recruit:** each of the ten pulls resolves fully first (pity, then the 50:50); then, if every result is below
  `ten_floor`, the tenth becomes a
  `ten_floor` result drawn from that pool. Pity is unaffected.
- **Free Mythic** (`freeFeatured`: dsq Weekly Waves, resss02 Endless Kennel): granted in `slot`, which must be in the
  live `featured` map (`SlotNotFeatured`). It uses the guarantee or the 50:50 and leaves `since` unchanged.

## Live config

`LiveOps.banner = { featured_hero?, featured_gear: [{slot, item}] }`. `live.checkBanner` refuses a slot listed twice.
A game's live validation (admin dry run) also runs `banner.checkFeatured` on every featured item: it must be in its
pool exactly once, with another item beside it. The check that it can drop at or before the banner's unlock joins
when content predicates land.

## Errors

`InvalidCount`, `OutputTooSmall`, `EmptyPool`, `FeaturedNotInPool`, `UnknownTier`, `SlotNotFeatured`.
