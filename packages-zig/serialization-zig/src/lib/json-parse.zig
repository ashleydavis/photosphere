//
// JSON parsing with the semantics of `JSON.parse`, producing the value it returns as a BsonValue (the model of a
// JavaScript value, see bson.zig). Numbers are JS numbers, objects keep JavaScript's property order (array index keys
// first in ascending order, then the other keys in the order they first appear) and a repeated key keeps its first
// position with its last value.
//

const std = @import("std");
const bson = @import("bson.zig");
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;

//
// Converts a parsed JSON value to the JavaScript value JSON.parse gives.
//
fn toJsValue(allocator: std.mem.Allocator, value: std.json.Value) !BsonValue {
    switch (value) {
        .null => return .null,
        .bool => |boolean| return .{
            .boolean = boolean,
        },
        .integer => |integer| return .{
            .number = @floatFromInt(integer),
        },
        .float => |float| return .{
            .number = float,
        },
        .number_string => |text| return .{
            .number = try std.fmt.parseFloat(f64, text),
        },
        .string => |text| return .{
            .string = try allocator.dupe(u8, text),
        },
        .array => |items| {
            const elements = try allocator.alloc(BsonValue, items.items.len);
            var initialized: usize = 0;
            errdefer {
                for (elements[0..initialized]) |*element| {
                    element.deinit(allocator);
                }
                allocator.free(elements);
            }
            for (items.items, 0..) |item, index| {
                elements[index] = try toJsValue(allocator, item);
                initialized += 1;
            }
            return .{
                .array = elements,
            };
        },
        .object => |object| {
            var document: BsonDocument = .empty;
            errdefer document.deinit(allocator);
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                const converted = toJsValue(allocator, entry.value_ptr.*) catch |err| {
                    allocator.free(key);
                    return err;
                };
                document.putOwnedKey(allocator, key, converted) catch |err| {
                    var owned_value = converted;
                    owned_value.deinit(allocator);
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
// Parses JSON text with the semantics of `JSON.parse(text)`. The caller owns the result and frees it with
// `BsonValue.deinit`.
//
pub fn jsonParse(allocator: std.mem.Allocator, text: []const u8) !BsonValue {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{
        .duplicate_field_behavior = .use_last,
        .parse_numbers = true,
    });
    defer parsed.deinit();
    return toJsValue(allocator, parsed.value);
}
