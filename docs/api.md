# Grant path

`f2p.econ` (`src/econ/`). Every currency, stack and flag change goes through these functions.

- **Each call is atomic:** the whole bundle is checked against the running state first, then committed. On an error,
  nothing changes and no ledger row is written.
- **Lines are evaluated in order.** The same flag granted twice in one bundle reports the second line as
  `already_owned`, in `preview` and in `apply`.
- **No allocation:** once the `Account` is initialized, no call allocates.

## Vocabulary

A receipt line is `{kind, id, amount}`. On the wire, `kind` is its tag name. Tags are append-only.

| Kind | Holding | id |
| --- | --- | --- |
| `currency` | wallet | `Currency`: gold, materials, essence, scrolls, gems |
| `hero_xp` | stack | 0 (the spendable XP pool) |
| `shards` | stack | hero or track item (one id space, [track.md](track.md)) |
| `runes` | stack | rune |
| `token` | stack | token: skips, event tokens, pass points, tier skips, selectors, Tactics cards |
| `decor` | stack | decor piece (it carries Comfort for the Inn hook) |
| `hero` | flag | hero |
| `cosmetic` | flag | cosmetic |
| `entitlement` | flag | Comfort Club, Loadout Expansion, Growth Funds, pass tracks |
| `gear` | instance | item uid; the body travels in `Receipt.items` (see [Gear](#gear)) |

- **Amounts:**
  - stack and wallet grants are > 0;
  - a flag line is +1 to grant or −1 to revoke (a refund);
  - spends take positive amounts, and the receipt records them as negative.
- **Outcome:** each receipt line and ledger row carries one:
  - `applied`;
  - `already_owned`: a flag grant for something owned, delta 0;
  - `not_owned`: a revoke of something not owned, delta 0;
  - `overflowed`: a gear grant that found the inventory full and went to the overflow box.

## Calls

```zig
grant.apply(acct, ctx, bundle, src, &receipt) Error!void
grant.preview(acct, ctx, bundle, outcomes) Error!void          // pure; same order and errors as apply
grant.spend(acct, ctx, cost, src, &receipt) Error!void
grant.exchange(acct, ctx, cost, gain, src, &receipt) Error!void // one commit; gain evaluated after cost
grant.open(acct, ctx, token_id, gain, src, &receipt) Error!void // spend 1 token + grant the chosen lines
grant.applyItems / previewItems / exchangeItems(..., items, ...) // the same, with gear bodies
grant.applyServer(acct, &server_receipt, &receipt) !ServerApply // .applied | .already_applied; error.Gap
grant.syncPremium(acct, balance) void                          // Gem mirror from the server; may be negative
```

- **`RulesId`:** `{ standard, hash }`. `standard` is the preset version (0 for a config naming none), and `hash`
  identifies the rules; the default `{0, 0}` means unset. Never pick a preset file for replay from `standard`
  alone: a config naming preset N may differ from it everywhere.
- **`Ctx`:** `{ authority: .client | .server, rules: RulesId }`. With client authority, any Gem line is
  `ServerAuthoritative`. The server verifier runs the same calls with `.server`.
- **Duplicates:** the caller converts duplicates before granting. It runs `preview`, swaps each `already_owned` line
  for its conversion (Gems at the pack rate for a racing purchase; content duplicate Shards for recruits and
  milestones), then calls `apply` once.
- **Server receipts** apply exactly once, in order:
  - `server_seq == acct.server_seq + 1` applies the receipt;
  - a seq at or below the current one returns `already_applied` with no change. This is not a failure: an IAP
    duplicate returns its original receipt and lands here;
  - a gap returns `error.Gap`, and the caller refetches from `acct.server_seq + 1`.

  Server lines are signed, and lines with amount 0 change nothing. `out` may alias the receipt. More than 64 lines is
  `TooManyLines`.

  The server has already committed the receipt, so a refusal blocks every later receipt until it is fixed:
  - `CapacityExceeded`: grow the account (`Account.grow`) and retry;
  - `Insufficient` on a client-owned stack: a state divergence to report and resync.

  The Gem mirror never refuses a server line: it follows the server, even below zero.
- **Selectors:** the token's content row names its choice set. The choice set never changes once the token id ships;
  a changed set gets a new id.
- **Errors:**
  - `InvalidLine`: a bad amount, or a bad currency or `hero_xp` id;
  - `Insufficient`;
  - `Overflow`;
  - `ServerAuthoritative`;
  - `CapacityExceeded`: a stack or flag table is full. The check uses peak occupancy in line order;
  - `Unsupported`: unused since gear landed, kept for the contract;
  - `InvalidItem`: a gear line without its body, a body without its line, a uid in the wrong range or already
    held, or more than 32 bodies;
  - `TooManyLines`: more than 64 lines.

## Gear

- **Lines:** `{gear, uid, +1}` grants the item whose body is in `items` (one body per line, no extras); `{gear, uid,
  -1}` removes it (Salvage, a refund). A `-1` for an item not held is `not_owned`.
- **Uids:** client grants use `Account.mintUid` (a persisted counter, so the verifier replays the same uids);
  server receipts use uids with `gear.server_uid_bit` set. Under client authority a server-range uid is refused, and
  in `applyServer` a client-range one is.
- **Bodies:** `Receipt.items` holds up to `max_receipt_items` (32) bodies, in line order, so a run settlement or an
  offline claim fits one receipt.
- **Overflow box:** loot is never lost. A `+1` that finds the inventory full goes to the box (`overflowed`); only a
  full box is `CapacityExceeded`. A purchase flow refuses checkout when `previewItems` shows `overflowed`.
  `forge.claimOverflow` moves an item back. Box size is content.
- **Bodies are checked:** at most 6 affixes and 3 sockets, unused sockets empty, `transferred <= level`, not
  equipped, uid not 0; otherwise `InvalidItem`. A client uid must already be minted (`< next_uid`).
- **Revoking socketed gear:** under server authority the grant first adds a `{runes, id, +1}` line per filled
  socket, then removes the item, in one receipt (nothing earned is taken). A signed server receipt already carries
  those lines, so `applyServer` does not add them again. A client `-1` of socketed gear is `InvalidItem`.
  `preview` reports outcomes for the caller's lines only.
- `items` may alias `out.item_buf` (the grant copies the bodies first).
- A bundle has at most one line per item uid (`InvalidItem` otherwise).

## Account and ledger

- **`Account.init(gpa, .{ .stacks, .flags, .gear, .overflow })`** sizes the sorted stack, flag, gear and overflow
  tables from content counts.
- **`Account.grow(gpa, cap)`** raises capacity after a content update, at a load boundary, never inside an
  operation.
- **`balance(kind, id)`** returns the wallet balance, the stack count, or 1/0 for a flag.
- **`Ledger`** is a ring holding the last 500 rows `{seq, source, kind, id, delta, after, outcome}`, one per receipt
  line. `seq` is local and never reused. Per (kind, id), the deltas sum to the balance change; the randomized test
  checks this.

## RNG streams

`f2p.streamRng(master_seed, stream)`, with streams loot, forge, recruit, gear_banner, offline and duel. Each stream
is derived through SplitMix from the seed and the stream tag, so one system's draws never shift another's. The tags
and the derivation are part of the replay contract.
