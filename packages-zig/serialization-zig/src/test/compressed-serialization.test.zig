//
// Tests for CompressedBinarySerializer and CompressedBinaryDeserializer
//

const std = @import("std");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const serialization = serialization_zig.serialization;
const bson = serialization_zig.bson;
const gzip_member = @import("gzip-member.zig");
const BinarySerializer = serialization.BinarySerializer;
const BinaryDeserializer = serialization.BinaryDeserializer;
const CompressedBinarySerializer = serialization.CompressedBinarySerializer;
const CompressedBinaryDeserializer = serialization.CompressedBinaryDeserializer;
const ISerializer = serialization.ISerializer;
const IDeserializer = serialization.IDeserializer;
const BsonDocument = bson.BsonDocument;
const BsonValue = bson.BsonValue;

//
// The Io used by the tests.
//
const io = std.testing.io;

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
// CompressedBinarySerializer
// ---------------------------------------------------------------------------------------------------------------

test "should compress data and write to main serializer" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Write some data
    try compressedSerializer.writeString("Hello, World!");
    try compressedSerializer.writeUInt32(42);
    try compressedSerializer.writeBoolean(true);

    // Finish compression
    try compressedSerializer.finish();

    // Get the compressed data from main serializer
    const mainBuffer = mainSerializer.getBuffer();
    try std.testing.expect(mainBuffer.len > 0);

    const compressedLength = std.mem.readInt(u32, mainBuffer[0..4], .little);
    try std.testing.expect(compressedLength > 0);
    try std.testing.expect(compressedLength <= mainBuffer.len - 4);
}

test "should handle empty data" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Write nothing, just finish
    try compressedSerializer.finish();

    try std.testing.expect(mainSerializer.getBuffer().len >= 4); // At least length prefix
}

test "should compress large amounts of data effectively" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Write a lot of repetitive data (should compress well)
    const repeatedString = "This is a test string that will be repeated many times. ";
    var index: usize = 0;
    while (index < 100) : (index += 1) {
        const text = try std.fmt.allocPrint(allocator, "{s}{d}", .{ repeatedString, index });
        defer allocator.free(text);
        try compressedSerializer.writeString(text);
    }

    try compressedSerializer.finish();

    const mainBuffer = mainSerializer.getBuffer();
    const compressedLength = std.mem.readInt(u32, mainBuffer[0..4], .little);

    // Compressed data should be significantly smaller than uncompressed
    const uncompressedSize = 100 * (repeatedString.len + 20); // Approximate
    try std.testing.expect(compressedLength < uncompressedSize / 2);
}

test "should support all write methods" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Test all write methods
    try compressedSerializer.writeUInt32(12345);
    try compressedSerializer.writeInt32(-12345);
    try compressedSerializer.writeUInt64(9007199254740991);
    try compressedSerializer.writeInt64(-9007199254740991);
    try compressedSerializer.writeFloat(3.14159); // This will be rounded to nearest representable float
    try compressedSerializer.writeDouble(3.141592653589793);
    try compressedSerializer.writeBoolean(true);
    try compressedSerializer.writeBoolean(false);
    try compressedSerializer.writeUInt8(255);
    try compressedSerializer.writeString("test string");
    try compressedSerializer.writeBuffer("test buffer");
    try compressedSerializer.writeBytes(&.{ 1, 2, 3, 4, 5 });
    var document = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
    });
    defer document.deinitFields(allocator);
    try compressedSerializer.writeBSON(document);

    try compressedSerializer.finish();

    try std.testing.expect(mainSerializer.getBuffer().len > 0);
}

test "should use custom initial capacity" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 2048);
    defer compressedSerializer.deinit();

    try compressedSerializer.writeString("test");
    try compressedSerializer.finish();

    try std.testing.expectEqual(@as(usize, 2048), compressedSerializer.serializer.capacity);
    try std.testing.expect(mainSerializer.getBuffer().len > 0);
}

// ---------------------------------------------------------------------------------------------------------------
// CompressedBinaryDeserializer
// ---------------------------------------------------------------------------------------------------------------

test "should decompress and read data correctly" {
    const allocator = std.testing.allocator;

    // Serialize with compression
    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    try compressedSerializer.writeString("Hello, World!");
    try compressedSerializer.writeUInt32(42);
    try compressedSerializer.writeBoolean(true);
    try compressedSerializer.finish();

    // Deserialize
    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    // Read back the data
    try std.testing.expectEqualStrings("Hello, World!", try compressedDeserializer.readString());
    try std.testing.expectEqual(@as(u32, 42), try compressedDeserializer.readUInt32());
    try std.testing.expectEqual(true, try compressedDeserializer.readBoolean());
}

test "should handle round-trip for all data types" {
    const allocator = std.testing.allocator;

    // Serialize
    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Use exact float values that can be precisely represented in 32-bit IEEE 754
    const exactFloat: f32 = 123.5; // Exactly representable: 123.5 = 123 + 1/2
    const exactFloat2: f32 = -42.25; // Exactly representable: -42.25 = -42 - 1/4
    const exactDouble: f64 = 3.141592653589793;
    var bsonObject = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
    });
    defer bsonObject.deinitFields(allocator);

    try compressedSerializer.writeUInt32(12345);
    try compressedSerializer.writeInt32(-12345);
    try compressedSerializer.writeUInt64(9007199254740991);
    try compressedSerializer.writeInt64(-9007199254740991);
    try compressedSerializer.writeFloat(exactFloat);
    try compressedSerializer.writeFloat(exactFloat2);
    try compressedSerializer.writeDouble(exactDouble);
    try compressedSerializer.writeBoolean(true);
    try compressedSerializer.writeBoolean(false);
    try compressedSerializer.writeUInt8(255);
    try compressedSerializer.writeString("test string");
    const testBuffer = "test buffer";
    try compressedSerializer.writeBuffer(testBuffer);
    try compressedSerializer.writeBytes(&.{ 1, 2, 3, 4, 5 });
    try compressedSerializer.writeBSON(bsonObject);
    try compressedSerializer.finish();

    // Deserialize
    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    // Verify all values - floats should be exact
    try std.testing.expectEqual(@as(u32, 12345), try compressedDeserializer.readUInt32());
    try std.testing.expectEqual(@as(i32, -12345), try compressedDeserializer.readInt32());
    try std.testing.expectEqual(@as(u64, 9007199254740991), try compressedDeserializer.readUInt64());
    try std.testing.expectEqual(@as(i64, -9007199254740991), try compressedDeserializer.readInt64());
    try std.testing.expectEqual(exactFloat, try compressedDeserializer.readFloat());
    try std.testing.expectEqual(exactFloat2, try compressedDeserializer.readFloat());
    try std.testing.expectEqual(exactDouble, try compressedDeserializer.readDouble());
    try std.testing.expectEqual(true, try compressedDeserializer.readBoolean());
    try std.testing.expectEqual(false, try compressedDeserializer.readBoolean());
    try std.testing.expectEqual(@as(u8, 255), try compressedDeserializer.readUInt8());
    try std.testing.expectEqualStrings("test string", try compressedDeserializer.readString());
    try std.testing.expectEqualSlices(u8, testBuffer, try compressedDeserializer.readBuffer());
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, try compressedDeserializer.readBytes(5));
    var received = try compressedDeserializer.readBSON();
    defer received.deinit(allocator);
    try std.testing.expect(received.eql(bsonObject));
}

test "should handle empty compressed data" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    const compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    // Should be able to create deserializer even with empty data
    try std.testing.expectEqual(@as(usize, 0), compressedDeserializer.deserializer.buffer.len);
}

test "should handle large amounts of data" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Write many strings
    var strings: [1000][]const u8 = undefined;
    defer for (strings) |string| {
        allocator.free(string);
    };
    for (&strings, 0..) |*string, index| {
        string.* = try std.fmt.allocPrint(allocator, "String number {d} with some content", .{index});
        try compressedSerializer.writeString(string.*);
    }
    try compressedSerializer.finish();

    // Deserialize
    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    // Read back all strings
    for (strings) |string| {
        try std.testing.expectEqualStrings(string, try compressedDeserializer.readString());
    }
}

test "should handle binary data with null bytes" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    const binaryData = [_]u8{ 0x00, 0x01, 0x02, 0xFF, 0x00, 0xAA };
    try compressedSerializer.writeBuffer(&binaryData);
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    try std.testing.expectEqualSlices(u8, &binaryData, try compressedDeserializer.readBuffer());
}

test "should handle Unicode strings" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    const unicodeStrings = [_][]const u8{
        "Hello, World!",
        "🚀 Unicode test",
        "émojis and spëcial chars",
        "中文测试",
        "日本語テスト",
        "Русский тест",
    };

    for (unicodeStrings) |string| {
        try compressedSerializer.writeString(string);
    }
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    for (unicodeStrings) |string| {
        try std.testing.expectEqualStrings(string, try compressedDeserializer.readString());
    }
}

test "should handle BSON objects with complex structures" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    var array = [_]BsonValue{ .{ .number = 1 }, .{ .number = 2 }, .{ .number = 3 }, .{ .number = 4 }, .{ .number = 5 } };
    var tags = [_]BsonValue{ .{ .string = "tag1" }, .{ .string = "tag2" }, .{ .string = "tag3" } };
    var deep = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "level", .value = .{ .number = 3 } },
        .{ .key = "data", .value = .{ .string = "deep value" } },
    });
    defer deep.deinitFields(allocator);
    var nested = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "array", .value = .{ .array = &array } },
        .{ .key = "bool", .value = .{ .boolean = true } },
        .{ .key = "date", .value = .{ .date = 1672531200000 } },
        .{ .key = "deep", .value = .{ .document = deep } },
    });
    defer nested.deinitFields(allocator);
    var complexObj = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
        .{ .key = "nested", .value = .{ .document = nested } },
        .{ .key = "tags", .value = .{ .array = &tags } },
    });
    defer complexObj.deinitFields(allocator);

    try compressedSerializer.writeBSON(complexObj);
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    var received = try compressedDeserializer.readBSON();
    defer received.deinit(allocator);
    try std.testing.expect(received.eql(complexObj));
}

test "should handle multiple compressed blocks in sequence" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();

    // First compressed block
    var compressedSerializer1 = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer1.deinit();
    try compressedSerializer1.writeString("First block");
    try compressedSerializer1.writeUInt32(1);
    try compressedSerializer1.finish();

    // Second compressed block
    var compressedSerializer2 = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer2.deinit();
    try compressedSerializer2.writeString("Second block");
    try compressedSerializer2.writeUInt32(2);
    try compressedSerializer2.finish();

    // Deserialize both blocks
    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());

    // Read first block
    var compressedDeserializer1 = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer1.deserializer.buffer);
    try std.testing.expectEqualStrings("First block", try compressedDeserializer1.readString());
    try std.testing.expectEqual(@as(u32, 1), try compressedDeserializer1.readUInt32());

    // Read second block
    var compressedDeserializer2 = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer2.deserializer.buffer);
    try std.testing.expectEqualStrings("Second block", try compressedDeserializer2.readString());
    try std.testing.expectEqual(@as(u32, 2), try compressedDeserializer2.readUInt32());
}

test "should maintain data integrity across compression" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    // Use exact float values that can be precisely represented
    const exactFloat: f32 = 1000.0; // Integer values are exactly representable
    const exactFloat2: f32 = 0.5; // Powers of 2 are exactly representable
    const exactFloat3: f32 = -123.125; // -123.125 = -123 - 1/8, exactly representable
    const testDouble: f64 = -9007199254740991; // Number.MIN_SAFE_INTEGER

    try compressedSerializer.writeUInt32(0xFFFFFFFF);
    try compressedSerializer.writeInt32(-0x7FFFFFFF);
    try compressedSerializer.writeUInt64(18446744073709551615);
    try compressedSerializer.writeInt64(-9223372036854775808);
    try compressedSerializer.writeFloat(exactFloat);
    try compressedSerializer.writeFloat(exactFloat2);
    try compressedSerializer.writeFloat(exactFloat3);
    try compressedSerializer.writeDouble(testDouble);
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), try compressedDeserializer.readUInt32());
    try std.testing.expectEqual(@as(i32, -0x7FFFFFFF), try compressedDeserializer.readInt32());
    try std.testing.expectEqual(@as(u64, 18446744073709551615), try compressedDeserializer.readUInt64());
    try std.testing.expectEqual(@as(i64, -9223372036854775808), try compressedDeserializer.readInt64());
    // Floats should be exact
    try std.testing.expectEqual(exactFloat, try compressedDeserializer.readFloat());
    try std.testing.expectEqual(exactFloat2, try compressedDeserializer.readFloat());
    try std.testing.expectEqual(exactFloat3, try compressedDeserializer.readFloat());
    try std.testing.expectEqual(testDouble, try compressedDeserializer.readDouble());
}

test "should handle edge case values" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();

    try compressedSerializer.writeUInt32(0);
    try compressedSerializer.writeInt32(0);
    try compressedSerializer.writeUInt64(0);
    try compressedSerializer.writeInt64(0);
    try compressedSerializer.writeFloat(0);
    try compressedSerializer.writeDouble(0);
    try compressedSerializer.writeBoolean(false);
    try compressedSerializer.writeUInt8(0);
    try compressedSerializer.writeString("");
    try compressedSerializer.writeBuffer("");
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);

    try std.testing.expectEqual(@as(u32, 0), try compressedDeserializer.readUInt32());
    try std.testing.expectEqual(@as(i32, 0), try compressedDeserializer.readInt32());
    try std.testing.expectEqual(@as(u64, 0), try compressedDeserializer.readUInt64());
    try std.testing.expectEqual(@as(i64, 0), try compressedDeserializer.readInt64());
    try std.testing.expectEqual(@as(f32, 0), try compressedDeserializer.readFloat());
    try std.testing.expectEqual(@as(f64, 0), try compressedDeserializer.readDouble());
    try std.testing.expectEqual(false, try compressedDeserializer.readBoolean());
    try std.testing.expectEqual(@as(u8, 0), try compressedDeserializer.readUInt8());
    try std.testing.expectEqualStrings("", try compressedDeserializer.readString());
    try std.testing.expectEqualSlices(u8, "", try compressedDeserializer.readBuffer());
}

// ---------------------------------------------------------------------------------------------------------------
// Integration with BinarySerializer/BinaryDeserializer
// ---------------------------------------------------------------------------------------------------------------

test "should work with nested compression" {
    const allocator = std.testing.allocator;

    // Create outer serializer
    var outerSerializer = try BinarySerializer.init(allocator, 1024);
    defer outerSerializer.deinit();
    var outerCompressed = try CompressedBinarySerializer.init(allocator, outerSerializer.asSerializer(), 1024);
    defer outerCompressed.deinit();

    // Create inner serializer within compressed block
    var innerSerializer = try BinarySerializer.init(allocator, 1024);
    defer innerSerializer.deinit();
    var innerCompressed = try CompressedBinarySerializer.init(allocator, innerSerializer.asSerializer(), 1024);
    defer innerCompressed.deinit();

    // Write to inner compressed serializer
    try innerCompressed.writeString("Inner data");
    try innerCompressed.writeUInt32(100);
    try innerCompressed.finish();

    // Write inner compressed data to outer compressed serializer
    try outerCompressed.writeBuffer(innerSerializer.getBuffer());
    try outerCompressed.writeString("Outer data");
    try outerCompressed.finish();

    // Deserialize outer
    var outerDeserializer = BinaryDeserializer.init(allocator, outerSerializer.getBuffer());
    var outerCompressedDeserializer = try CompressedBinaryDeserializer.init(allocator, outerDeserializer.asDeserializer());
    defer allocator.free(outerCompressedDeserializer.deserializer.buffer);

    // Read inner buffer
    const innerBufferRead = try outerCompressedDeserializer.readBuffer();
    try std.testing.expectEqualStrings("Outer data", try outerCompressedDeserializer.readString());

    // Deserialize inner
    var innerDeserializer = BinaryDeserializer.init(allocator, innerBufferRead);
    var innerCompressedDeserializer = try CompressedBinaryDeserializer.init(allocator, innerDeserializer.asDeserializer());
    defer allocator.free(innerCompressedDeserializer.deserializer.buffer);

    try std.testing.expectEqualStrings("Inner data", try innerCompressedDeserializer.readString());
    try std.testing.expectEqual(@as(u32, 100), try innerCompressedDeserializer.readUInt32());
}

// ---------------------------------------------------------------------------------------------------------------
// Interoperability with gzip output made by Bun (golden fixtures)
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
    const array = try allocator.dupe(BsonValue, &.{ .{ .number = 1 }, .{ .number = 2 }, .{ .number = 3 } });
    defer allocator.free(array);
    var nested = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "array", .value = .{ .array = array } },
        .{ .key = "bool", .value = .{ .boolean = true } },
    });
    defer nested.deinitFields(allocator);
    var document = try BsonDocument.fromFields(allocator, &.{
        .{ .key = "name", .value = .{ .string = "test" } },
        .{ .key = "value", .value = .{ .number = 42 } },
        .{ .key = "nested", .value = .{ .document = nested } },
    });
    defer document.deinitFields(allocator);
    try serializer.writeBSON(document);
}

//
// Builds the uncompressed bytes written by writeAllTypes.
//
fn allTypesBytes(allocator: std.mem.Allocator) ![]u8 {
    var serializer = try BinarySerializer.init(allocator, 1024);
    defer serializer.deinit();
    try writeAllTypes(allocator, serializer.asSerializer());
    return allocator.dupe(u8, serializer.getBuffer());
}

//
// Builds the same bytes as the golden fixture compressed-node.bin: [u32 7][compressed writeAllTypes][u32 8].
//
fn buildZigCompressed(allocator: std.mem.Allocator) ![]u8 {
    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    try mainSerializer.writeUInt32(7);
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();
    try writeAllTypes(allocator, compressedSerializer.asSerializer());
    try compressedSerializer.finish();
    try mainSerializer.writeUInt32(8);
    return allocator.dupe(u8, mainSerializer.getBuffer());
}

test "CompressedBinaryDeserializer reads gzip output made by Bun (golden fixture)" {
    const allocator = std.testing.allocator;

    var mainDeserializer = BinaryDeserializer.init(allocator, try readFixture(allocator, "compressed-node.bin"));
    defer allocator.free(mainDeserializer.buffer);
    try std.testing.expectEqual(@as(u32, 7), try mainDeserializer.readUInt32());
    const compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);
    const all_types = try allTypesBytes(allocator);
    defer allocator.free(all_types);
    try std.testing.expectEqualSlices(u8, all_types, compressedDeserializer.deserializer.buffer);
    try std.testing.expectEqual(@as(u32, 8), try mainDeserializer.readUInt32());
}

test "CompressedBinaryDeserializer reads gzip output made by Bun of empty and large data (golden fixtures)" {
    const allocator = std.testing.allocator;

    var emptyDeserializer = BinaryDeserializer.init(allocator, try readFixture(allocator, "compressed-empty-node.bin"));
    defer allocator.free(emptyDeserializer.buffer);
    const emptyCompressed = try CompressedBinaryDeserializer.init(allocator, emptyDeserializer.asDeserializer());
    defer allocator.free(emptyCompressed.deserializer.buffer);
    try std.testing.expectEqual(@as(usize, 0), emptyCompressed.deserializer.buffer.len);

    var largeDeserializer = BinaryDeserializer.init(allocator, try readFixture(allocator, "compressed-large-node.bin"));
    defer allocator.free(largeDeserializer.buffer);
    var largeCompressed = try CompressedBinaryDeserializer.init(allocator, largeDeserializer.asDeserializer());
    defer allocator.free(largeCompressed.deserializer.buffer);
    var index: usize = 0;
    while (index < 1000) : (index += 1) {
        const expected = try std.fmt.allocPrint(allocator, "String number {d} with some content", .{index});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, try largeCompressed.readString());
    }
}

test "CompressedBinarySerializer output is byte-identical to Bun's gzip output (compressed-node.bin)" {
    const allocator = std.testing.allocator;

    // The fixture is the uint32 7, the compressed block (its uint32 length, then the gzip member) and the uint32 8.
    const actual = try buildZigCompressed(allocator);
    defer allocator.free(actual);
    const expected = try readFixture(allocator, "compressed-node.bin");
    defer allocator.free(expected);
    try std.testing.expectEqual(expected.len, actual.len);
    try std.testing.expectEqualSlices(u8, expected[0..8], actual[0..8]);
    try gzip_member.expectGzipMemberEqual(expected[8 .. expected.len - 4], actual[8 .. actual.len - 4]);
    try std.testing.expectEqualSlices(u8, expected[expected.len - 4 ..], actual[actual.len - 4 ..]);
}

//
// Checks that a compressed block (the uint32 length of the gzip member, then the member) made on this platform matches
// one Bun made on Linux.
//
fn expectCompressedBlockEqual(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected[0..4], actual[0..4]);
    try gzip_member.expectGzipMemberEqual(expected[4..], actual[4..]);
}

test "CompressedBinarySerializer output of empty and large data is byte-identical to Bun's gzip output" {
    const allocator = std.testing.allocator;

    var emptyMain = try BinarySerializer.init(allocator, 1024);
    defer emptyMain.deinit();
    var emptySerializer = try CompressedBinarySerializer.init(allocator, emptyMain.asSerializer(), 1024);
    defer emptySerializer.deinit();
    try emptySerializer.finish();
    const emptyFixture = try readFixture(allocator, "compressed-empty-node.bin");
    defer allocator.free(emptyFixture);
    try expectCompressedBlockEqual(emptyFixture, emptyMain.getBuffer());

    var largeMain = try BinarySerializer.init(allocator, 1024);
    defer largeMain.deinit();
    var largeSerializer = try CompressedBinarySerializer.init(allocator, largeMain.asSerializer(), 1024);
    defer largeSerializer.deinit();
    var index: usize = 0;
    while (index < 1000) : (index += 1) {
        const text = try std.fmt.allocPrint(allocator, "String number {d} with some content", .{index});
        defer allocator.free(text);
        try largeSerializer.writeString(text);
    }
    try largeSerializer.finish();
    const largeFixture = try readFixture(allocator, "compressed-large-node.bin");
    defer allocator.free(largeFixture);
    try expectCompressedBlockEqual(largeFixture, largeMain.getBuffer());
}

test "CompressedBinaryDeserializer throws on data that is not gzip" {
    const allocator = std.testing.allocator;

    var mainDeserializer = BinaryDeserializer.init(allocator, &.{ 4, 0, 0, 0, 1, 2, 3, 4 });
    const result = CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    try std.testing.expectError(error.Thrown, result);
    try std.testing.expectEqualStrings("incorrect header check", utils.errors.lastErrorMessage());
}

test "CompressedBinaryDeserializer throws zlib's messages for truncated and corrupted gzip data" {
    const allocator = std.testing.allocator;

    var main = try BinarySerializer.init(allocator, 1024);
    defer main.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, main.asSerializer(), 1024);
    defer compressedSerializer.deinit();
    try compressedSerializer.writeString("hello world hello world");
    try compressedSerializer.finish();
    const block = main.getBuffer();
    const compressed = block[4..];

    // Truncated: drop the last 6 bytes of the gzip data.
    var truncated = try BinarySerializer.init(allocator, 1024);
    defer truncated.deinit();
    try truncated.writeBuffer(compressed[0 .. compressed.len - 6]);
    var truncatedDeserializer = BinaryDeserializer.init(allocator, truncated.getBuffer());
    try std.testing.expectError(error.Thrown, CompressedBinaryDeserializer.init(allocator, truncatedDeserializer.asDeserializer()));
    try std.testing.expectEqualStrings("unexpected end of file", utils.errors.lastErrorMessage());

    // Corrupted CRC: zero the 4 checksum bytes before the size.
    const corrupted = try allocator.dupe(u8, compressed);
    defer allocator.free(corrupted);
    @memset(corrupted[corrupted.len - 8 .. corrupted.len - 4], 0);
    var corruptedSerializer = try BinarySerializer.init(allocator, 1024);
    defer corruptedSerializer.deinit();
    try corruptedSerializer.writeBuffer(corrupted);
    var corruptedDeserializer = BinaryDeserializer.init(allocator, corruptedSerializer.getBuffer());
    try std.testing.expectError(error.Thrown, CompressedBinaryDeserializer.init(allocator, corruptedDeserializer.asDeserializer()));
    try std.testing.expectEqualStrings("incorrect data check", utils.errors.lastErrorMessage());
}

test "should read every type through the IDeserializer interface" {
    const allocator = std.testing.allocator;

    var mainSerializer = try BinarySerializer.init(allocator, 1024);
    defer mainSerializer.deinit();
    var compressedSerializer = try CompressedBinarySerializer.init(allocator, mainSerializer.asSerializer(), 1024);
    defer compressedSerializer.deinit();
    const serializer = compressedSerializer.asSerializer();
    try serializer.writeUInt32(1);
    try serializer.writeInt32(-2);
    try serializer.writeUInt64(3);
    try serializer.writeInt64(-4);
    try serializer.writeFloat(5.5);
    try serializer.writeDouble(6.25);
    try serializer.writeBoolean(true);
    try serializer.writeUInt8(7);
    try serializer.writeString("eight");
    try serializer.writeBuffer("nine");
    try serializer.writeBytes("ten");
    var document = try BsonDocument.fromFields(allocator, &.{.{ .key = "eleven", .value = .{ .number = 11 } }});
    defer document.deinitFields(allocator);
    try serializer.writeBSON(document);
    try compressedSerializer.finish();

    var mainDeserializer = BinaryDeserializer.init(allocator, mainSerializer.getBuffer());
    var compressedDeserializer = try CompressedBinaryDeserializer.init(allocator, mainDeserializer.asDeserializer());
    defer allocator.free(compressedDeserializer.deserializer.buffer);
    const deserializer = compressedDeserializer.asDeserializer();
    try std.testing.expectEqual(@as(u32, 1), try deserializer.readUInt32());
    try std.testing.expectEqual(@as(i32, -2), try deserializer.readInt32());
    try std.testing.expectEqual(@as(u64, 3), try deserializer.readUInt64());
    try std.testing.expectEqual(@as(i64, -4), try deserializer.readInt64());
    try std.testing.expectEqual(@as(f32, 5.5), try deserializer.readFloat());
    try std.testing.expectEqual(@as(f64, 6.25), try deserializer.readDouble());
    try std.testing.expectEqual(true, try deserializer.readBoolean());
    try std.testing.expectEqual(@as(u8, 7), try deserializer.readUInt8());
    try std.testing.expectEqualStrings("eight", try deserializer.readString());
    try std.testing.expectEqualStrings("nine", try deserializer.readBuffer());
    try std.testing.expectEqualStrings("ten", try deserializer.readBytes(3));
    var received = try deserializer.readBSON();
    defer received.deinit(allocator);
    try std.testing.expect(document.eql(received));
}
