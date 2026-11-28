//! Account state the grant path writes: the wallet, counted stacks and owned flags, the ledger and the last
//! applied server receipt number. Tables are sized once at `init` from content counts; no allocation afterwards.
//! In-memory only until the save module is signed off (hub spec product/save-proposal.md).

const std = @import("std");
const types = @import("types.zig");
const Ledger = @import("ledger.zig").Ledger;
const gear = @import("gear.zig");
const GearItem = gear.GearItem;

const Allocator = std.mem.Allocator;

pub const Capacity = struct {
    /// Distinct (kind, id) stacks: hero XP, Shards per hero, Rune ids, tokens, decor.
    stacks: u32,
    /// Distinct owned flags: heroes, cosmetics, entitlements.
    flags: u32,
    /// Gear inventory slots.
    gear: u32 = 0,
    /// Overflow box: loot that found the inventory full waits here for the player to clear.
    overflow: u32 = 0,
};

/// Sort key: kind in the high bits, id in the low 32.
pub fn key(kind: types.Kind, id: u32) u64 {
    return (@as(u64, @intFromEnum(kind)) << 32) | id;
}

pub const Account = struct {
    wallet: [types.currency_count]i64 = @splat(0),
    stack_keys: []u64,
    stack_counts: []i64,
    stack_len: u32 = 0,
    flag_keys: []u64,
    flag_len: u32 = 0,
    ledger: Ledger = .{},
    /// Last server receipt applied (`grant.applyServer`).
    server_seq: u64 = 0,
    /// Gear inventory and overflow box, each sorted by uid. A uid is in at most one of them.
    gear: []GearItem,
    gear_len: u32 = 0,
    overflow: []GearItem,
    overflow_len: u32 = 0,
    /// Next client-minted gear uid (`mintUid`); persisted so the verifier replays the same uids.
    next_uid: u32 = 1,

    pub fn init(gpa: Allocator, cap: Capacity) Allocator.Error!Account {
        const sk = try gpa.alloc(u64, cap.stacks);
        errdefer gpa.free(sk);
        const sc = try gpa.alloc(i64, cap.stacks);
        errdefer gpa.free(sc);
        const fk = try gpa.alloc(u64, cap.flags);
        errdefer gpa.free(fk);
        const g = try gpa.alloc(GearItem, cap.gear);
        errdefer gpa.free(g);
        const o = try gpa.alloc(GearItem, cap.overflow);
        return .{ .stack_keys = sk, .stack_counts = sc, .flag_keys = fk, .gear = g, .overflow = o };
    }

    pub fn deinit(self: *Account, gpa: Allocator) void {
        gpa.free(self.stack_keys);
        gpa.free(self.stack_counts);
        gpa.free(self.flag_keys);
        gpa.free(self.gear);
        gpa.free(self.overflow);
        self.* = undefined;
    }

    /// A fresh client uid for a rolled drop. Never reused, even when the grant using it fails.
    pub fn mintUid(self: *Account) u32 {
        const uid = self.next_uid;
        std.debug.assert(uid & gear.server_uid_bit == 0);
        self.next_uid += 1;
        return uid;
    }

    pub fn findGear(self: *const Account, uid: u32) ?usize {
        return findItem(self.gear[0..self.gear_len], uid);
    }

    pub fn findOverflow(self: *const Account, uid: u32) ?usize {
        return findItem(self.overflow[0..self.overflow_len], uid);
    }

    /// The inventory item with `uid` (not the overflow box).
    pub fn item(self: *Account, uid: u32) ?*GearItem {
        return if (self.findGear(uid)) |i| &self.gear[i] else null;
    }

    pub fn holdsGear(self: *const Account, uid: u32) bool {
        return self.findGear(uid) != null or self.findOverflow(uid) != null;
    }

    pub const GearRoom = struct {
        inventory: u32,
        overflow: u32,

        /// Whether `drops` more pieces can land (inventory first, then the box) without `CapacityExceeded`.
        pub fn fits(self: GearRoom, drops: u32) bool {
            return @as(u64, self.inventory) + self.overflow >= drops;
        }
    };

    /// Free gear slots: check before starting a run (or an auto-farm loop, or a claim that rolls gear) that can drop
    /// pieces, so settlement's `CapacityExceeded` stays a backstop.
    pub fn gearRoom(self: *const Account) GearRoom {
        return .{ .inventory = @intCast(self.gear.len - self.gear_len), .overflow = @intCast(self.overflow.len - self.overflow_len) };
    }

    /// Caller checked capacity and that the uid is not held.
    pub fn insertGear(self: *Account, it: GearItem, to_overflow: bool) void {
        if (to_overflow) insertItem(self.overflow, &self.overflow_len, it) else insertItem(self.gear, &self.gear_len, it);
    }

    /// Removes `uid` from the inventory or the overflow box; returns the body.
    pub fn removeGear(self: *Account, uid: u32) GearItem {
        if (self.findGear(uid)) |i| return removeItem(self.gear, &self.gear_len, i);
        return removeItem(self.overflow, &self.overflow_len, self.findOverflow(uid).?);
    }

    /// Raises table capacity after a content update, at a load boundary (never inside an operation). Rows keep
    /// their order; shrinking is not supported.
    pub fn grow(self: *Account, gpa: Allocator, cap: Capacity) Allocator.Error!void {
        std.debug.assert(cap.stacks >= self.stack_len and cap.flags >= self.flag_len);
        if (cap.stacks > self.stack_keys.len) {
            const sk = try gpa.alloc(u64, cap.stacks);
            errdefer gpa.free(sk);
            const sc = try gpa.alloc(i64, cap.stacks);
            @memcpy(sk[0..self.stack_len], self.stack_keys[0..self.stack_len]);
            @memcpy(sc[0..self.stack_len], self.stack_counts[0..self.stack_len]);
            gpa.free(self.stack_keys);
            gpa.free(self.stack_counts);
            self.stack_keys = sk;
            self.stack_counts = sc;
        }
        if (cap.flags > self.flag_keys.len) {
            const fk = try gpa.alloc(u64, cap.flags);
            @memcpy(fk[0..self.flag_len], self.flag_keys[0..self.flag_len]);
            gpa.free(self.flag_keys);
            self.flag_keys = fk;
        }
        try growItems(gpa, &self.gear, self.gear_len, cap.gear);
        try growItems(gpa, &self.overflow, self.overflow_len, cap.overflow);
    }

    pub fn currency(self: *const Account, c: types.Currency) i64 {
        return self.wallet[@intFromEnum(c)];
    }

    /// Wallet balance, stack count, or 1/0 for a flag or a held gear uid (inventory or overflow box).
    pub fn balance(self: *const Account, kind: types.Kind, id: u32) i64 {
        return switch (types.holding(kind)) {
            .wallet => if (id < types.currency_count) self.wallet[id] else 0,
            .stack => if (self.findStack(key(kind, id))) |i| self.stack_counts[i] else 0,
            .flag => @intFromBool(self.findFlag(key(kind, id)) != null),
            .instance => @intFromBool(self.holdsGear(id)),
        };
    }

    pub fn owns(self: *const Account, kind: types.Kind, id: u32) bool {
        std.debug.assert(types.holding(kind) == .flag);
        return self.findFlag(key(kind, id)) != null;
    }

    pub fn findStack(self: *const Account, k: u64) ?usize {
        return find(self.stack_keys[0..self.stack_len], k);
    }

    pub fn findFlag(self: *const Account, k: u64) ?usize {
        return find(self.flag_keys[0..self.flag_len], k);
    }

    /// Caller checked capacity.
    pub fn insertStack(self: *Account, k: u64, count: i64) void {
        const at = lowerBound(self.stack_keys[0..self.stack_len], k);
        std.debug.assert(self.stack_len < self.stack_keys.len);
        std.debug.assert(at == self.stack_len or self.stack_keys[at] != k);
        var i: usize = self.stack_len;
        while (i > at) : (i -= 1) {
            self.stack_keys[i] = self.stack_keys[i - 1];
            self.stack_counts[i] = self.stack_counts[i - 1];
        }
        self.stack_keys[at] = k;
        self.stack_counts[at] = count;
        self.stack_len += 1;
    }

    /// Caller checked capacity.
    pub fn insertFlag(self: *Account, k: u64) void {
        const at = lowerBound(self.flag_keys[0..self.flag_len], k);
        std.debug.assert(self.flag_len < self.flag_keys.len);
        std.debug.assert(at == self.flag_len or self.flag_keys[at] != k);
        var i: usize = self.flag_len;
        while (i > at) : (i -= 1) self.flag_keys[i] = self.flag_keys[i - 1];
        self.flag_keys[at] = k;
        self.flag_len += 1;
    }

    pub fn removeFlag(self: *Account, k: u64) void {
        const at = self.findFlag(k).?;
        var i = at;
        while (i + 1 < self.flag_len) : (i += 1) self.flag_keys[i] = self.flag_keys[i + 1];
        self.flag_len -= 1;
    }
};

fn growItems(gpa: Allocator, items: *[]GearItem, len: u32, want: u32) Allocator.Error!void {
    std.debug.assert(want >= len);
    if (want <= items.len) return;
    const n = try gpa.alloc(GearItem, want);
    @memcpy(n[0..len], items.*[0..len]);
    gpa.free(items.*);
    items.* = n;
}

fn itemLowerBound(items: []const GearItem, uid: u32) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].uid < uid) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn findItem(items: []const GearItem, uid: u32) ?usize {
    const at = itemLowerBound(items, uid);
    return if (at < items.len and items[at].uid == uid) at else null;
}

fn insertItem(buf: []GearItem, len: *u32, it: GearItem) void {
    std.debug.assert(len.* < buf.len);
    const at = itemLowerBound(buf[0..len.*], it.uid);
    std.debug.assert(at == len.* or buf[at].uid != it.uid);
    var i: usize = len.*;
    while (i > at) : (i -= 1) buf[i] = buf[i - 1];
    buf[at] = it;
    len.* += 1;
}

fn removeItem(buf: []GearItem, len: *u32, at: usize) GearItem {
    const it = buf[at];
    var i = at;
    while (i + 1 < len.*) : (i += 1) buf[i] = buf[i + 1];
    len.* -= 1;
    return it;
}

fn lowerBound(keys: []const u64, k: u64) usize {
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (keys[mid] < k) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn find(keys: []const u64, k: u64) ?usize {
    const at = lowerBound(keys, k);
    return if (at < keys.len and keys[at] == k) at else null;
}

test "sorted stack and flag tables" {
    const gpa = std.testing.allocator;
    var a = try Account.init(gpa, .{ .stacks = 4, .flags = 4 });
    defer a.deinit(gpa);
    a.insertStack(key(.shards, 7), 10);
    a.insertStack(key(.hero_xp, 0), 5);
    a.insertStack(key(.shards, 2), 1);
    try std.testing.expectEqual(@as(i64, 10), a.balance(.shards, 7));
    try std.testing.expectEqual(@as(i64, 1), a.balance(.shards, 2));
    try std.testing.expectEqual(@as(i64, 0), a.balance(.shards, 3));
    a.insertFlag(key(.entitlement, 3));
    a.insertFlag(key(.hero, 1));
    try std.testing.expect(a.owns(.hero, 1));
    a.removeFlag(key(.hero, 1));
    try std.testing.expect(!a.owns(.hero, 1));
    try std.testing.expect(a.owns(.entitlement, 3));
}
