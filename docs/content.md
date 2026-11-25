# Game content checks

Code: `src/content.zig`. File: `<game>.content.json`, passed to the bake as `--content` (`addEconomy`'s `content`
option). Content is the game's: the package does not merge it into the economy, it only checks it against the
resolved economy and the Forge's rules. Stats, stat budgets and combat effects of affixes, sets and powers stay in
the game. dsq's file is `tests/fixtures/dsq.content.json`: the §15 slice heroes plus gear from resss03
`docs/gear-content.md`, which is **draft, unsigned**. While `status` is `draft`, the bake passes and prints a note.

The content's `game` must match the override file's. Enum fields (rarities, `access`, `status`) are names: a number
is refused, because `0` means Rare for a hero and Common for a gear piece.

## Shape

| Key | Holds |
| --- | --- |
| `game`, `status` | the game id; `draft` or `signed` |
| `heroes` | `{ id, name, rarity, access: start/stage/milestone/recruit, unlock?, recruit }`; `recruit: false` ranks with Essence only (dsq's Kez) |
| `slots` | `{ id, name }` |
| `rarity` | per rarity: `{ affixes, unique, sockets_min, sockets_max, set, range_permille }` |
| `tier_permille`, `round_to` | affix range scale per tier (its length is the tier count); scaled ranges floor to this multiple |
| `affixes` | `{ id, name }` |
| `pools` | per slot: `forge.AffixRoll` rows `{ id, min, max, weight }` at Rare, Tier I |
| `powers` | unique powers `{ id, name, slots }` |
| `sets` | Imbue sets `{ id, name, slots }` |
| `gear` | definitions `{ id, name, slot, rarity, power? }` |
| `starter_gear` | tutorial pieces `{ def, tier, affixes }` with fixed values |

## Run time

- `load(gpa, bytes, economy, &why)`: parses the file and runs the bake's checks against the loaded economy. A game
  that ships or receives the file loads it this way, never with a bare `std.json` parse: the helpers below assume
  checked content.
- `scaledPool(c, slot, rarity, tier, &buf)` (`buf: [max_pool_rows]AffixRoll`): the slot's rolls with `min` and `max` × rarity permille × tier permille
  ÷ 10⁶, floored to `round_to`; weights unchanged. Pass it to `forge.reroll` and to drop rolls. dsq: Common Tier I
  Might is 120–210, and Mythic Tier V tops out at 670.
- `eligibleSets(c, slot, &buf)` (`buf: [max_sets]u16`): the sets for `forge.imbue`.
- `recruitGap(c, economy)`: a recruit rarity the standard can pay with no recruitable hero of it.
- **Unique powers** live in the item's `power` field, outside `affixes`, so a reroll never reaches them. A
  Legendary in dsq has 4 affixes plus its power; a Mythic has 5 plus its power.

## Bake checks

- **Heroes:** unique ids and names; a recruit-only hero is in the recruit pools; a stage or milestone hero names
  its unlock. Every recruit rarity the standard can pay (odds above 0, or the ten-recruit floor) has a recruitable
  hero: a note while `draft` (dsq's slice has only Rares), an error once `signed`.
- **Slots and rarities:** unique slot ids, 1..255 positive tier scales, a positive `round_to`. Each rarity rolls
  1..6 affixes, has an ordered socket range of at most 3, and a positive range scale. Rarities that carry sets match
  `forge.imbue.min_rarity`. Every tier the Gear Banner pulls (`banner.gear.tiers`) has a tier scale.
- **One id space** for affixes, powers and sets: an id used by two of them is refused.
- **Pools:**
  - every slot has exactly one pool, of at most `max_pool_rows` (32); at most `max_sets` (32) sets;
  - known affixes, each named once;
  - positive weights, `0 ≤ min ≤ max`, no overflow at the top scale, and every `min` still above 0 at the lowest
    rarity and tier, so no roll can be worth nothing;
  - at least one row more than the most affixes a piece rolls, so a full Mythic always has another affix to reroll into.
- **Gear definitions:** unique ids, a known slot, and a power exactly when the rarity carries one; the power must
  fit the slot.
- **Starter pieces:** a known definition, a tier in range, the rarity's affix count, distinct affixes from the
  slot's pool, and every value inside its scaled range.

Offers, banners, tokens and event pools stay in the store catalog (`--catalog`, [store.md](store.md)). The two
files merge once dsq's store families are decided.
