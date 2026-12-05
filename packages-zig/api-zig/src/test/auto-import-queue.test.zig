const std = @import("std");
const utils = @import("utils-zig");
const api_zig = @import("api-zig");
const AutoImportQueue = api_zig.auto_import_queue.AutoImportQueue;
const IMediaItem = api_zig.media_source.IMediaItem;

//
// Makes a media item with the given source id. The other fields do not matter here, which is the
// point: this class decides order, nothing else. The item owns its source id and file path, so the
// caller frees them with freeMediaItem.
//
fn mediaItem(allocator: std.mem.Allocator, sourceId: []const u8) !IMediaItem {
    const ownedSourceId = try allocator.dupe(u8, sourceId);
    errdefer allocator.free(ownedSourceId);
    return .{
        .sourceId = ownedSourceId,
        .filePath = try std.fs.path.join(allocator, &.{ "/photos", sourceId }),
        .displayName = sourceId,
        .contentType = "image/jpeg",
        .size = 1000,
        .createdAt = 1767225600000, // 2026-01-01T00:00:00.000Z
    };
}

//
// Frees an item makeItem built: the source id and file path it owns.
//
fn freeMediaItem(allocator: std.mem.Allocator, item: IMediaItem) void {
    allocator.free(item.sourceId);
    allocator.free(item.filePath);
}

//
// Frees a list of items mediaItems built, and the list itself.
//
fn freeMediaItems(allocator: std.mem.Allocator, items: []const IMediaItem) void {
    for (items) |item| {
        freeMediaItem(allocator, item);
    }
    allocator.free(items);
}

//
// Makes a list of media items named item-0, item-1 and so on.
//
fn mediaItems(allocator: std.mem.Allocator, count: usize) ![]IMediaItem {
    var items: std.ArrayList(IMediaItem) = .empty;
    errdefer {
        for (items.items) |item| {
            freeMediaItem(allocator, item);
        }
        items.deinit(allocator);
    }
    for (0..count) |index| {
        const sourceId = try std.fmt.allocPrint(allocator, "item-{d}", .{index});
        defer allocator.free(sourceId);
        const item = try mediaItem(allocator, sourceId);
        items.append(allocator, item) catch |err| {
            freeMediaItem(allocator, item);
            return err;
        };
    }

    return try items.toOwnedSlice(allocator);
}

//
// Takes items from the queue until it gives nothing back, and returns their ids. The caller frees the list, but not the ids,
// which belong to the items that were offered.
//
// The limit is a backstop: a queue that never ran dry would otherwise hang the test.
//
fn drain(allocator: std.mem.Allocator, queue: *AutoImportQueue) ![]const []const u8 {
    const limit = 10000;
    var released: std.ArrayList([]const u8) = .empty;
    errdefer released.deinit(allocator);
    while (released.items.len < limit) {
        const item = queue.nextItem() orelse {
            return try released.toOwnedSlice(allocator);
        };
        try released.append(allocator, item.sourceId);
    }

    return try released.toOwnedSlice(allocator);
}

//
// Asserts that two lists of ids are equal.
//
fn expectIds(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedId, actualId| {
        try std.testing.expectEqualStrings(expectedId, actualId);
    }
}

test "nothing is released from an empty queue" {
    var queue = AutoImportQueue.init(std.testing.allocator);
    defer queue.deinit();

    try std.testing.expect(queue.nextItem() == null);
}

test "everything offered comes straight out, with nothing held back" {
    const allocator = std.testing.allocator;

    // The whole point of removing the rate limit: a library offered to the queue is available
    // as fast as the import can take it, rather than at a fixed number a minute.
    var queue = AutoImportQueue.init(allocator);
    defer queue.deinit();
    const items = try mediaItems(allocator, 500);
    defer freeMediaItems(allocator, items);
    _ = try queue.addItems(items);

    const ids = try drain(allocator, &queue);
    defer allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 500), ids.len);
}

test "items come out in the order they were offered" {
    const allocator = std.testing.allocator;
    var queue = AutoImportQueue.init(allocator);
    defer queue.deinit();
    const items = try mediaItems(allocator, 3);
    defer freeMediaItems(allocator, items);
    _ = try queue.addItems(items);

    const ids = try drain(allocator, &queue);
    defer allocator.free(ids);
    try expectIds(&.{ "item-0", "item-1", "item-2" }, ids);
}

test "a photo offered later is still released, behind what was already waiting" {
    const allocator = std.testing.allocator;

    // A photo taken during an import: it goes to the back of what is queued, and because items
    // come out one at a time it is never behind more than the one being imported now.
    var queue = AutoImportQueue.init(allocator);
    defer queue.deinit();
    const first = try mediaItems(allocator, 2);
    defer freeMediaItems(allocator, first);
    const later = try mediaItem(allocator, "just-taken.jpg");
    defer freeMediaItem(allocator, later);
    _ = try queue.addItems(first);
    _ = try queue.addItems(&.{later});

    const ids = try drain(allocator, &queue);
    defer allocator.free(ids);
    try expectIds(&.{ "item-0", "item-1", "just-taken.jpg" }, ids);
}

test "an item already queued is not queued a second time" {
    const allocator = std.testing.allocator;

    // Every run reads the source from the beginning, so the same items are offered over and
    // over. Without this a library would be imported once per page fetch.
    var queue = AutoImportQueue.init(allocator);
    defer queue.deinit();
    const first = try mediaItems(allocator, 3);
    defer freeMediaItems(allocator, first);
    const second = try mediaItems(allocator, 3);
    defer freeMediaItems(allocator, second);

    try std.testing.expectEqual(@as(usize, 3), try queue.addItems(first));
    try std.testing.expectEqual(@as(usize, 0), try queue.addItems(second));
    const ids = try drain(allocator, &queue);
    defer allocator.free(ids);
    try expectIds(&.{ "item-0", "item-1", "item-2" }, ids);
}

test "an item is not queued again after it has been released" {
    const allocator = std.testing.allocator;
    var queue = AutoImportQueue.init(allocator);
    defer queue.deinit();
    const first = try mediaItem(allocator, "photo.jpg");
    defer freeMediaItem(allocator, first);
    const second = try mediaItem(allocator, "photo.jpg");
    defer freeMediaItem(allocator, second);
    _ = try queue.addItems(&.{first});
    _ = queue.nextItem();

    try std.testing.expectEqual(@as(usize, 0), try queue.addItems(&.{second}));
    try std.testing.expect(queue.nextItem() == null);
}

test "what is waiting is reported until it has all been released" {
    const allocator = std.testing.allocator;
    var queue = AutoImportQueue.init(allocator);
    defer queue.deinit();
    try std.testing.expectEqual(false, queue.hasPending());
    try std.testing.expectEqual(@as(usize, 0), queue.pendingCount());

    const items = try mediaItems(allocator, 2);
    defer freeMediaItems(allocator, items);
    _ = try queue.addItems(items);
    try std.testing.expectEqual(true, queue.hasPending());
    try std.testing.expectEqual(@as(usize, 2), queue.pendingCount());

    _ = queue.nextItem();
    try std.testing.expectEqual(@as(usize, 1), queue.pendingCount());

    _ = queue.nextItem();
    try std.testing.expectEqual(false, queue.hasPending());
    try std.testing.expectEqual(@as(usize, 0), queue.pendingCount());
}
