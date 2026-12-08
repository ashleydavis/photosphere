const std = @import("std");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const bson = serialization_zig.bson;
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;
const applyToJson = bdb.js_value.applyToJson;

//
// Converts a BSON value to the JSON value of a task event (Zig task events are std.json.Value).
//
// Dates, binaries and ObjectIds become the strings JSON.stringify makes of them. A whole number becomes a JSON integer,
// where a number with a fraction becomes a float. A field whose value is undefined is left out of a document and
// written as null in an array, as JSON.stringify does.
//
// The arrays, objects and strings of the result are allocated for the caller, which frees each of them once it has
// finished with the value. A string is a copy, so it outlives the BSON document it came from.
//
pub fn bsonValueToJson(allocator: std.mem.Allocator, rawValue: BsonValue) anyerror!std.json.Value {
    var value = try applyToJson(allocator, rawValue);
    // A Long becomes a new document, which is freed once it has been copied into the result. A Date, Binary and
    // ObjectId become a new string, which the result takes ownership of.
    defer if (rawValue == .int64) {
        value.deinit(allocator);
    };
    switch (value) {
        .number => |number| {
            return numberToJson(number);
        },
        .string => |text| {
            // A string the BSON document holds is copied, so the result outlives it. A string applyToJson made for a
            // Date, Binary, UUID or ObjectId is already the caller's.
            if (rawValue == .string) {
                return .{
                    .string = try allocator.dupe(u8, text),
                };
            }
            return .{
                .string = text,
            };
        },
        .boolean => |boolean| {
            return .{
                .bool = boolean,
            };
        },
        .null, .undefined => {
            return .null;
        },
        .document => |document| {
            return .{
                .object = try bsonDocumentToJsonObject(allocator, document),
            };
        },
        .array => |elements| {
            var array = try std.json.Array.initCapacity(allocator, elements.len);
            errdefer array.deinit();
            for (elements) |element| {
                array.appendAssumeCapacity(try bsonValueToJson(allocator, element));
            }
            return .{
                .array = array,
            };
        },
        .double, .int32, .int64, .date, .binary, .objectId => {
            // applyToJson has already turned these into numbers, documents or strings, as JSON.stringify writes them.
            unreachable;
        },
    }
}

//
// Converts a BSON document to a JSON object, leaving out the fields whose value is undefined.
// The object and its keys are allocated for the caller, which frees the object once it has finished with it. The keys
// are the document's own key slices, with the values as bsonValueToJson writes them.
//
pub fn bsonDocumentToJsonObject(allocator: std.mem.Allocator, document: BsonDocument) anyerror!std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    for (document.fields.items) |field| {
        if (field.value == .undefined) {
            continue;
        }
        try object.put(allocator, field.key, try bsonValueToJson(allocator, field.value));
    }
    return object;
}

//
// Converts a JS number to a JSON integer when it is a whole number a JSON integer holds exactly, and to a float otherwise.
// A NaN or infinite number becomes null, as JSON.stringify writes it.
//
fn numberToJson(number: f64) std.json.Value {
    if (!std.math.isFinite(number)) {
        return .null;
    }
    const maxExactInteger: f64 = 9007199254740991;
    if (@floor(number) == number and @abs(number) <= maxExactInteger) {
        return .{
            .integer = @intFromFloat(number),
        };
    }
    return .{
        .float = number,
    };
}

//
// Frees the arrays, objects and strings a converted value owns. The keys borrow the BSON document's field names, so an
// object releases its storage and leaves the keys alone.
//
pub fn freeJsonValue(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .string => |text| allocator.free(text),
        .array => |*array| {
            for (array.items) |*element| {
                freeJsonValue(allocator, element);
            }
            array.deinit();
        },
        .object => |*object| {
            for (object.values()) |*fieldValue| {
                freeJsonValue(allocator, fieldValue);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}
