//
// Tests for apply-database-ops.zig.
//
// The tests of applyMetadataDatabaseOps use a real collection over an in-memory store, which is the collection the code runs against.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const node_utils = @import("node-utils-zig");
const bdb = @import("bdb-zig");
const serialization_zig = @import("serialization-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const DatabaseFixture = @import("database-fixture.zig").DatabaseFixture;
const apply_database_ops = node_api.apply_database_ops;
const media_file_database = node_api.media_file_database;
const IDatabaseOp = api.database_op.IDatabaseOp;
const IBsonCollection = bdb.collection.IBsonCollection;

//
// Valid BSON document id (16-byte hex) for tests that hit the real collection implementation.
//
const BSON_RECORD_ID = "a1b2c3d4-e5f6-7890-abcd-ef1234567890";

//
// A database op the page sends, with its inner op given as text.
//
const IOpJson = struct {
    // The path of the database the op is for.
    databaseId: []const u8,

    // The collection the op is for.
    collectionName: []const u8,

    // The id of the record the op changes.
    recordId: []const u8,

    // The inner op, as JSON text.
    op: utils.json.Raw,
};

//
// A set op: the fields to write into the record.
//
const ISetOpJson = struct {
    // Always "set".
    type: []const u8,

    // The fields to write, as JSON text.
    fields: utils.json.Raw,
};

//
// A push or pull op: the value to add to or take from an array field.
//
const IFieldOpJson = struct {
    // "push" or "pull".
    type: []const u8,

    // The name of the array field.
    field: []const u8,

    // The value to add or take, as JSON text.
    value: utils.json.Raw,
};

//
// The fields of a minimal asset, followed by any extra fields.
//
const IMinimalAssetJson = struct {
    // The asset's id.
    _id: []const u8,

    // The name of the original file.
    origFileName: []const u8,

    // The asset's content type.
    contentType: []const u8,

    // The width in pixels.
    width: u32,

    // The height in pixels.
    height: u32,

    // The asset's hash.
    hash: []const u8,

    // The date of the file.
    fileDate: []const u8,

    // The date of the upload.
    uploadDate: []const u8,

    // The micro thumbnail.
    micro: []const u8,

    // The dominant colour.
    color: [3]u8,

    // Extra fields, written after the ones above.
    extra: std.json.ObjectMap,

    //
    // Called by std.json when the asset is written: writes the declared fields in order, then the extra fields in place of the `extra` field.
    //
    pub fn jsonStringify(self: IMinimalAssetJson, json_writer: anytype) !void {
        try json_writer.beginObject();
        inline for (std.meta.fields(IMinimalAssetJson)) |field| {
            if (comptime !std.mem.eql(u8, field.name, "extra")) {
                try json_writer.objectField(field.name);
                try json_writer.write(@field(self, field.name));
            }
        }
        var iterator = self.extra.iterator();
        while (iterator.next()) |entry| {
            try json_writer.objectField(entry.key_ptr.*);
            try json_writer.write(entry.value_ptr.*);
        }
        try json_writer.endObject();
    }
};

//
// The fields of a minimal asset the page sends, with the extra fields added after them.
//
fn minimalAssetJson(allocator: std.mem.Allocator, id: []const u8, extra: std.json.ObjectMap) ![]const u8 {
    return utils.json.stringify(allocator, IMinimalAssetJson{
        ._id = id,
        .origFileName = "x.jpg",
        .contentType = "image/jpeg",
        .width = 1,
        .height = 1,
        .hash = "ab",
        .fileDate = "2020-01-01T00:00:00.000Z",
        .uploadDate = "2020-01-01T00:00:00.000Z",
        .micro = "",
        .color = .{ 0, 0, 0 },
        .extra = extra,
    });
}

//
// Extra asset fields holding a labels field, and the parse they read through, freed by deinit.
//
const ExtraFields = struct {
    // The parsed labels value the map points at, freed by deinit.
    parsed: std.json.Parsed(std.json.Value),

    // The extra fields.
    map: std.json.ObjectMap,

    //
    // Frees the parse and everything allocated in it.
    //
    fn deinit(self: *ExtraFields) void {
        self.parsed.deinit();
    }
};

//
// Extra asset fields holding a labels field with the value given as JSON text.
//
fn labelsField(allocator: std.mem.Allocator, labelsJson: []const u8) !ExtraFields {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, labelsJson, .{});
    errdefer parsed.deinit();
    var extra: std.json.ObjectMap = .empty;
    try extra.put(parsed.arena.allocator(), "labels", parsed.value);
    return .{ .parsed = parsed, .map = extra };
}

//
// The JSON text of a metadata database op with its inner op given as JSON text.
//
fn opJson(allocator: std.mem.Allocator, databaseId: []const u8, recordId: []const u8, innerOp: []const u8) ![]const u8 {
    return utils.json.stringify(allocator, IOpJson{
        .databaseId = databaseId,
        .collectionName = "metadata",
        .recordId = recordId,
        .op = .{
            .text = innerOp,
        },
    });
}

//
// The JSON text of a set op writing the fields given as JSON text.
//
fn setOpJson(allocator: std.mem.Allocator, fields: []const u8) ![]const u8 {
    return utils.json.stringify(allocator, ISetOpJson{
        .type = "set",
        .fields = .{
            .text = fields,
        },
    });
}

//
// The JSON text of a push or pull op on the array field with the value given as JSON text.
//
fn fieldOpJson(allocator: std.mem.Allocator, opType: []const u8, field: []const u8, value: []const u8) ![]const u8 {
    return utils.json.stringify(allocator, IFieldOpJson{
        .type = opType,
        .field = field,
        .value = .{
            .text = value,
        },
    });
}

//
// Reads a database op from the JSON the page sends.
//
const ParsedOp = struct {
    // The parsed JSON the op borrows its strings and values from, freed by deinit.
    parsed: std.json.Parsed(std.json.Value),

    // The operation.
    op: IDatabaseOp,

    //
    // Frees the parse the operation reads through.
    //
    fn deinit(self: *ParsedOp) void {
        self.parsed.deinit();
    }
};

fn opFromJson(allocator: std.mem.Allocator, text: []const u8) !ParsedOp {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    errdefer parsed.deinit();
    return .{
        .parsed = parsed,
        .op = try api.database_op.databaseOpFromJson(parsed.value),
    };
}

//
// Minimal database op for grouping tests (payload contents are irrelevant to groupOpsByDatabaseId).
//
fn groupingOp(allocator: std.mem.Allocator, databaseId: []const u8, recordId: []const u8) !ParsedOp {
    const inner = try setOpJson(allocator, "{}");
    defer allocator.free(inner);
    const text = try opJson(allocator, databaseId, recordId, inner);
    defer allocator.free(text);
    return opFromJson(allocator, text);
}

//
// A collection over an in-memory store.
//
const Fixture = struct {
    // The in-memory store.
    memory: MemoryStorage,

    // Deterministic uuids.
    uuidGenerator: node_utils.test_uuid_generator.TestUuidGenerator,

    // Deterministic time.
    timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider,

    // The collection under test.
    collection: *IBsonCollection,

    // The database the collection belongs to, freed by deinit.
    database: *bdb.database.BsonDatabase,

    //
    // Fills in the fixture.
    //
    fn init(fixture: *Fixture, allocator: std.mem.Allocator) !void {
        fixture.memory = MemoryStorage.init(allocator);
        fixture.uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
        fixture.timestampProvider = .{};
        fixture.database = try bdb.database.BsonDatabase.init(allocator, fixture.memory.asStorage(), ".db/bson", fixture.uuidGenerator.uuidGenerator(), fixture.timestampProvider.timestampProvider());
        fixture.collection = try fixture.database.collection("metadata");
    }

    //
    // Frees the database, the store and the generator.
    //
    fn deinit(fixture: *Fixture, allocator: std.mem.Allocator) void {
        fixture.database.deinit();
        fixture.memory.deinit(allocator);
        fixture.uuidGenerator.deinit(allocator);
    }
};

test "groupOpsByDatabaseId returns an empty map for an empty op list" {
    var groups = try apply_database_ops.groupOpsByDatabaseId(std.testing.allocator, &.{});
    defer {
        for (groups.values()) |*group| {
            group.deinit(std.testing.allocator);
        }
        groups.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 0), groups.count());
}

test "groupOpsByDatabaseId places a single op under its databaseId" {
    const allocator = std.testing.allocator;
    var op = try groupingOp(allocator, "/db/a", "r1");
    defer op.deinit();
    var groups = try apply_database_ops.groupOpsByDatabaseId(allocator, &.{ op.op });
    defer {
        for (groups.values()) |*group| {
            group.deinit(allocator);
        }
        groups.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), groups.count());
    try std.testing.expectEqual(@as(usize, 1), groups.get("/db/a").?.items.len);
    try std.testing.expectEqualStrings("r1", groups.get("/db/a").?.items[0].recordId);
}

test "groupOpsByDatabaseId appends ops for the same databaseId in input order" {
    const allocator = std.testing.allocator;
    var first = try groupingOp(allocator, "/db/shared", "first");
    defer first.deinit();
    var second = try groupingOp(allocator, "/db/shared", "second");
    defer second.deinit();
    var groups = try apply_database_ops.groupOpsByDatabaseId(allocator, &.{ first.op, second.op });
    defer {
        for (groups.values()) |*group| {
            group.deinit(allocator);
        }
        groups.deinit(allocator);
    }
    const grouped = groups.get("/db/shared").?.items;
    try std.testing.expectEqual(@as(usize, 2), grouped.len);
    try std.testing.expectEqualStrings("first", grouped[0].recordId);
    try std.testing.expectEqualStrings("second", grouped[1].recordId);
}

test "groupOpsByDatabaseId splits ops with different databaseIds into separate arrays" {
    const allocator = std.testing.allocator;
    var pathA = try groupingOp(allocator, "/db/a", "x");
    defer pathA.deinit();
    var pathB = try groupingOp(allocator, "/db/b", "y");
    defer pathB.deinit();
    var pathA2 = try groupingOp(allocator, "/db/a", "z");
    defer pathA2.deinit();
    var groups = try apply_database_ops.groupOpsByDatabaseId(allocator, &.{ pathA.op, pathB.op, pathA2.op });
    defer {
        for (groups.values()) |*group| {
            group.deinit(allocator);
        }
        groups.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), groups.count());
    try std.testing.expectEqual(@as(usize, 2), groups.get("/db/a").?.items.len);
    try std.testing.expectEqualStrings("x", groups.get("/db/a").?.items[0].recordId);
    try std.testing.expectEqualStrings("z", groups.get("/db/a").?.items[1].recordId);
    try std.testing.expectEqual(@as(usize, 1), groups.get("/db/b").?.items.len);
    try std.testing.expectEqualStrings("y", groups.get("/db/b").?.items[0].recordId);
}

test "groupOpsByDatabaseId iterates database keys in first-seen order" {
    const allocator = std.testing.allocator;
    var bFirst = try groupingOp(allocator, "/db/b", "1");
    defer bFirst.deinit();
    var aSecond = try groupingOp(allocator, "/db/a", "2");
    defer aSecond.deinit();
    var bThird = try groupingOp(allocator, "/db/b", "3");
    defer bThird.deinit();
    var groups = try apply_database_ops.groupOpsByDatabaseId(allocator, &.{ bFirst.op, aSecond.op, bThird.op });
    defer {
        for (groups.values()) |*group| {
            group.deinit(allocator);
        }
        groups.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), groups.keys().len);
    try std.testing.expectEqualStrings("/db/b", groups.keys()[0]);
    try std.testing.expectEqualStrings("/db/a", groups.keys()[1]);
}

test "applyMetadataDatabaseOps set with upsert creates a new metadata record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    const fields = try minimalAssetJson(allocator, "wrong-id-should-be-stripped", .empty);
    defer allocator.free(fields);
    const inner = try setOpJson(allocator, fields);
    defer allocator.free(inner);
    const text = try opJson(allocator, "/ignored-for-this-test", BSON_RECORD_ID, inner);
    defer allocator.free(text);
    var op = try opFromJson(allocator, text);
    defer op.deinit();

    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ op.op });

    var saved = (try fixture.collection.getOne(io, log, BSON_RECORD_ID)).?;
    defer saved.deinitFields(allocator);
    try std.testing.expectEqualStrings(BSON_RECORD_ID, saved.get("_id").?.string);
    try std.testing.expectEqualStrings("x.jpg", saved.get("origFileName").?.string);
}

test "applyMetadataDatabaseOps set merges into an existing record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    var description: std.json.ObjectMap = .empty;
    defer description.deinit(allocator);
    try description.put(allocator, "description", .{ .string = "old" });
    const existingFields = try minimalAssetJson(allocator, BSON_RECORD_ID, description);
    defer allocator.free(existingFields);
    const existingInner = try setOpJson(allocator, existingFields);
    defer allocator.free(existingInner);
    const existingText = try opJson(allocator, "/x", BSON_RECORD_ID, existingInner);
    defer allocator.free(existingText);
    var existing = try opFromJson(allocator, existingText);
    defer existing.deinit();
    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ existing.op });
    const changeInner = try setOpJson(allocator, "{\"description\":\"new\"}");
    defer allocator.free(changeInner);
    const changeText = try opJson(allocator, "/x", BSON_RECORD_ID, changeInner);
    defer allocator.free(changeText);
    var change = try opFromJson(allocator, changeText);
    defer change.deinit();

    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ change.op });

    var saved = (try fixture.collection.getOne(io, log, BSON_RECORD_ID)).?;
    defer saved.deinitFields(allocator);
    try std.testing.expectEqualStrings("new", saved.get("description").?.string);
    try std.testing.expectEqualStrings("x.jpg", saved.get("origFileName").?.string);
}

//
// Makes a record with a labels array, then applies an op of the given type and value to it, and returns the labels afterwards.
//
fn labelsAfter(log: ILog, allocator: std.mem.Allocator, startingFields: std.json.ObjectMap, opType: []const u8, value: []const u8) ![]const []const u8 {
    const io = std.testing.io;
    var fixture: *Fixture = try allocator.create(Fixture);
    try fixture.init(allocator);
    defer {
        fixture.deinit(allocator);
        allocator.destroy(fixture);
    }
    const startingJson = try minimalAssetJson(allocator, BSON_RECORD_ID, startingFields);
    defer allocator.free(startingJson);
    const createInner = try setOpJson(allocator, startingJson);
    defer allocator.free(createInner);
    const createText = try opJson(allocator, "/x", BSON_RECORD_ID, createInner);
    defer allocator.free(createText);
    var create = try opFromJson(allocator, createText);
    defer create.deinit();
    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ create.op });
    const valueJson = try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
    defer allocator.free(valueJson);
    const changeInner = try fieldOpJson(allocator, opType, "labels", valueJson);
    defer allocator.free(changeInner);
    const changeText = try opJson(allocator, "/x", BSON_RECORD_ID, changeInner);
    defer allocator.free(changeText);
    var change = try opFromJson(allocator, changeText);
    defer change.deinit();
    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ change.op });
    var saved = (try fixture.collection.getOne(io, log, BSON_RECORD_ID)).?;
    defer saved.deinitFields(allocator);
    var labels: std.ArrayList([]const u8) = .empty;
    for (saved.get("labels").?.array) |label| {
        try labels.append(allocator, try allocator.dupe(u8, label.string));
    }
    return labels.toOwnedSlice(allocator);
}

test "applyMetadataDatabaseOps push appends a value to an array field when absent" {
    const log = utils.mute_log.MuteLog.init();
    var startingFields = try labelsField(std.testing.allocator, "[\"x\"]");
    defer startingFields.deinit();
    const labels = try labelsAfter(log, std.testing.allocator, startingFields.map, "push", "y");
    defer {
        for (labels) |label| {
            std.testing.allocator.free(label);
        }
        std.testing.allocator.free(labels);
    }
    try std.testing.expectEqual(@as(usize, 2), labels.len);
    try std.testing.expectEqualStrings("x", labels[0]);
    try std.testing.expectEqualStrings("y", labels[1]);
}

test "applyMetadataDatabaseOps push does not duplicate an existing value" {
    const log = utils.mute_log.MuteLog.init();
    var startingFields = try labelsField(std.testing.allocator, "[\"x\"]");
    defer startingFields.deinit();
    const labels = try labelsAfter(log, std.testing.allocator, startingFields.map, "push", "x");
    defer {
        for (labels) |label| {
            std.testing.allocator.free(label);
        }
        std.testing.allocator.free(labels);
    }
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("x", labels[0]);
}

test "applyMetadataDatabaseOps push creates the array when the field is not an array" {
    const log = utils.mute_log.MuteLog.init();
    const labels = try labelsAfter(log, std.testing.allocator, .empty, "push", "x");
    defer {
        for (labels) |label| {
            std.testing.allocator.free(label);
        }
        std.testing.allocator.free(labels);
    }
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("x", labels[0]);
}

test "applyMetadataDatabaseOps push appends an object value even when an equal object is already there" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    var labels = try labelsField(allocator, "[{\"a\":1}]");
    defer labels.deinit();
    const createFields = try minimalAssetJson(allocator, BSON_RECORD_ID, labels.map);
    defer allocator.free(createFields);
    const createInner = try setOpJson(allocator, createFields);
    defer allocator.free(createInner);
    const createText = try opJson(allocator, "/x", BSON_RECORD_ID, createInner);
    defer allocator.free(createText);
    var create = try opFromJson(allocator, createText);
    defer create.deinit();
    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ create.op });
    const changeInner = try fieldOpJson(allocator, "push", "labels", "{\"a\":1}");
    defer allocator.free(changeInner);
    const changeText = try opJson(allocator, "/x", BSON_RECORD_ID, changeInner);
    defer allocator.free(changeText);
    var change = try opFromJson(allocator, changeText);
    defer change.deinit();

    try apply_database_ops.applyMetadataDatabaseOps(allocator, io, log, fixture.collection, &.{ change.op });

    var saved = (try fixture.collection.getOne(io, log, BSON_RECORD_ID)).?;
    defer saved.deinitFields(allocator);
    try std.testing.expectEqual(@as(usize, 2), saved.get("labels").?.array.len);
}

test "applyMetadataDatabaseOps pull removes a value from an array field" {
    const log = utils.mute_log.MuteLog.init();
    var startingFields = try labelsField(std.testing.allocator, "[\"x\",\"y\"]");
    defer startingFields.deinit();
    const labels = try labelsAfter(log, std.testing.allocator, startingFields.map, "pull", "x");
    defer {
        for (labels) |label| {
            std.testing.allocator.free(label);
        }
        std.testing.allocator.free(labels);
    }
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("y", labels[0]);
}

test "applyMetadataDatabaseOps push throws when the record is missing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    var op = try opFromJson(allocator, "{\"databaseId\":\"/x\",\"collectionName\":\"metadata\",\"recordId\":\"c1c2c3c4-e5f6-7890-abcd-ef1234567890\",\"op\":{\"type\":\"push\",\"field\":\"labels\",\"value\":\"x\"}}");
    defer op.deinit();

    try std.testing.expectError(error.Thrown, apply_database_ops.applyMetadataDatabaseOps(allocator, std.testing.io, log, fixture.collection, &.{ op.op }));
    try std.testing.expectEqualStrings("Cannot push: metadata record \"c1c2c3c4-e5f6-7890-abcd-ef1234567890\" does not exist.", utils.errors.errorMessage(error.Thrown));
}

test "applyMetadataDatabaseOps pull throws when the record is missing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    var op = try opFromJson(allocator, "{\"databaseId\":\"/x\",\"collectionName\":\"metadata\",\"recordId\":\"c1c2c3c4-e5f6-7890-abcd-ef1234567890\",\"op\":{\"type\":\"pull\",\"field\":\"labels\",\"value\":\"x\"}}");
    defer op.deinit();

    try std.testing.expectError(error.Thrown, apply_database_ops.applyMetadataDatabaseOps(allocator, std.testing.io, log, fixture.collection, &.{ op.op }));
    try std.testing.expectEqualStrings("Cannot pull: metadata record \"c1c2c3c4-e5f6-7890-abcd-ef1234567890\" does not exist.", utils.errors.errorMessage(error.Thrown));
}

test "applyMetadataDatabaseOps rejects unsupported collection names" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit(allocator);
    var op = try opFromJson(allocator, "{\"databaseId\":\"/x\",\"collectionName\":\"other\",\"recordId\":\"a1\",\"op\":{\"type\":\"set\",\"fields\":{\"description\":\"x\"}}}");
    defer op.deinit();

    try std.testing.expectError(error.Thrown, apply_database_ops.applyMetadataDatabaseOps(allocator, std.testing.io, log, fixture.collection, &.{ op.op }));
    try std.testing.expectEqualStrings("Unsupported collection \"other\". Only \"metadata\" is supported.", utils.errors.errorMessage(error.Thrown));
}

//
// A set op for a new record in the database at the path.
//
fn setOpFor(allocator: std.mem.Allocator, databasePath: []const u8, recordId: []const u8) !ParsedOp {
    const fields = try minimalAssetJson(allocator, recordId, .empty);
    defer allocator.free(fields);
    const inner = try setOpJson(allocator, fields);
    defer allocator.free(inner);
    const text = try opJson(allocator, databasePath, recordId, inner);
    defer allocator.free(text);
    return opFromJson(allocator, text);
}

test "applyDatabaseOps acquires write lock and persists metadata on a real database directory" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "apply-database-ops-lock");
    defer fixture.deinit(io, log);
    var op = try setOpFor(allocator, fixture.dir, BSON_RECORD_ID);
    defer op.deinit();

    try apply_database_ops.applyDatabaseOps(allocator, io, log, "", fixture.uuidGenerator.uuidGenerator(), fixture.timestampProvider.timestampProvider(), "session-1", &.{ op.op }, null);

    var created = try node_api.open_storage.openStorage(allocator, io, log, "", fixture.dir, null, null, null);
    defer created.deinit(allocator);
    var verifyDb = try media_file_database.createMediaFileDatabase(allocator, created.storage, fixture.uuidGenerator.uuidGenerator(), fixture.timestampProvider.timestampProvider());
    defer verifyDb.deinit();
    try media_file_database.loadSortIndexes(allocator, log, created.storage, verifyDb.metadataCollection);
    var loaded = (try verifyDb.metadataCollection.getOne(io, log, BSON_RECORD_ID)).?;
    defer loaded.deinitFields(allocator);
    try std.testing.expectEqualStrings("x.jpg", loaded.get("origFileName").?.string);
    // The lock is let go once the ops are applied.
    try std.testing.expect((try fixture.rawStorage.checkWriteLock(allocator, io, ".db/write.lock")) == null);
}

test "applyDatabaseOps does nothing for an empty op list" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);
    var timestampProvider: utils.timestamp_provider.TimestampProvider = .{};

    try apply_database_ops.applyDatabaseOps(allocator, io, log, "", uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider(), "session-1", &.{}, null);
}

test "applyDatabaseOps throws when another session holds the write lock, and changes nothing" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, memory.log, "apply-database-ops-locked");
    defer fixture.deinit(io, memory.log);
    try std.testing.expect(try fixture.rawStorage.acquireWriteLock(allocator, io, memory.log, ".db/write.lock", "another-session"));
    var op = try setOpFor(allocator, fixture.dir, BSON_RECORD_ID);
    defer op.deinit();

    try std.testing.expectError(error.Thrown, apply_database_ops.applyDatabaseOps(allocator, io, memory.log, "", fixture.uuidGenerator.uuidGenerator(), fixture.timestampProvider.timestampProvider(), "session-1", &.{ op.op }, null));
    try std.testing.expectEqualStrings("Failed to acquire write lock.", utils.errors.errorMessage(error.Thrown));
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Lock is currently held by \"another-session\"") != null);

    // The other session still holds its lock.
    const lockInfo = (try fixture.rawStorage.checkWriteLock(allocator, io, ".db/write.lock")).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings("another-session", lockInfo.owner);
}

//
// The current time as `new Date().toISOString()`.
//
fn isoNow(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try serialization_zig.js_date.writeIsoString(&text.writer, std.Io.Clock.real.now(io).toMilliseconds());
    return try allocator.dupe(u8, text.written());
}

test "applyDatabaseOps stamps lastModifiedAt on the database state after applying ops" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "apply-database-ops-stamp");
    defer fixture.deinit(io, log);
    var op = try setOpFor(allocator, fixture.dir, BSON_RECORD_ID);
    defer op.deinit();

    const before = try isoNow(allocator, io);
    defer allocator.free(before);
    try apply_database_ops.applyDatabaseOps(allocator, io, log, "", fixture.uuidGenerator.uuidGenerator(), fixture.timestampProvider.timestampProvider(), "session-1", &.{ op.op }, null);
    const after = try isoNow(allocator, io);
    defer allocator.free(after);

    var state = (try api.database_state.loadDatabaseState(allocator, io, log, fixture.rawStorage)).?;
    defer api.database_state.deinitDatabaseState(allocator, &state);
    try std.testing.expect(state.lastModifiedAt != null);
    try std.testing.expectEqual(@as(usize, 24), state.lastModifiedAt.?.len);
    try std.testing.expect(std.mem.order(u8, before, state.lastModifiedAt.?) != .gt);
    try std.testing.expect(std.mem.order(u8, state.lastModifiedAt.?, after) != .gt);
}

test "applyDatabaseOps writes state separately for each database group" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var fixtureA: DatabaseFixture = undefined;
    try fixtureA.init(allocator, io, log, "apply-database-ops-stamp-a");
    defer fixtureA.deinit(io, log);
    var fixtureB: DatabaseFixture = undefined;
    try fixtureB.init(allocator, io, log, "apply-database-ops-stamp-b");
    defer fixtureB.deinit(io, log);
    const recordIdB = "b1c2d3e4-f506-7890-abcd-ef1234567890";
    var opA = try setOpFor(allocator, fixtureA.dir, BSON_RECORD_ID);
    defer opA.deinit();
    var opB = try setOpFor(allocator, fixtureB.dir, recordIdB);
    defer opB.deinit();

    try apply_database_ops.applyDatabaseOps(allocator, io, log, "", fixtureA.uuidGenerator.uuidGenerator(), fixtureA.timestampProvider.timestampProvider(), "session-1", &.{ opA.op, opB.op }, null);

    var stateA = (try api.database_state.loadDatabaseState(allocator, io, log, fixtureA.rawStorage)).?;
    defer api.database_state.deinitDatabaseState(allocator, &stateA);
    var stateB = (try api.database_state.loadDatabaseState(allocator, io, log, fixtureB.rawStorage)).?;
    defer api.database_state.deinitDatabaseState(allocator, &stateB);
    try std.testing.expect(stateA.lastModifiedAt != null);
    try std.testing.expect(stateB.lastModifiedAt != null);
}
