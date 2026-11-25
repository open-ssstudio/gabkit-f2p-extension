//! Enums that JSON names only by tag name. `std.json` also accepts an enum's integer value, so `"rarity": 0` would
//! parse silently, and mean Rare in one enum and Common in another; content files must say the name.

const std = @import("std");

pub fn ByName(comptime E: type) type {
    return struct {
        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !E {
            const s = try std.json.innerParse([]const u8, a, source, options);
            return std.meta.stringToEnum(E, s) orelse error.InvalidEnumTag;
        }

        pub fn jsonParseFromValue(_: std.mem.Allocator, v: std.json.Value, _: std.json.ParseOptions) !E {
            if (v != .string) return error.UnexpectedToken;
            return std.meta.stringToEnum(E, v.string) orelse error.InvalidEnumTag;
        }
    };
}
