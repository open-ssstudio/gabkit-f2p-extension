# gabkit-f2p-extension agent guide

Rules for agents working on this package. Claude Code reads this through `CLAUDE.md`. The machine-wide doctrine
still applies.

## Sources of truth

| Fact | Owner |
|---|---|
| Agreed design: direction, layers, systems, API order | `docs/f2p-extension-brief.md` in `~/ws/resss03` (read-only here) |
| Config layers, override file, open keys, bake checks | `docs/config.md` |
| Grant path, receipts, ledger, server receipts | `docs/api.md` |
| Banner rules, pity, the 50:50, live featured items | `docs/banner.md` |
| Forge rules, gear actions, Salvage refund | `docs/forge.md` |
| Inn, Quick Nap, ads, expeditions, settlement, farm cap | `docs/idle-and-settlement.md` |
| Store offers, limits, Growth Funds, Vault, rebate, pushed offers, catalog guardrails | `docs/store.md` |
| Economy model port, content shape, parity rules, assertions | `docs/model.md` |
| Proposed save modules (blocked on owner sign-off) | hub spec `product/save-proposal.md` (`tsh sync` → `.specs/`) |
| Retention layer design and order, steps 6–12 (agreed 2026-11-25) | hub spec `product/meta-layer-proposal.md` (`tsh sync` → `.specs/`) |
| Limit periods, season calendar, daily allowances | `docs/calendar.md` |
| Quests, achievements, activity tracks, task lists | `docs/quests.md` |
| Daily Boss participation, score tiers, weekly title | `docs/daily-boss.md` |
| Passes, login calendar, wheel | `docs/pass.md` |
| Events, event shop, leftovers, rank bands | `docs/event.md` |
| Duel ladder, weekly brackets, guild goals | `docs/ladder.md` |
| Upgrade tracks (heroes included), catch-up | `docs/track.md` |
| Timed privileges (step 12 primitive) | `docs/privilege.md` |
| Player-protection bounds (both routes, load, live) | `docs/bounds.md` |
| Integrating a game: build, load, authority per call, persisted state | `docs/integration.md` |
| Game content checks: heroes, gear rules, affix pools, sets, starter gear | `docs/content.md` |
| Economy shape and rules (the standard) | `src/standard/schema.zig`; preset values in `standard/economy/v<N>.json` |

If a doc disagrees with the code, the code wins; fix the doc in the same change.

## Layout

| Path | What |
|---|---|
| `src/` | Module `f2p` (std + GabKit only): `econ/` grant path and gear, `banner.zig`, `forge.zig`, `idle.zig`, `settle.zig`, `store.zig`, `calendar.zig`, `quests.zig`, `daily_boss.zig`, `pass.zig`, `login.zig`, `event.zig`, `duel.zig`, `ladder.zig`, `track.zig`, `privilege.zig`, `content.zig`, `standard/` schema, resolver, loader, live layer, player-protection bounds, `rng_streams.zig` |
| `standard/economy/` | One values file per standard version (v1 is edited in place until launch) |
| `tools/f2p-bake/` | The bake CLI. The two tools are the only code here that does I/O |
| `tools/f2p-model/` | The economy model (host tool, port of resss03's `economy_model.py`); never part of `f2p` |
| `tests/fixtures/` | Override and manifest fixtures, the golden deviation list, model content (`<game>.model.json`), game content (`<game>.content.json`, [content.md](docs/content.md)) a game-owned config (`sample.config.json`, golden `sample.deviations.md`), and the model golden `dsq.model.md` (the reference script's output) |

## Rules

- **Two design sessions own the design:** resss03-6d (dsq-f2p) and idle-001-ca (resss02). Send questions and
  `assumed:`/`blocked:` items to both. A change to the standard needs both to agree.
- **Persisted and wire contracts:** enum tags in `econ/types.zig` and `rng_streams.zig` are append-only. Until launch
  (owner 2026-11-25) `standard/economy/v1.json` holds prototype values and is edited in place: the rules hash moves
  with it, the golden hashes and fixtures are updated in the same change, and saves are throwaway. After launch a
  published standard file is never edited; a retune is a new version.
- **Blocked:** no package-owned save module ships until the owner signs off.
- Zero allocation in operations once an `Account` is initialized; allocation happens only at load.
- Expected failures are error returns; assertions are for internal invariants.
- Commit only when the owner asks. One-line commit messages.

## Verify

```bash
zig build test --summary all
zig build model-check      # after any standard change; a stub game prints UNCHECKED, not a pass
```
