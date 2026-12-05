const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const media_file_database = @import("media-file-database.zig");
const tree = @import("tree.zig");
const errors = utils.errors;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const ITimestampProvider = utils.timestamp_provider.ITimestampProvider;
const IBsonCollection = bdb.collection.IBsonCollection;
const IDatabaseOp = api.database_op.IDatabaseOp;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;

//
// Groups operations by target database path (databaseId on each op), in the order the paths are first seen.
// (Zig: the Map is a std.StringArrayHashMapUnmanaged; the lists and the map are allocated with the allocator.)
//
pub fn groupOpsByDatabaseId(allocator: std.mem.Allocator, ops: []const IDatabaseOp) !std.StringArrayHashMapUnmanaged(std.ArrayList(IDatabaseOp)) {
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(IDatabaseOp)) = .empty;
    for (ops) |op| {
        if (groups.getPtr(op.databaseId)) |existing| {
            try existing.append(allocator, op);
        }
        else {
            var group: std.ArrayList(IDatabaseOp) = .empty;
            try group.append(allocator, op);
            try groups.put(allocator, op.databaseId, group);
        }
    }
    return groups;
}

//
// Reads a JSON value as a BSON value. The strings and keys are borrowed from the JSON value, which must outlive the
// value; the documents' field arrays and the arrays' element arrays are allocated, and freed with
// deinitBorrowedValue.
//
fn toBsonValue(allocator: std.mem.Allocator, value: std.json.Value) !BsonValue {
    switch (value) {
        .null => return .null,
        .bool => |boolean| return .{ .boolean = boolean },
        .integer => |integer| return .{ .number = @floatFromInt(integer) },
        .float => |float| return .{ .number = float },
        .number_string => |text| return .{ .number = try std.fmt.parseFloat(f64, text) },
        .string => |text| return .{ .string = text },
        .array => |items| {
            const elements = try allocator.alloc(BsonValue, items.items.len);
            var initialized: usize = 0;
            errdefer {
                for (elements[0..initialized]) |*element| {
                    deinitBorrowedValue(element, allocator);
                }
                allocator.free(elements);
            }
            for (items.items, 0..) |item, index| {
                elements[index] = try toBsonValue(allocator, item);
                initialized += 1;
            }
            return .{
                .array = elements,
            };
        },
        .object => |object| {
            var document: BsonDocument = .empty;
            errdefer document.deinitFields(allocator);
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const converted = try toBsonValue(allocator, entry.value_ptr.*);
                document.put(allocator, entry.key_ptr.*, converted) catch |err| {
                    var freeable = converted;
                    deinitBorrowedValue(&freeable, allocator);
                    return err;
                };
            }
            return .{
                .document = document,
            };
        },
    }
}

//
// Frees the documents and arrays of a value built by toBsonValue: the field arrays and element arrays it allocated.
// The strings and keys are borrowed from the JSON the value was built from, so they are not freed.
//
fn deinitBorrowedValue(value: *BsonValue, allocator: std.mem.Allocator) void {
    switch (value.*) {
        .document => |*document| {
            for (document.fields.items) |*field| {
                deinitBorrowedValue(&field.value, allocator);
            }
            document.fields.deinit(allocator);
        },
        .array => |elements| {
            for (elements) |*element| {
                deinitBorrowedValue(element, allocator);
            }
            allocator.free(elements);
        },
        else => {},
    }
}

//
// Whether two values are the same: scalars by value, while objects
// and arrays only by identity, which a value read from an operation never has with one already in the record.
//
fn isSameValue(left: BsonValue, right: BsonValue) bool {
    switch (left) {
        .document, .array, .binary => {
            return false;
        },
        else => {
            return left.eql(right);
        },
    }
}

//
// Applies a single metadata operation using the given metadata collection.
//
pub fn applyMetadataDatabaseOps(allocator: std.mem.Allocator, io: std.Io, log: ILog, metadataCollection: *IBsonCollection, ops: []const IDatabaseOp) !void {
    for (ops) |op| {
        if (!std.mem.eql(u8, op.collectionName, "metadata")) {
            return errors.throwError("Unsupported collection \"{s}\". Only \"metadata\" is supported.", .{op.collectionName});
        }

        switch (op.op) {
            .set => |setOp| {
                // Every field except _id: the record is addressed by recordId, so an _id in the fields is ignored.
                var updates: BsonDocument = .empty;
                defer updates.deinitFields(allocator);
                defer {
                    for (updates.fields.items) |*field| {
                        deinitBorrowedValue(&field.value, allocator);
                    }
                }
                var iterator = setOp.fields.iterator();
                while (iterator.next()) |entry| {
                    if (std.mem.eql(u8, entry.key_ptr.*, "_id")) {
                        continue;
                    }
                    try updates.put(allocator, entry.key_ptr.*, try toBsonValue(allocator, entry.value_ptr.*));
                }
                _ = try metadataCollection.updateOne(io, log, op.recordId, updates, .{
                    .upsert = true,
                });
            },
            .push => |pushOp| {
                var existing = try metadataCollection.getOne(io, log, op.recordId) orelse {
                    return errors.throwError("Cannot push: metadata record \"{s}\" does not exist.", .{op.recordId});
                };
                defer existing.deinitFields(allocator);
                const previous = existing.get(pushOp.field);
                var asArray: std.ArrayList(BsonValue) = .empty;
                defer asArray.deinit(allocator);
                if (previous) |previousValue| {
                    if (previousValue == .array) {
                        try asArray.appendSlice(allocator, previousValue.array);
                    }
                }
                var value = try toBsonValue(allocator, pushOp.value);
                defer deinitBorrowedValue(&value, allocator);
                var included = false;
                for (asArray.items) |item| {
                    if (isSameValue(item, value)) {
                        included = true;
                        break;
                    }
                }
                if (!included) {
                    try asArray.append(allocator, value);
                }
                var partial: BsonDocument = .empty;
                defer partial.deinitFields(allocator);
                try partial.put(allocator, pushOp.field, .{
                    .array = asArray.items,
                });
                _ = try metadataCollection.updateOne(io, log, op.recordId, partial, .{});
            },
            .pull => |pullOp| {
                var existing = try metadataCollection.getOne(io, log, op.recordId) orelse {
                    return errors.throwError("Cannot pull: metadata record \"{s}\" does not exist.", .{op.recordId});
                };
                defer existing.deinitFields(allocator);
                const previous = existing.get(pullOp.field);
                var value = try toBsonValue(allocator, pullOp.value);
                defer deinitBorrowedValue(&value, allocator);
                var filtered: std.ArrayList(BsonValue) = .empty;
                defer filtered.deinit(allocator);
                if (previous) |previousValue| {
                    if (previousValue == .array) {
                        for (previousValue.array) |item| {
                            if (!isSameValue(item, value)) {
                                try filtered.append(allocator, item);
                            }
                        }
                    }
                }
                var partial: BsonDocument = .empty;
                defer partial.deinitFields(allocator);
                try partial.put(allocator, pullOp.field, .{
                    .array = filtered.items,
                });
                _ = try metadataCollection.updateOne(io, log, op.recordId, partial, .{});
            },
        }
    }
}

//
// Persists metadata changes to disk for one or more databases (grouped by each op's databaseId).
// uuidGenerator and timestampProvider are passed through to the BSON database; sessionId owns .db/write.lock during writes.
// baseDir is the directory a relative database path is resolved against: the dbs directory of the app's data directory, or empty for the working directory.
// (Zig: the write lock is acquired with 3 attempts, the default of acquireWriteLock's maxAttempts, as Zig has no default
// parameter values; the lock is released before the failure of the try block is returned, as the finally block does.)
//
pub fn applyDatabaseOps(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, uuidGenerator: IUuidGenerator, timestampProvider: ITimestampProvider, sessionId: []const u8, ops: []const IDatabaseOp, host: ?utils.native_caller.INativeCaller) !void {
    _ = host;
    if (ops.len == 0) {
        return;
    }

    var groups = try groupOpsByDatabaseId(allocator, ops);
    defer {
        for (groups.values()) |*group| {
            group.deinit(allocator);
        }
        groups.deinit(allocator);
    }
    for (groups.keys(), groups.values()) |databasePath, pathOps| {
        var created = try storage_zig.storage_factory.createStorage(allocator, io, baseDir, databasePath, null, null);
        defer created.deinit(allocator);
        const rawStorage = created.rawStorage;
        const assetStorage = created.storage;
        var database = try media_file_database.createMediaFileDatabase(allocator, assetStorage, uuidGenerator, timestampProvider);
        defer database.deinit();
        try media_file_database.loadSortIndexes(allocator, log, assetStorage, database.metadataCollection);

        if (!try api.write_lock.acquireWriteLock(allocator, io, log, rawStorage, sessionId, 3)) {
            return errors.throwError("Failed to acquire write lock.", .{});
        }

        const result = applyGroupUnderLock(allocator, io, log, assetStorage, rawStorage, database, pathOps.items);
        try api.write_lock.releaseWriteLock(allocator, io, log, rawStorage);
        try result;
    }
}

//
// The try block of applyDatabaseOps, run holding the write lock.
// Zig needs it as a function to release the lock whether it failed or not.
//
fn applyGroupUnderLock(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: storage_zig.storage.IStorage, rawStorage: storage_zig.storage.IStorage, database: media_file_database.IMediaFileDatabase, pathOps: []const IDatabaseOp) !void {
    try applyMetadataDatabaseOps(allocator, io, log, database.metadataCollection, pathOps);
    try database.bsonDatabase.commit(io, log);
    try tree.stampDatabaseModified(allocator, io, log, assetStorage, rawStorage);
}
