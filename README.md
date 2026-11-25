# gabkit-f2p-extension

Shared free-to-play meta systems for games built on [GabKit](https://github.com/gabins123): **resss02** and
**resss03 (dsq-f2p)**. It is game-side code that sits next to GabKit, not inside it.

**Status:** steps 1–5 of the first API are built: grant and ledger, the standard economy and its bake, the banner
service ([docs/banner.md](docs/banner.md)), gear with the Forge ([docs/forge.md](docs/forge.md)), idle income
with settlement ([docs/idle-and-settlement.md](docs/idle-and-settlement.md)), and the store with its offer catalog
([docs/store.md](docs/store.md)). The retention layer (steps 6–12, [docs/meta-layer-proposal.md](docs/meta-layer-proposal.md)) is
agreed; step 6, periods, seasons and allowances ([docs/calendar.md](docs/calendar.md)), step 7, quests
([docs/quests.md](docs/quests.md)), step 7b, Daily Boss rewards ([docs/daily-boss.md](docs/daily-boss.md)), step 8,
passes ([docs/pass.md](docs/pass.md)), step 9, events and rank bands ([docs/event.md](docs/event.md), opt-in with
no v1 values), step 10, the duel ladder, brackets and guild goals ([docs/ladder.md](docs/ladder.md)), step 11, upgrade tracks
and catch-up ([docs/track.md](docs/track.md)), and step 12, the timed-privilege primitive
([docs/privilege.md](docs/privilege.md)), are built. The economy model is ported ([docs/model.md](docs/model.md)): dsq matches the
reference, resss02 is a stub.

## The standard is the system; numbers are the game's

- **The standard:** the economy's shape (`src/standard/schema.zig`), its value rules, the bake checks, the economy
  model and the rules hash. Every game gets all of them, whatever its numbers.
- **Economy values:** costs, odds, pity, curves, income formulas, caps, pack quantities and prices. A game supplies
  them in one of two ways:
  - **Preset plus overrides:** pin a preset (`standard/economy/v1.json`, tuned for an idle RPG) and change keys in an
    override file, each with a reason. dsq and resss02 work this way.
  - **A game-owned config:** the whole economy in the game's own file, optionally naming a preset to compare with.
    The bake runs the same checks and lists the differences, with no reasons required.
- **Content (per game):** heroes, enemies, stages or floors, gear pools, the offer catalog, progress-to-S tables,
  unlock predicates, free-item sources, ad placements, art and modes.
- **Live config** from the server may change only the live-ops keys: prices, offers, banner schedule and featured
  items, events and the ad cap.

See [docs/integration.md](docs/integration.md) to build a game on the package, [docs/config.md](docs/config.md) for the layers and the bake, and [docs/api.md](docs/api.md) for the grant path.

## Scope

- Heroes: XP and level, Rank 1–10 caps, Shards and Essence, the 3-branch skill tree with free respec, Bond, loadouts
- Banner service for heroes and gear: 50:50 with a carried guarantee, pity, odds by tier, featured item, cadence
- Gear and Forge: Upgrade with the failure-only Bonus guarantee, Salvage, Reroll, Transfer, Imbue, Rune fusion
- Boons, gates and settlement: clear, retreat and wipe receipts, the daily farm cap
- Idle: the Inn, Quick Nap, expeditions
- Store: offer catalog and limits, Moment offers, Gem Vault and Rebate, Growth Funds, passes, Comfort Club, ad cap
- Quests and achievements, Daily Boss, Tactics presets, the async PvP duel contract

## Rules

- **Host-free Zig:** std and GabKit only. No SDL, platform SDK, I/O or clock reads; the host passes time in. RNG is
  GabKit's `Rng`, one named stream per system.
- **Pure operations** over `(config, state, input, Rng)`, so the server verifier runs the same code.
- **One grant path:** every currency, stack and flag change goes through `grant`, with a ledger row and a receipt
  `[{kind, id, amount}]`.
- **Earned is derived:** unlocks are computed from career facts, never stored as flags.
- A change to the standard, a shared rule or a schema needs both games to agree, and both games' economy-model checks
  to pass.
- Package-owned save schemas are a persisted format: proposed in [docs/save-proposal.md](docs/save-proposal.md), not
  shipped until the owner signs off.

## Build

Zig 0.17.1, with GabKit checked out at `../gabkit`. The GabKit dependency is a path, so for now a game must consume
this package as a path dependency checked out beside GabKit, and both must point at the same GabKit checkout. A
pinned hash dependency replaces this before a release build.

```bash
zig build test --summary all   # unit tests, plus the bake over tests/fixtures against its golden deviation list
```

A game resolves its economy in its own `build.zig`:

```zig
const f2p = b.dependency("gabkit_f2p", .{});
const econ = @import("gabkit_f2p").addEconomy(b, f2p, .{
    .overrides = b.path("content/economy.overrides.json"),
    .manifest = b.path("content/manifest.json"),
});
// econ.resolved: load at run time with f2p.standard.load; econ.deviations: the Markdown deviation list.
```

## Design sources

- The agreed brief: `docs/f2p-extension-brief.md` in `gabins123/resss03`
- resss02: `docs/resss02-design.md` and `docs/resss02-technical.md` (T20) in `gabins123/resss-02`
- dsq-f2p: `docs/DESIGN.md` §16 in `gabins123/resss03`
