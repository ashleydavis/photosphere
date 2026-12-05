//
// Tests for BufferMap.
//

const std = @import("std");
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const errors = @import("utils-zig").errors;
const BufferMap = merkle_tree_zig.buffer_map.BufferMap;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// The SHA-256 of a string.
//
fn sha256(text: []const u8) [Sha256.digest_length]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(text, &digest, .{});
    return digest;
}

test "should set and get values" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");
    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");
    try std.testing.expectEqualStrings("value1", (try bufferMap.get(&key1)).?);
    try std.testing.expectEqualStrings("value2", (try bufferMap.get(&key2)).?);
    try std.testing.expectEqual(@as(usize, 2), bufferMap.size());
}

test "should update existing values" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key = sha256("test");
    _ = try bufferMap.set(&key, "value1");
    _ = try bufferMap.set(&key, "value2");
    try std.testing.expectEqualStrings("value2", (try bufferMap.get(&key)).?);
    try std.testing.expectEqual(@as(usize, 1), bufferMap.size());
}

test "should return undefined for non-existent keys" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key = sha256("test");
    try std.testing.expect((try bufferMap.get(&key)) == null);
}

test "should check key existence with has" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key = sha256("test");

    try std.testing.expectEqual(false, try bufferMap.has(&key));

    _ = try bufferMap.set(&key, "value");
    try std.testing.expectEqual(true, try bufferMap.has(&key));
}

test "should delete key-value pairs" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key = sha256("test");

    _ = try bufferMap.set(&key, "value");
    try std.testing.expectEqual(true, try bufferMap.has(&key));

    const deleted = try bufferMap.delete(&key);
    try std.testing.expectEqual(true, deleted);
    try std.testing.expectEqual(false, try bufferMap.has(&key));
    try std.testing.expect((try bufferMap.get(&key)) == null);
    try std.testing.expectEqual(@as(usize, 0), bufferMap.size());
}

test "should return false when deleting non-existent key" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key = sha256("test");
    const deleted = try bufferMap.delete(&key);
    try std.testing.expectEqual(false, deleted);
}

test "should handle buffer key content equality (not reference)" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test");
    const key2 = sha256("test");
    _ = try bufferMap.set(&key1, "value");
    try std.testing.expectEqualStrings("value", (try bufferMap.get(&key2)).?); // Different reference, same content
    try std.testing.expectEqual(true, try bufferMap.has(&key2));
}

test "should throw error for non-32-byte buffer keys" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    try std.testing.expectError(error.Thrown, bufferMap.set("short", "value"));
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "BufferMap expects 32-byte hashes"));
}

test "should clear all entries" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");

    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");
    try std.testing.expectEqual(@as(usize, 2), bufferMap.size());

    bufferMap.clear();
    try std.testing.expectEqual(@as(usize, 0), bufferMap.size());
    try std.testing.expectEqual(false, try bufferMap.has(&key1));
    try std.testing.expectEqual(false, try bufferMap.has(&key2));
}

test "should iterate over values" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");

    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");

    var values: std.ArrayList([]const u8) = .empty;
    defer values.deinit(std.testing.allocator);
    var valueIterator = bufferMap.values();
    while (valueIterator.next()) |value| {
        try values.append(std.testing.allocator, value);
    }
    try std.testing.expectEqual(@as(usize, 2), values.items.len);
    try std.testing.expect(containsString(values.items, "value1"));
    try std.testing.expect(containsString(values.items, "value2"));
}

test "should iterate over keys" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");

    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");

    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(std.testing.allocator);
    var keyIterator = bufferMap.keys();
    while (keyIterator.next()) |key| {
        try keys.append(std.testing.allocator, key);
    }
    try std.testing.expectEqual(@as(usize, 2), keys.items.len);
    try std.testing.expect(containsString(keys.items, &key1));
    try std.testing.expect(containsString(keys.items, &key2));
}

//
// Collects the pairs a map yields.
//
const PairCollector = struct {
    // Allocates the list.
    allocator: std.mem.Allocator,

    // The collected pairs.
    pairs: std.ArrayList(BufferMap([]const u8).Entry),
};

//
// The forEach callback: collects the pair.
//
fn collectPair(collector: *PairCollector, entry: BufferMap([]const u8).Entry) anyerror!void {
    try collector.pairs.append(collector.allocator, entry);
}

//
// Returns true when the pairs contain the key with the value.
//
fn containsPair(pairs: []const BufferMap([]const u8).Entry, key: []const u8, value: []const u8) bool {
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair.key, key) and std.mem.eql(u8, pair.value, value)) {
            return true;
        }
    }
    return false;
}

//
// Returns true when the list contains the string.
//
fn containsString(strings: []const []const u8, text: []const u8) bool {
    for (strings) |candidate| {
        if (std.mem.eql(u8, candidate, text)) {
            return true;
        }
    }
    return false;
}

test "should support forEach" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");

    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");

    var collector: PairCollector = .{
        .allocator = std.testing.allocator,
        .pairs = .empty,
    };
    defer collector.pairs.deinit(std.testing.allocator);
    try bufferMap.forEach(&collector, collectPair);

    try std.testing.expectEqual(@as(usize, 2), collector.pairs.items.len);
    try std.testing.expect(containsPair(collector.pairs.items, &key1, "value1"));
    try std.testing.expect(containsPair(collector.pairs.items, &key2, "value2"));
}

test "should support iteration with for...of" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");

    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");

    // The Zig form of `for (const entry of bufferMap)` is iterating entries().
    var collected: std.ArrayList(BufferMap([]const u8).Entry) = .empty;
    defer collected.deinit(std.testing.allocator);
    var entryIterator = bufferMap.entries();
    while (entryIterator.next()) |entry| {
        try collected.append(std.testing.allocator, entry);
    }

    try std.testing.expectEqual(@as(usize, 2), collected.items.len);
    try std.testing.expect(containsPair(collected.items, &key1, "value1"));
    try std.testing.expect(containsPair(collected.items, &key2, "value2"));
}

test "should handle entries iteration" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");

    _ = try bufferMap.set(&key1, "value1");
    _ = try bufferMap.set(&key2, "value2");

    var entries: std.ArrayList(BufferMap([]const u8).Entry) = .empty;
    defer entries.deinit(std.testing.allocator);
    var entryIterator = bufferMap.entries();
    while (entryIterator.next()) |entry| {
        try entries.append(std.testing.allocator, entry);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expect(containsPair(entries.items, &key1, "value1"));
    try std.testing.expect(containsPair(entries.items, &key2, "value2"));
}

test "should handle hash collisions correctly" {
    const allocator = std.testing.allocator;
    var bufferMap = BufferMap([]const u8).init(allocator);
    defer bufferMap.deinit();
    var keys: [100][32]u8 = undefined;
    var values: [100][]const u8 = undefined;
    var valueList: std.ArrayList([]const u8) = .empty;
    defer {
        for (valueList.items) |value| {
            allocator.free(value);
        }
        valueList.deinit(allocator);
    }
    for (&keys, &values, 0..) |*key, *value, index| {
        const keyText = try std.fmt.allocPrint(allocator, "test{d}", .{index});
        defer allocator.free(keyText);
        key.* = sha256(keyText);
        value.* = try std.fmt.allocPrint(allocator, "value{d}", .{index});
        try valueList.append(allocator, value.*);
        _ = try bufferMap.set(key, value.*);
    }
    try std.testing.expectEqual(@as(usize, 100), bufferMap.size());

    // Verify all entries are still accessible
    for (&keys, values) |*key, value| {
        try std.testing.expectEqualStrings(value, (try bufferMap.get(key)).?);
        try std.testing.expectEqual(true, try bufferMap.has(key));
    }
}

test "should work with different value types" {
    var numberMap = BufferMap(u64).init(std.testing.allocator);
    defer numberMap.deinit();
    const key = sha256("test");
    _ = try numberMap.set(&key, 42);
    try std.testing.expectEqual(@as(?u64, 42), try numberMap.get(&key));
}

//
// An object value for the map tests.
//
const TestObject = struct {
    // A name.
    name: []const u8,

    // A count.
    count: u32,
};

test "should work with object values" {
    var objectMap = BufferMap(*const TestObject).init(std.testing.allocator);
    defer objectMap.deinit();
    const key = sha256("test");
    const object: TestObject = .{ .name = "test", .count = 5 };
    _ = try objectMap.set(&key, &object);
    try std.testing.expectEqual(&object, (try objectMap.get(&key)).?);
    try std.testing.expectEqualStrings("test", (try objectMap.get(&key)).?.name);
    try std.testing.expectEqual(@as(u32, 5), (try objectMap.get(&key)).?.count);
}

test "should return this from set method for chaining" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    const key1 = sha256("test1");
    const key2 = sha256("test2");
    const result = try (try bufferMap.set(&key1, "value1")).set(&key2, "value2");
    try std.testing.expectEqual(&bufferMap, result);
    try std.testing.expectEqual(@as(usize, 2), bufferMap.size());
    try std.testing.expectEqualStrings("value1", (try bufferMap.get(&key1)).?);
    try std.testing.expectEqualStrings("value2", (try bufferMap.get(&key2)).?);
}

//
// A key whose bucket is taken by another key is still not in the map: all zeros and a key whose first two 4-byte
// chunks are equal both XOR to bucket 0, so the get finds the bucket and must not find the key in it.
//
test "should return undefined for a non-existent key that shares a bucket with a key in the map" {
    var bufferMap = BufferMap([]const u8).init(std.testing.allocator);
    defer bufferMap.deinit();
    var present = [_]u8{0} ** 32;
    @memcpy(present[0..8], &[_]u8{ 1, 2, 3, 4, 1, 2, 3, 4 });
    const absent = [_]u8{0} ** 32;
    _ = try bufferMap.set(&present, "value");

    try std.testing.expect((try bufferMap.get(&absent)) == null);
    try std.testing.expectEqualStrings("value", (try bufferMap.get(&present)).?);
}
