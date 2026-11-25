# Package save modules: proposal

**Status: blocked.** These are persisted formats and need the owner's sign-off before they are implemented (brief
§10). Until then, `Account` is in-memory only, and each game keeps its own save code.

The proposal uses GabKit save format v1 (`docs/formats/save.md` in GabKit). A game embeds the package's modules in
its slot document beside its own modules and commits their shape lock in its own `save_schema.lock.json`.

## `f2p.account` v1

```json
{
  "wallet": { "gold": 0, "materials": 0, "essence": 0, "scrolls": 0 },
  "stacks": [ ["shards", 7, 20], ["token", 40, 1] ],
  "flags": [ ["hero", 7], ["entitlement", 2] ],
  "server_seq": 0
}
```

- **Gems are not saved.** The mirror comes from the server at boot (`syncPremium`), following the RemoteWins rule.
- **Stacks and flags** are saved as `[kind, id, …]` rows sorted by key, with the kind as its tag name. A stack row
  ends with its count, which may be 0.
- **Load checks:** the module refuses a negative count, a duplicate key, an unknown kind or a currency id out of range
  (`CorruptData`, through the game's semantic validation on load).

## `f2p.ledger` v1

The last 500 rows, oldest first: `[seq, source_tag, source_ref, kind, id, delta, after, outcome]`, plus `next_seq`. It
is local only, for support and bug reports.

## Gear

- **Inventory and overflow box:** two lists of item rows sorted by uid: `uid, def, slot, rarity, tier, ascension, level,
  bonus, rerolls, transferred, set, power, locked, affixes [[id, value]…], socket_count, sockets [rune|null…], hero`.
- **`power`:** the definition's unique power id or null (dsq Legendary and Mythic), held outside the affixes so no
  reroll reaches it ([content.md](content.md)); proposed 2026-11-25 with dsq's gear content.
- **`ascension`:** reserved, always 0 in v1 (0 stages). A growth stage above the rarity, separate from Tier I–V;
  stages come only with values signed by both owners (agreed by both design sessions 2026-11-25,
  [meta-layer-proposal.md](meta-layer-proposal.md)). Reserving it now avoids a save-format version later.
- **Rune ids:** stack ids are `type << 8 | level` (levels 1..`forge.rune_fusion.max_level`); socket entries use
  the same id.
- **`next_uid`:** the client uid counter. It never goes back, so a replay mints the same uids.
- **Load checks:** a uid in both lists or twice in one, a level above the row count, `transferred > level`, a bonus
  above the bar, more than 6 affixes or 3 sockets, an `ascension` above the standard's stage count, or a client uid at or above `next_uid`, is `CorruptData`.

## Idle and settlement

- **Clock:** `last` (seconds).
- **Carry:** four e4 remainders (Gold, Hero XP, Materials, Essence), each below 10000.
- **Inn:** `mark`, `rate {s, bonus_pct}`, `banked_e4[4]`, `banked_s`.
- **Quick Nap and ads:** `{day, used}` each.
- **Expeditions:** per slot `{active, start, hours, s, signal, rune}`; `day`, `hours_started[slot]`, `signal_week`,
  `signal_used`.
- **Farm:** `day`, `used_mmin[3]`, `stage_mask` (u64, a bit per chapter), `last_attempt`.
- **Load checks:** a carry at or above 10000, `banked_s` above the Comfort Club cap, a trip length not in the
  standard, or a used count above its daily limit is `CorruptData`.

## Allowances and quests

- **Allowances:** per allowance `{period, free_used, ad_used, last_attempt}` ([calendar.md](calendar.md)). Scored
  allowances live on the server, which spends them when it issues the attempt seed.
- **Quest sets:** per set `{period, progress[16], claimed, owed[8], claims[8]}` ([quests.md](quests.md)). `progress`
  is indexed by task position, so content appends tasks and never reorders them. `claims` is lifetime and never
  decreases: it carries the opening bonus count.
- **Load checks:** a used count above its allowance, `claimed` bits past the set's milestones, `progress` above a
  task's target, or `owed`/`claims` on a milestone the set does not have is `CorruptData`.

## Passes and login calendar

- **Per pass:** `{period, points, claimed[4], chests}` ([pass.md](pass.md)); per login calendar `{last_day, count}`.
- **Load checks:** `claimed` bits past the pass's tiers, or `points` above what the period's sources could earn, is
  `CorruptData`.

## Events

- **Per event:** `{event, bought[32], closed, banded}` ([event.md](event.md)).
- **Load checks:** `bought` above a row's limit is `CorruptData`.

## Upgrade tracks

- **Per item** (each owned hero; a pet or mount on a standard track): `{level, rank, paid[4], shards_paid,
  essence_paid}` ([track.md](track.md)).
- **Load checks** (each `CorruptData`): `level` or `rank` of 0; `level` above the rank's cap or `max_level`; `rank`
  above the track's ranks; a negative `paid`; `paid[k]` above `levelCost(1, level)[k]`; or `shards_paid +
  essence_paid` other than `rankUnits(1, rank)`. The last two keep a reset from refunding more than was paid.

## Timed privileges (server state)

- **Per account:** the privilege table `{entitlement, expires_at}` rows and `last_op` ([privilege.md](privilege.md)).
  The row count is the game's choice.
- **Load checks:** more rows in use than the table holds, or one entitlement in two rows, is `CorruptData`.

## Duels and guild goals (server state)

- **Per player:** duels `{result, day, wins, week, season, best, framed, banded}`; per guild goal `{period, paid}`
  ([ladder.md](ladder.md)). Rating is the server's.
- **Load checks:** `wins` above `daily_wins.count`, `best` above the league count, or `paid` bits past the goal's
  thresholds is `CorruptData`.

## Daily Boss (server state)

- **Per player:** `{participated, paid, closed, week, week_days, titled}` ([daily-boss.md](daily-boss.md)); `paid` is
  the 8-day participation window behind `participated`.
- **Load checks:** `closed` or `participated` after the current day, or `week_days` above 7, is `CorruptData`.

## Store (server state)

The server owns these; the client keeps no copy that it merges.

- **Purchase counts:** per `(offer_id, period)`, the `store.period` key.
- **Gem pack doubles:** `PackFirsts.mask` (u64, a bit per pack index).
- **Growth Funds:** per fund `FundClaims{premium, basic}` (u64 masks) beside the owned entitlements.
- **Vault:** `{gems, day, filled_today}`.
- **Pushed offers:** `{day, shown[2], quiet_from, positive_since}` and the dismissed ids.
- **Load checks:** a Vault above its cap or a fill above the ceiling, a claim bit past the fund's milestones, or a
  shown count above its daily limit is `CorruptData`.

## Banner pity

`{ "recruit": { "since": 0, "guaranteed": false }, "gear": { "since": 0, "guaranteed": false } }`, part of
`f2p.account`. A `since` at or above the standard's pity is refused at load (`CorruptData`).

## RNG stream state

Per profile:

- the master seed;
- for each stream in use, its 32-byte `Rng.save()` state as hex, keyed by stream name.

An attempt-scoped stream (an expedition, a scored run) draws its seed at start and saves it with the attempt. That
way, the preview equals the claim.

## Growing the tables when content grows

resss02 adds about 2 heroes a month, so content counts rise across updates. Capacity is not saved:

1. At load, the game computes capacity from the current content counts: heroes, runes, tokens and decor for stacks,
   and heroes, cosmetics and entitlements for flags. It adds headroom for one content update.
2. It calls `Account.init` with `max(saved rows, content capacity)`, then inserts the saved rows.
3. **Growing after a live content update while the game runs** is `Account.grow(gpa, cap)`, which is already built
   (it isn't a format). It allocates new tables, copies the sorted rows and frees the old tables. It runs at a
   content-load boundary, never inside an operation.
4. **A saved row for an id the current content doesn't know** is kept, not dropped. The game may still be on older
   content than the save. The row is ignored by systems until the content knows its id.

## Open questions for sign-off

1. Should a ledger row carry the receipt's `RulesId` for support use? That adds 10 bytes per row.
2. Should account and ledger be one module or two? This proposal uses two, so that a ledger format change never bumps
   the account module.
