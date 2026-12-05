//
// The device photo library, presented as a media source.
//
// This is what lets the automatic import task run unchanged on a mobile: the task only ever talks to IMediaSource, and this is the
// mobile's implementation of it, as FolderMediaSource is the desktop's. The library is reached through the native calls
// mediaLibraryList, mediaLibraryOpen, mediaLibraryClose and mediaLibraryDelete, which the mobile's native app handles.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");

const errors = utils.errors;
const INativeCaller = utils.native_caller.INativeCaller;
const IAutoImportSource = api.auto_import_settings.IAutoImportSource;
const IMediaItem = api.media_source.IMediaItem;
const IMediaSource = api.media_source.IMediaSource;
const IMediaSourceListPage = api.media_source.IMediaSourceListPage;
const MediaSourceDeleteError = api.media_source.MediaSourceDeleteError;
const IMediaSourceBuildOptions = node_api.media_source_registry.IMediaSourceBuildOptions;

//
// One item in the library, as the native app describes it.
//
const IListedItem = struct {
    // The platform's own identifier for the item.
    id: []const u8,

    // What to show the user while this item is being imported.
    displayName: []const u8,

    // The item's MIME type.
    mimeType: []const u8,

    // The item's size in bytes.
    size: u64,

    // When the item was created, in milliseconds since the epoch.
    createdAtMs: i64,

    // The album the item belongs to, or an empty string when it claims none.
    albumId: []const u8,
};

//
// One page of the library, as the native app describes it.
//
const IListedPage = struct {
    // The items in the page.
    items: []const IListedItem,

    // Where the next page starts, absent at the end of the library.
    nextCursor: ?[]const u8 = null,
};

//
// What the native app answers mediaLibraryDelete with.
//
const IDeleteReply = struct {
    // The items that were deleted.
    deletedIds: []const []const u8,

    // The items that were not, because the user declined the system confirmation or the platform refused.
    failedIds: []const []const u8,
};

//
// A media source over the device photo library.
//
pub const DeviceMediaSource = struct {
    // The albums to take items from. Empty means the whole library. The list is allocated with the caller's allocator and
    // freed by deinit; the album id strings themselves belong to the settings the source was built from.
    albumIds: []const []const u8,

    // Asks the mobile's native app for the library.
    nativeCaller: INativeCaller,

    //
    // Makes the source for the configured device sources. The reserved "everything" id is not an album to filter by: a list that
    // includes it covers the whole library, which is what a user gets before they choose albums.
    //
    // The caller owns the returned source's albumIds list and frees it by calling deinit with the same allocator.
    //
    pub fn init(allocator: std.mem.Allocator, sources: []const IAutoImportSource, nativeCaller: INativeCaller) !DeviceMediaSource {
        var wantedAlbumIds: std.ArrayList([]const u8) = .empty;
        defer wantedAlbumIds.deinit(allocator);
        for (sources) |source| {
            const albumId = source.@"device-album".albumId;
            if (std.mem.eql(u8, albumId, api.auto_import_settings.ALL_DEVICE_MEDIA_ALBUM_ID)) {
                return .{
                    .albumIds = &.{},
                    .nativeCaller = nativeCaller,
                };
            }
            if (albumId.len > 0) {
                try wantedAlbumIds.append(allocator, albumId);
            }
        }
        return .{
            .albumIds = try wantedAlbumIds.toOwnedSlice(allocator),
            .nativeCaller = nativeCaller,
        };
    }

    //
    // Frees the album id list. Call it when the source is finished with.
    //
    pub fn deinit(self: *DeviceMediaSource, allocator: std.mem.Allocator) void {
        allocator.free(self.albumIds);
    }

    //
    // The IMediaSource interface for this source (the source must not move while it is used).
    //
    pub fn mediaSource(self: *DeviceMediaSource) IMediaSource {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The IMediaSource functions of this source.
    //
    const vtable: IMediaSource.VTable = .{
        .listPage = listPageErased,
        .openItem = openItemErased,
        .closeItem = closeItemErased,
        .deleteItems = deleteItemsErased,
        .deinit = deinitErased,
    };

    //
    // Whether an item is one this source offers: any item when no albums are named, otherwise the items of the named albums.
    //
    pub fn isWanted(self: *const DeviceMediaSource, albumId: []const u8) bool {
        if (self.albumIds.len == 0) {
            return true;
        }
        for (self.albumIds) |wanted| {
            if (std.mem.eql(u8, wanted, albumId)) {
                return true;
            }
        }
        return false;
    }

    //
    // Returns one page of the library. A page that the album filter empties still yields its cursor, so the walk carries on to the
    // next page rather than stopping at the first page that happened to hold nothing wanted.
    //
    // The caller owns the returned items and cursor and frees them with the allocator it passed in.
    //
    pub fn listPage(self: *DeviceMediaSource, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) !IMediaSourceListPage {
        _ = log;
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .cursor = cursor orelse "",
            .pageSize = pageSize,
        }, .{});
        defer allocator.free(request);
        const reply = try self.nativeCaller.call(io, allocator, "mediaLibraryList", request);
        defer allocator.free(reply);
        var parsed = std.json.parseFromSlice(IListedPage, allocator, reply, .{
            .ignore_unknown_fields = true,
        }) catch {
            return errors.throwError("The mobile's answer to mediaLibraryList could not be read.", .{});
        };
        defer parsed.deinit();
        const page = parsed.value;
        var items: std.ArrayList(IMediaItem) = .empty;
        errdefer {
            for (items.items) |item| {
                allocator.free(item.sourceId);
                allocator.free(item.displayName);
                allocator.free(item.contentType);
            }
            items.deinit(allocator);
        }
        // Reserve first, so appending an item cannot fail once its strings are allocated and it has to be cleaned up on its own.
        try items.ensureTotalCapacity(allocator, page.items.len);
        for (page.items) |item| {
            if (!self.isWanted(item.albumId)) {
                continue;
            }
            const sourceId = try allocator.dupe(u8, item.id);
            const displayName = allocator.dupe(u8, item.displayName) catch |err| {
                allocator.free(sourceId);
                return err;
            };
            const contentType = allocator.dupe(u8, item.mimeType) catch |err| {
                allocator.free(sourceId);
                allocator.free(displayName);
                return err;
            };
            items.appendAssumeCapacity(.{
                .sourceId = sourceId,
                // The path is only known once the item has been opened, which the task does just before handing the item to the
                // import. Until then there is nothing to read.
                .filePath = "",
                .displayName = displayName,
                .contentType = contentType,
                .size = item.size,
                .createdAt = item.createdAtMs,
            });
        }
        var nextCursor: ?[]const u8 = null;
        errdefer {
            if (nextCursor) |next| {
                allocator.free(next);
            }
        }
        if (page.nextCursor) |next| {
            nextCursor = try allocator.dupe(u8, next);
        }
        return .{
            .items = try items.toOwnedSlice(allocator),
            .nextCursor = nextCursor,
        };
    }

    //
    // Copies the item out of the photo library into the app's storage and returns the path the import can read it from. A library
    // item is not a file the import can open, which is why this exists.
    //
    // The caller owns the returned path and frees it with the allocator it passed in.
    //
    pub fn openItem(self: *DeviceMediaSource, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) ![]const u8 {
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .itemId = item.sourceId,
        }, .{});
        defer allocator.free(request);
        const reply = try self.nativeCaller.call(io, allocator, "mediaLibraryOpen", request);
        defer allocator.free(reply);
        var parsed = std.json.parseFromSlice([]const u8, allocator, reply, .{}) catch {
            return errors.throwError("The mobile's answer to mediaLibraryOpen could not be read.", .{});
        };
        defer parsed.deinit();
        return try allocator.dupe(u8, parsed.value);
    }

    //
    // Deletes the copy the open made. The item itself is untouched: removing it from the device is cleanup, and is a separate,
    // confirmed operation.
    //
    pub fn closeItem(self: *DeviceMediaSource, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) !void {
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .itemId = item.sourceId,
        }, .{});
        defer allocator.free(request);
        const reply = try self.nativeCaller.call(io, allocator, "mediaLibraryClose", request);
        defer allocator.free(reply);
    }

    //
    // Asks the platform to delete the named items from the photo library. The platform puts a system confirmation in front of
    // deleting media the app does not own, so this is one request per batch rather than one per photo. A user who declines, or a
    // platform that refuses, is reported through the error rather than passed over: the caller has to know which photos are still on
    // the device.
    //
    pub fn deleteItems(self: *DeviceMediaSource, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) !void {
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .itemIds = sourceIds,
        }, .{});
        defer allocator.free(request);
        const replyText = try self.nativeCaller.call(io, allocator, "mediaLibraryDelete", request);
        defer allocator.free(replyText);
        var reply = std.json.parseFromSlice(IDeleteReply, allocator, replyText, .{
            .ignore_unknown_fields = true,
        }) catch {
            return errors.throwError("The mobile's answer to mediaLibraryDelete could not be read.", .{});
        };
        defer reply.deinit();
        if (reply.value.failedIds.len > 0) {
            return MediaSourceDeleteError.throw(reply.value.failedIds, "The photo library did not delete {d} item(s).", .{reply.value.failedIds.len});
        }
    }

    //
    // The IMediaSource listPage of this source, called through the interface.
    //
    fn listPageErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) anyerror!IMediaSourceListPage {
        const self: *DeviceMediaSource = @ptrCast(@alignCast(ptr));
        return self.listPage(allocator, io, log, cursor, pageSize);
    }

    //
    // The IMediaSource openItem of this source, called through the interface.
    //
    fn openItemErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror![]const u8 {
        const self: *DeviceMediaSource = @ptrCast(@alignCast(ptr));
        return self.openItem(allocator, io, item);
    }

    //
    // The IMediaSource closeItem of this source, called through the interface.
    //
    fn closeItemErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!void {
        const self: *DeviceMediaSource = @ptrCast(@alignCast(ptr));
        return self.closeItem(allocator, io, item);
    }

    //
    // The IMediaSource deleteItems of this source, called through the interface.
    //
    fn deleteItemsErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) anyerror!void {
        const self: *DeviceMediaSource = @ptrCast(@alignCast(ptr));
        return self.deleteItems(allocator, io, sourceIds);
    }

    //
    // The IMediaSource deinit of this source, called through the interface.
    //
    fn deinitErased(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *DeviceMediaSource = @ptrCast(@alignCast(ptr));
        self.deinit(allocator);
        allocator.destroy(self);
    }
};

//
// Builds the media source covering every configured device source. It needs the native caller of the task, and a program without
// one (every desktop) has no photo library to read, which is an error naming that.
//
// The built source is one the caller frees through its IMediaSource interface.
//
pub fn buildDeviceMediaSource(allocator: std.mem.Allocator, sources: []const IAutoImportSource, options: IMediaSourceBuildOptions) anyerror!IMediaSource {
    const nativeCaller = options.nativeCaller orelse {
        return errors.throwError("The device photo library can only be read in the Photosphere app on a mobile.", .{});
    };
    const source = try allocator.create(DeviceMediaSource);
    errdefer allocator.destroy(source);
    source.* = try DeviceMediaSource.init(allocator, sources, nativeCaller);
    return source.mediaSource();
}

//
// Registers the builder for the device photo library, for the platform that can serve it.
//
pub fn registerDeviceMediaSourceBuilder() !void {
    try node_api.media_source_registry.registerMediaSourceBuilder("device-album", buildDeviceMediaSource);
}
