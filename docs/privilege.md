# Timed privileges

Retention step 12, the primitive only. Code: `src/privilege.zig`. No standard keys, no v1 values, and no offer sells a
timed privilege; neither game has one. Agreed by both sessions on 2026-11-25.

## The table

A privilege is an entitlement held until `expires_at` (exclusive), in a table of `{ entitlement, expires_at }` rows
beside the account's flags. The flags, the store's `Owned` rule and the per-season pass entitlement are unchanged. A
permanent entitlement stays a flag: Comfort Club may become a permanent privilege with its existing hooks
(`comfort_club_cap_hours`, `comfort_club_slots`) and no stipend, and it needs nothing here.

| Call | Does | Errors |
| --- | --- | --- |
| `extend(entitlement, seconds, now, op)` | adds `seconds` from the current end while active, from `now` once lapsed; returns the new end | `ServerAuthoritative`, `AlreadyApplied`, `InvalidLength`, `CapacityExceeded`, `Overflow` |
| `revoke(entitlement, now, op)` | ends it now (a refund or chargeback) | `ServerAuthoritative`, `AlreadyApplied`, `NotHeld` |
| `active(entitlement, now)`, `expiry(entitlement)` | reads | |
| `holds(acct, table, entitlement, now)` | a permanent flag or an active privilege | |

- **Server-written:** each change carries the server's increasing operation id (`last_op`), so a retried change never
  applies twice. The server applies a player's operations in id order.
- **Storage:** caller-owned rows, sized by the caller; no allocation. A full table reuses a lapsed row and refuses
  only when every row is active.

## Stipends

No stipend in v1. If one ever exists, `owedDays(last_paid_day, now, expires_at)` gives the UTC days to mail: every day
after the last paid one up to today, never past the privilege's last held day. A missed day is mailed, never lost, and
nothing pays past the end date. Stipend values would be a model-checked standard change inside the free budget, which
both games currently rule out (no monthly cards).
