# Quests, achievements and task lists

`f2p.quests` (`src/quests.zig`). Brief §5.7, step 7 of the retention layer (the hub spec `product/meta-layer-proposal.md`).

## Who owns what

- **The standard** (`economy.quests.sets`): each set's cadence and its milestone rewards. The rewards count toward
  the shared free budget, so they are standard values and the economy model reads them.
- **Content:** the counters, and each set's tasks (a target on a counter, worth some points), plus unlock
  predicates.
- **The game:** records progress from settled receipts or unique attempt records, so a retried settlement never
  counts twice.

## Standard sets

A set is `{ id, reset, window_days?, milestones }`:
- **`reset`:** a period ([calendar.md](calendar.md)), or `once` for achievements and task lists.
- **`window_days`:** progress counts only for this many days from install (a 7-day task list). Claims still pay
  after it closes.
- **`window_from: return`, `return_gap_days`:** a comeback task list. It opens for `window_days` from the player's
  latest return (`Facts.returned_at`, set when `isReturn` holds), needs `reset: once`, and each return is a new
  period. See [track.md](track.md#catch-up).
- **Milestones:** 1..8, with ascending `points` and a `reward` of 1..8 currency or stack lines (no holes). A set's
  rewards and bonuses together name at most 64 distinct (kind, id) pairs, so a claim of every milestone fits one
  receipt.
- **Sets are append-only within a standard line:** a receipt's `Source.ref` is the set's index.
- **`opening: { count, bonus }`:** the first `count` claims of a milestone per account also pay `bonus`. The count is
  lifetime, so a calendar reset never restores the opening completions or pays the opening contract twice.

v1 holds dsq's two sets (DESIGN §12 and §14):

| Set | Reset | Milestone | Reward | Opening |
| --- | --- | --- | --- | --- |
| `daily_orders` | `per_day` | 3 points (any three of four) | 400 Gold, 80 Hero XP, 15 Materials, 4 Essence, 1 Scroll | +7 Scrolls for the first 7 |
| `weekly_contract` | `per_week` | 3 points | 1,200 Gold, 120 Hero XP, 25 Materials, 8 Essence, 6 Scrolls, 60 Gems | +8 Scrolls once |

An activity chest ladder (20/40/60/80/100 points) is one set with five milestones. resss02 adds its own sets when its
quest content starts, inside the shared free budget.

## Content

- **Counters** `{ name, paid }`. `paid` marks purchases and Gem spend.
- **Tasks** `{ counter, target, points = 1 }`, given per set as `{ set, tasks }`.
- **`Content.validate`** (content bake, `InvalidQuests`): each row names a standard set once; it has 1..16 tasks on
  known counters; **no task counts a paid counter**; targets and points are positive; and the tasks' points can reach
  the last milestone.

## Calls

- **`SetState.record(set, tasks, counter, amount, facts)`** adds to every task on that counter, capped at its target,
  while the set is open (unlocked, inside its window). It returns whether anything moved.
- **`points`** and **`claimable`** (a milestone mask) read the current period only. **`due`** (per-milestone counts)
  and **`hasClaim`** also include what is owed from ended periods; the claim button reads them.
- **`claim(quests, set, tasks, state, facts, acct, ctx, out)`** pays, in one receipt (`Source{ .quest, set }`) merged
  per (kind, id), every reached and unclaimed milestone of the current period plus every milestone owed from an
  ended period, each with its opening bonus while one is due. If nothing is due it returns `NothingToClaim`. A reward
  with Gems (the weekly contract) needs server authority. The state is written only after the grant succeeds. It
  returns the milestone payments made, owed ones included, which is what pass points count ([pass.md](pass.md)).
- **Nothing earned is lost:** when a period ends, its reached but unclaimed milestones move to `owed`, and the next
  claim pays them.

## State

`{ period, progress[16], claimed, owed[8], claims[8] }`. It is caller-owned and persisted later (save sign-off
pending; proposed in the hub spec `product/save-proposal.md`). `claims` is lifetime and carries the opening count.
`progress` is indexed by task position, so content never reorders a set's tasks; it appends.

## Trust

Task progress lives in the local save, so an edited save can complete a set's tasks without playing them.
- **The bound:** a set pays each milestone at most once per period (once per account for `once`), so a cheat gains at
  most the set's own planned reward: for v1, the weekly contract's 60 Gems a week. It never gains more than an honest
  player who does every task.
- **Gem-paying sets:** the claim already needs server authority (the grant path refuses Gems on the client). Once the
  server verifies the receipts behind a counter, a Gem-paying set's progress counts only receipts the server has
  accepted (by `server_seq`), not the client's own count. This holds for every reset, `once` included (achievements may pay Gems).
- **`per_event` and `per_season` keys come from the caller's scope.** For a Gem-paying set the server supplies them
  from its own calendar, so a forged event id cannot open a fresh period.
