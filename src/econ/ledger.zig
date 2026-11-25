//! Bounded local ledger: the last `capacity` changes, one row per receipt line. `grant` is its only writer.
//! It feeds bug reports, the "where did my gold go" flow and the test invariant: per (kind, id), the deltas of the
//! rows still held sum to the balance change over that span.

const std = @import("std");
const types = @import("types.zig");

pub const capacity = 500;

pub const Row = struct {
    /// Local, monotonic from 1; never reused.
    seq: u64,
    source: types.Source,
    kind: types.Kind,
    id: u32,
    delta: i64,
    /// Balance after the change (1/0 for a flag).
    after: i64,
    outcome: types.Outcome,
};

pub const Ledger = struct {
    rows: [capacity]Row = undefined,
    /// Index of the oldest row.
    head: u16 = 0,
    len: u16 = 0,
    next_seq: u64 = 1,

    pub fn append(self: *Ledger, row: Row) void {
        var r = row;
        r.seq = self.next_seq;
        self.next_seq += 1;
        if (self.len < capacity) {
            self.rows[(self.head + self.len) % capacity] = r;
            self.len += 1;
        } else {
            self.rows[self.head] = r;
            self.head = (self.head + 1) % capacity;
        }
    }

    /// Row `i` counted from the oldest held row.
    pub fn at(self: *const Ledger, i: usize) Row {
        std.debug.assert(i < self.len);
        return self.rows[(self.head + i) % capacity];
    }

    pub fn last(self: *const Ledger) ?Row {
        return if (self.len == 0) null else self.at(self.len - 1);
    }
};

test "ring keeps the newest rows and monotonic seq" {
    var l: Ledger = .{};
    for (0..capacity + 3) |i| l.append(.{
        .seq = 0,
        .source = .{ .tag = .quest },
        .kind = .currency,
        .id = 0,
        .delta = @intCast(i),
        .after = 0,
        .outcome = .applied,
    });
    try std.testing.expectEqual(@as(u16, capacity), l.len);
    try std.testing.expectEqual(@as(u64, 4), l.at(0).seq);
    try std.testing.expectEqual(@as(i64, 3), l.at(0).delta);
    try std.testing.expectEqual(@as(u64, capacity + 3), l.last().?.seq);
}
