//! f2p: shared free-to-play meta rules for GabKit games. Host-free: std and GabKit only, no I/O, no clock reads.
//! Operations are pure over (config, state, input, Rng), so the server verifier runs the same code.

pub const econ = struct {
    pub const types = @import("econ/types.zig");
    pub const account = @import("econ/account.zig");
    pub const ledger = @import("econ/ledger.zig");
    pub const grant = @import("econ/grant.zig");
    pub const gear = @import("econ/gear.zig");

    pub const Kind = types.Kind;
    pub const Currency = types.Currency;
    pub const Line = types.Line;
    pub const Outcome = types.Outcome;
    pub const Source = types.Source;
    pub const SourceTag = types.SourceTag;
    pub const Receipt = types.Receipt;
    pub const Ctx = types.Ctx;
    pub const Account = account.Account;
    pub const GearItem = gear.GearItem;
    pub const ItemRarity = gear.ItemRarity;
    pub const Ledger = ledger.Ledger;
};

pub const standard = @import("standard/root.zig");
pub const calendar = @import("calendar.zig");
pub const quests = @import("quests.zig");
pub const daily_boss = @import("daily_boss.zig");
pub const pass = @import("pass.zig");
pub const login = @import("login.zig");
pub const event = @import("event.zig");
pub const duel = @import("duel.zig");
pub const ladder = @import("ladder.zig");
pub const track = @import("track.zig");
pub const privilege = @import("privilege.zig");
pub const content = @import("content.zig");
pub const banner = @import("banner.zig");
pub const forge = @import("forge.zig");
pub const idle = @import("idle.zig");
pub const settle = @import("settle.zig");
pub const store = @import("store.zig");
pub const rng_streams = @import("rng_streams.zig");
pub const Stream = rng_streams.Stream;
pub const streamRng = rng_streams.streamRng;
/// The generator `streamRng` returns; store one per stream in the profile.
pub const Rng = @import("gk_rng").Rng;

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(econ);
    _ = @import("econ/grant_test.zig");
    _ = @import("banner_test.zig");
    _ = @import("forge_test.zig");
    _ = @import("idle_test.zig");
    _ = @import("settle_test.zig");
    _ = @import("store_test.zig");
    _ = @import("calendar_test.zig");
    _ = @import("quests_test.zig");
    _ = @import("daily_boss_test.zig");
    _ = @import("pass_test.zig");
    _ = @import("login_test.zig");
    _ = @import("event_test.zig");
    _ = @import("duel_test.zig");
    _ = @import("track_test.zig");
    _ = @import("privilege_test.zig");
    _ = @import("content_test.zig");
}
