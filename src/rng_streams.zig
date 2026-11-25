//! Named RNG streams per system, derived from one profile or attempt seed, so a Forge roll never shifts a Recruit
//! roll. Stream tags and the derivation are part of the replay contract: append streams, never renumber.

const std = @import("std");
const Rng = @import("gk_rng").Rng;

pub const Stream = enum(u8) {
    loot = 1,
    forge = 2,
    recruit = 3,
    gear_banner = 4,
    offline = 5,
    duel = 6,
};

pub fn streamRng(master_seed: u64, stream: Stream) Rng {
    var x = master_seed ^ (@as(u64, @intFromEnum(stream)) *% 0xd1b54a32d192ed03);
    return Rng.init(Rng.splitMix64(&x));
}

test "streams are fixed and independent" {
    var a = streamRng(42, .forge);
    var b = streamRng(42, .recruit);
    var a2 = streamRng(42, .forge);
    const x = a.next();
    try std.testing.expectEqual(x, a2.next());
    try std.testing.expect(x != b.next());
    // Golden: the derivation is a replay contract.
    var g = streamRng(0, .loot);
    try std.testing.expectEqual(@as(u64, 15399411259700385692), g.next());
}
