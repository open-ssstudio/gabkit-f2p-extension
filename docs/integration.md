# Integrating the package

How a game builds on `f2p`. It is written for dsq's first slice (DESIGN §15, "Prototype scope": one shoreline, one
12-round stage, five heroes, no server, no real-money checkout), and it applies to any client. Each system's rules
live in its own doc; this page covers wiring, authority and state.

## 1. Depend and bake

```zig
// build.zig.zon: a local checkout while both repos change together; pin a commit once the game has history.
.dependencies = .{ .gabkit_f2p = .{ .path = "../gabkit-f2p-extension" } },

// build.zig
const f2p_dep = b.dependency("gabkit_f2p", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("f2p", f2p_dep.module("f2p"));
const econ = @import("gabkit_f2p").addEconomy(b, f2p_dep, .{
    .overrides = b.path("economy/dsq.overrides.json"), // { "game": "dsq", "standard": 1, "overrides": {} }
    // or .config = b.path("economy/x.config.json"),   // a whole economy the game owns (docs/config.md)
    .content = b.path("economy/dsq.content.json"),     // heroes, gear rules, affix pools, sets (docs/content.md)
    // .catalog = b.path("economy/dsq.catalog.json"),  // offers and pools, once dsq has them
});
// Embed the resolved file through a generated module (the package's own tests do the same).
const wf = b.addWriteFiles();
_ = wf.addCopyFile(econ.resolved, "economy.resolved.json");
exe.root_module.addAnonymousImport("economy", .{
    .root_source_file = wf.add("economy.zig", "pub const json = @embedFile(\"economy.resolved.json\");\n"),
});
```

The bake runs at build time on the host. It resolves the pinned preset (`standard/economy/v1.json`) with the
override file, or reads the game-owned config, checks every value rule, and fails the build with the reason on any violation. Its outputs are
`economy.resolved.json`, which the game ships, and `deviations.md`, which goes in the game's design docs. dsq has no
overrides: its file is `tests/fixtures/dsq.overrides.json`. See [config.md](config.md).

## 2. Load at start-up

```zig
const f2p = @import("f2p");
var loaded = try f2p.standard.load(gpa, @import("economy").json); // checks the rules hash and value rules
defer loaded.deinit();
const e = loaded.economy(); // *const Economy, read-only for the session

var acct = try f2p.econ.Account.init(gpa, .{ .stacks = 64, .flags = 64, .gear = 200, .overflow = 50 });
defer acct.deinit(gpa);

const client: f2p.econ.Ctx = .{ .authority = .client, .rules = loaded.rules };
```

Allocation happens only here, at load. Every operation after `Account.init` is allocation-free. `Account.grow`
raises a capacity when an operation returns `CapacityExceeded`.

- **The rules id:** every receipt carries `ctx.rules`, which is `{ standard, hash }` from `load` (`standard` is the
  preset, 0 for a config that names none). Build the `Ctx`
  from `loaded.rules` once and pass it to every call, so a receipt always names the rules that produced it.
- **The live layer** (`f2p.standard.live`): server-sent ad caps and banner featured items. A client with no server
  never applies it.

## 3. The slice's calls

**Authority:** "client" runs on the game client. "Either" runs on the client or the server verifier, which runs the
same code. "Server" refuses a client `Ctx` with `ServerAuthoritative`.

| Slice need | Call | Authority | State it changes |
| --- | --- | --- | --- |
| Run settlement (12-round stage) | `settle.settle(e, &farm, &carry, run, &acct, ctx, now, &out)` | either | `Farm`, `Carry`, `Account` |
| Inn claim | `idle.claimInn(e, &inn, &carry, comfort_club, &acct, ctx, now, &out)` | either | `Inn`, `Carry`, `Account` |
| Inn display | `inn.preview(&e.inn, comfort_club, now)`, `idle.innCapSeconds` | pure | none |
| Inn rate change (new progress index S) | `inn.checkpoint(&e.inn, comfort_club, now, rate)` | pure | `Inn` |
| Rank-cap preview | `const t = loaded.heroTrack()`, then `track.cap`, `track.levelCost`, `track.rankUnits` | pure | none |
| Hero level-up / rank-up | `track.levelUp(&t, &st, hero, to, ...)`, `track.rankUp(&t, &st, hero, to, shards, essence, ...)` | either | `track.State`, `Account` |
| Skill points | `track.skillPoints(level, 4, 15)` | pure | none |
| Forge Upgrade with Bonus progress | `forge.upgrade(&e.forge, &acct, ctx, uid, &forge_rng, src, &out)`; the result has `bonus` | either | item in `Account` |
| Forge Reroll / Transfer / Salvage / Imbue | `forge.reroll` (pool from `content.scaledPool`), `forge.transfer`, `forge.salvage`, `forge.imbue` (sets from `content.eligibleSets`) | either | item, `Account` |
| Equip (starter gear) | `forge.equip(&acct, uid, hero)` | either (no grant) | item in `Account` |

**Outside the package:** the skill-branch respec is free outside a run and moves no currency, so the game owns it
and only reads `skillPoints`. Gear stats for the starter comparison are content, and so is the comparison UI; the starter pieces' affixes come
from `content.starter_gear`. Load the content file at run time with `f2p.content.load(gpa, bytes, e, &why)`, which runs the bake's checks
against the loaded economy ([content.md](content.md)).

**RNG:** derive each system's generator (`f2p.Rng`) from the profile seed with `f2p.streamRng(seed, .forge)` (likewise `.loot`
for drops). Streams are independent, so a Forge roll never shifts a loot roll. Persist the generator state with the
profile.

**Not in the slice, server-only:**
- any Gem line in a grant (`grant.apply` refuses one from the client);
- `store.purchase`;
- a Gem-priced `idle.quickNap`;
- `duel.win`, `duel.rollover`, `duel.seasonEnd`;
- `event.payBand`;
- `ladder.payChests`;
- `privilege.extend`, `privilege.revoke`.

The Daily Boss and Ranked Heat are server-side by design (DESIGN §5).

### A prototype with no server

Build one `Ctx` with `.authority = .client` and never construct a `.server` one in game code. Every slice call
accepts it, and every server-only call refuses it at runtime. A debug tool that needs a server call (granting test
Gems, say) belongs behind a build option that is off in shipped builds:

```zig
fn devServer(rules: f2p.econ.types.RulesId) f2p.econ.Ctx {
    if (!build_options.dev_server) @compileError("devServer is a debug tool; enable -Ddev_server");
    return .{ .authority = .server, .rules = rules };
}
```

## 4. What the game persists

Save formats are not package-owned yet: they wait on owner sign-off (the hub spec `product/save-proposal.md`). Until
then the game stores these caller-owned states itself, and prototype saves are disposable.

| State | Holds |
| --- | --- |
| `Account` | wallet, stacks, flags, gear inventory and overflow box, `next_uid`, `server_seq`, the ledger ring |
| `idle.Inn`, `idle.Carry` | Inn segment and bank; fractional carry shared by Inn, settlement and trips |
| `settle.Farm` | the day's farm-cap use, farm-stage mask, `last_attempt` (the settlement retry key) |
| `track.State` per owned hero | `{ level, rank, paid, shards_paid, essence_paid }` |
| RNG stream states | per stream, so replays draw the same values |
| The rules id | `loaded.rules` of the economy the save was written under |

- **Receipts:** each operation fills one `Receipt` with its lines, `source` `{ tag, ref }` and `rules`. A campaign
  attempt settles from its receipt plus the seed, rules version, loadout hash and journal (DESIGN §5 Authority). Keep
  the receipt with the attempt journal so a future verifier can replay it.
- **Retries:** settlement is keyed by `Run.attempt`, which must be above `Farm.last_attempt`, so a retried settlement
  is `AlreadySettled`. Track upgrades are keyed by their target level or rank, so a retry is `NothingToDo`. State is
  written only after the grant succeeds, so a refused call leaves everything unchanged.
- **Load:** a save written under different rules (another `rules.hash`) is the game's migration decision; the
  package does not migrate.
