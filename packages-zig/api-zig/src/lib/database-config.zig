//
// Database config stored at .db/config.json.
// Created on init/upgrade; holds configuration only (currently origin).
// Runtime values (lastModifiedAt, lastSyncedAt, lastReplicatedAt, contentHash) live in the state
// file (.db/state.dat).
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const IStorage = storage_zig.storage.IStorage;
const retry = utils.retry.retry;
const errors = utils.errors;

//
// The path of the config file relative to the database root.
//
const CONFIG_PATH = ".db/config.json";

//
// The database config. Every field is optional (null means the key is absent).
// The `= null` defaults let std.json parse objects that leave keys out.
//
pub const IDatabaseConfig = struct {
    // Path or URI of the database this copy was replicated from.
    origin: ?[]const u8 = null,
};

//
// Reads .db/config.json for retry.
//
const ReadConfigOperation = struct {
    // The text that stands for this operation in the timeout message of retryOnce.
    pub const source = "() => rawStorage.read(\".db/config.json\")";

    // The storage to read from.
    rawStorage: IStorage,

    //
    // Reads the config file.
    //
    pub fn run(self: *ReadConfigOperation, allocator: std.mem.Allocator, io: std.Io, log: ILog) !?[]u8 {
        return self.rawStorage.read(allocator, io, log, CONFIG_PATH);
    }
};

//
// Writes .db/config.json for retry.
//
const WriteConfigOperation = struct {
    // The text that stands for this operation in the timeout message of retryOnce.
    pub const source = "() => rawStorage.write(\".db/config.json\", \"application/json\", Buffer.from(text, \"utf8\"))";

    // The storage to write to.
    rawStorage: IStorage,

    // The file contents.
    data: []const u8,

    //
    // Writes the config file.
    //
    pub fn run(self: *WriteConfigOperation, allocator: std.mem.Allocator, io: std.Io, _: ILog) !void {
        return self.rawStorage.write(allocator, io, CONFIG_PATH, "application/json", self.data);
    }
};

//
// Loads the database config from .db/config.json. Returns null if the file does not exist.
// (Zig: returns the parsed JSON document, so that
// updateDatabaseConfig keeps its keys and their order; JSON `null` in the file is returned as .null.
// The caller must call deinit() on the returned value when it is done with it.)
//
pub fn loadDatabaseConfig(allocator: std.mem.Allocator, io: std.Io, log: ILog, rawStorage: IStorage) !?std.json.Parsed(std.json.Value) {
    if (!try rawStorage.fileExists(allocator, io, CONFIG_PATH)) {
        return null;
    }
    var operation: ReadConfigOperation = .{
        .rawStorage = rawStorage,
    };
    const data = try retry(allocator, io, log, &operation, 3, 1_000, 2, 30_000, null) orelse {
        return null;
    };
    defer allocator.free(data);
    const text = data;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{
        .allocate = .alloc_always,

        // The last value of a repeated key is kept.
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        errors.recordError("SyntaxError", "JSON Parse error: {s}", .{@errorName(err)});
        return errors.throwWrappedError("Failed to parse database config at {s}", .{CONFIG_PATH});
    };
    return parsed;
}

//
// Saves the full database config to .db/config.json.
// (Zig: `config` is an IDatabaseConfig or a std.json.Value object; null fields are left out of the file.)
//
pub fn saveDatabaseConfig(allocator: std.mem.Allocator, io: std.Io, log: ILog, rawStorage: IStorage, config: anytype) !void {
    const text = try std.json.Stringify.valueAlloc(allocator, config, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    defer allocator.free(text);
    var operation: WriteConfigOperation = .{
        .rawStorage = rawStorage,
        .data = text,
    };
    try retry(allocator, io, log, &operation, 3, 1_000, 2, 30_000, null);
}

//
// Updates the database config by merging partial into the existing config (or empty object).
// (Zig has no partial type, so partial is an IDatabaseConfig and every field of it is present. A field
// that is null is a key present with no value: it overwrites the existing one, and the JSON writer
// leaves it out, so the key is removed from the config. A partial that leaves a key out of the merge cannot be written.
// No caller needs one.)
//
pub fn updateDatabaseConfig(allocator: std.mem.Allocator, io: std.Io, log: ILog, rawStorage: IStorage, partial: IDatabaseConfig) !void {
    const existing = try loadDatabaseConfig(allocator, io, log, rawStorage);
    defer {
        if (existing) |parsed| {
            parsed.deinit();
        }
    }

    // `{ ...existing ?? {}, ...partial }`: the keys of the existing object in order, then the keys of partial
    // (an existing key keeps its position). Spreading a value that is not an object adds no keys.
    var merged: std.json.ObjectMap = .empty;
    defer merged.deinit(allocator);
    if (existing) |parsed| {
        switch (parsed.value) {
            .object => |existingObject| {
                var iterator = existingObject.iterator();
                while (iterator.next()) |entry| {
                    try merged.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
                }
            },
            else => {},
        }
    }
    inline for (@typeInfo(IDatabaseConfig).@"struct".fields) |field| {
        if (@field(partial, field.name)) |value| {
            try merged.put(allocator, field.name, .{
                .string = value,
            });
        }
        else {
            _ = merged.orderedRemove(field.name);
        }
    }
    try saveDatabaseConfig(allocator, io, log, rawStorage, std.json.Value{
        .object = merged,
    });
}
