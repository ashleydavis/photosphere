const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const registry = node_api.media_source_registry;
const IMediaItem = node_api.media_source.IMediaItem;
const IMediaSource = node_api.media_source.IMediaSource;
const IMediaSourceListPage = node_api.media_source.IMediaSourceListPage;
const IMediaSourceBuildOptions = registry.IMediaSourceBuildOptions;
const IAutoImportSource = api.auto_import_settings.IAutoImportSource;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const errors = utils.errors;

//
// A media source over a fixed list of items, so the composite can be tested without touching a filesystem or a
// photo library.
//
const ListMediaSource = struct {
    // Names the source.
    label: []const u8 = "folder",

    // The names of the items the source offers, in listing order.
    itemNames: []const []const u8 = &.{},

    // The source ids this source was asked to delete, one entry per request, in order.
    deleteRequests: std.ArrayList([]const []const u8) = .empty,

    // The items exported through this source, in order.
    exported: std.ArrayList([]const u8) = .empty,

    // The items released through this source, in order.
    released: std.ArrayList([]const u8) = .empty,

    // The items the source lists, made once and kept so a later page can borrow their strings. Freed by
    // deinit.
    listedItems: ?[]IMediaItem = null,

    //
    // Frees the listed items' strings, the lists it recorded and itself.
    //
    fn deinit(self: *ListMediaSource, allocator: std.mem.Allocator) void {
        if (self.listedItems) |listedItems| {
            for (listedItems) |item| {
                allocator.free(item.sourceId);
                allocator.free(item.filePath);
            }
            allocator.free(listedItems);
        }
        for (self.deleteRequests.items) |request| {
            allocator.free(request);
        }
        self.deleteRequests.deinit(allocator);
        self.exported.deinit(allocator);
        self.released.deinit(allocator);
    }

    //
    // Gets the IMediaSource interface of this source.
    //
    fn mediaSource(self: *ListMediaSource) IMediaSource {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The IMediaSource functions of this source.
    //
    const vtable: IMediaSource.VTable = .{
        .listPage = listPage,
        .openItem = openItem,
        .closeItem = closeItem,
        .deleteItems = deleteItems,
        .deinit = ignoreDeinit,
    };

    //
    // IMediaSource.deinit for this test source, which the test owns rather than the caller of the interface.
    //
    fn ignoreDeinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        _ = ptr;
        _ = allocator;
    }

    //
    // Lists the page of items that follows the cursor, which is the source id of the last item of the page before.
    //
    fn listPage(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) anyerror!IMediaSourceListPage {
        _ = log;
        _ = io;
        const self: *ListMediaSource = @ptrCast(@alignCast(ptr));
        if (self.listedItems == null) {
            var items: std.ArrayList(IMediaItem) = .empty;
            for (self.itemNames) |name| {
                try items.append(allocator, .{
                    .sourceId = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.label, name }),
                    .filePath = try std.fmt.allocPrint(allocator, "/{s}/{s}", .{ self.label, name }),
                    .displayName = name,
                    .contentType = "image/jpeg",
                    .size = 100,
                    .createdAt = 1767225600000,
                });
            }
            self.listedItems = try items.toOwnedSlice(allocator);
        }
        const items = self.listedItems.?;

        var startIndex: usize = 0;
        if (cursor) |cursorSourceId| {
            for (items, 0..) |item, index| {
                if (std.mem.eql(u8, item.sourceId, cursorSourceId)) {
                    startIndex = index + 1;
                    break;
                }
            }
        }
        const endOfPage = @min(startIndex + pageSize, items.len);
        const page = items[startIndex..endOfPage];
        return .{
            .items = page,
            .nextCursor = if (endOfPage < items.len and page.len > 0) page[page.len - 1].sourceId else null,
        };
    }

    //
    // Records the export and returns the item's path.
    //
    fn openItem(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror![]const u8 {
        _ = io;
        const self: *ListMediaSource = @ptrCast(@alignCast(ptr));
        try self.exported.append(allocator, item.sourceId);
        return item.filePath;
    }

    //
    // Records the release.
    //
    fn closeItem(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!void {
        _ = io;
        const self: *ListMediaSource = @ptrCast(@alignCast(ptr));
        try self.released.append(allocator, item.sourceId);
    }

    //
    // Records the request and deletes nothing.
    //
    fn deleteItems(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) anyerror!void {
        _ = io;
        const self: *ListMediaSource = @ptrCast(@alignCast(ptr));
        try self.deleteRequests.append(allocator, try allocator.dupe([]const u8, sourceIds));
    }
};

//
// Drains every page of a source into one list.
//
fn listAll(log: ILog, allocator: std.mem.Allocator, source: IMediaSource, pageSize: usize) ![]IMediaItem {
    var items: std.ArrayList(IMediaItem) = .empty;
    var cursor: ?[]const u8 = null;
    var pages: usize = 0;
    while (true) {
        const page = try source.listPage(allocator, std.testing.io, log, cursor, pageSize);
        defer {
            for (page.items) |item| {
                allocator.free(item.sourceId);
            }
            allocator.free(page.items);
        }
        for (page.items) |item| {
            var copy = item;
            // The composite stamped this one, so it is the caller's to free.
            copy.sourceId = try allocator.dupe(u8, item.sourceId);
            try items.append(allocator, copy);
        }
        if (cursor) |oldCursor| {
            allocator.free(oldCursor);
        }
        cursor = page.nextCursor;
        pages += 1;
        if (pages > 50) {
            return error.PagingDidNotTerminate;
        }
        if (cursor == null) {
            break;
        }
    }
    return items.toOwnedSlice(allocator);
}

//
// Frees what listAll returned.
//
fn freeListedItems(allocator: std.mem.Allocator, items: []IMediaItem) void {
    for (items) |item| {
        allocator.free(item.sourceId);
    }
    allocator.free(items);
}

//
// Generates names for the temporary files the builders make.
//
var buildGenerator: RandomUuidGenerator = .{};

//
// Makes the options every builder is handed.
//
fn buildOptions() IMediaSourceBuildOptions {
    return .{
        .sessionTempDir = "/tmp/session",
        .uuidGenerator = buildGenerator.uuidGenerator(),
        .nativeCaller = null,
    };
}

test "refuses to build from no sources at all" {

    try std.testing.expectError(error.Thrown, registry.buildMediaSource(std.testing.allocator, &.{}, buildOptions()));
    try std.testing.expect(std.ascii.indexOfIgnoreCase(errors.lastErrorMessage(), "no automatic import sources") != null);
}

test "fails loudly for a source type nobody registered" {
    registry.clearMediaSourceBuilders();
    defer registry.clearMediaSourceBuilders();
    const sources = [_]IAutoImportSource{.{
        .@"device-album" = .{
            .albumId = "camera",
        },
    }};

    try std.testing.expectError(error.Thrown, registry.buildMediaSource(std.testing.allocator, &sources, buildOptions()));
    try std.testing.expect(std.ascii.indexOfIgnoreCase(errors.lastErrorMessage(), "no media source builder is registered") != null);
}

test "one folder is built as a folder media source, not wrapped in a composite" {
    registry.clearMediaSourceBuilders();
    defer registry.clearMediaSourceBuilders();
    try registry.registerMediaSourceBuilder("folder", registry.buildFolderMediaSource);

    const source = try registry.buildMediaSource(std.testing.allocator, &.{.{
        .folder = .{
            .path = "/photos",
            .recurse = true,
        },
    }}, buildOptions());

    const built: *node_api.folder_media_source.FolderMediaSource = @ptrCast(@alignCast(source.ptr));
    defer built.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/photos", built.folders[0].path);
}

test "two folders are presented as one composite source" {
    registry.clearMediaSourceBuilders();
    defer registry.clearMediaSourceBuilders();
    try registry.registerMediaSourceBuilder("folder", registry.buildFolderMediaSource);

    const source = try registry.buildMediaSource(std.testing.allocator, &.{
        .{
            .folder = .{
                .path = "/one",
                .recurse = true,
            },
        },
        .{
            .folder = .{
                .path = "/two",
                .recurse = false,
            },
        },
    }, buildOptions());

    // Two folders are one folder source, not a composite: buildMediaSource combines by source type.
    const built: *node_api.folder_media_source.FolderMediaSource = @ptrCast(@alignCast(source.ptr));
    defer built.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), built.folders.len);
}

test "composite lists both children, one after the other" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{ "a.jpg", "b.jpg" },
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"c.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);

    const items = try listAll(log, std.testing.allocator, composite.mediaSource(), 10);
    defer freeListedItems(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("a.jpg", items[0].displayName);
    try std.testing.expectEqualStrings("b.jpg", items[1].displayName);
    try std.testing.expectEqualStrings("c.jpg", items[2].displayName);
}

test "composite pages across the boundary between children" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{ "a.jpg", "b.jpg", "c.jpg" },
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{ "d.jpg", "e.jpg" },
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);

    const items = try listAll(log, std.testing.allocator, composite.mediaSource(), 2);
    defer freeListedItems(std.testing.allocator, items);

    const expected = [_][]const u8{ "a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg" };
    try std.testing.expectEqual(expected.len, items.len);
    for (expected, 0..) |name, index| {
        try std.testing.expectEqualStrings(name, items[index].displayName);
    }
}

test "composite: an empty child does not end the listing" {
    const log = utils.mute_log.MuteLog.init();
    var empty: ListMediaSource = .{
        .label = "empty",
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"a.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ empty.mediaSource(), second.mediaSource() });
    defer empty.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);

    const items = try listAll(log, std.testing.allocator, composite.mediaSource(), 10);
    defer freeListedItems(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("a.jpg", items[0].displayName);
}

test "a composite of empty children lists nothing" {
    const log = utils.mute_log.MuteLog.init();
    var one: ListMediaSource = .{
        .label = "one",
    };
    var two: ListMediaSource = .{
        .label = "two",
    };
    var composite = registry.CompositeMediaSource.init(&.{ one.mediaSource(), two.mediaSource() });
    defer one.deinit(std.testing.allocator);
    defer two.deinit(std.testing.allocator);

    const items = try listAll(log, std.testing.allocator, composite.mediaSource(), 10);
    defer freeListedItems(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 0), items.len);
}

test "each item says which child it came from" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"b.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);

    const items = try listAll(log, std.testing.allocator, composite.mediaSource(), 10);
    defer freeListedItems(std.testing.allocator, items);

    try std.testing.expectEqualStrings("0#first/a.jpg", items[0].sourceId);
    try std.testing.expectEqualStrings("1#second/b.jpg", items[1].sourceId);
}

test "exporting goes to the child the item came from, with the stamp removed" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"b.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);
    const source = composite.mediaSource();

    const items = try listAll(log, std.testing.allocator, source, 10);
    defer freeListedItems(std.testing.allocator, items);
    _ = try source.openItem(std.testing.allocator, std.testing.io, items[1]);

    try std.testing.expectEqual(@as(usize, 0), first.exported.items.len);
    try std.testing.expectEqual(@as(usize, 1), second.exported.items.len);
    try std.testing.expectEqualStrings("second/b.jpg", second.exported.items[0]);
}

test "releasing goes to the child the item came from" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"b.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);
    const source = composite.mediaSource();

    const items = try listAll(log, std.testing.allocator, source, 10);
    defer freeListedItems(std.testing.allocator, items);
    try source.closeItem(std.testing.allocator, std.testing.io, items[0]);

    try std.testing.expectEqual(@as(usize, 1), first.released.items.len);
    try std.testing.expectEqualStrings("first/a.jpg", first.released.items[0]);
    try std.testing.expectEqual(@as(usize, 0), second.released.items.len);
}

test "each child is asked to delete only its own ids" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"b.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);
    const source = composite.mediaSource();

    const items = try listAll(log, std.testing.allocator, source, 10);
    defer freeListedItems(std.testing.allocator, items);
    try source.deleteItems(std.testing.allocator, std.testing.io, &.{ items[0].sourceId, items[1].sourceId });

    try std.testing.expectEqual(@as(usize, 1), first.deleteRequests.items.len);
    try std.testing.expectEqual(@as(usize, 1), first.deleteRequests.items[0].len);
    try std.testing.expectEqualStrings("first/a.jpg", first.deleteRequests.items[0][0]);
    try std.testing.expectEqual(@as(usize, 1), second.deleteRequests.items.len);
    try std.testing.expectEqual(@as(usize, 1), second.deleteRequests.items[0].len);
    try std.testing.expectEqualStrings("second/b.jpg", second.deleteRequests.items[0][0]);
}

test "a child with nothing to delete is not asked" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var second: ListMediaSource = .{
        .label = "second",
        .itemNames = &.{"b.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{ first.mediaSource(), second.mediaSource() });
    defer first.deinit(std.testing.allocator);
    defer second.deinit(std.testing.allocator);
    const source = composite.mediaSource();

    const items = try listAll(log, std.testing.allocator, source, 10);
    defer freeListedItems(std.testing.allocator, items);
    try source.deleteItems(std.testing.allocator, std.testing.io, &.{items[0].sourceId});

    try std.testing.expectEqual(@as(usize, 1), first.deleteRequests.items.len);
    try std.testing.expectEqualStrings("first/a.jpg", first.deleteRequests.items[0][0]);
    try std.testing.expectEqual(@as(usize, 0), second.deleteRequests.items.len);
}

test "an id that did not come from this composite is refused rather than handed to a child" {
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{first.mediaSource()});
    defer first.deinit(std.testing.allocator);

    try std.testing.expectError(error.Thrown, composite.mediaSource().deleteItems(std.testing.allocator, std.testing.io, &.{"/somewhere/else.jpg"}));
    try std.testing.expect(std.ascii.indexOfIgnoreCase(errors.lastErrorMessage(), "did not come from this composite") != null);
}

test "an id naming a child that does not exist is refused" {
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{first.mediaSource()});
    defer first.deinit(std.testing.allocator);

    try std.testing.expectError(error.Thrown, composite.mediaSource().deleteItems(std.testing.allocator, std.testing.io, &.{"7#first/a.jpg"}));
    try std.testing.expect(std.ascii.indexOfIgnoreCase(errors.lastErrorMessage(), "no child at index 7") != null);
}

test "a malformed cursor is refused rather than silently starting over" {
    const log = utils.mute_log.MuteLog.init();
    var first: ListMediaSource = .{
        .label = "first",
        .itemNames = &.{"a.jpg"},
    };
    var composite = registry.CompositeMediaSource.init(&.{first.mediaSource()});
    defer first.deinit(std.testing.allocator);

    try std.testing.expectError(error.Thrown, composite.mediaSource().listPage(std.testing.allocator, std.testing.io, log, "not-a-cursor", 10));
    try std.testing.expect(std.ascii.indexOfIgnoreCase(errors.lastErrorMessage(), "malformed composite") != null);
}
