# Forge

`f2p.forge` (`src/forge.zig`). Prices are in `economy.forge` ([config.md](config.md)); affix pools, eligible sets,
sockets per piece and the Rune ladder are content. Nothing breaks or downgrades an item, and no Forge action removes
one except Salvage. A grant `-1` line also removes one (a refund or a server revoke). Under client authority it is
refused for socketed gear; under server authority the Runes go back to their stacks first, in the same receipt.

**Status:** Upgrade and Reroll values are signed off (dsq DESIGN §8). Salvage, Imbue, Rune fusion and Transfer values
were proposed by idle-001-ca and signed by both owners on 2026-11-24 as tunable v1 starting values.

## Atomic steps

Each paid action spends through `grant` first. A refused spend changes nothing and draws nothing from the Forge
stream (`Stream.forge`). Only after the spend does the action roll and change the item.

## Calls

```zig
forge.upgrade(cfg, acct, ctx, uid, rng, src, out) !UpgradeResult      // {success, levels, bonus}
forge.reroll(cfg, acct, ctx, uid, index, pool, rng, src, out) !Affix
forge.rerollOdds(item, index, pool) !u32                               // the displayed odds' denominator
forge.transfer(cfg, acct, source_uid, target_uid) !u8                  // free
forge.salvage(cfg, acct, ctx, uid, src, out) !u64                      // Materials paid
forge.imbue(cfg, acct, ctx, uid, set, eligible_sets, src, out) !void
forge.fuse(cfg, acct, ctx, from, src, out) !u32                       // the new Rune id
forge.socket(cfg, acct, ctx, uid, index, rune, src, out) / forge.unsocket(acct, ctx, uid, index, src, out)
forge.RuneId{ type, level }.pack() / RuneId.unpack(id, max_level)
forge.equip(acct, uid, hero?) !?u32                                    // the displaced item
forge.claimOverflow(acct, uid) !void
forge.autoSalvage(cfg, rarity_mask, lines, items)                      // pure, before applyItems
forge.upgradeCost / rerollCost / imbueCost / salvageValue / scaled
```

## Rules

- **Upgrade:** row `level` is the attempt to `level + 1`, at `ceil(base × m / 1000)` Gold and Materials. A full bar
  succeeds for `bonus_levels` (capped at the top), draws nothing and empties the bar. Otherwise `below(10000) <
  success_bp` adds one level and leaves the bar; a failure adds the row's points, capped at `bonus_bar`.
- **Reroll:** price `ceil(base × m × min(cap, 1000 + step × prior) / 10⁶)`, one rounding. The new affix is drawn by
  `weight` (content, default 1) from the pool minus the item's *other* affixes, so the rerolled affix may return with
  a new value; the value is uniform in its integer range. An empty pool, a zero weight or `min > max` is refused
  before the spend. The pool is the content's slot pool scaled to the item's rarity and tier (`content.scaledPool`,
  [content.md](content.md)). A unique power is the item's `power` field, never an affix, so no reroll reaches it.
- **Transfer:** the target becomes `max(target, floor(source × level_bp / 10000))` and records that level in
  `transferred`; the source stays at +0 with an empty bar and `transferred = 0`. Refused if the target would not
  rise; `same_slot` requires matching slots; rarity may differ. Free.
- **Salvage:** `base_materials[rarity] + floor(refund_permille × nominal / 1000)`, where nominal is the rarity-scaled
  Materials of rows `transferred+1..level` plus the nominal Materials of the item's past rerolls. Failed attempts are
  not refunded, and levels received by Transfer never refund, so no Upgrade → Transfer → Salvage cycle pays more than
  salvaging directly (tested over every rarity pair and level). Refuses equipped, socketed and locked items. Works on
  the overflow box too. No Gold.
- **Imbue:** `min_rarity` and up; the player picks one of the content sets eligible for the slot; re-imbuing
  overwrites at the same price; the same set again is `NoChange`.
- **Rune ids:** `type << 8 | level`, levels 1..`max_level` (5 in v1); anything else is `InvalidLevel`. Content
  names the types and stats (dsq's six, resss02's own); a game sizes its stack capacity for every type × level, so
  returning Runes never fails for room.
- **Fusion:** `inputs` Runes of one type and level make one of `{type, level + 1}`, for `gold[level - 1]`. The
  target is derived, never named by the caller; `MaxLevel` at the top.
- **Sockets:** socketing spends the Rune from its stack; unsocketing returns it, free.
- **Equip:** one hero per item; equipping displaces the hero's item in the same slot.

## Gear on the grant path

See [api.md](api.md#gear): `{gear, uid, ±1}` lines, bodies in `Receipt.items` (≤ 32), client and server uid ranges,
and the overflow box (`overflowed`). Auto-salvage is the duplicates pattern: the caller runs `autoSalvage` over the
rolled drops before `applyItems`, so the receipt shows Materials; locked bodies are skipped.

## Errors

`grant` errors, plus `NotFound`, `MaxLevel`, `EmptyPool`, `InvalidPool`, `InvalidIndex`, `NoGain`, `SlotMismatch`,
`SameItem`, `Equipped`, `Socketed`, `Locked`, `RarityTooLow`, `NotEligible`, `NoChange`, `InvalidLevel`,
`SocketFull`, `SocketEmpty`.
