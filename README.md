# gabkit-f2p-extension

Shared free-to-play meta systems for games built on [GabKit](https://github.com/gabins123): **resss02** and
**resss03 (dsq-f2p)**. It is game-side code that sits next to GabKit, not inside it.

**Status:** empty. No code until a game starts its meta work.

## Scope

The package holds the **rules, schemas and code** both games share:

- Heroes: XP and level, Rank 1–10 caps, Shards and Essence, the 3-branch skill tree with free respec, Bond
- Recruit: featured pity that carries over between banners, duplicates, ten-recruit guarantees
- Gear: item schema, rarities, tiers, affix ranges, sockets, Rune fusion
- Forge: Upgrade with the failure-only Bonus guarantee, Salvage, Reroll, Transfer, Imbue (never breaks or downgrades)
- Boons and gates: temporary boon schema and tags, gate reward preview, run settlement and receipts
- Store: offer and checkout rules, Growth Fund, passes, Comfort Club, ad caps, Gear Chest counter
- Idle: Inn offline rewards, Quick Nap, expeditions

## Rules

- **Every balance number is a per-game table:** costs, odds, Bonus progress, XP and rank curves, and pack contents
  and prices. The package defines the table schemas; each game ships its own values.
- Each game keeps its own wallets, inventories and live catalog. Combat stays in the game and reaches the package
  only through tag queries, encounter checkpoints and stage outcomes.
- A change to a shared rule or schema needs both games to agree.
- No SDL or platform SDK imports. RNG is GabKit's `Rng`.

## Design sources

- resss02: `docs/resss02-design.md` and `docs/resss02-technical.md` (T20) in `gabins123/resss-02`
- dsq-f2p: `docs/DESIGN.md` §16 in `gabins123/resss03`
