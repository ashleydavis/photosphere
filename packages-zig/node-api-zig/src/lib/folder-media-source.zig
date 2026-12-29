const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const file_scanner = @import("file-scanner.zig");
const media_source = @import("media-source.zig");
const errors = utils.errors;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const path = node_utils.path;
const IFolderImportSource = api.import_settings.IFolderImportSource;
const FileWalker = file_scanner.FileWalker;
const FoundFile = file_scanner.FoundFile;
const FoundZipMember = file_scanner.FoundZipMember;
const ScanProgressCallback = file_scanner.ScanProgressCallback;
const ScannerState = file_scanner.ScannerState;
const IMediaItem = media_source.IMediaItem;
const IMediaSource = media_source.IMediaSource;
const IOpenedItem = media_source.IOpenedItem;
const IMediaSourceListPage = media_source.IMediaSourceListPage;
const IScanProgress = media_source.IScanProgress;
const MediaSourceDeleteError = media_source.MediaSourceDeleteError;

//
// A media source over folders on the local filesystem, used by the CLI and the desktop app.
//
// The folders are walked as the pages are asked for, so the first files are imported while the rest are still to be
// found. A file inside a zip is listed from the zip's directory and copied out only when it is opened, and the copy is
// deleted when it is closed, so an import never needs room for a whole unpacked zip.
//
// The walk is the one `scanPaths` uses, so the content-type filtering and zip handling are the one implementation.
//

//
// An item found by the walk, together with where it can be read from.
//
const IScannedItem = struct {
    // The item as the import task sees it.
    item: IMediaItem,

    // Where the item is in a zip, or null when it is a file on disk.
    zipMember: ?FoundZipMember,

    // The copy of a zip item that openItem made and closeItem deletes, or null while there is none.
    copyPath: ?[]const u8,
};

//
// Forwards file scanner progress to the media source progress callback.
//
const FolderProgressAdapter = struct {
    upstream: ?IScanProgress,

    fn call(context: ?*anyopaque, log: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
        const self: *FolderProgressAdapter = @ptrCast(@alignCast(context.?));
        if (self.upstream) |upstream| {
            upstream.function(upstream.context, log, currentlyScanning, @ptrCast(state));
        }
    }
};

//
// One walk over the folders of a source.
//
const FolderWalk = struct {
    // The folders resolved to absolute paths, in the order of the source's folders.
    folderPaths: []const []const u8,

    // Where files are copied to out of zips.
    tempDir: []const u8,

    // Finds the files. It borrows the two fields above, and the items found borrow zip paths from it.
    walker: FileWalker,

    //
    // Starts a walk over the folders.
    //
    fn init(allocator: std.mem.Allocator, io: std.Io, log: ILog, folders: []const IFolderImportSource, sessionTempDir: []const u8, uuidGenerator: IUuidGenerator) !FolderWalk {
        const currentPath = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(currentPath);

        var folderPaths: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (folderPaths.items) |folderPath| {
                allocator.free(folderPath);
            }
            folderPaths.deinit(allocator);
        }
        try folderPaths.ensureTotalCapacityPrecise(allocator, folders.len);
        for (folders) |folder| {
            folderPaths.appendAssumeCapacity(try std.fs.path.resolve(allocator, &.{ currentPath, folder.path }));
        }

        const tempDir = try file_scanner.createScannerTempDir(allocator, io, log, sessionTempDir);
        errdefer allocator.free(tempDir);

        const ownedFolderPaths = try folderPaths.toOwnedSlice(allocator);
        return .{
            .folderPaths = ownedFolderPaths,
            .tempDir = tempDir,
            .walker = FileWalker.init(ownedFolderPaths, .{
                .ignorePatterns = &.{".db"},
            }, tempDir, uuidGenerator),
        };
    }

    //
    // Frees the walk. The walker's files must be closed.
    //
    fn deinit(self: *FolderWalk, allocator: std.mem.Allocator) void {
        self.walker.deinit(allocator);
        for (self.folderPaths) |folderPath| {
            allocator.free(folderPath);
        }
        allocator.free(self.folderPaths);
        allocator.free(self.tempDir);
    }
};

//
// A media source over a list of watched folders.
//
pub const FolderMediaSource = struct {
    // Allocates everything the source keeps, for as long as it lives.
    allocator: std.mem.Allocator,

    // The folders being watched, each with its own recurse flag.
    folders: []const IFolderImportSource,

    // Temporary directory files are copied into out of zips.
    sessionTempDir: []const u8,

    // Generates the names of the copies.
    uuidGenerator: IUuidGenerator,

    // The walk the pages come from, or null before the first page.
    walk: ?FolderWalk,

    // Every item the walk has listed, by source id. The keys are the items' own source ids. The items stay until
    // the next walk starts, because the import still uses them after their page has gone.
    itemsBySourceId: std.StringHashMapUnmanaged(IScannedItem),

    // The items of the last page. They borrow their strings from itemsBySourceId.
    pageItems: std.ArrayList(IMediaItem),

    // The cursor the last page returned, which is the only one the next page can start at. Null when there is no
    // next page.
    nextCursor: ?[]const u8,

    // True when listing reports scan progress to the importer.
    reportScanProgress: bool = true,
    // Progress callback for the current listing.
    progress: ?IScanProgress = null,

    //
    // Creates the source.
    //
    pub fn init(allocator: std.mem.Allocator, folders: []const IFolderImportSource, sessionTempDir: []const u8, uuidGenerator: IUuidGenerator) FolderMediaSource {
        return .{
            .allocator = allocator,
            .folders = folders,
            .sessionTempDir = sessionTempDir,
            .uuidGenerator = uuidGenerator,
            .walk = null,
            .itemsBySourceId = .empty,
            .pageItems = .empty,
            .nextCursor = null,
        };
    }

    //
    // Frees the folders, the walk and everything it listed, then the source itself. A copy that was never closed is left
    // on disk for the owner of the session's temporary directory, which removes the whole directory.
    //
    pub fn deinit(self: *FolderMediaSource, allocator: std.mem.Allocator) void {
        self.clearWalk();
        self.itemsBySourceId.deinit(allocator);
        self.pageItems.deinit(allocator);
        allocator.free(self.folders);
        allocator.destroy(self);
    }

    //
    // Frees the walk and the items it listed.
    //
    fn clearWalk(self: *FolderMediaSource) void {
        const allocator = self.allocator;
        self.nextCursor = null;
        self.pageItems.clearRetainingCapacity();
        var scannedItems = self.itemsBySourceId.valueIterator();
        while (scannedItems.next()) |scannedItem| {
            // The other strings of the item are part of its source id or are not allocated.
            allocator.free(scannedItem.item.sourceId);
            if (scannedItem.copyPath) |copyPath| {
                allocator.free(copyPath);
            }
        }
        self.itemsBySourceId.clearRetainingCapacity();
        if (self.walk) |*walk| {
            walk.deinit(allocator);
            self.walk = null;
        }
    }

    //
    // Gets the IMediaSource interface for this source (the source must not move while it is used).
    //
    pub fn mediaSource(self: *FolderMediaSource) IMediaSource {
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
        .canDeleteItem = canDeleteItemErased,
        .deleteItems = deleteItemsErased,
        .setProgressCallback = setProgressCallbackErased,
        .deinit = deinitErased,
    };

    //
    fn setProgressCallbackErased(ptr: *anyopaque, callback: ?IScanProgress) void {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        self.progress = callback;
    }

    // IMediaSource.deinit for this implementation.
    //
    fn deinitErased(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        self.deinit(allocator);
    }

    //
    // IMediaSource.listPage for this implementation.
    //
    fn listPageErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) anyerror!IMediaSourceListPage {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        return self.listPage(allocator, io, log, cursor, pageSize);
    }

    //
    // IMediaSource.openItem for this implementation.
    //
    fn openItemErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!IOpenedItem {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        return self.openItem(allocator, io, item);
    }

    //
    // IMediaSource.closeItem for this implementation.
    //
    fn closeItemErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!void {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        return self.closeItem(allocator, io, item);
    }

    //
    // IMediaSource.canDeleteItem for this implementation.
    //
    fn canDeleteItemErased(ptr: *anyopaque, item: IMediaItem) bool {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        return self.canDeleteItem(item);
    }

    //
    // IMediaSource.deleteItems for this implementation.
    //
    fn deleteItemsErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) anyerror!void {
        const self: *FolderMediaSource = @ptrCast(@alignCast(ptr));
        return self.deleteItems(allocator, io, sourceIds);
    }

    //
    // Whether the folder a file was found in takes it. A non-recursive folder takes only the files sitting directly in
    // it, and the files in zips. The walk always covers the whole tree, so the filtering happens here.
    //
    fn folderTakesFile(self: *const FolderMediaSource, walk: *const FolderWalk, found: FoundFile) bool {
        const folderIndex = walk.walker.nextPath - 1;
        if (self.folders[folderIndex].recurse or found.zipMember != null) {
            return true;
        }
        return std.mem.eql(u8, path.dirname(found.logicalPath), walk.folderPaths[folderIndex]);
    }

    //
    // Returns the next page of the folders' contents, walking only as far as the page needs. A null cursor starts a new
    // walk. Any other cursor has to be the one the last page returned.
    //
    // A page can hold fewer items than were asked for: it ends early once a zip found inside another zip has been
    // listed, so the temporary copy of that zip can be deleted before many more are made. Asking for a page says that the
    // items of the pages before it have been opened or are not going to be.
    //
    pub fn listPage(self: *FolderMediaSource, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) !IMediaSourceListPage {
        std.debug.assert(pageSize > 0);
        if (cursor) |cursorSourceId| {
            if (self.nextCursor == null or !std.mem.eql(u8, self.nextCursor.?, cursorSourceId)) {
                return errors.throwError("A folder listing can only carry on from its last page, and \"{s}\" is not where that ended.", .{cursorSourceId});
            }
        }
        else {
            self.clearWalk();
            self.walk = try FolderWalk.init(self.allocator, io, log, self.folders, self.sessionTempDir, self.uuidGenerator);
        }

        const walk = &self.walk.?;
        defer walk.walker.closeFiles(io);
        walk.walker.deleteFinishedZipCopies(io, log);
        self.pageItems.clearRetainingCapacity();
        self.nextCursor = null;

        var progressAdapter: FolderProgressAdapter = .{ .upstream = self.progress };
        var progressCallback: ?ScanProgressCallback = null;
        if (self.reportScanProgress and self.progress != null) {
            progressCallback = .{
                .context = &progressAdapter,
                .function = FolderProgressAdapter.call,
            };
        }

        while (try walk.walker.next(allocator, io, log, progressCallback)) |found| {
            try self.addFoundFile(allocator, walk, found);
            const pageIsFull = self.pageItems.items.len >= pageSize;
            const copyIsWaiting = self.pageItems.items.len > 0 and walk.walker.hasFinishedZipCopies();
            if (pageIsFull or copyIsWaiting) {
                self.nextCursor = self.pageItems.items[self.pageItems.items.len - 1].sourceId;
                break;
            }
        }
        return .{
            .items = self.pageItems.items,
            .nextCursor = self.nextCursor,
        };
    }

    //
    // Adds a file the walk found to the page, unless its folder does not take it or it has been listed already, as it
    // has when one folder is inside another. Takes ownership of the file's path.
    //
    fn addFoundFile(self: *FolderMediaSource, allocator: std.mem.Allocator, walk: *const FolderWalk, found: FoundFile) !void {
        if (!self.folderTakesFile(walk, found) or self.itemsBySourceId.contains(found.logicalPath)) {
            allocator.free(found.logicalPath);
            return;
        }
        errdefer allocator.free(found.logicalPath);

        var filePath = found.logicalPath;
        if (found.zipMember != null) {
            filePath = "";
        }
        const item: IMediaItem = .{
            .sourceId = found.logicalPath,
            .filePath = filePath,
            .displayName = path.basename(found.logicalPath),
            .contentType = found.contentType,
            .size = found.fileStat.length,
            .createdAt = found.fileStat.lastModified,
        };
        try self.pageItems.ensureUnusedCapacity(self.allocator, 1);
        try self.itemsBySourceId.put(self.allocator, item.sourceId, .{
            .item = item,
            .zipMember = found.zipMember,
            .copyPath = null,
        });
        self.pageItems.appendAssumeCapacity(item);
    }

    //
    // Returns the path of the item's file. An item in a zip is copied out of it first, and closeItem deletes the copy.
    // The source owns the paths. The logical path is the source id, which goes through the zip to the file.
    //
    pub fn openItem(self: *FolderMediaSource, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) !IOpenedItem {
        const scannedItem = self.itemsBySourceId.getPtr(item.sourceId) orelse {
            return errors.throwError("\"{s}\" cannot be opened because the folder listing does not hold it.", .{item.sourceId});
        };
        const zipMember = scannedItem.zipMember orelse {
            return .{
                .filePath = item.filePath,
                .logicalPath = item.sourceId,
            };
        };
        if (scannedItem.copyPath == null) {
            scannedItem.copyPath = try file_scanner.copyFoundZipMember(allocator, io, zipMember, item.sourceId, self.walk.?.tempDir, self.uuidGenerator);
        }
        return .{
            .filePath = scannedItem.copyPath.?,
            .logicalPath = item.sourceId,
        };
    }

    //
    // Deletes the copy openItem made of an item in a zip. Any other item is the user's own file and is left alone.
    //
    pub fn closeItem(self: *FolderMediaSource, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) !void {
        const scannedItem = self.itemsBySourceId.getPtr(item.sourceId) orelse {
            return errors.throwError("\"{s}\" cannot be closed because the folder listing does not hold it.", .{item.sourceId});
        };
        const copyPath = scannedItem.copyPath orelse {
            return;
        };
        scannedItem.copyPath = null;
        defer allocator.free(copyPath);

        try std.Io.Dir.cwd().deleteFile(io, copyPath);
    }

    //
    // Whether the item is a file on disk, which is the only kind this source can delete. A file inside a zip cannot be
    // deleted without its zip.
    //
    pub fn canDeleteItem(self: *const FolderMediaSource, item: IMediaItem) bool {
        const scannedItem = self.itemsBySourceId.get(item.sourceId) orelse {
            return false;
        };
        return scannedItem.zipMember == null;
    }

    //
    // Deletes the named source files. An item that came out of a zip archive has no file of its own
    // to delete, and neither does one this source has never listed, so both are named in the error
    // rather than silently passed over.
    //
    pub fn deleteItems(self: *FolderMediaSource, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) !void {
        var undeletable: std.ArrayList([]const u8) = .empty;
        defer undeletable.deinit(allocator);

        for (sourceIds) |sourceId| {
            const scannedItem = self.itemsBySourceId.get(sourceId) orelse {
                try undeletable.append(allocator, sourceId);
                continue;
            };
            if (scannedItem.zipMember != null) {
                try undeletable.append(allocator, sourceId);
                continue;
            }

            std.Io.Dir.cwd().deleteFile(io, scannedItem.item.filePath) catch |err| {
                if (err == error.FileNotFound) {
                    // Already gone, which is the outcome the caller asked for.
                    continue;
                }
                try undeletable.append(allocator, sourceId);
            };
        }

        if (undeletable.items.len > 0) {
            return MediaSourceDeleteError.throw(undeletable.items, "Failed to delete {d} source file(s) from the watched folders.", .{undeletable.items.len});
        }
    }
};
