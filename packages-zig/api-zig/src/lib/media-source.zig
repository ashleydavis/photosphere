//
// The abstraction the media-import task scans through.
//
// A media source is somewhere media arrives: a folder on a desktop machine, or the device photo
// library on a mobile. The media-import task only ever talks to this interface, so the same task runs
// unchanged on the CLI, on the desktop and on mobile, and adding a new kind of source does not touch
// the task at all.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const ziggy = @import("ziggy");
const errors = utils.errors;

//
// One piece of media offered by a source.
//
pub const IMediaItem = struct {
    // Identifies this item within its source and does not change between listings. A folder source
    // uses the file's logical path; a device library uses the platform's asset identifier. The
    // media-import cursor is recorded in terms of these, so it has to be stable across a restart.
    sourceId: []const u8,

    // Where the importer can read the bytes. Absolute on desktop, sandbox-relative on mobile. For a
    // source that materialises a temporary copy this is only valid between openItem and
    // closeItem.
    filePath: []const u8,

    // What to show the user while this item is being imported.
    displayName: []const u8,

    // The MIME type of the item.
    contentType: []const u8,

    // The size of the item in bytes.
    size: u64,

    // When the item was created, as far as the source can tell (milliseconds since the epoch, like
    // the time of a Date in JavaScript).
    createdAt: i64,
};

//
// What opening an item gives the importer.
//
pub const IOpenedItem = struct {
    // The path the importer can read the item's bytes from.
    filePath: []const u8,

    // The path to show the user and to record. For a file inside a zip it goes through the zip to the file, where
    // filePath is only a temporary copy. The same as filePath for a source with nothing better to show.
    logicalPath: []const u8,
};

//
// One page of a source listing.
//
pub const IMediaSourceListPage = struct {
    // The items in this page, in the source's stable listing order.
    items: []const IMediaItem,

    // Where the next page starts. Undefined at the end of the listing.
    nextCursor: ?[]const u8,
};

//
// Somewhere media arrives that media import lists and imports from.
//
pub const IMediaSource = struct {
    // Pointer to the implementation.
    ptr: *anyopaque,

    // The implementation's functions.
    vtable: *const VTable,

    //
    // The functions an implementation of IMediaSource provides.
    //
    pub const VTable = struct {
        // Returns one page of the source's contents.
        listPage: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) anyerror!IMediaSourceListPage,

        // Returns the paths the importer reads the item from and records it under.
        openItem: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!IOpenedItem,

        // Releases whatever openItem materialised.
        closeItem: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!void,

        // Whether deleteItems can delete the item.
        canDeleteItem: *const fn (ptr: *anyopaque, item: IMediaItem) bool,

        // Deletes the named items from the source.
        deleteItems: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) anyerror!void,

        // Frees the source and everything it owns.
        // Sets or clears the progress callback called while listing items.
        setProgressCallback: ?*const fn (ptr: *anyopaque, callback: ?IScanProgress) void = null,
        deinit: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
    };

    //
    // Returns one page of the source's contents. Pass undefined as the cursor to start at the
    // beginning, and the previous page's nextCursor to continue. Open every item wanted from a page
    // before asking for the next one: a source may let go of what it needs to open them.
    //
    pub fn listPage(self: IMediaSource, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) anyerror!IMediaSourceListPage {
        return self.vtable.listPage(self.ptr, allocator, io, log, cursor, pageSize);
    }

    //
    // Returns the paths the importer reads the item from and records it under. A source whose items are
    // already files returns the path unchanged; one that has to materialise a copy makes it here.
    //
    pub fn openItem(self: IMediaSource, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!IOpenedItem {
        return self.vtable.openItem(self.ptr, allocator, io, item);
    }

    //
    // Releases whatever openItem materialised. Does nothing for a source whose items are already
    // files.
    //
    pub fn closeItem(self: IMediaSource, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!void {
        return self.vtable.closeItem(self.ptr, allocator, io, item);
    }

    //
    // Whether deleteItems can delete the item. A file inside a zip cannot be deleted without its zip, so cleanup
    // leaves it out of what it offers to delete.
    //
    pub fn canDeleteItem(self: IMediaSource, item: IMediaItem) bool {
        return self.vtable.canDeleteItem(self.ptr, item);
    }

    //
    // Deletes the named items from the source. Throws MediaSourceDeleteError naming the items it
    // could not delete, rather than reporting success for work that did not happen.
    //
    pub fn deleteItems(self: IMediaSource, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) anyerror!void {
        return self.vtable.deleteItems(self.ptr, allocator, io, sourceIds);
    }

    //
    // Frees the source and everything it owns.
    //
    //
    // Sets the progress callback called while listing items.
    //
    pub fn setProgressCallback(self: IMediaSource, callback: ?IScanProgress) void {
        if (self.vtable.setProgressCallback) |setCallback| {
            setCallback(self.ptr, callback);
        }
    }

    pub fn deinit(self: IMediaSource, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.ptr, allocator);
    }
};

//
// Allocator for the source ids the most recent MediaSourceDeleteError carries (they outlive the call
// that threw it). Each thread has its own, as it has its own lastDeleteErrorSourceIds, so no allocator is used by two threads and the
// ids are freed on the thread that allocated them.
//
threadlocal var delete_error_allocator_state: ziggy.utils.thread_allocator.ThreadAllocator = .init;

//
// The source ids of the most recent MediaSourceDeleteError thrown on this thread (a Zig error cannot
// carry them; see errors.zig for how the message is carried).
//
threadlocal var lastDeleteErrorSourceIds: std.ArrayList([]const u8) = .empty;

//
// Thrown when a source is asked to delete items it cannot delete. It names them, so the caller can
// report which source files are still on the device rather than assuming they are gone.
// It is thrown with `return MediaSourceDeleteError.throw(sourceIds, format, args)`, and the ids are read back with
// `MediaSourceDeleteError.sourceIds()`.
//
pub const MediaSourceDeleteError = struct {
    //
    // Equivalent of `throw new MediaSourceDeleteError(message, sourceIds)`.
    //
    pub fn throw(undeletableSourceIds: []const []const u8, comptime format: []const u8, args: anytype) !void {
        const delete_error_allocator = delete_error_allocator_state.allocator();
        for (lastDeleteErrorSourceIds.items) |sourceId| {
            delete_error_allocator.free(sourceId);
        }
        lastDeleteErrorSourceIds.clearRetainingCapacity();
        for (undeletableSourceIds) |sourceId| {
            try lastDeleteErrorSourceIds.append(delete_error_allocator, try delete_error_allocator.dupe(u8, sourceId));
        }
        errors.recordError("MediaSourceDeleteError", format, args);
        return error.Thrown;
    }

    //
    // Equivalent of `error instanceof MediaSourceDeleteError` for the most recent error.
    //
    pub fn isInstance(err: anyerror) bool {
        return err == error.Thrown and std.mem.eql(u8, errors.lastErrorName(), "MediaSourceDeleteError");
    }

    //
    // The source ids that could not be deleted, valid until the next
    // MediaSourceDeleteError is thrown on this thread.
    //
    pub fn sourceIds() []const []const u8 {
        return lastDeleteErrorSourceIds.items;
    }
};

//
// A progress callback supplied by a source while it lists items.
//
pub const IScanProgress = struct {
    // The callback's state.
    context: ?*anyopaque,

    // Receives the current item name and the scanner state.
    function: *const fn (context: ?*anyopaque, log: ILog, currentlyScanning: ?[]const u8, state: *const anyopaque) void,
};
