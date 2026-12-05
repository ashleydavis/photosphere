//
// Tests for binary serialization and deserialization with versioning support.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const serialization_zig = @import("serialization-zig");
const memory_storage = @import("memory-storage.zig");
const serialization = serialization_zig.serialization;
const bson = serialization_zig.bson;
const errors = utils.errors;
const MemoryStorage = memory_storage.MemoryStorage;
const BinarySerializer = serialization.BinarySerializer;
const BinaryDeserializer = serialization.BinaryDeserializer;
const ISerializer = serialization.ISerializer;
const IDeserializer = serialization.IDeserializer;
const BsonDocument = bson.BsonDocument;
const BsonValue = bson.BsonValue;
const Sha256 = std.crypto.hash.sha2.Sha256;
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");

//
// The Io used by the tests.
//
const io = std.testing.io;

//
// Test data types and serializers
//
const TestDataV1 = struct {
    // A name.
    name: []const u8,

    // A number.
    value: i64,
};

//
// Version 2 test data (adds a description).
//
const TestDataV2 = struct {
    // A name.
    name: []const u8,

    // A number.
    value: i64,

    // A description.
    description: []const u8,
};

//
// Version 3 test data (adds tags).
//
const TestDataV3 = struct {
    // A name.
    name: []const u8,

    // A number.
    value: i64,

    // A description.
    description: []const u8,

    // Tags.
    tags: []const []const u8,
};

//
// What the deserializers return for any version.
//
const TestData = struct {
    // A name.
    name: []const u8,

    // A number.
    value: i64,

    // A description (v2 and later).
    description: ?[]const u8 = null,

    // Tags (v3 and later).
    tags: ?[]const []const u8 = null,

    //
    // Frees the strings and tags the JSON parser allocated for this value.
    //
    fn deinit(self: *TestData, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.description) |description| {
            allocator.free(description);
        }
        if (self.tags) |tags| {
            for (tags) |tag| {
                allocator.free(tag);
            }
            allocator.free(tags);
        }
    }
};

//
// Frees the JSON parser allocations of a value returned by loadWithBuffer.
//
fn deinitLoadedTestData(allocator: std.mem.Allocator, data: ?TestData) void {
    if (data) |value| {
        var owned = value;
        owned.deinit(allocator);
    }
}

//
// Serializer and deserializer functions that write data as a JSON string.
//
fn Json(comptime T: type) type {
    return struct {
        //
        // Writes data as a JSON string.
        //
        fn serialize(allocator: std.mem.Allocator, data: T, serializer: ISerializer) anyerror!void {
            const json = try std.json.Stringify.valueAlloc(allocator, data, .{});
            defer allocator.free(json);
            try serializer.writeString(json);
        }

        //
        // Reads data from a JSON string.
        //
        fn deserialize(allocator: std.mem.Allocator, context: void, deserializer: IDeserializer) anyerror!TestData {
            _ = context;
            const json_string = try deserializer.readString();
            return std.json.parseFromSliceLeaky(TestData, allocator, json_string, .{ .allocate = .alloc_always });
        }
    };
}

//
// Serializer functions for different versions
//
const serializeV1 = Json(TestDataV1).serialize;
const serializeV2 = Json(TestDataV2).serialize;
const serializeV3 = Json(TestDataV3).serialize;

//
// Deserializer functions for different versions
//
const deserializeV1 = Json(TestDataV1).deserialize;
const deserializeV2 = Json(TestDataV2).deserialize;
const deserializeV3 = Json(TestDataV3).deserialize;

//
// A deserializer map entry for the test data.
//
const Entry = serialization.DeserializerEntry(TestData, void);

//
// Checks that two strings are equal.
//
fn expectString(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(expected, actual);
}

//
// Checks that the loaded data equals the expected data.
//
fn expectTestData(expected: TestData, actual: ?TestData) !void {
    const loaded = actual orelse {
        return error.TestExpectedData;
    };
    try expectString(expected.name, loaded.name);
    try std.testing.expectEqual(expected.value, loaded.value);
    if (expected.description) |description| {
        try expectString(description, loaded.description.?);
    }
    else {
        try std.testing.expect(loaded.description == null);
    }
    if (expected.tags) |tags| {
        try std.testing.expectEqual(tags.len, loaded.tags.?.len);
        for (tags, loaded.tags.?) |tag, loaded_tag| {
            try expectString(tag, loaded_tag);
        }
    }
    else {
        try std.testing.expect(loaded.tags == null);
    }
}

//
// Checks that a call failed with error.Thrown and a message containing the given text.
//
fn expectThrownContaining(result: anytype, text: []const u8) !void {
    if (result) |_| {
        return error.TestExpectedError;
    }
    else |err| {
        try std.testing.expectEqual(error.Thrown, err);
        if (std.mem.indexOf(u8, errors.lastErrorMessage(), text) == null) {
            std.debug.print("message '{s}' does not contain '{s}'\n", .{ errors.lastErrorMessage(), text });
            return error.TestUnexpectedMessage;
        }
    }
}

//
// Reads a fixture file.
//
fn readFixture(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const fixture_path = try std.fs.path.join(allocator, &.{ "serialization-zig", "src", "test", "fixtures", name });
    defer allocator.free(fixture_path);
    return std.Io.Dir.cwd().readFileAlloc(io, fixture_path, allocator, .unlimited);
}

//
// Frees the allocations in a value a test built: its arrays and the field lists of its documents. The strings and binary
// data it was built from belong to the test and are not freed.
//
fn deinitBuiltValue(allocator: std.mem.Allocator, value: *BsonValue) void {
    switch (value.*) {
        .document => |*document| {
            deinitBuiltDocument(allocator, document);
        },
        .array => |elements| {
            for (elements) |*element| {
                deinitBuiltValue(allocator, element);
            }
            allocator.free(elements);
        },
        else => {},
    }
}

//
// Frees the field list of a document a test built, along with the arrays and nested documents in its values (see
// deinitBuiltValue).
//
fn deinitBuiltDocument(allocator: std.mem.Allocator, document: *BsonDocument) void {
    for (document.fields.items) |*field| {
        deinitBuiltValue(allocator, &field.value);
    }
    document.deinitFields(allocator);
}

// ---------------------------------------------------------------------------------------------------------------
// save function
// ---------------------------------------------------------------------------------------------------------------

test "should save data with version header" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV1 = .{ .name = "test", .value = 42 };
    const filePath = "test.bin";
    const version = 1;

    try serialization.save(allocator, io, log, &storage, filePath, data, version, "TEST", serializeV1);

    const savedBuffer = (try storage.read(allocator, io, log, filePath)).?;
    defer allocator.free(savedBuffer);
    try std.testing.expect(savedBuffer.len > 40); // Version (4) + type (4) + data + checksum (32)

    // Check version header
    try std.testing.expectEqual(@as(u32, version), std.mem.readInt(u32, savedBuffer[0..4], .little));
    try expectString("TEST", savedBuffer[4..8]);

    // Check checksum footer exists (32 bytes for SHA-256)
    const savedChecksum = savedBuffer[savedBuffer.len - 32 ..];
    try std.testing.expectEqual(@as(usize, 32), savedChecksum.len);

    // Check payload (after version and type)
    var deserializer = BinaryDeserializer.init(allocator, savedBuffer[8 .. savedBuffer.len - 32]);
    var deserializedData = try std.json.parseFromSliceLeaky(TestData, allocator, try deserializer.readString(), .{ .allocate = .alloc_always });
    defer deserializedData.deinit(allocator);
    try expectTestData(.{ .name = "test", .value = 42 }, deserializedData);
}

test "should handle different data types" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const Serializers = struct {
        fn stringSerializer(_: std.mem.Allocator, data: []const u8, serializer: ISerializer) anyerror!void {
            try serializer.writeString(data);
        }
        fn numberSerializer(_: std.mem.Allocator, data: i32, serializer: ISerializer) anyerror!void {
            try serializer.writeInt32(data);
        }
    };
    var objectData = try BsonDocument.fromFields(allocator, &.{.{ .key = "foo", .value = .{ .string = "bar" } }});
    defer objectData.deinitFields(allocator);
    const ObjectSerializer = struct {
        fn objectSerializer(_: std.mem.Allocator, data: BsonDocument, serializer: ISerializer) anyerror!void {
            try serializer.writeBSON(data);
        }
    };

    try serialization.save(allocator, io, log, &storage, "string.bin", @as([]const u8, "hello world"), 1, "TEST", Serializers.stringSerializer);
    try serialization.save(allocator, io, log, &storage, "number.bin", @as(i32, 12345), 2, "TEST", Serializers.numberSerializer);
    try serialization.save(allocator, io, log, &storage, "object.bin", objectData, 3, "TEST", ObjectSerializer.objectSerializer);

    try std.testing.expect(storage.fileExists("string.bin"));
    try std.testing.expect(storage.fileExists("number.bin"));
    try std.testing.expect(storage.fileExists("object.bin"));
}

test "should handle large version numbers" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV1 = .{ .name = "test", .value = 42 };
    const largeVersion: u32 = 0xFFFFFFFF; // Maximum 32-bit unsigned integer

    try serialization.save(allocator, io, log, &storage, "large-version.bin", data, largeVersion, "TEST", serializeV1);

    const savedBuffer = (try storage.read(allocator, io, log, "large-version.bin")).?;
    defer allocator.free(savedBuffer);
    try std.testing.expectEqual(largeVersion, std.mem.readInt(u32, savedBuffer[0..4], .little));
}

test "save throws when the type code is not 4 characters" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV1 = .{ .name = "test", .value = 42 };
    try expectThrownContaining(serialization.save(allocator, io, log, &storage, "bad.bin", data, 1, "TOOLONG", serializeV1), "Type code must be exactly 4 ASCII characters, got \"TOOLONG\" (length 7)");
}

test "save counts the type code in UTF-16 code units and writes the low byte of each, like Buffer.from(typeCode, \"ascii\")" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV1 = .{ .name = "test", .value = 42 };

    // "aé€" is three characters and seven bytes of UTF-8; "a😀" is three UTF-16 code units (the emoji is two).
    try expectThrownContaining(serialization.save(allocator, io, log, &storage, "short.bin", data, 1, "aé€", serializeV1), "Type code must be exactly 4 ASCII characters, got \"aé€\" (length 3)");
    try expectThrownContaining(serialization.save(allocator, io, log, &storage, "emoji.bin", data, 1, "a😀", serializeV1), "Type code must be exactly 4 ASCII characters, got \"a😀\" (length 3)");

    // U+00E9 becomes 0xE9, U+20AC becomes 0xAC, and the two halves of U+1F600 (D83D DE00) become 0x3D and 0x00.
    try serialization.save(allocator, io, log, &storage, "wide.bin", data, 1, "aé€x", serializeV1);
    const wideBuffer = (try storage.read(allocator, io, log, "wide.bin")).?;
    defer allocator.free(wideBuffer);
    try std.testing.expectEqualSlices(u8, &.{ 0x61, 0xE9, 0xAC, 0x78 }, wideBuffer[4..8]);
    try serialization.save(allocator, io, log, &storage, "pair.bin", data, 1, "a😀b", serializeV1);
    const pairBuffer = (try storage.read(allocator, io, log, "pair.bin")).?;
    defer allocator.free(pairBuffer);
    try std.testing.expectEqualSlices(u8, &.{ 0x61, 0x3D, 0x00, 0x62 }, pairBuffer[4..8]);
}

test "readString replaces each ill-formed UTF-8 sequence with U+FFFD, like toString(\"utf8\")" {
    const allocator = std.testing.allocator;

    // The bytes and the text Bun's toString("utf8") gives for them: a lone 0xFF, a truncated three-byte sequence, a truncated
    // four-byte sequence and an encoded surrogate (0xED 0xA0 0x80, three replacements).
    const bytes = [_]u8{ 0x61, 0xFF, 0x62, 0xE2, 0x82, 0x63, 0xF0, 0x9F, 0x98, 0xED, 0xA0, 0x80 };
    var serializer = try BinarySerializer.init(allocator, 64);
    defer serializer.deinit();
    try serializer.writeUInt32(bytes.len);
    try serializer.writeBytes(&bytes);
    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());
    const text = try deserializer.readString();
    defer allocator.free(text);
    try std.testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}c\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}", text);
}

test "save output matches the golden fixture" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV1 = .{ .name = "test", .value = 42 };
    try serialization.save(allocator, io, log, &storage, "save.bin", data, 1, "TEST", serializeV1);

    const expected = try readFixture(allocator, "save-v6.bin");
    defer allocator.free(expected);
    const actual = (try storage.read(allocator, io, log, "save.bin")).?;
    defer allocator.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

// ---------------------------------------------------------------------------------------------------------------
// load function
// ---------------------------------------------------------------------------------------------------------------

test "should load data using correct deserializer based on version" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const dataV1: TestDataV1 = .{ .name = "test", .value = 42 };
    const dataV2: TestDataV2 = .{ .name = "test", .value = 42, .description = "a test object" };

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
        .{ .version = 2, .deserializer = deserializeV2 },
    };

    // Save v1 data
    try serialization.save(allocator, io, log, &storage, "data-v1.bin", dataV1, 1, "TEST", serializeV1);
    // Save v2 data
    try serialization.save(allocator, io, log, &storage, "data-v2.bin", dataV2, 2, "TEST", serializeV2);

    // Load and verify v1 data
    const loadedV1 = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "data-v1.bin", "TEST", {}, &deserializers);
    defer if (loadedV1.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loadedV1.data);
    try expectTestData(.{ .name = "test", .value = 42 }, loadedV1.data);

    // Load and verify v2 data
    const loadedV2 = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "data-v2.bin", "TEST", {}, &deserializers);
    defer if (loadedV2.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loadedV2.data);
    try expectTestData(.{ .name = "test", .value = 42, .description = "a test object" }, loadedV2.data);
}

test "should throw UnsupportedVersionError for unknown version" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV3 = .{
        .name = "test",
        .value = 42,
        .description = "a test object",
        .tags = &.{ "tag1", "tag2" },
    };

    // Save with version 3
    try serialization.save(allocator, io, log, &storage, "data-v3.bin", data, 3, "TEST", serializeV3);

    // Try to load with deserializers that only support v1 and v2
    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
        .{ .version = 2, .deserializer = deserializeV2 },
    };

    const result = serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "data-v3.bin", "TEST", {}, &deserializers);
    try expectThrownContaining(result, "No deserializer found for version 3");
    try expectString("UnsupportedVersionError", errors.lastErrorName());
    try expectString("No deserializer found for version 3 from file data-v3.bin. Available versions: 2, 1", errors.lastErrorMessage());
}

test "should throw error for empty or too small files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    // Test with completely empty file (hits minimum 4-byte check)
    try storage.write(allocator, io, "empty.bin", null, "");
    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "empty.bin", "TEST", {}, &deserializers), "too small");
    try expectString("File 'empty.bin' is too small. File has 0 bytes, minimum 4.", errors.lastErrorMessage());

    // Test with file smaller than v6 minimum (40 bytes); treated as legacy and fails checksum
    try storage.write(allocator, io, "small.bin", null, &([_]u8{0} ** 39));
    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "small.bin", "TEST", {}, &deserializers), "Checksum mismatch");
}

test "should return undefined for non-existent files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    const result = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "non-existent.bin", "TEST", {}, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    try std.testing.expect(result.data == null);
}

test "should handle files with minimal data" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const Deserializers = struct {
        fn readString(_: std.mem.Allocator, _: void, deserializer: IDeserializer) anyerror![]const u8 {
            return deserializer.readString();
        }
    };
    const deserializers = [_]serialization.DeserializerEntry([]const u8, void){
        .{ .version = 1, .deserializer = Deserializers.readString },
    };

    // Create a file with v6 layout: version (4) + type (4) + payload + checksum (32)
    const dataWithVersionAndType = [_]u8{ 1, 0, 0, 0, 'T', 'E', 'S', 'T', 0, 0, 0, 0 };
    var checksum: [32]u8 = undefined;
    Sha256.hash(&dataWithVersionAndType, &checksum, .{});
    const fileBuffer = try std.mem.concat(allocator, u8, &.{ &dataWithVersionAndType, &checksum });
    defer allocator.free(fileBuffer);

    try storage.write(allocator, io, "minimal.bin", null, fileBuffer);

    const result = try serialization.loadWithBuffer([]const u8, allocator, io, log, &storage, "minimal.bin", "TEST", {}, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    try expectString("", result.data.?);
}

test "load passes the context to the deserializer" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const Deserializers = struct {
        fn readWithOffset(_: std.mem.Allocator, offset: *const u32, deserializer: IDeserializer) anyerror!u32 {
            return offset.* + try deserializer.readUInt32();
        }
        fn writeValue(_: std.mem.Allocator, data: u32, serializer: ISerializer) anyerror!void {
            try serializer.writeUInt32(data);
        }
    };
    try serialization.save(allocator, io, log, &storage, "value.bin", @as(u32, 5), 1, "TEST", Deserializers.writeValue);

    const offset: u32 = 100;
    const deserializers = [_]serialization.DeserializerEntry(u32, *const u32){
        .{ .version = 1, .deserializer = Deserializers.readWithOffset },
    };
    const result = try serialization.loadWithBuffer(u32, allocator, io, log, &storage, "value.bin", "TEST", &offset, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    try std.testing.expectEqual(@as(?u32, 105), result.data);
}

test "load reads legacy files with and without checksum (golden fixtures)" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    const legacyChecksumFixture = try readFixture(allocator, "legacy-checksum.bin");
    defer allocator.free(legacyChecksumFixture);
    const legacyNoChecksumFixture = try readFixture(allocator, "legacy-no-checksum.bin");
    defer allocator.free(legacyNoChecksumFixture);
    const legacyShortFixture = try readFixture(allocator, "legacy-short.bin");
    defer allocator.free(legacyShortFixture);
    const saveV6Fixture = try readFixture(allocator, "save-v6.bin");
    defer allocator.free(saveV6Fixture);

    try storage.write(allocator, io, "legacy-checksum.bin", null, legacyChecksumFixture);
    try storage.write(allocator, io, "legacy-no-checksum.bin", null, legacyNoChecksumFixture);
    try storage.write(allocator, io, "legacy-short.bin", null, legacyShortFixture);
    try storage.write(allocator, io, "save-v6.bin", null, saveV6Fixture);

    const legacyChecksum = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "legacy-checksum.bin", "TEST", {}, &deserializers);
    defer if (legacyChecksum.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, legacyChecksum.data);
    try expectTestData(.{ .name = "legacy with checksum", .value = 1 }, legacyChecksum.data);

    const legacyNoChecksum = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "legacy-no-checksum.bin", "TEST", {}, &deserializers);
    defer if (legacyNoChecksum.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, legacyNoChecksum.data);
    try expectTestData(.{ .name = "legacy without checksum", .value = 2 }, legacyNoChecksum.data);

    const savedV6 = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "save-v6.bin", "TEST", {}, &deserializers);
    defer if (savedV6.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, savedV6.data);
    try expectTestData(.{ .name = "test", .value = 42 }, savedV6.data);

    const ShortDeserializer = struct {
        fn readShort(_: std.mem.Allocator, _: void, deserializer: IDeserializer) anyerror![]const u8 {
            return deserializer.readString();
        }
    };
    const shortDeserializers = [_]serialization.DeserializerEntry([]const u8, void){
        .{ .version = 1, .deserializer = ShortDeserializer.readShort },
    };
    const short = try serialization.loadWithBuffer([]const u8, allocator, io, log, &storage, "legacy-short.bin", "TEST", {}, &shortDeserializers);
    defer if (short.buffer) |buffer| allocator.free(buffer);
    try expectString("{\"a\":1}", short.data.?);
}

test "load of a v6 file with a different type code falls back to the legacy layout" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const data: TestDataV1 = .{ .name = "test", .value = 42 };
    try serialization.save(allocator, io, log, &storage, "other.bin", data, 1, "OTHR", serializeV1);

    // The checksum matches, so the legacy path reads [version][payload] where the payload starts with "OTHR".
    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };
    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "other.bin", "TEST", {}, &deserializers), "Cannot read");
}

// ---------------------------------------------------------------------------------------------------------------
// round-trip compatibility
// ---------------------------------------------------------------------------------------------------------------

test "should maintain data integrity across save/load cycles" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
        .{ .version = 2, .deserializer = deserializeV2 },
        .{ .version = 3, .deserializer = deserializeV3 },
    };

    try serialization.save(allocator, io, log, &storage, "roundtrip-v1.bin", TestDataV1{ .name = "simple", .value = 123 }, 1, "TEST", serializeV1);
    try serialization.save(allocator, io, log, &storage, "roundtrip-v2.bin", TestDataV2{ .name = "complex", .value = 456, .description = "test description" }, 2, "TEST", serializeV2);
    try serialization.save(allocator, io, log, &storage, "roundtrip-v3.bin", TestDataV3{ .name = "full", .value = 789, .description = "full test", .tags = &.{ "a", "b", "c" } }, 3, "TEST", serializeV3);

    const loadedV1 = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "roundtrip-v1.bin", "TEST", {}, &deserializers);
    defer if (loadedV1.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loadedV1.data);
    try expectTestData(.{ .name = "simple", .value = 123 }, loadedV1.data);

    const loadedV2 = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "roundtrip-v2.bin", "TEST", {}, &deserializers);
    defer if (loadedV2.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loadedV2.data);
    try expectTestData(.{ .name = "complex", .value = 456, .description = "test description" }, loadedV2.data);

    const loadedV3 = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "roundtrip-v3.bin", "TEST", {}, &deserializers);
    defer if (loadedV3.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loadedV3.data);
    try expectTestData(.{ .name = "full", .value = 789, .description = "full test", .tags = &.{ "a", "b", "c" } }, loadedV3.data);
}

test "should handle special characters and binary data" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const specialName = "🚀 Unicode test with émojis and spëcial chars; This contains null bytes: \x00\x01\x02\xc3\xbf";
    const data: TestDataV3 = .{ .name = specialName, .value = 9007199254740991, .description = "", .tags = &.{ "many levels", "" } };

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV3 },
    };

    try serialization.save(allocator, io, log, &storage, "special.bin", data, 1, "TEST", serializeV3);
    const loadedData = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "special.bin", "TEST", {}, &deserializers);
    defer if (loadedData.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loadedData.data);

    try expectTestData(.{ .name = specialName, .value = 9007199254740991, .description = "", .tags = &.{ "many levels", "" } }, loadedData.data);
}

// ---------------------------------------------------------------------------------------------------------------
// checksum verification
// ---------------------------------------------------------------------------------------------------------------

test "should detect corrupted data with checksum mismatch" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    // Save valid data
    try serialization.save(allocator, io, log, &storage, "valid.bin", TestDataV1{ .name = "test", .value = 42 }, 1, "TEST", serializeV1);

    const corruptedBuffer = (try storage.read(allocator, io, log, "valid.bin")).?;
    defer allocator.free(corruptedBuffer);
    if (corruptedBuffer.len > 12) {
        corruptedBuffer[8] = corruptedBuffer[8] ^ 0xFF;
    }

    try storage.write(allocator, io, "corrupted.bin", null, corruptedBuffer);

    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "corrupted.bin", "TEST", {}, &deserializers), "Checksum mismatch");
}

test "should detect corrupted checksum header" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    try serialization.save(allocator, io, log, &storage, "valid.bin", TestDataV1{ .name = "test", .value = 42 }, 1, "TEST", serializeV1);

    const corruptedBuffer = (try storage.read(allocator, io, log, "valid.bin")).?;
    defer allocator.free(corruptedBuffer);
    var badChecksum: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&badChecksum, "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef");
    @memcpy(corruptedBuffer[corruptedBuffer.len - 32 ..], &badChecksum);

    try storage.write(allocator, io, "bad-checksum.bin", null, corruptedBuffer);

    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "bad-checksum.bin", "TEST", {}, &deserializers), "Checksum mismatch");
}

test "should show exact checksum values in error message" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    try serialization.save(allocator, io, log, &storage, "valid.bin", TestDataV1{ .name = "test", .value = 42 }, 1, "TEST", serializeV1);

    const corruptedBuffer = (try storage.read(allocator, io, log, "valid.bin")).?;
    defer allocator.free(corruptedBuffer);
    var badChecksum: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&badChecksum, "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef");
    @memcpy(corruptedBuffer[corruptedBuffer.len - 32 ..], &badChecksum);

    try storage.write(allocator, io, "bad-checksum.bin", null, corruptedBuffer);

    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "bad-checksum.bin", "TEST", {}, &deserializers), "Checksum mismatch");

    // Verify it contains the expected and actual checksums in hex (32-byte format)
    var calculated: [32]u8 = undefined;
    Sha256.hash(corruptedBuffer[0 .. corruptedBuffer.len - 32], &calculated, .{});
    const expectedMessage = try std.fmt.allocPrint(allocator, "Checksum mismatch: expected 1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef, got {x}", .{&calculated});
    defer allocator.free(expectedMessage);
    try expectString(expectedMessage, errors.lastErrorMessage());
}

// ---------------------------------------------------------------------------------------------------------------
// error handling
// ---------------------------------------------------------------------------------------------------------------

test "should handle serializer errors gracefully" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const Serializers = struct {
        fn badSerializer(_: std.mem.Allocator, _: TestDataV1, _: ISerializer) anyerror!void {
            return errors.throwError("Serializer error", .{});
        }
    };

    try expectThrownContaining(serialization.save(allocator, io, log, &storage, "bad.bin", TestDataV1{ .name = "data", .value = 1 }, 1, "TEST", Serializers.badSerializer), "Serializer error");
    try std.testing.expect(!storage.fileExists("bad.bin"));
}

test "should handle deserializer errors gracefully" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const Functions = struct {
        fn goodSerializer(_: std.mem.Allocator, data: []const u8, serializer: ISerializer) anyerror!void {
            try serializer.writeString(data);
        }
        fn badDeserializer(_: std.mem.Allocator, _: void, _: IDeserializer) anyerror![]const u8 {
            return errors.throwError("Deserializer error", .{});
        }
    };

    // Save valid data
    try serialization.save(allocator, io, log, &storage, "good-data.bin", @as([]const u8, "test"), 1, "TEST", Functions.goodSerializer);

    const deserializers = [_]serialization.DeserializerEntry([]const u8, void){
        .{ .version = 1, .deserializer = Functions.badDeserializer },
    };

    try expectThrownContaining(serialization.loadWithBuffer([]const u8, allocator, io, log, &storage, "good-data.bin", "TEST", {}, &deserializers), "Deserializer error");
}

// ---------------------------------------------------------------------------------------------------------------
// BSON serialization
// ---------------------------------------------------------------------------------------------------------------

test "should write and read BSON objects with type safety" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    var array = [_]BsonValue{ .{ .number = 1 }, .{ .number = 2 }, .{ .number = 3 } };
    var nested = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "array", .value = .{ .array = &array } },
        .{ .key = "bool", .value = .{ .boolean = true } },
    });
    defer nested.deinitFields(allocator);
    var testObj = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
        .{ .key = "nested", .value = .{ .document = nested } },
    });
    defer testObj.deinitFields(allocator);

    // Write BSON object
    try serializer.writeBSON(testObj);

    // Get buffer and create deserializer
    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());

    // Read BSON object back
    var result = try deserializer.readBSON();
    defer result.deinit(allocator);

    try std.testing.expect(result.eql(testObj));
    try expectString("test", result.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 42), result.get("value").?.number);
}

test "should handle multiple BSON objects in sequence with different types" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    var data = [_]BsonValue{ .{ .number = 1 }, .{ .number = 2 }, .{ .number = 3 } };
    var obj1 = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "id", .value = .{ .number = 1 } },
        .{ .key = "name", .value = .{ .string = "first" } },
    });
    defer obj1.deinitFields(allocator);
    var obj2 = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "id", .value = .{ .number = 2 } },
        .{ .key = "name", .value = .{ .string = "second" } },
        .{ .key = "data", .value = .{ .array = &data } },
    });
    defer obj2.deinitFields(allocator);
    var deep = try BsonDocument.fromFields(allocator, &.{.{ .key = "deep", .value = .{ .string = "value" } }});
    defer deep.deinitFields(allocator);
    var nested = try BsonDocument.fromFields(allocator, &.{.{ .key = "nested", .value = .{ .document = deep } }});
    defer nested.deinitFields(allocator);
    var obj3 = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "id", .value = .{ .number = 3 } },
        .{ .key = "complex", .value = .{ .document = nested } },
    });
    defer obj3.deinitFields(allocator);

    // Write multiple BSON objects
    try serializer.writeBSON(obj1);
    try serializer.writeBSON(obj2);
    try serializer.writeBSON(obj3);

    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());

    // Read objects back in order
    var read1 = try deserializer.readBSON();
    defer read1.deinit(allocator);
    try std.testing.expect(read1.eql(obj1));
    var read2 = try deserializer.readBSON();
    defer read2.deinit(allocator);
    try std.testing.expect(read2.eql(obj2));
    var read3 = try deserializer.readBSON();
    defer read3.deinit(allocator);
    try std.testing.expect(read3.eql(obj3));
}

test "should handle empty BSON objects" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    try serializer.writeBSON(BsonDocument.empty);

    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());
    var result = try deserializer.readBSON();
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), result.count());
}

test "should handle BSON with special types" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    var specialObj = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "date", .value = .{ .date = 1672531200000 } },
        .{ .key = "buffer", .value = .{ .binary = .{ .subType = 0, .data = "hello" } } },
        .{ .key = "null_value", .value = .null },
        .{ .key = "undefined_value", .value = .undefined },
        .{ .key = "number", .value = .{ .number = 3.14159 } },
        .{ .key = "bigNumber", .value = .{ .number = 9007199254740991 } },
    });
    defer specialObj.deinitFields(allocator);

    try serializer.writeBSON(specialObj);

    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());
    var result = try deserializer.readBSON();
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(i64, 1672531200000), result.get("date").?.date);
    // BSON wraps Buffer in Binary type, so we need to check the underlying buffer
    try expectString("hello", result.get("buffer").?.binary.data);
    try std.testing.expect(result.get("null_value").? == .null);
    try std.testing.expectEqual(@as(f64, 3.14159), result.get("number").?.number);
    try std.testing.expectEqual(@as(f64, 9007199254740991), result.get("bigNumber").?.number);
    try std.testing.expect(result.get("undefined_value") == null);
}

test "should mix BSON with other data types" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    var bsonObj = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
    });
    defer bsonObj.deinitFields(allocator);
    const stringData = "hello world";
    const numberData: i32 = 123;

    // Write mixed data
    try serializer.writeString(stringData);
    try serializer.writeBSON(bsonObj);
    try serializer.writeInt32(numberData);

    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());

    // Read back in same order
    try expectString(stringData, try deserializer.readString());
    var decoded = try deserializer.readBSON();
    defer decoded.deinit(allocator);
    try std.testing.expect(decoded.eql(bsonObj));
    try std.testing.expectEqual(numberData, try deserializer.readInt32());
}

test "should handle BSON serialization errors gracefully" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();

    // A circular reference cannot be expressed with BsonDocument, so this uses the other object npm bson rejects: a key with a null byte.
    var badObj = try BsonDocument.fromFields(allocator, &.{.{ .key = "bad\x00key", .value = .{ .string = "test" } }});
    defer badObj.deinitFields(allocator);

    try expectThrownContaining(serializer.writeBSON(badObj), "must not contain null bytes");
}

test "should detect corrupted BSON data" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    var testObj = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
    });
    defer testObj.deinitFields(allocator);

    try serializer.writeBSON(testObj);

    // Corrupt the BSON data (change length to be incorrect)
    const corruptedBuffer = try allocator.dupe(u8, serializer.getBuffer());
    defer allocator.free(corruptedBuffer);
    std.mem.writeInt(u32, corruptedBuffer[0..4], 999, .little); // Write incorrect length

    var deserializer = BinaryDeserializer.init(allocator, corruptedBuffer);

    try expectThrownContaining(deserializer.readBSON(), "Cannot read 999 bytes");
}

// ---------------------------------------------------------------------------------------------------------------
// Migration system
// ---------------------------------------------------------------------------------------------------------------

test "should work without migrations when versions match" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    // Save v2 data
    try serialization.save(allocator, io, log, &storage, "data-v2.bin", TestDataV2{ .name = "test", .value = 42, .description = "v2 data" }, 2, "TEST", serializeV2);

    const deserializers = [_]Entry{
        .{ .version = 2, .deserializer = deserializeV2 },
    };

    const result = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "data-v2.bin", "TEST", {}, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, result.data);
    try expectTestData(.{ .name = "test", .value = 42, .description = "v2 data" }, result.data);
}

// ---------------------------------------------------------------------------------------------------------------
// checksum options
// ---------------------------------------------------------------------------------------------------------------

test "should enable checksum by default when options is undefined" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    try serialization.save(allocator, io, log, &storage, "default.bin", TestDataV1{ .name = "test", .value = 42 }, 1, "TEST", serializeV1);

    const savedBuffer = (try storage.read(allocator, io, log, "default.bin")).?;
    defer allocator.free(savedBuffer);
    try std.testing.expect(savedBuffer.len > 40); // Version (4) + type (4) + data + checksum (32)

    const result = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "default.bin", "TEST", {}, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, result.data);
    try expectTestData(.{ .name = "test", .value = 42 }, result.data);
}

test "should always write v6 format with type and checksum" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };

    try serialization.save(allocator, io, log, &storage, "v6-format.bin", TestDataV1{ .name = "test", .value = 42 }, 1, "TEST", serializeV1);

    const savedBuffer = (try storage.read(allocator, io, log, "v6-format.bin")).?;
    defer allocator.free(savedBuffer);
    try std.testing.expect(savedBuffer.len >= 40);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, savedBuffer[0..4], .little));
    try expectString("TEST", savedBuffer[4..8]);

    const result = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "v6-format.bin", "TEST", {}, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, result.data);
    try expectTestData(.{ .name = "test", .value = 42 }, result.data);
}

test "should maintain data integrity with checksum" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const specialName = "🚀 Unicode test with émojis; Binary data: \x00\x01\x02\xc3\xbf";
    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV3 },
    };

    try serialization.save(allocator, io, log, &storage, "special-checksum.bin", TestDataV3{ .name = specialName, .value = -1, .description = "deeply nested value", .tags = &.{"42"} }, 1, "TEST", serializeV3);
    const result = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "special-checksum.bin", "TEST", {}, &deserializers);
    defer if (result.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, result.data);

    try expectTestData(.{ .name = specialName, .value = -1, .description = "deeply nested value", .tags = &.{"42"} }, result.data);
}

// ---------------------------------------------------------------------------------------------------------------
// verify
// ---------------------------------------------------------------------------------------------------------------

test "should return valid: false for non-existent file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const result = try serialization.verify(allocator, io, log, &storage, "nonexistent.bin");
    try std.testing.expect(!result.valid);
    try std.testing.expectEqual(@as(u64, 0), result.size);
    try expectString("File not found or empty", result.@"error".?);
}

test "should verify v6 file successfully" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try serialization.save(allocator, io, log, &storage, "verify-checksum.bin", TestDataV1{ .name = "verify test", .value = 99 }, 1, "TEST", serializeV1);
    const result = try serialization.verify(allocator, io, log, &storage, "verify-checksum.bin");
    try std.testing.expect(result.valid);
    try std.testing.expect(result.size > 40);
    try std.testing.expect(result.@"error" == null);
}

test "should return valid: false when file is too small for v6 format" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try storage.write(allocator, io, "tiny.bin", null, &([_]u8{0} ** 10));
    const result = try serialization.verify(allocator, io, log, &storage, "tiny.bin");
    defer allocator.free(result.@"error".?);
    try std.testing.expect(!result.valid);
    try std.testing.expectEqual(@as(u64, 10), result.size);
    try expectString("File too small for v6 format (10 bytes, minimum 40)", result.@"error".?);
}

test "should return valid: false on checksum mismatch" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try serialization.save(allocator, io, log, &storage, "good-checksum.bin", TestDataV1{ .name = "verify test", .value = 99 }, 1, "TEST", serializeV1);
    const buffer = (try storage.read(allocator, io, log, "good-checksum.bin")).?;
    defer allocator.free(buffer);
    // Corrupt the last byte (checksum)
    buffer[buffer.len - 1] ^= 0xff;
    try storage.write(allocator, io, "corrupt-checksum.bin", null, buffer);
    const result = try serialization.verify(allocator, io, log, &storage, "corrupt-checksum.bin");
    defer allocator.free(result.@"error".?);
    try std.testing.expect(!result.valid);
    try std.testing.expectEqual(@as(u64, buffer.len), result.size);
    try std.testing.expect(std.mem.startsWith(u8, result.@"error".?, "Checksum mismatch: expected "));
}

test "should report correct size for valid v6 file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try serialization.save(allocator, io, log, &storage, "size-check.bin", TestDataV1{ .name = "verify test", .value = 99 }, 1, "TEST", serializeV1);
    const expectedBuffer = (try storage.read(allocator, io, log, "size-check.bin")).?;
    defer allocator.free(expectedBuffer);
    const result = try serialization.verify(allocator, io, log, &storage, "size-check.bin");
    try std.testing.expect(result.valid);
    try std.testing.expectEqual(@as(u64, expectedBuffer.len), result.size);
}

// ---------------------------------------------------------------------------------------------------------------
// loadVersion
// ---------------------------------------------------------------------------------------------------------------

test "loadVersion reads the version header" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try serialization.save(allocator, io, log, &storage, "versioned.bin", TestDataV1{ .name = "test", .value = 42 }, 6, "TEST", serializeV1);
    try std.testing.expectEqual(@as(?u32, 6), serialization.loadVersion(allocator, io, log, &storage, "versioned.bin"));
    try std.testing.expectEqual(@as(usize, 0), storage.openStreams);
}

test "loadVersion returns undefined for short or missing files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try storage.write(allocator, io, "short.bin", null, &.{ 1, 2, 3 });
    try std.testing.expectEqual(@as(?u32, null), serialization.loadVersion(allocator, io, log, &storage, "short.bin"));
    try std.testing.expectEqual(@as(?u32, null), serialization.loadVersion(allocator, io, log, &storage, "missing.bin"));
    try std.testing.expectEqual(@as(usize, 0), storage.openStreams);
}

// ---------------------------------------------------------------------------------------------------------------
// BinarySerializer / BinaryDeserializer
// ---------------------------------------------------------------------------------------------------------------

//
// Writes the same values the golden fixture was generated from.
//
fn writeAllTypes(allocator: std.mem.Allocator, serializer: ISerializer) !void {
    try serializer.writeUInt32(0xDEADBEEF);
    try serializer.writeInt32(-12345);
    try serializer.writeUInt64(18446744073709551615);
    try serializer.writeInt64(-9223372036854775808);
    try serializer.writeFloat(3.14159);
    try serializer.writeDouble(std.math.pi);
    try serializer.writeBoolean(true);
    try serializer.writeBoolean(false);
    try serializer.writeUInt8(255);
    try serializer.writeString("Hello 🚀 émojis");
    try serializer.writeBuffer(&.{ 0, 1, 2, 255 });
    try serializer.writeBytes(&.{ 9, 8, 7 });
    var document = try allTypesBson(allocator);
    defer deinitBuiltDocument(allocator, &document);
    try serializer.writeBSON(document);
}

//
// The BSON document written by writeAllTypes.
//
fn allTypesBson(allocator: std.mem.Allocator) !BsonDocument {
    const array = try allocator.dupe(BsonValue, &.{ .{ .number = 1 }, .{ .number = 2 }, .{ .number = 3 } });
    const nested = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "array", .value = .{ .array = array } },
        .{ .key = "bool", .value = .{ .boolean = true } },
    });
    return BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
        .{ .key = "nested", .value = .{ .document = nested } },
    });
}

//
// Reads and checks the values written by writeAllTypes.
//
pub fn expectAllTypes(allocator: std.mem.Allocator, deserializer: IDeserializer) !void {
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), try deserializer.readUInt32());
    try std.testing.expectEqual(@as(i32, -12345), try deserializer.readInt32());
    try std.testing.expectEqual(@as(u64, 18446744073709551615), try deserializer.readUInt64());
    try std.testing.expectEqual(@as(i64, -9223372036854775808), try deserializer.readInt64());
    try std.testing.expectEqual(@as(f32, 3.14159), try deserializer.readFloat());
    try std.testing.expectEqual(@as(f64, std.math.pi), try deserializer.readDouble());
    try std.testing.expectEqual(true, try deserializer.readBoolean());
    try std.testing.expectEqual(false, try deserializer.readBoolean());
    try std.testing.expectEqual(@as(u8, 255), try deserializer.readUInt8());
    try expectString("Hello 🚀 émojis", try deserializer.readString());
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, try deserializer.readBuffer());
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7 }, try deserializer.readBytes(3));
    var received = try deserializer.readBSON();
    defer received.deinit(allocator);
    var expected_document = try allTypesBson(allocator);
    defer deinitBuiltDocument(allocator, &expected_document);
    try std.testing.expect(received.eql(expected_document));
}

test "BinarySerializer output matches the golden fixture" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 16);
    defer serializer.deinit();
    try writeAllTypes(allocator, serializer.asSerializer());

    const expected = try readFixture(allocator, "binary-serializer.bin");
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, serializer.getBuffer());
}

test "BinaryDeserializer reads the BinarySerializer output in the golden fixture" {
    const allocator = std.testing.allocator;

    const fixture = try readFixture(allocator, "binary-serializer.bin");
    defer allocator.free(fixture);
    var deserializer = BinaryDeserializer.init(allocator, fixture);
    try expectAllTypes(allocator, deserializer.asDeserializer());
    try expectThrownContaining(deserializer.readUInt8(), "Cannot read 1 bytes at position");
}

test "BinarySerializer grows its buffer from a small initial capacity" {
    const allocator = std.testing.allocator;

    var serializer = try BinarySerializer.init(allocator, 1);
    defer serializer.deinit();
    var index: u32 = 0;
    while (index < 100) : (index += 1) {
        try serializer.writeUInt32(index);
    }
    try std.testing.expectEqual(@as(usize, 400), serializer.getBuffer().len);
    try std.testing.expectEqual(@as(usize, 512), serializer.capacity);
    var deserializer = BinaryDeserializer.init(allocator, serializer.getBuffer());
    index = 0;
    while (index < 100) : (index += 1) {
        try std.testing.expectEqual(index, try deserializer.readUInt32());
    }
}

test "BinaryDeserializer checkBounds error message" {
    const allocator = std.testing.allocator;

    var deserializer = BinaryDeserializer.init(allocator, &.{ 1, 2 });
    try expectThrownContaining(deserializer.readUInt32(), "");
    try expectString("Cannot read 4 bytes at position 0. Buffer length: 2", errors.lastErrorMessage());
}

// ---------------------------------------------------------------------------------------------------------------
// Real data from test/dbs/v6
// ---------------------------------------------------------------------------------------------------------------

//
// A record read from a version 1 shard (fields only).
//
const ShardRecord = struct {
    // The 16-byte record id as hex.
    id: []const u8,

    // The record fields.
    fields: BsonDocument,
};

//
// Reads a version 1 shard.
//
fn deserializeShardV1(allocator: std.mem.Allocator, _: void, deserializer: IDeserializer) anyerror![]ShardRecord {
    const recordCount = try deserializer.readUInt32();
    const records = try allocator.alloc(ShardRecord, recordCount);
    var initialized: usize = 0;
    errdefer {
        deinitShardRecords(allocator, records, initialized);
    }
    for (records) |*record| {
        const recordIdBuffer = try deserializer.readBytes(16);
        record.id = try std.fmt.allocPrint(allocator, "{x}", .{recordIdBuffer});
        record.fields = deserializer.readBSON() catch |err| {
            allocator.free(record.id);
            return err;
        };
        initialized += 1;
    }
    return records;
}

//
// Frees the records a shard deserializer allocated: each id and BSON document of the first `initialized` records, then the
// whole record list.
//
fn deinitShardRecords(allocator: std.mem.Allocator, records: []ShardRecord, initialized: usize) void {
    for (records[0..initialized]) |*record| {
        allocator.free(record.id);
        record.fields.deinit(allocator);
    }
    allocator.free(records);
}

//
// Summary of a shard record in the golden fixture.
//
const ShardRecordSummary = struct {
    // The record id as hex.
    id: []const u8,

    // The field names in order.
    keys: []const []const u8,

    // The hash field.
    hash: []const u8,

    // The width field.
    width: f64,
};

//
// Summary of the files tree in the golden fixture.
//
const FilesTreeSummary = struct {
    // The tree UUID as hex.
    id: []const u8,

    // The string table.
    strings: []const []const u8,
};

//
// The summary of the v6 database in the golden fixture.
//
const V6Summary = struct {
    // The records of shard 96.
    shardRecords: []const ShardRecordSummary,

    // The files tree.
    filesTree: FilesTreeSummary,
};

//
// Reads the summary of the v6 database in the golden fixture.
//
fn readV6Summary(allocator: std.mem.Allocator) !V6Summary {
    const json = try readFixture(allocator, "v6-summary.json");
    defer allocator.free(json);
    return std.json.parseFromSliceLeaky(V6Summary, allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

//
// Frees the strings and lists the JSON parser allocated for a summary read by readV6Summary.
//
fn deinitV6Summary(allocator: std.mem.Allocator, summary: *V6Summary) void {
    for (summary.shardRecords) |*record| {
        allocator.free(record.id);
        for (record.keys) |key| {
            allocator.free(key);
        }
        allocator.free(record.keys);
        allocator.free(record.hash);
    }
    allocator.free(summary.shardRecords);
    allocator.free(summary.filesTree.id);
    for (summary.filesTree.strings) |string| {
        allocator.free(string);
    }
    allocator.free(summary.filesTree.strings);
}

test "load reads a real shard from test/dbs/v6 and its BSON re-encodes to the same bytes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const shardPath = "../test/dbs/v6/.db/bson/collections/metadata/shards/96";
    const shardBytes = try std.Io.Dir.cwd().readFileAlloc(io, shardPath, allocator, .unlimited);
    defer allocator.free(shardBytes);
    try storage.write(allocator, io, "shard", null, shardBytes);

    const deserializers = [_]serialization.DeserializerEntry([]ShardRecord, void){
        .{ .version = 1, .deserializer = deserializeShardV1 },
    };
    const loaded = try serialization.loadWithBuffer([]ShardRecord, allocator, io, log, &storage, "shard", "SHAR", {}, &deserializers);
    defer if (loaded.buffer) |buffer| allocator.free(buffer);
    const records = loaded.data.?;
    defer deinitShardRecords(allocator, records, records.len);

    var summary = try readV6Summary(allocator);
    defer deinitV6Summary(allocator, &summary);
    try std.testing.expectEqual(summary.shardRecords.len, records.len);
    for (summary.shardRecords, records) |expected, record| {
        try expectString(expected.id, record.id);
        try std.testing.expectEqual(expected.keys.len, record.fields.count());
        for (expected.keys, record.fields.fields.items) |key, field| {
            try expectString(key, field.key);
        }
        try expectString(expected.hash, record.fields.get("hash").?.string);
        try std.testing.expectEqual(expected.width, record.fields.get("width").?.number);
    }

    // Re-encoding every record gives the original bytes (the shard is [version][count]([id][bson])*, no checksum).
    var deserializer = BinaryDeserializer.init(allocator, shardBytes[8..]);
    for (records) |record| {
        _ = try deserializer.readBytes(16);
        const length = try deserializer.readUInt32();
        const original = try deserializer.readBytes(length);
        const reencoded = try bson.serialize(allocator, record.fields);
        defer allocator.free(reencoded);
        try std.testing.expectEqualSlices(u8, original, reencoded);
    }
}

test "load reads the real files tree from test/dbs/v6 including its gzip string table" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const treeBytes = try std.Io.Dir.cwd().readFileAlloc(io, "../test/dbs/v6/.db/files.dat", allocator, .unlimited);
    defer allocator.free(treeBytes);
    try storage.write(allocator, io, "files.dat", null, treeBytes);

    const Tree = struct {
        // The files imported count from the database metadata.
        filesImported: f64,

        // The tree UUID as hex.
        id: []const u8,

        // The string table.
        strings: [][]const u8,

        //
        // Reads the start of a v6 merkle tree.
        //
        fn deserialize(treeAllocator: std.mem.Allocator, _: void, deserializer: IDeserializer) anyerror!@This() {
            var databaseMetadata = try deserializer.readBSON();
            defer databaseMetadata.deinit(treeAllocator);
            const id = try std.fmt.allocPrint(treeAllocator, "{x}", .{try deserializer.readBytes(16)});
            errdefer treeAllocator.free(id);
            var stringTableDeserializer = try serialization.CompressedBinaryDeserializer.init(treeAllocator, deserializer);
            defer stringTableDeserializer.deinit();
            const stringCount = try stringTableDeserializer.readUInt32();
            const strings = try treeAllocator.alloc([]const u8, stringCount);
            var initialized: usize = 0;
            errdefer {
                for (strings[0..initialized]) |string| {
                    treeAllocator.free(string);
                }
                treeAllocator.free(strings);
            }
            for (strings) |*string| {
                // The decompressed block is freed when this function returns, so its strings are copied out.
                string.* = try treeAllocator.dupe(u8, try stringTableDeserializer.readString());
                initialized += 1;
            }
            return .{ .filesImported = databaseMetadata.get("filesImported").?.number, .id = id, .strings = strings };
        }
    };
    const deserializers = [_]serialization.DeserializerEntry(Tree, void){
        .{ .version = 6, .deserializer = Tree.deserialize },
    };
    const loaded = try serialization.loadWithBuffer(Tree, allocator, io, log, &storage, "files.dat", "FTRE", {}, &deserializers);
    defer if (loaded.buffer) |buffer| allocator.free(buffer);
    const tree = loaded.data.?;
    defer {
        allocator.free(tree.id);
        for (tree.strings) |string| {
            allocator.free(string);
        }
        allocator.free(tree.strings);
    }

    var summary = try readV6Summary(allocator);
    defer deinitV6Summary(allocator, &summary);
    try std.testing.expectEqual(@as(f64, 1), tree.filesImported);
    try expectString(summary.filesTree.id, tree.id);
    try std.testing.expectEqual(summary.filesTree.strings.len, tree.strings.len);
    for (summary.filesTree.strings, tree.strings) |expected, actual| {
        try expectString(expected, actual);
    }

    const verifyResult = try serialization.verify(allocator, io, log, &storage, "files.dat");
    try std.testing.expect(verifyResult.valid);
    try std.testing.expectEqual(@as(?u32, 6), serialization.loadVersion(allocator, io, log, &storage, "files.dat"));
}

// ---------------------------------------------------------------------------------------------------------------
// retries of the storage read and write
// ---------------------------------------------------------------------------------------------------------------

//
// A storage whose every read and write fails.
//
const FailingStorage = struct {
    //
    // Fails to read.
    //
    pub fn read(self: *FailingStorage, allocator: std.mem.Allocator, ioArgument: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        _ = log;
        _ = self;
        _ = allocator;
        _ = ioArgument;
        return errors.throwError("cannot read {s}", .{filePath});
    }

    //
    // Fails to write.
    //
    pub fn write(self: *FailingStorage, allocator: std.mem.Allocator, ioArgument: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        _ = self;
        _ = allocator;
        _ = ioArgument;
        _ = contentType;
        _ = data;
        return errors.throwError("cannot write {s}", .{filePath});
    }
};

test "save names the file it could not write once every retry has failed" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    var backoff_time: virtual_time_io.VirtualTimeIo = undefined;
    backoff_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.backoff);
    defer backoff_time.deinit();
    const backoff_io = backoff_time.io();
    const allocator = std.testing.allocator;
    var storage: FailingStorage = .{};

    // (Retry's final error, which it writes straight to the console, is captured, because the test runner fails a test that writes to stderr.)
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    utils.console.setCapture(null, &stderr_capture.writer);
    defer utils.console.setCapture(null, null);

    const testData: TestDataV1 = .{ .name = "test", .value = 42 };
    try expectThrownContaining(serialization.save(allocator, backoff_io, memory.log, &storage, "data.bin", testData, 1, "TEST", serializeV1), "Failed to write data.bin: cannot write data.bin");
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Failed to write data.bin. Retrying after: cannot write data.bin") != null);
}

test "load names the file it could not read once every retry has failed" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    var backoff_time: virtual_time_io.VirtualTimeIo = undefined;
    backoff_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.backoff);
    defer backoff_time.deinit();
    const backoff_io = backoff_time.io();
    const allocator = std.testing.allocator;
    var storage: FailingStorage = .{};

    // (Retry's final error, which it writes straight to the console, is captured, because the test runner fails a test that writes to stderr.)
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    utils.console.setCapture(null, &stderr_capture.writer);
    defer utils.console.setCapture(null, null);

    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };
    try expectThrownContaining(serialization.loadWithBuffer(TestData, allocator, backoff_io, memory.log, &storage, "data.bin", "TEST", {}, &deserializers), "Failed to read data.bin: cannot read data.bin");
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Failed to read data.bin. Retrying after: cannot read data.bin") != null);
}

test "verify names the file it could not read once every retry has failed" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    var backoff_time: virtual_time_io.VirtualTimeIo = undefined;
    backoff_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.backoff);
    defer backoff_time.deinit();
    const backoff_io = backoff_time.io();
    const allocator = std.testing.allocator;
    var storage: FailingStorage = .{};

    // (Retry's final error, which it writes straight to the console, is captured, because the test runner fails a test that writes to stderr.)
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    utils.console.setCapture(null, &stderr_capture.writer);
    defer utils.console.setCapture(null, null);

    try expectThrownContaining(serialization.verify(allocator, backoff_io, memory.log, &storage, "data.bin"), "Failed to read data.bin: cannot read data.bin");
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Failed to read data.bin. Retrying after: cannot read data.bin") != null);
}

//
// checkUInt32 is the range check of `buffer.writeUInt32LE`, with the runtime's message.
//
test "checkUInt32 accepts 0 to 4294967295 and refuses anything else like writeUInt32LE" {
    try std.testing.expectEqual(@as(u32, 0), try serialization.checkUInt32(0));
    try std.testing.expectEqual(@as(u32, 4294967295), try serialization.checkUInt32(4294967295));
    try std.testing.expectError(error.Thrown, serialization.checkUInt32(4294967296));
    try std.testing.expectEqualStrings("The value of \"value\" is out of range. It must be >= 0 and <= 4294967295. Received 4294967296", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, serialization.checkUInt32(-1234567));
    try std.testing.expectEqualStrings("The value of \"value\" is out of range. It must be >= 0 and <= 4294967295. Received -1234567", utils.errors.lastErrorMessage());
}

test "the type code is read as toString(\"ascii\") reads it, which drops the high bit of each byte" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    const deserializers = [_]Entry{
        .{ .version = 1, .deserializer = deserializeV1 },
    };
    try serialization.save(allocator, io, log, &storage, "data.bin", TestDataV1{ .name = "test", .value = 42 }, 1, "TEST", serializeV1);

    // Set the high bit of each byte of the type code and write the checksum again.
    const saved = (try storage.read(allocator, io, log, "data.bin")).?;
    defer allocator.free(saved);
    const data = saved[0 .. saved.len - 32];
    for (data[4..8]) |*byte| {
        byte.* |= 0x80;
    }
    var checksum: [32]u8 = undefined;
    Sha256.hash(data, &checksum, .{});
    @memcpy(saved[saved.len - 32 ..], &checksum);
    try storage.write(allocator, io, "data.bin", null, saved);

    const loaded = try serialization.loadWithBuffer(TestData, allocator, io, log, &storage, "data.bin", "TEST", {}, &deserializers);
    defer if (loaded.buffer) |buffer| allocator.free(buffer);
    defer deinitLoadedTestData(allocator, loaded.data);
    try expectTestData(.{ .name = "test", .value = 42 }, loaded.data);
}

test "load reports the checksum mismatch when a legacy file's deserializer fails" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    const Functions = struct {
        fn writeString(_: std.mem.Allocator, data: []const u8, serializer: ISerializer) anyerror!void {
            try serializer.writeString(data);
        }
        fn failToRead(_: std.mem.Allocator, _: void, _: IDeserializer) anyerror![]const u8 {
            return errors.throwError("Cannot read this", .{});
        }
    };

    // A file long enough for the legacy layout, with 32 bytes at the end that are not its checksum. Version 1 has a
    // deserializer, and that deserializer throws, so load catches it and reports the checksum mismatch.
    var legacy = try BinarySerializer.init(allocator, 1024);
    defer legacy.deinit();
    try legacy.writeUInt32(1);
    try legacy.writeString("payload");
    const file = try std.mem.concat(allocator, u8, &.{ legacy.getBuffer(), &([_]u8{0xab} ** 32) });
    defer allocator.free(file);
    try storage.write(allocator, io, "legacy-fail.bin", null, file);

    const deserializers = [_]serialization.DeserializerEntry([]const u8, void){
        .{ .version = 1, .deserializer = Functions.failToRead },
    };
    try expectThrownContaining(serialization.loadWithBuffer([]const u8, allocator, io, log, &storage, "legacy-fail.bin", "TEST", {}, &deserializers), "Checksum mismatch");
    var calculated: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(legacy.getBuffer(), &calculated, .{});
    const expectedMessage = try std.fmt.allocPrint(allocator, "Checksum mismatch: expected {x}, got {x}", .{ &([_]u8{0xab} ** 32), &calculated });
    defer allocator.free(expectedMessage);
    try expectString(expectedMessage, errors.lastErrorMessage());
}

test "readString and readBuffer throw when the length prefix runs past the end of the buffer" {
    const allocator = std.testing.allocator;

    var stringDeserializer = BinaryDeserializer.init(allocator, &.{ 100, 0, 0, 0 });
    try expectThrownContaining(stringDeserializer.readString(), "Cannot read 100 bytes at position 4. Buffer length: 4");
    try expectString("Cannot read 100 bytes at position 4. Buffer length: 4", errors.lastErrorMessage());

    var bufferDeserializer = BinaryDeserializer.init(allocator, &.{ 7, 0, 0, 0, 'x' });
    try expectThrownContaining(bufferDeserializer.readBuffer(), "Cannot read 7 bytes at position 4. Buffer length: 5");
    try expectString("Cannot read 7 bytes at position 4. Buffer length: 5", errors.lastErrorMessage());
}

test "readBoolean reads any byte that is not zero as true" {
    const allocator = std.testing.allocator;

    var deserializer = BinaryDeserializer.init(allocator, &.{ 2, 0, 255 });
    try std.testing.expect(try deserializer.readBoolean());
    try std.testing.expect(!(try deserializer.readBoolean()));
    try std.testing.expect(try deserializer.readBoolean());
}
