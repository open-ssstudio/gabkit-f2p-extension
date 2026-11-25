//! Resolves one game's economy, checked against the package schema, in one of two ways: the pinned standard preset
//! plus the game's override file (`resolve`), or a whole config the game owns (`resolveConfig`), optionally compared
//! with a preset. Produces the resolved JSON the game loads, its rules hash and the deviation list.
//! Build-time code (it allocates), but host-free: callers pass bytes in and write the outputs themselves.
//!
//! Override file:
//!   { "game": "resss02", "standard": 1,
//!     "overrides": { "<dotted.key>": { "value": <json>, "reason": "<why>", "base": <json> } } }
//! A value replaces the whole subtree at its key. `base` is the standard value the override was written against; when
//! the pinned standard differs from it, the deviation list adds a `shadowed` row. Content manifest: { "hooks": ["inn.income_multiplier"] }.

const std = @import("std");
const schema = @import("schema.zig");
const ErrorDetail = @import("gk_foundation").ErrorDetail;

const json = std.json;
const Allocator = std.mem.Allocator;
const Economy = schema.Economy;

pub const Error = error{
    OutOfMemory,
    InvalidStandard,
    InvalidOverrides,
    InvalidConfig,
    InvalidManifest,
    VersionMismatch,
    UnknownKey,
    MissingReason,
    MissingBase,
    NoOpOverride,
    TypeMismatch,
    UnknownHook,
    OpenKeyRequired,
    FillWithoutHook,
};

pub const Inputs = struct {
    standard_json: []const u8,
    overrides_json: []const u8,
    manifest_json: ?[]const u8 = null,
};

pub const DeviationKind = enum {
    overridden,
    filled,
    /// The standard at this key moved since the override was written (its `base`): the override hides a retune.
    shadowed,
    /// A game-owned config differs from the preset it names (no reason required).
    differs,
};

pub const Deviation = struct {
    /// Dotted key; an element of an overridden array of equal length is `key[i]`.
    key: []const u8,
    kind: DeviationKind,
    standard: []const u8,
    value: []const u8,
    reason: []const u8,
    /// Config route: the `reasons` key the reason came from.
    reason_key: []const u8 = "",
};

/// The resolved file a game ships. `rules_hash` is XxHash3, seeded with the standard version, of the compact JSON
/// of the resolved `economy` tree as written: the standard's keys plus the overridden subtrees in canonical form.
/// A field the schema gains later with a default is absent from the standard's part of the tree, but an overridden
/// subtree is written whole, defaults included: re-baking a game with a struct-valued override can move its hash.
/// An archived resolved file always loads, because `load` hashes the tree as written.
pub const File = struct {
    /// The standard preset the rules were built from (override file) or compared with (config); 0 for a config that
    /// names none. It seeds the rules hash.
    standard: u16,
    game: []const u8,
    rules_hash: []const u8,
    economy: Economy,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    file: File,
    rules_hash: u64,
    resolved_json: []const u8,
    deviations: []const Deviation,
    deviations_md: []const u8,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
    }
};

/// The pinned standard version of an override file, so the caller can pick `v<N>.json`.
pub fn pinnedVersion(gpa: Allocator, overrides_json: []const u8, detail: *ErrorDetail) Error!u16 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = json.parseFromSliceLeaky(json.Value, arena.allocator(), overrides_json, .{}) catch {
        detail.set("override file is not valid JSON", .{});
        return error.InvalidOverrides;
    };
    const ov = try parseOverrideHeader(root, detail);
    return ov.standard;
}

pub fn rulesHash(gpa: Allocator, standard: u16, economy_tree: json.Value) Allocator.Error!u64 {
    const bytes = try json.Stringify.valueAlloc(gpa, economy_tree, .{});
    defer gpa.free(bytes);
    return std.hash.XxHash3.hash(standard, bytes);
}

const OutFile = struct {
    standard: u16,
    game: []const u8,
    rules_hash: []const u8,
    economy: json.Value,
};

pub fn resolve(gpa: Allocator, in: Inputs, detail: *ErrorDetail) Error!Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Standard.
    const std_root = json.parseFromSliceLeaky(json.Value, a, in.standard_json, .{}) catch {
        detail.set("standard is not valid JSON", .{});
        return error.InvalidStandard;
    };
    const std_version = intField(std_root, "version") orelse {
        detail.set("standard has no integer 'version'", .{});
        return error.InvalidStandard;
    };
    const std_econ = objField(std_root, "economy") orelse {
        detail.set("standard has no 'economy' object", .{});
        return error.InvalidStandard;
    };
    const std_typed = json.parseFromValueLeaky(Economy, a, std_econ, .{}) catch |e| {
        detail.set("standard v{d} does not match the schema: {s}", .{ std_version, @errorName(e) });
        return error.InvalidStandard;
    };
    var why: []const u8 = "";
    schema.validate(&std_typed, &why) catch {
        detail.set("standard v{d}: {s}", .{ std_version, why });
        return error.InvalidStandard;
    };
    checkNullsAreOpen(a, std_econ, "", detail) catch |e| return if (e == error.InvalidConfig) error.InvalidStandard else e;
    // Resolution edits a copy so the standard stays available for comparison.
    const econ = try cloneValue(a, std_econ);

    // Overrides.
    const ov_root = json.parseFromSliceLeaky(json.Value, a, in.overrides_json, .{}) catch {
        detail.set("override file is not valid JSON", .{});
        return error.InvalidOverrides;
    };
    const ov = try parseOverrideHeader(ov_root, detail);
    if (ov.standard != std_version) {
        detail.set("override file pins standard v{d}, got v{d}", .{ ov.standard, std_version });
        return error.VersionMismatch;
    }

    // Manifest.
    var hooks: []const []const u8 = &.{};
    if (in.manifest_json) |mj| hooks = try parseManifest(a, mj, detail);

    // Apply overrides in key order, so the deviation list is stable.
    const keys = try a.dupe([]const u8, ov.overrides.keys());
    std.mem.sort([]const u8, keys, {}, lessString);
    for (keys) |p| for (keys) |k| {
        if (k.len > p.len and std.mem.startsWith(u8, k, p) and k[p.len] == '.') {
            detail.set("override '{s}' overlaps override '{s}'", .{ k, p });
            return error.InvalidOverrides;
        }
    };
    var devs: std.ArrayList(Deviation) = .empty;
    for (keys) |key| {
        const entry = ov.overrides.get(key).?;
        const value, const reason, const base = try parseEntry(key, entry, detail);
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, key, '.');
        while (it.next()) |p| try parts.append(a, p);

        const slot = walk(econ, parts.items) orelse {
            detail.set("override '{s}': no such key in standard v{d}", .{ key, std_version });
            return error.UnknownKey;
        };
        const standard_value = walk(std_econ, parts.items).?;
        if (value == .null) {
            detail.set("override '{s}': an override cannot clear a key", .{key});
            return error.TypeMismatch;
        }
        // Compare typed, canonical forms: std.json coerces "10", 10.0 and enum integers, and fills defaults.
        const sc = try checkPath(Economy, a, parts.items, standard_value.*); // the standard parsed whole above
        const nc = checkPath(Economy, a, parts.items, value) catch |e| {
            detail.set("override '{s}': value does not fit the key's type", .{key});
            return e;
        };
        if (std.mem.eql(u8, sc.whole, nc.whole)) {
            detail.set("override '{s}': value equals the standard", .{key});
            return error.NoOpOverride;
        }
        const kind: DeviationKind = if (standard_value.* == .null) .filled else .overridden;
        if (sc.elems != null and nc.elems != null and sc.elems.?.len == nc.elems.?.len) {
            for (sc.elems.?, nc.elems.?, 0..) |sv, nv, i| if (!std.mem.eql(u8, sv, nv)) {
                try devs.append(a, .{
                    .key = try std.fmt.allocPrint(a, "{s}[{d}]", .{ key, i }),
                    .kind = kind,
                    .standard = sv,
                    .value = nv,
                    .reason = reason,
                });
            };
        } else {
            try devs.append(a, .{ .key = key, .kind = kind, .standard = sc.whole, .value = nc.whole, .reason = reason });
        }
        const b = base orelse {
            detail.set("override '{s}': needs 'base', the standard value it was written against (now {s})", .{ key, sc.whole });
            return error.MissingBase;
        };
        const bc = checkPath(Economy, a, parts.items, b) catch |e| {
            detail.set("override '{s}': 'base' does not fit the key's type", .{key});
            return e;
        };
        if (!std.mem.eql(u8, bc.whole, sc.whole)) {
            try devs.append(a, .{ .key = key, .kind = .shadowed, .standard = sc.whole, .value = bc.whole, .reason = reason });
        }
        slot.* = json.parseFromSliceLeaky(json.Value, a, nc.whole, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // our own stringify output
        };
    }

    // Unsigned keys must name real standard values, or the header would mislabel what is signed.
    if (objField(std_root, "unsigned")) |u| if (u.object.get("keys")) |ks| if (ks == .array) for (ks.array.items) |k| {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, if (k == .string) k.string else "", '.');
        while (it.next()) |p| try parts.append(a, p);
        if (k != .string or walk(std_econ, parts.items) == null) {
            detail.set("standard v{d}: 'unsigned' lists a key that is not in the standard", .{std_version});
            return error.UnknownKey;
        }
    };

    // Open keys against the manifest hooks.
    for (schema.open_keys) |ok| {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, ok.key, '.');
        while (it.next()) |p| try parts.append(a, p);
        const std_slot = walk(std_econ, parts.items) orelse continue;
        if (std_slot.* != .null) continue; // no longer open in this version
        // A parent override may omit the key; canonical form normally writes it, but absent counts as open.
        const filled = if (walk(econ, parts.items)) |s| s.* != .null else false;
        const used = contains(hooks, ok.hook);
        if (used and !filled) {
            detail.set("open key '{s}' needs a value: the manifest uses hook '{s}'", .{ ok.key, ok.hook });
            return error.OpenKeyRequired;
        }
        if (filled and !used) {
            detail.set("open key '{s}' is filled but the manifest does not use hook '{s}'", .{ ok.key, ok.hook });
            return error.FillWithoutHook;
        }
    }

    const economy = json.parseFromValueLeaky(Economy, a, econ, .{}) catch {
        detail.set("resolved economy does not match the schema", .{});
        return error.TypeMismatch;
    };
    schema.validate(&economy, &why) catch {
        detail.set("resolved economy: {s}", .{why});
        return error.TypeMismatch;
    };
    const hash = try rulesHash(a, ov.standard, econ);
    const hex = try std.fmt.allocPrint(a, "{x:0>16}", .{hash});
    const file: File = .{ .standard = ov.standard, .game = ov.game, .rules_hash = hex, .economy = economy };
    const out: OutFile = .{ .standard = ov.standard, .game = ov.game, .rules_hash = hex, .economy = econ };
    const resolved_json = try json.Stringify.valueAlloc(a, out, .{ .whitespace = .indent_2 });
    const md = try deviationsMarkdown(a, file, std_root, devs.items);
    return .{
        .arena = arena,
        .file = file,
        .rules_hash = hash,
        .resolved_json = resolved_json,
        .deviations = devs.items,
        .deviations_md = md,
    };
}

pub const ConfigInputs = struct {
    /// `{ "game": "...", "preset": N (optional), "reasons": { "<leaf key>": "<why>" } (optional), "economy": { ... } }`.
    config_json: []const u8,
    /// The preset file `v<N>.json` the config names, for the comparison list; null when it names none.
    preset_json: ?[]const u8 = null,
    manifest_json: ?[]const u8 = null,
};

/// The preset a config file names, or 0, so the caller can pick `v<N>.json`.
pub fn configPreset(gpa: Allocator, config_json: []const u8, detail: *ErrorDetail) Error!u16 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = json.parseFromSliceLeaky(json.Value, arena.allocator(), config_json, .{}) catch {
        detail.set("config file is not valid JSON", .{});
        return error.InvalidConfig;
    };
    return (try parseConfigHeader(root, detail)).preset;
}

/// Resolves a whole economy the game owns. The same schema and value rules apply as to a resolved override file, and a
/// hook the manifest uses needs its open key filled (`FillWithoutHook` is override-route only); nothing has to match
/// a preset. When the config names a preset, the deviation list compares the
/// two (typed, defaults filled in) without asking for reasons. The rules hash is seeded with the preset (0 if none),
/// so a config equal to a preset as written hashes like the preset itself.
pub fn resolveConfig(gpa: Allocator, in: ConfigInputs, detail: *ErrorDetail) Error!Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const root = json.parseFromSliceLeaky(json.Value, a, in.config_json, .{}) catch {
        detail.set("config file is not valid JSON", .{});
        return error.InvalidConfig;
    };
    const hdr = try parseConfigHeader(root, detail);
    const econ = root.object.get("economy").?;
    // Nulls: the typed parse below decides (allowed on optional fields only), so a resolved economy written whole,
    // with its optional nulls, is a valid config and keeps its hash.

    var hooks: []const []const u8 = &.{};
    if (in.manifest_json) |mj| hooks = try parseManifest(a, mj, detail);
    // A config may leave an open key out or null while no hook uses it; a used hook needs its value.
    for (schema.open_keys) |ok| {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, ok.key, '.');
        while (it.next()) |p| try parts.append(a, p);
        const filled = if (walk(econ, parts.items)) |s| s.* != .null else false;
        if (contains(hooks, ok.hook) and !filled) {
            detail.set("open key '{s}' needs a value: the manifest uses hook '{s}'", .{ ok.key, ok.hook });
            return error.OpenKeyRequired;
        }
    }

    const economy = json.parseFromValueLeaky(Economy, a, econ, .{}) catch |e| {
        detail.set("config economy does not match the schema: {s}", .{@errorName(e)});
        return error.TypeMismatch;
    };
    var why: []const u8 = "";
    schema.validate(&economy, &why) catch {
        detail.set("config economy: {s}", .{why});
        return error.TypeMismatch;
    };

    var devs: std.ArrayList(Deviation) = .empty;
    var kept_unsigned: std.ArrayList([]const u8) = .empty;
    var preset_status: []const u8 = "";
    if (hdr.preset != 0) {
        const pj = in.preset_json orelse {
            detail.set("config names preset v{d}, but no preset file was given", .{hdr.preset});
            return error.VersionMismatch;
        };
        const p_root = json.parseFromSliceLeaky(json.Value, a, pj, .{}) catch {
            detail.set("preset is not valid JSON", .{});
            return error.InvalidStandard;
        };
        if (intField(p_root, "version") != hdr.preset) {
            detail.set("config names preset v{d}, got another file", .{hdr.preset});
            return error.VersionMismatch;
        }
        const p_econ = objField(p_root, "economy") orelse {
            detail.set("preset has no 'economy' object", .{});
            return error.InvalidStandard;
        };
        const p_typed = json.parseFromValueLeaky(Economy, a, p_econ, .{}) catch |e| {
            detail.set("preset v{d} does not match the schema: {s}", .{ hdr.preset, @errorName(e) });
            return error.InvalidStandard;
        };
        if (p_root.object.get("status")) |s| if (s == .string) {
            preset_status = s.string;
        };
        // Canonical typed trees on both sides, so a default written out on one side only is not a difference.
        const pc = try canonicalTree(a, p_typed);
        const gc = try canonicalTree(a, economy);
        try diffTrees(a, &devs, "", pc, gc);
        // Unsigned preset values the config keeps as they are stay flagged: copying a value isn't signing it.
        if (objField(p_root, "unsigned")) |u| if (u.object.get("keys")) |ks| if (ks == .array) for (ks.array.items) |k| {
            if (k != .string) continue;
            for (devs.items) |d| {
                if (covers(k.string, d.key)) break;
            } else try kept_unsigned.append(a, k.string);
        };
    } else if (in.preset_json != null) {
        detail.set("a preset file was given, but the config names no preset", .{});
        return error.VersionMismatch;
    }

    // Optional reasons: each names a differing leaf or a parent of one; the most specific one wins.
    if (hdr.reasons) |rs| {
        var it = rs.iterator();
        while (it.next()) |kv| {
            var used = false;
            for (devs.items) |*d| if (covers(kv.key_ptr.*, d.key)) {
                used = true;
                if (d.reason.len == 0 or kv.key_ptr.len > d.reason_key.len) {
                    d.reason = kv.value_ptr.string;
                    d.reason_key = kv.key_ptr.*;
                }
            };
            if (!used) {
                detail.set("config file: reason for '{s}', which does not differ from the preset", .{kv.key_ptr.*});
                return error.InvalidConfig;
            }
        }
    }

    const hash = try rulesHash(a, hdr.preset, econ);
    const hex = try std.fmt.allocPrint(a, "{x:0>16}", .{hash});
    const file: File = .{ .standard = hdr.preset, .game = hdr.game, .rules_hash = hex, .economy = economy };
    const out: OutFile = .{ .standard = hdr.preset, .game = hdr.game, .rules_hash = hex, .economy = econ };
    const resolved_json = try json.Stringify.valueAlloc(a, out, .{ .whitespace = .indent_2 });
    const md = try configMarkdown(a, file, preset_status, devs.items, kept_unsigned.items, hdr.reasons != null);
    return .{
        .arena = arena,
        .file = file,
        .rules_hash = hash,
        .resolved_json = resolved_json,
        .deviations = devs.items,
        .deviations_md = md,
    };
}

const ConfigHeader = struct { game: []const u8, preset: u16, reasons: ?json.ObjectMap };

fn parseConfigHeader(root: json.Value, detail: *ErrorDetail) Error!ConfigHeader {
    if (root != .object) {
        detail.set("config file must be an object", .{});
        return error.InvalidConfig;
    }
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (!(std.mem.eql(u8, k, "game") or std.mem.eql(u8, k, "preset") or std.mem.eql(u8, k, "reasons") or std.mem.eql(u8, k, "economy"))) {
            detail.set("config file: unknown field '{s}'", .{k});
            return error.InvalidConfig;
        }
    }
    const game = root.object.get("game") orelse .null;
    if (game != .string or game.string.len == 0 or objField(root, "economy") == null) {
        detail.set("config file needs 'game' (string) and 'economy' (object); 'preset' (integer) is optional", .{});
        return error.InvalidConfig;
    }
    var preset: u16 = 0;
    if (root.object.get("preset")) |p| {
        if (p != .integer or p.integer < 1 or p.integer > std.math.maxInt(u16)) {
            detail.set("config file: 'preset' must be a standard version (1 or more)", .{});
            return error.InvalidConfig;
        }
        preset = @intCast(p.integer);
    }
    var reasons: ?json.ObjectMap = null;
    if (root.object.get("reasons")) |r| {
        if (r != .object) {
            detail.set("config file: 'reasons' must map keys to text", .{});
            return error.InvalidConfig;
        }
        var ri = r.object.iterator();
        while (ri.next()) |kv| if (kv.value_ptr.* != .string or std.mem.trim(u8, kv.value_ptr.string, " \t\r\n").len == 0) {
            detail.set("config file: reason for '{s}' must be non-empty text", .{kv.key_ptr.*});
            return error.InvalidConfig;
        };
        reasons = r.object;
    }
    return .{ .game = game.string, .preset = preset, .reasons = reasons };
}

fn canonicalTree(a: Allocator, e: Economy) Error!json.Value {
    const bytes = try json.Stringify.valueAlloc(a, e, .{});
    return json.parseFromSliceLeaky(json.Value, a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable, // our own stringify output
    };
}

/// One `differs` row per leaf that changed. Objects with the same keys and arrays of the same length recurse
/// (`key.field`, `key[i]`); anything else is one row for the whole value.
fn diffTrees(a: Allocator, devs: *std.ArrayList(Deviation), key: []const u8, p: json.Value, g: json.Value) Allocator.Error!void {
    if (p == .object and g == .object and p.object.count() == g.object.count()) same_keys: {
        var it = p.object.iterator();
        while (it.next()) |kv| if (!g.object.contains(kv.key_ptr.*)) break :same_keys;
        var keys = try a.dupe([]const u8, p.object.keys());
        std.mem.sort([]const u8, keys[0..], {}, lessString);
        for (keys) |k| {
            const child = if (key.len == 0) k else try std.fmt.allocPrint(a, "{s}.{s}", .{ key, k });
            try diffTrees(a, devs, child, p.object.get(k).?, g.object.get(k).?);
        }
        return;
    }
    if (p == .array and g == .array and p.array.items.len == g.array.items.len) {
        for (p.array.items, g.array.items, 0..) |pv, gv, i| {
            try diffTrees(a, devs, try std.fmt.allocPrint(a, "{s}[{d}]", .{ key, i }), pv, gv);
        }
        return;
    }
    const ps = try json.Stringify.valueAlloc(a, p, .{});
    const gs = try json.Stringify.valueAlloc(a, g, .{});
    if (std.mem.eql(u8, ps, gs)) return;
    try devs.append(a, .{ .key = key, .kind = .differs, .standard = ps, .value = gs, .reason = "" });
}

/// `reasons` and `kept_unsigned` are the config route's: a reason column when the config has `reasons`, and the
/// preset's unsigned keys the config leaves unchanged.
fn configMarkdown(a: Allocator, file: File, preset_status: []const u8, devs: []const Deviation, kept_unsigned: []const []const u8, reasons: bool) Allocator.Error![]const u8 {
    return configMd(a, file, preset_status, devs, kept_unsigned, reasons) catch error.OutOfMemory;
}

fn configMd(a: Allocator, file: File, preset_status: []const u8, devs: []const Deviation, kept_unsigned: []const []const u8, reasons: bool) (std.Io.Writer.Error || Allocator.Error)![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const ww = &w.writer;
    try ww.print("# Economy config: {s}\n\nGame-owned config, rules hash `{s}`. ", .{ file.game, file.rules_hash });
    const model_note = "The economy model is not part of the bake: this config ships after its own model pass, and without a model fixture it is UNCHECKED.\n\n";
    if (file.standard == 0) {
        try ww.writeAll("Generated by f2p-bake; do not edit.\n\n");
        try ww.writeAll(model_note);
        try ww.writeAll("The config names no preset, so there is nothing to compare.\n");
        return w.written();
    }
    try ww.print("Compared with standard preset v{d}", .{file.standard});
    if (preset_status.len > 0) try ww.print(" ({s})", .{preset_status});
    try ww.writeAll(". Generated by f2p-bake; do not edit.\n\n");
    try ww.writeAll(model_note);
    if (kept_unsigned.len > 0) {
        try ww.writeAll("**Unsigned preset values kept** (proposed, not yet signed off by both owners):");
        for (kept_unsigned) |k| {
            try ww.writeByte(' ');
            try cell(ww, k);
        }
        try ww.writeAll(".\n\n");
    }
    if (devs.len == 0) {
        try ww.writeAll("No differences: this game runs the preset as published.\n");
        return w.written();
    }
    try ww.writeAll(if (reasons) "| Key | Preset | Game | Reason |\n| --- | --- | --- | --- |\n" else "| Key | Preset | Game |\n| --- | --- | --- |\n");
    for (devs) |d| {
        try ww.writeAll("| ");
        try cell(ww, d.key);
        try ww.writeAll(" | ");
        try cell(ww, d.standard);
        try ww.writeAll(" | ");
        try cell(ww, d.value);
        if (reasons) {
            try ww.writeAll(" | ");
            try text(ww, d.reason);
        }
        try ww.writeAll(" |\n");
    }
    return w.written();
}

/// True when `parent` is `key` or a dotted or indexed ancestor of it.
fn covers(parent: []const u8, key: []const u8) bool {
    if (!std.mem.startsWith(u8, key, parent)) return false;
    return key.len == parent.len or key[parent.len] == '.' or key[parent.len] == '[';
}

/// A table cell holding `s` as a code span: the fence is one backtick longer than any run inside, `|` is escaped
/// (GFM splits cells before code spans), and a padding space keeps a leading or trailing backtick apart.
fn cell(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    var longest: usize = 0;
    var run: usize = 0;
    for (s) |c| {
        run = if (c == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    const pad = longest > 0 and s.len > 0 and (s[0] == '`' or s[s.len - 1] == '`');
    try w.splatByteAll('`', longest + 1);
    if (pad) try w.writeByte(' ');
    for (s) |c| {
        if (c == '|') try w.writeByte('\\');
        try w.writeByte(if (c == '\n') ' ' else c);
    }
    if (pad) try w.writeByte(' ');
    try w.splatByteAll('`', longest + 1);
}

/// Plain table text: `|` escaped, newlines flattened.
fn text(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| {
        if (c == '|') try w.writeByte('\\');
        try w.writeByte(if (c == '\n') ' ' else c);
    }
}

const OverrideHeader = struct {
    game: []const u8,
    standard: u16,
    overrides: json.ObjectMap,
};

fn parseOverrideHeader(root: json.Value, detail: *ErrorDetail) Error!OverrideHeader {
    if (root != .object) {
        detail.set("override file must be an object", .{});
        return error.InvalidOverrides;
    }
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (!(std.mem.eql(u8, k, "game") or std.mem.eql(u8, k, "standard") or std.mem.eql(u8, k, "overrides"))) {
            detail.set("override file: unknown field '{s}'", .{k});
            return error.InvalidOverrides;
        }
    }
    const game = root.object.get("game") orelse .null;
    const version = intField(root, "standard");
    const overrides = root.object.get("overrides") orelse .null;
    if (game != .string or game.string.len == 0 or version == null or overrides != .object) {
        detail.set("override file needs 'game' (string), 'standard' (integer) and 'overrides' (object)", .{});
        return error.InvalidOverrides;
    }
    if (version.? < 1 or version.? > std.math.maxInt(u16)) {
        detail.set("override file: bad standard version {d}", .{version.?});
        return error.InvalidOverrides;
    }
    return .{ .game = game.string, .standard = @intCast(version.?), .overrides = overrides.object };
}

fn parseEntry(key: []const u8, entry: json.Value, detail: *ErrorDetail) Error!struct { json.Value, []const u8, ?json.Value } {
    if (entry != .object) {
        detail.set("override '{s}': must be {{\"value\", \"reason\", \"base\"}}", .{key});
        return error.InvalidOverrides;
    }
    var it = entry.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (!(std.mem.eql(u8, k, "value") or std.mem.eql(u8, k, "reason") or std.mem.eql(u8, k, "base"))) {
            detail.set("override '{s}': unknown field '{s}'", .{ key, k });
            return error.InvalidOverrides;
        }
    }
    const value = entry.object.get("value") orelse {
        detail.set("override '{s}': missing 'value'", .{key});
        return error.InvalidOverrides;
    };
    const reason = entry.object.get("reason") orelse .null;
    if (reason != .string or std.mem.trim(u8, reason.string, " \t\r\n").len == 0) {
        detail.set("override '{s}': needs a non-empty 'reason'", .{key});
        return error.MissingReason;
    }
    return .{ value, reason.string, entry.object.get("base") };
}

fn parseManifest(a: Allocator, bytes: []const u8, detail: *ErrorDetail) Error![]const []const u8 {
    const Manifest = struct { hooks: []const []const u8 = &.{} };
    const m = json.parseFromSliceLeaky(Manifest, a, bytes, .{}) catch {
        detail.set("manifest must be {{\"hooks\": [string...]}}", .{});
        return error.InvalidManifest;
    };
    for (m.hooks) |h| if (!contains(&schema.hooks, h)) {
        detail.set("manifest: unknown hook '{s}'", .{h});
        return error.UnknownHook;
    };
    return m.hooks;
}

fn checkNullsAreOpen(a: Allocator, v: json.Value, prefix: []const u8, detail: *ErrorDetail) Error!void {
    switch (v) {
        .null => {
            for (schema.open_keys) |ok| if (std.mem.eql(u8, ok.key, prefix)) return;
            detail.set("'{s}' is null but not an open key", .{prefix});
            return error.InvalidConfig;
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |kv| {
                const p = if (prefix.len == 0) kv.key_ptr.* else try std.fmt.allocPrint(a, "{s}.{s}", .{ prefix, kv.key_ptr.* });
                try checkNullsAreOpen(a, kv.value_ptr.*, p, detail);
            }
        },
        else => {},
    }
}

const Canon = struct {
    /// Compact JSON of the typed value.
    whole: []const u8,
    /// Per element, when the type is a slice.
    elems: ?[]const []const u8 = null,
};

/// Parses `v` as the type at `parts` inside `T` and returns its canonical JSON.
fn checkPath(comptime T: type, a: Allocator, parts: []const []const u8, v: json.Value) Error!Canon {
    if (parts.len == 0) {
        const typed = json.parseFromValueLeaky(T, a, v, .{}) catch return error.TypeMismatch;
        var c: Canon = .{ .whole = try json.Stringify.valueAlloc(a, typed, .{}) };
        const info = @typeInfo(T);
        if (info == .pointer and info.pointer.size == .slice) {
            const elems = try a.alloc([]const u8, typed.len);
            for (typed, elems) |x, *e| e.* = try json.Stringify.valueAlloc(a, x, .{});
            c.elems = elems;
        }
        return c;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |n, FT| {
                if (std.mem.eql(u8, n, parts[0])) return checkPath(FT, a, parts[1..], v);
            }
            return error.UnknownKey;
        },
        .optional => |o| return checkPath(o.child, a, parts, v),
        else => return error.UnknownKey,
    }
}

fn walk(root: json.Value, parts: []const []const u8) ?*json.Value {
    var cur = root;
    var slot: ?*json.Value = null;
    for (parts) |p| {
        if (cur != .object) return null;
        slot = cur.object.getPtr(p) orelse return null;
        cur = slot.?.*;
    }
    return slot;
}

fn cloneValue(a: Allocator, v: json.Value) Allocator.Error!json.Value {
    return switch (v) {
        .array => |arr| blk: {
            var out = json.Array.init(a);
            for (arr.items) |x| try out.append(try cloneValue(a, x));
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |kv| try out.put(a, kv.key_ptr.*, try cloneValue(a, kv.value_ptr.*));
            break :blk .{ .object = out };
        },
        else => v,
    };
}

fn intField(v: json.Value, name: []const u8) ?i64 {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .integer) f.integer else null;
}

fn objField(v: json.Value, name: []const u8) ?json.Value {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .object) f else null;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn lessString(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn overrideRow(w: *std.Io.Writer, d: Deviation) std.Io.Writer.Error!void {
    try w.writeAll("| ");
    try cell(w, d.key);
    try w.print(" | {s} | ", .{@tagName(d.kind)});
    try cell(w, d.standard);
    try w.writeAll(" | ");
    if (d.kind == .shadowed) try w.writeAll("written against ");
    try cell(w, d.value);
    try w.writeAll(" | ");
    try text(w, d.reason);
    try w.writeAll(" |\n");
}

fn deviationsMarkdown(a: Allocator, file: File, std_root: json.Value, devs: []const Deviation) Allocator.Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const status = if (std_root.object.get("status")) |s| (if (s == .string) s.string else "") else "";
    w.writer.print("# Economy deviations: {s}\n\nStandard economy v{d}", .{ file.game, file.standard }) catch return error.OutOfMemory;
    if (status.len > 0) w.writer.print(" ({s})", .{status}) catch return error.OutOfMemory;
    w.writer.print(", rules hash `{s}`. Generated by f2p-bake from the game's override file; do not edit.\n\n", .{file.rules_hash}) catch return error.OutOfMemory;
    if (objField(std_root, "unsigned")) |u| {
        const keys = u.object.get("keys") orelse json.Value{ .null = {} };
        if (keys == .array and keys.array.items.len > 0) {
            w.writer.writeAll("**Unsigned standard values** (proposed, not yet signed off by both owners):") catch return error.OutOfMemory;
            for (keys.array.items) |k| if (k == .string) {
                w.writer.print(" `{s}`", .{k.string}) catch return error.OutOfMemory;
            };
            w.writer.writeAll(".\n\n") catch return error.OutOfMemory;
        }
    }
    if (devs.len == 0) {
        w.writer.writeAll("No deviations: this game runs the standard as published.\n") catch return error.OutOfMemory;
        return w.written();
    }
    w.writer.writeAll("| Key | Kind | Standard | Game | Reason |\n| --- | --- | --- | --- | --- |\n") catch return error.OutOfMemory;
    for (devs) |d| {
        overrideRow(&w.writer, d) catch return error.OutOfMemory;
    }
    return w.written();
}
