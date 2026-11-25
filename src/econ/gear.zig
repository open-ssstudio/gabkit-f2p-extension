//! Gear instances: the `gear` holding. A grant line is `{gear, uid, ±1}`; the rolled item body travels beside the
//! lines (`Receipt.items`, the `items` argument of the `*Items` grant calls). Uids are client-minted from the
//! account's counter (replayable by the verifier) or server-minted with `server_uid_bit` set.

pub const ItemRarity = enum(u8) {
    common = 0,
    uncommon = 1,
    rare = 2,
    epic = 3,
    legendary = 4,
    mythic = 5,

    // JSON names a rarity, never its number.
    pub const jsonParse = by_name.jsonParse;
    pub const jsonParseFromValue = by_name.jsonParseFromValue;
    const by_name = @import("../json_enum.zig").ByName(@This());
};

pub const max_affixes = 6;
pub const max_sockets = 3;
pub const server_uid_bit: u32 = 1 << 31;

pub const Affix = struct { id: u16, value: i32 };

pub const GearItem = struct {
    uid: u32,
    /// Content item definition.
    def: u32,
    slot: u8,
    rarity: ItemRarity,
    tier: u8,
    level: u8 = 0,
    /// Bonus guarantee bar, 0..bonus_bar.
    bonus: u16 = 0,
    /// Completed rerolls, across all affixes; drives the reroll price.
    rerolls: u16 = 0,
    /// Level the item stood at after its last received Transfer (0 if none, or after it was a Transfer source).
    /// Salvage refunds only rows above it, so every refunded row was paid on this item at its own rarity.
    transferred: u8 = 0,
    set: ?u16 = null,
    /// The definition's unique power (Legendary and Mythic in dsq), held outside the affixes so no reroll reaches it.
    power: ?u16 = null,
    /// Player lock: Salvage refuses it, auto-salvage skips it.
    locked: bool = false,
    affix_len: u8 = 0,
    affixes: [max_affixes]Affix = @splat(.{ .id = 0, .value = 0 }),
    /// Sockets this piece has (content, by rarity).
    socket_count: u8 = 0,
    /// Rune ids (`runes` stack ids) in the sockets.
    sockets: [max_sockets]?u32 = @splat(null),
    /// The hero wearing it; one hero at a time.
    hero: ?u32 = null,

    pub fn socketed(self: *const GearItem) bool {
        for (self.sockets[0..self.socket_count]) |s| if (s != null) return true;
        return false;
    }
};
