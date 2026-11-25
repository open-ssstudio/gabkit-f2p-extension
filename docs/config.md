# Config layers and the bake

**The standard is the system, not the numbers** (owner direction, 2026-11-25). Every game shares the economy's shape
(`src/standard/schema.zig`), its value rules, the bake checks below, the economy model and the rules hash. The
numbers in `standard/economy/v<N>.json` are a **preset**: tuned starting values for an idle RPG that a game may build
on or replace. A game supplies its economy in one of two ways. Both get every bake check; the economy model is separate, and every
baked economy ships only after its own game's model pass, or is reported UNCHECKED ([model.md](model.md)):

| | Preset plus override file | Game-owned config |
| --- | --- | --- |
| File | `{ game, standard: N, overrides }` | `{ game, preset?: N, economy }` |
| Bake input | `--overrides` (`addEconomy .overrides`) | `--config` (`addEconomy .config`) |
| Values | the preset, with listed keys replaced | the whole economy, as the game writes it |
| Difference list | every override, with its reason and `base` | every difference from the named preset, no reasons |
| Rules hash seed | the pinned version | the named preset, or 0 |
| Fits | a game close to the preset (dsq, resss02) | a game that runs differently, or several configs per game |

A game that keeps its numbers in another format converts them into one of these files at build time; the system only
ever reads `schema.Economy`. A game with several configs (modes, A/B tests) bakes each one: each has its own rules
hash, so receipts stay replayable. Changing the shape or a rule still needs both design sessions; a game's own
numbers don't.

Resolution goes in layers. Each layer may change only the keys the layer before opens to it.

1. **Preset** (`standard/economy/v<N>.json`, v1 holds the dsq v4.4 values) **or the game-owned config.**
2. **Game override file** (preset route only): pins a preset version. Every key carries a reason.
3. **Live config** (`live.applyLive` re-checks every player-protection bound, [bounds.md](bounds.md)): the `LiveOps` schema (`src/standard/live.zig`) sent by the server. It can only express live-ops
   keys. Parsing is strict, so an unknown key is an error, not something to ignore.

## Units

All values are integers, so the client and the server verifier agree bit for bit. The displayed number and the
rolled number come from the same field.

| Suffix | Unit | Example |
| --- | --- | --- |
| `_e4` | 1e-4 | Inn Essence 0.36 + 0.0045·S → `{ "base": 3600, "per_s": 45 }` |
| `_bp` | parts per 10,000 | 89% Rare → 8900; a row sums to exactly 10000 |
| `_permille` | parts per 1,000 | Forge ×2.2 → 2200; cost = ceil(base·m/1000) |

Fractional income such as the Inn carry is kept in `_e4` units, and only whole units are granted.

## Standard file

```json
{ "version": 1, "status": "draft", "source": "...", "economy": { ... } }
```

- **v1 holds prototype values and is edited in place until launch** (owner, 2026-11-25). A test locks the hash of v1
  with no overrides, so any edit is deliberate: update the golden hashes and fixtures in the same change and report the
  edit to both design sessions. Player-protection bounds ([bounds.md](bounds.md)) still hold on every edit.
- **`unsigned`** (optional) lists keys whose values are proposed but not yet signed off by both owners
  (`{ "note", "keys": [...] }`). The bake prints them at the top of every deviation list. v1 lists `passes.list`.
- **After launch a published file is never edited:** a retune is a new version.
- **A key added in a later version needs a default** that reproduces the earlier behavior.
- **Open keys:** a `null` value marks an open key. Every `null` must be listed in `schema.open_keys` with the hook
  that needs it (`inn.comfort_bonus_cap` for the hook `inn.income_multiplier`). v1 has no open key: it sets the
  Comfort cap to 10 %. A later version may leave a key open again, and the bake then requires a game that uses the
  hook to fill it.

## Game override file

```json
{
  "game": "resss02",
  "standard": 1,
  "overrides": {
    "pvp.rewards": {
      "value": "cosmetic_only",
      "reason": "money never buys rank or power currency (design §10.3)",
      "base": "resources"
    }
  }
}
```

- **Keys are dotted paths** into the standard tree. A value replaces the whole subtree at its key: a scalar, an
  object or a whole array. There is no per-index patching.
- **`base`** is required: the standard value the override was written against (`null` for an open key). When the
  pinned standard no longer equals it, the deviation list adds a `shadowed` row, so a retune of the standard that an
  override hides is always visible. To accept the new standard value, update `base`; to adopt it, drop the override.
- **Filling an open key** uses the same entry shape. The deviation list shows it as `filled` when the key itself is
  overridden. A fill made through a parent override (`inn` with `comfort_bonus_cap` set) shows as one `overridden`
  row for the parent.

## Game-owned config

```json
{ "game": "resss04", "preset": 1,
  "reasons": { "banner.recruit": "shorter seasons" },
  "economy": { "hero": { ... }, "inn": { ... }, ... } }
```

- **`economy`** is the whole tree, parsed strictly against the schema. A key left out takes its schema default, and a
  `null` is allowed exactly where the schema has an optional field, so a resolved economy written whole (optional
  `null`s included) is a valid config. An open key whose hook the manifest uses needs a value; `FillWithoutHook` is
  override-route only, since a filled key with no hook does nothing.
- **`preset`** is optional. When it is set, `deviations.md` lists every value that differs from that preset, compared
  as typed values with defaults filled in: one row per changed leaf (`banner.recruit.pity`,
  `quests.sets[0].milestones[2].points`), and one row for a whole array whose length changed or an optional that
  went between `null` and set.
- **`reasons`** is optional: text per differing key, or per a parent of one (the most specific wins). A reason for a
  key that doesn't differ is `InvalidConfig`. With `reasons`, the list gains a Reason column.
- **Unsigned preset values:** a key in the preset's `unsigned` list that the config leaves unchanged stays flagged
  at the top of the list (copying a value isn't signing it). A key the config changes is the game's own number.
- A config equal to its preset as written gets the preset's rules hash, so moving a game from the override file to a
  config doesn't move its receipts' rules id, provided the config is the resolved economy as written. Any value that
  differs moves the hash: resss02, moved to a config, keeps `9d9887bb75ca2d12` only by copying its resolved
  economy, overrides included.

## Content manifest

`{ "hooks": ["inn.income_multiplier"] }` lists the optional integration points the game's content uses. Content keys
(progress tables, pools, unlock predicates) will join it as their systems land.

## Store catalog

`f2p-bake --catalog <file>` (`catalog` in `addEconomy`) checks a game's store catalog, `{ "offers": [rows],
"content": { gear_pool, hero_pool, decor, tokens (with their `choices`), cosmetic_entitlements } }` (`f2p.store.Catalog`), against the
resolved store. A failed guardrail is `InvalidCatalog` with the rule ([store.md](store.md)). The same step checks the
standard's quest, pass, Growth Fund and Daily Boss token lines against `content.tokens`: none may be a scored, duel or
non-earnable token (`store.validateRewardTokens`).

## Bake checks (`f2p-bake`, `addEconomy`)

| Check | Error |
| --- | --- |
| Override key not in the pinned standard | `UnknownKey` |
| Reason missing or blank | `MissingReason` |
| `base` missing (the error shows the current standard value to copy) | `MissingBase` |
| `base` does not fit the key's type, or an entry has a field other than `value`, `reason`, `base` | `TypeMismatch`, `InvalidOverrides` |
| Value does not fit the key's type (including a negative value for an unsigned key, or an unknown enum tag) | `TypeMismatch` |
| Override sets a key to `null` | `TypeMismatch` |
| Override equals the standard, compared as typed canonical values (`"10"`, `10.0` and `10` are equal) | `NoOpOverride` |
| One override key is inside another (`inn` and `inn.cap_hours`) | `InvalidOverrides` |
| A formula denominator (`Quadratic.den`) is not positive; also checked at load | `TypeMismatch` |
| Override file pins a different version than the file read | `VersionMismatch` |
| Config: unknown header field, no `game` or `economy`, a `preset` below 1 | `InvalidConfig` |
| Config: a `null` on a required field | `TypeMismatch` |
| Config: `reasons` not an object of non-empty text, or a reason for a key that doesn't differ | `InvalidConfig` |
| Config names a preset the bake wasn't given, or was given a preset it doesn't name | `VersionMismatch` |
| Manifest uses a hook whose open key has no value | `OpenKeyRequired` |
| Open key filled, but the manifest doesn't list its hook (override route only) | `FillWithoutHook` |
| Manifest names an unknown hook | `UnknownHook` |
| Standard has a `null` that is not an open key, or doesn't match the schema | `InvalidStandard` |
| Forge: no upgrade rows (or over 255), `success_bp` outside 1..10000, `bonus_points` outside 1..`bonus_bar`, a zero rarity multiplier, `cap_permille` < 1000, `level_bp` > 10000, `refund_permille` > 1000, fewer than 2 fusion inputs, `max_level` < 2, or not one fusion Gold price per level below `max_level`; also checked at load | `TypeMismatch` |
| Settlement and idle: `backload_permille` empty, over 8 groups or not summing to 1000; `stage_drop_bp` or `rune_bp` above 10000; a `keep_permille` above 1000; `boss_k` < 1; expedition slots outside 1..8 or Comfort Club below the base; a trip length outside 1..`daily_slot_hours`; the Signal length not a trip length; `rune_level` outside the Rune levels; Inn cap hours < 1 or Comfort Club below the base; no Quick Nap prices | `TypeMismatch` |
| Store: Gem packs empty or over 64, not ascending in price, or falling in Gems per cent; a repeated offer family; a paid offer below the smallest pack; an offer with no contents, a currency line without a currency id, a non-positive amount, a flag or gear line other than 1, or a window without limit `once`; an `upgrade_of` naming an unknown offer, itself or another upgrade, a base or upgrade selling no entitlement, or an upgrade that is free or has another limit than its base; a Growth Fund with 0 or over 64 milestones, a milestone of 0 or over 8 lines, with a hole or with a line that is not a currency or stack, or naming an offer that is unknown or not `once`; `fund_basic_permille` > 1000; a Vault below the smallest pack or with a ceiling outside 1..cap; pushed `per_day` or `lifetime_hours` of 0; `quiet_min_minutes` above `quiet_max_minutes`; rebate tiers not positive and ascending | `TypeMismatch` |
| Quests: a repeated set id; a reset of `none`; 0 or over 8 milestones; milestone points not positive and ascending; a reward or opening bonus with 0 or over 8 lines, a hole, a kind other than a currency or stack, or a non-positive amount; an opening count of 0; more than 64 distinct (kind, id) lines across a set's rewards and bonuses | `TypeMismatch` |
| Daily Boss: participation with over 8 lines (0 lines means the game has no Daily Boss), a hole, or a non-counted kind; tiers without participation; over 4 tiers; a repeated tier id; `top_permille` outside 1..1000 or not descending; a tier paying anything but Gold, Materials or a cosmetic; a weekly rule with an unknown tier or days outside 1..7 | `TypeMismatch` |
| Passes: see [pass.md](pass.md#bake-checks) | `TypeMismatch` |
| Events: rank bands, see [event.md](event.md#bake-checks) | `TypeMismatch` |
| Tracks: see [track.md](track.md#bake-checks); a pass `catch_up` on a `once` pass, outside 1..1000 permille, or with `behind_tiers` not below `tiers`; a comeback quest set without reset `once`, a window or a positive return gap | `TypeMismatch` |
| Duels, brackets and guild goals: see [ladder.md](ladder.md#bake-checks); a duel or guild reward outside its kinds, or non-cosmetic duel rewards under `pvp.rewards: cosmetic_only` while duels are enabled | `TypeMismatch` |
| Player-protection bounds B1–B8 ([bounds.md](bounds.md)): message `bound: <rule> (B<n>)`; also checked at load (`CorruptData`) and by `live.applyLive` (`OutOfBounds`) | `TypeMismatch` |
| Banner: an odds row doesn't sum to 10000, `pity` < 1, `featured_bp` > 10000, `ten_floor` is legendary, or the gear tiers are empty, unsorted or repeated; also checked at load | `TypeMismatch` |

These checks land with their systems: every banner pool item can drop in play at or
before the banner's unlock predicate (content bake, and live validation for featured items); and a shipped selector
token's choice set never changes (content bake against the previous manifest).

## Outputs

- **`economy.resolved.json`:** `{ standard, game, rules_hash, economy }`, the same for both routes (`standard` is 0
  for a config with no preset).
  - `economy` is the resolved tree. Override route: the preset's keys as written, with each overridden subtree in
    canonical typed form. Config route: the config's tree as written.
  - `rules_hash` is XxHash3 of the compact JSON of that tree, as 16 hex digits, seeded with the pinned preset
    version (override route) or the named preset, 0 for none (config route).
    `load` hashes the tree as written, so an archived resolved file always loads under a newer package.
  - A field the schema gains later with a default is absent from the standard's part of the tree, so it doesn't move
    the hash there. An overridden subtree is written whole, defaults included, so re-baking a game whose override
    replaces a struct can move its hash.
  - `f2p.standard.load` checks the hash at load. It goes in every receipt header as `RulesId`.
- **`deviations.md`:** one row per deviation, sorted by key. Keys and values are code spans, with `|` escaped and
  backticks fenced, so free strings (band ids, offer families) never break the table.
  - Override route, `| Key | Kind | Standard | Game | Reason |`: an overridden array of the same length lists only its
    changed elements (`key[i]`). A `shadowed` row follows its key's rows: `| key | shadowed | <standard now> |
    written against <base> | reason |`.
  - Config route, `| Key | Preset | Game |` plus `Reason` when the config has `reasons`: see the game-owned config
    section above. The header notes the model pass and any unsigned preset values kept.
