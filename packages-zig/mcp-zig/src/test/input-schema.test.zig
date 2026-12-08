//
// Tests for input-schema.zig: the JSON Schema reported for a tool's input and the check of a tool call's arguments.
// Every test uses the testing allocator, so anything the schema or the parsed arguments own and the test does not free
// fails the test.
//

const std = @import("std");
const serialization_zig = @import("serialization-zig");
const mcp = @import("mcp-zig");
const input_schema = mcp.input_schema;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;

const emptyShape = [_]input_schema.IField{};

//
// A field of the given type that must be given.
//
fn required(name: []const u8, fieldType: input_schema.IFieldType) input_schema.IField {
    return .{ .name = name, .fieldType = fieldType, .presence = .required };
}

//
// A field of the given type that may be left out.
//
fn optional(name: []const u8, fieldType: input_schema.IFieldType) input_schema.IField {
    return .{ .name = name, .fieldType = fieldType, .presence = .optional };
}

//
// A field of the given type that is a value when left out.
//
fn withDefault(name: []const u8, fieldType: input_schema.IFieldType, value: BsonValue) input_schema.IField {
    return .{ .name = name, .fieldType = fieldType, .presence = .{ .default = value } };
}

//
// A copy of a value that owns its strings, arrays and documents, so a document holding it can be freed.
//
fn ownedValue(allocator: std.mem.Allocator, value: BsonValue) std.mem.Allocator.Error!BsonValue {
    return switch (value) {
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .array => |elements| blk: {
            const copied = try allocator.alloc(BsonValue, elements.len);
            for (elements, 0..) |element, elementIndex| {
                copied[elementIndex] = try ownedValue(allocator, element);
            }
            break :blk .{ .array = copied };
        },
        .binary => |binary| .{ .binary = .{ .subType = binary.subType, .data = try allocator.dupe(u8, binary.data) } },
        else => value,
    };
}

//
// The arguments of a call as a document, from field name and value pairs. The values are listed by the test and copied
// into memory the document owns.
//
fn arguments(allocator: std.mem.Allocator, pairs: []const struct { []const u8, BsonValue }) !BsonDocument {
    var document: BsonDocument = .empty;
    for (pairs) |pair| {
        try document.put(allocator, pair[0], try ownedValue(allocator, pair[1]));
    }
    return document;
}

test "toJsonSchema of an input without fields is the empty object schema" {
    const allocator = std.testing.allocator;
    var schema = try input_schema.toJsonSchema(allocator, &emptyShape);
    defer schema.deinit(allocator);
    try std.testing.expect(schema == .document);
    try std.testing.expectEqualStrings("http://json-schema.org/draft-07/schema#", schema.document.get("$schema").?.string);
    try std.testing.expectEqualStrings("object", schema.document.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 0), schema.document.get("properties").?.document.fields.items.len);
}

test "toJsonSchema writes every field type and lists the required fields" {
    var enumeration = [_][]const u8{ "fast", "thorough" };
    const inputFields = [_]input_schema.IField{
        required("text", .string),
        optional("enabled", .boolean),
        required("count", .{ .integer = .{ .minimum = 1, .maximum = 100 } }),
        optional("tags", .stringArray),
        optional("mode", .{ .enumeration = &enumeration }),
        withDefault("depth", .{ .integer = .{ .minimum = 0, .maximum = 9 } }, .{ .number = 3 }),
    };
    const allocator = std.testing.allocator;
    var schema = try input_schema.toJsonSchema(allocator, &inputFields);
    defer schema.deinit(allocator);

    const properties = schema.document.get("properties").?.document;
    try std.testing.expectEqualStrings("string", properties.get("text").?.document.get("type").?.string);
    try std.testing.expectEqualStrings("boolean", properties.get("enabled").?.document.get("type").?.string);
    const count = properties.get("count").?.document;
    try std.testing.expectEqualStrings("integer", count.get("type").?.string);
    try std.testing.expectEqual(@as(f64, 1), count.get("minimum").?.number);
    try std.testing.expectEqual(@as(f64, 100), count.get("maximum").?.number);
    const tags = properties.get("tags").?.document;
    try std.testing.expectEqualStrings("array", tags.get("type").?.string);
    try std.testing.expectEqualStrings("string", tags.get("items").?.document.get("type").?.string);
    const mode = properties.get("mode").?.document;
    try std.testing.expectEqualStrings("fast", mode.get("enum").?.array[0].string);
    try std.testing.expectEqualStrings("thorough", mode.get("enum").?.array[1].string);
    try std.testing.expectEqual(@as(f64, 3), properties.get("depth").?.document.get("default").?.number);

    const listedRequired = schema.document.get("required").?.array;
    try std.testing.expectEqual(@as(usize, 2), listedRequired.len);
    try std.testing.expectEqualStrings("text", listedRequired[0].string);
    try std.testing.expectEqualStrings("count", listedRequired[1].string);
    try std.testing.expect(schema.document.get("additionalProperties").?.boolean == false);
}

test "parsedType names each kind of value as zod does" {
    try std.testing.expectEqualStrings("undefined", input_schema.parsedType(null));
    try std.testing.expectEqualStrings("undefined", input_schema.parsedType(.undefined));
    try std.testing.expectEqualStrings("null", input_schema.parsedType(.null));
    try std.testing.expectEqualStrings("string", input_schema.parsedType(.{ .string = "x" }));
    try std.testing.expectEqualStrings("number", input_schema.parsedType(.{ .number = 1 }));
    try std.testing.expectEqualStrings("number", input_schema.parsedType(.{ .int32 = 1 }));
    try std.testing.expectEqualStrings("number", input_schema.parsedType(.{ .int64 = 1 }));
    try std.testing.expectEqualStrings("number", input_schema.parsedType(.{ .double = 1 }));
    try std.testing.expectEqualStrings("boolean", input_schema.parsedType(.{ .boolean = true }));
    try std.testing.expectEqualStrings("array", input_schema.parsedType(.{ .array = &.{} }));
    try std.testing.expectEqualStrings("object", input_schema.parsedType(.{ .document = .empty }));
}

test "invalidTypeIssue4 words the issue the way the SDK does" {
    const allocator = std.testing.allocator;
    var issue = try input_schema.invalidTypeIssue4(allocator, "object", null, &.{.{ .string = "params" }});
    defer issue.deinit(allocator);
    try std.testing.expectEqualStrings("object", issue.document.get("expected").?.string);
    try std.testing.expectEqualStrings("invalid_type", issue.document.get("code").?.string);
    try std.testing.expectEqualStrings("Invalid input: expected object, received undefined", issue.document.get("message").?.string);
    try std.testing.expectEqualStrings("params", issue.document.get("path").?.array[0].string);
}

test "parseArguments of no arguments and no fields is one zod 4 issue" {
    const allocator = std.testing.allocator;
    var result = try input_schema.parseArguments(allocator, &emptyShape, null);
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(@as(usize, 1), result.failure.len);
    try std.testing.expectEqualStrings("Invalid input: expected object, received undefined", result.failure[0].document.get("message").?.string);
}

test "parseArguments of no arguments and some fields reports each required one" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        required("name", .string),
        optional("extra", .string),
    };
    var result = try input_schema.parseArguments(allocator, &inputFields, null);
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(@as(usize, 1), result.failure.len);
    try std.testing.expectEqualStrings("Required", result.failure[0].document.get("message").?.string);
    // zod reports the missing object itself, so the path is empty.
    try std.testing.expectEqual(@as(usize, 0), result.failure[0].document.get("path").?.array.len);
}

test "parseArguments fills defaults and drops unknown fields" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        required("name", .string),
        optional("extra", .string),
        withDefault("limit", .{ .integer = .{ .minimum = 1, .maximum = 10 } }, .{ .number = 5 }),
        withDefault("labels", .stringArray, .{ .array = &.{} }),
    };
    const argumentValues = [_]struct { []const u8, BsonValue }{
        .{ "name", .{ .string = "asset.jpg" } },
        .{ "unknown", .{ .string = "ignored" } },
    };
    var callArguments = try arguments(allocator, &argumentValues);
    defer callArguments.deinit(allocator);

    var result = try input_schema.parseArguments(allocator, &inputFields, callArguments);
    defer result.deinit(allocator);
    try std.testing.expect(result == .success);
    const parsed = result.success;
    try std.testing.expectEqualStrings("asset.jpg", parsed.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 5), parsed.get("limit").?.number);
    try std.testing.expect(parsed.get("labels").?.array.len == 0);
    try std.testing.expect(parsed.get("extra") == null);
    try std.testing.expect(parsed.get("unknown") == null);
}

test "parseArguments reports a value of the wrong type and keeps the parsed fields out" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        required("name", .string),
        required("enabled", .boolean),
    };
    const argumentValues = [_]struct { []const u8, BsonValue }{
        .{ "name", .{ .number = 7 } },
        .{ "enabled", .{ .boolean = true } },
    };
    var callArguments = try arguments(allocator, &argumentValues);
    defer callArguments.deinit(allocator);

    var result = try input_schema.parseArguments(allocator, &inputFields, callArguments);
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(@as(usize, 1), result.failure.len);
    try std.testing.expectEqualStrings("invalid_type", result.failure[0].document.get("code").?.string);
    try std.testing.expectEqualStrings("string", result.failure[0].document.get("expected").?.string);
    try std.testing.expectEqualStrings("number", result.failure[0].document.get("received").?.string);
    try std.testing.expectEqualStrings("Expected string, received number", result.failure[0].document.get("message").?.string);
}

test "parseArguments reports an integer that is a float and one outside its bounds" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        required("count", .{ .integer = .{ .minimum = 1, .maximum = 10 } }),
    };

    const floatValues = [_]struct { []const u8, BsonValue }{.{ "count", .{ .number = 2.5 } }};
    var floatArguments = try arguments(allocator, &floatValues);
    defer floatArguments.deinit(allocator);
    var floatResult = try input_schema.parseArguments(allocator, &inputFields, floatArguments);
    defer floatResult.deinit(allocator);
    try std.testing.expect(floatResult == .failure);
    try std.testing.expectEqual(@as(usize, 1), floatResult.failure.len);
    try std.testing.expectEqualStrings("Expected integer, received float", floatResult.failure[0].document.get("message").?.string);

    const smallValues = [_]struct { []const u8, BsonValue }{.{ "count", .{ .number = 0 } }};
    var smallArguments = try arguments(allocator, &smallValues);
    defer smallArguments.deinit(allocator);
    var smallResult = try input_schema.parseArguments(allocator, &inputFields, smallArguments);
    defer smallResult.deinit(allocator);
    try std.testing.expect(smallResult == .failure);
    try std.testing.expectEqualStrings("too_small", smallResult.failure[0].document.get("code").?.string);
    try std.testing.expectEqualStrings("Number must be greater than or equal to 1", smallResult.failure[0].document.get("message").?.string);

    const bigValues = [_]struct { []const u8, BsonValue }{.{ "count", .{ .number = 11 } }};
    var bigArguments = try arguments(allocator, &bigValues);
    defer bigArguments.deinit(allocator);
    var bigResult = try input_schema.parseArguments(allocator, &inputFields, bigArguments);
    defer bigResult.deinit(allocator);
    try std.testing.expect(bigResult == .failure);
    try std.testing.expectEqualStrings("too_big", bigResult.failure[0].document.get("code").?.string);
    try std.testing.expectEqualStrings("Number must be less than or equal to 10", bigResult.failure[0].document.get("message").?.string);
}

test "parseArguments reports an element of a string array that is not a string" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        required("tags", .stringArray),
    };
    const elements = [_]BsonValue{ .{ .string = "ok" }, .{ .number = 1 } };
    const argumentValues = [_]struct { []const u8, BsonValue }{.{ "tags", .{ .array = @constCast(&elements) } }};
    var callArguments = try arguments(allocator, &argumentValues);
    defer callArguments.deinit(allocator);

    var result = try input_schema.parseArguments(allocator, &inputFields, callArguments);
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(@as(usize, 1), result.failure.len);
    const path = result.failure[0].document.get("path").?.array;
    try std.testing.expectEqualStrings("tags", path[0].string);
    try std.testing.expectEqual(@as(f64, 1), path[1].number);

    const notArrayValues = [_]struct { []const u8, BsonValue }{.{ "tags", .{ .string = "nope" } }};
    var notArrayArguments = try arguments(allocator, &notArrayValues);
    defer notArrayArguments.deinit(allocator);
    var notArrayResult = try input_schema.parseArguments(allocator, &inputFields, notArrayArguments);
    defer notArrayResult.deinit(allocator);
    try std.testing.expect(notArrayResult == .failure);
    try std.testing.expectEqualStrings("array", notArrayResult.failure[0].document.get("expected").?.string);
}

test "parseArguments reports an enumeration value that is not allowed" {
    const allocator = std.testing.allocator;
    var values = [_][]const u8{ "fast", "thorough" };
    var inputFields = [_]input_schema.IField{
        required("mode", .{ .enumeration = &values }),
    };

    const allowedValues = [_]struct { []const u8, BsonValue }{.{ "mode", .{ .string = "fast" } }};
    var allowedArguments = try arguments(allocator, &allowedValues);
    defer allowedArguments.deinit(allocator);
    var allowedResult = try input_schema.parseArguments(allocator, &inputFields, allowedArguments);
    defer allowedResult.deinit(allocator);
    try std.testing.expect(allowedResult == .success);

    const invalidValues = [_]struct { []const u8, BsonValue }{.{ "mode", .{ .string = "slow" } }};
    var invalidArguments = try arguments(allocator, &invalidValues);
    defer invalidArguments.deinit(allocator);
    var invalidResult = try input_schema.parseArguments(allocator, &inputFields, invalidArguments);
    defer invalidResult.deinit(allocator);
    try std.testing.expect(invalidResult == .failure);
    try std.testing.expectEqualStrings("invalid_enum_value", invalidResult.failure[0].document.get("code").?.string);
    try std.testing.expectEqualStrings("Invalid enum value. Expected 'fast' | 'thorough', received 'slow'", invalidResult.failure[0].document.get("message").?.string);
    try std.testing.expectEqualStrings("fast", invalidResult.failure[0].document.get("options").?.array[0].string);

    const wrongTypeValues = [_]struct { []const u8, BsonValue }{.{ "mode", .{ .number = 1 } }};
    var wrongTypeArguments = try arguments(allocator, &wrongTypeValues);
    defer wrongTypeArguments.deinit(allocator);
    var wrongTypeResult = try input_schema.parseArguments(allocator, &inputFields, wrongTypeArguments);
    defer wrongTypeResult.deinit(allocator);
    try std.testing.expect(wrongTypeResult == .failure);
    try std.testing.expectEqualStrings("'fast' | 'thorough'", wrongTypeResult.failure[0].document.get("expected").?.string);
    try std.testing.expectEqualStrings("Expected 'fast' | 'thorough', received number", wrongTypeResult.failure[0].document.get("message").?.string);
}

test "parseArguments copies a binary default into the parsed arguments" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        withDefault("blob", .string, .{ .binary = .{ .subType = 0, .data = "abcd" } }),
    };
    var result = try input_schema.parseArguments(allocator, &inputFields, null);
    result.deinit(allocator);
}

test "formatIssues writes the issues as indented JSON" {
    const allocator = std.testing.allocator;
    var inputFields = [_]input_schema.IField{
        required("name", .string),
    };
    var result = try input_schema.parseArguments(allocator, &inputFields, null);
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    const text = try input_schema.formatIssues(allocator, result.failure);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"code\": \"invalid_type\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"message\": \"Required\"") != null);
}
