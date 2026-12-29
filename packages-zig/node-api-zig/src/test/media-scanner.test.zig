const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const string_lists = @import("string-lists.zig");
const media_scanner = node_api.media_scanner;
const MediaScanner = media_scanner.MediaScanner;
const IMediaScannerDeps = media_scanner.IMediaScannerDeps;
const IMediaScannerProgress = media_scanner.IMediaScannerProgress;
const ImportQueue = api.import_queue.ImportQueue;
const IMediaItem = node_api.media_source.IMediaItem;
const IMediaSource = node_api.media_source.IMediaSource;
const IOpenedItem = node_api.media_source.IOpenedItem;
const IMediaSourceListPage = node_api.media_source.IMediaSourceListPage;
const IScannedImportFile = node_api.import_scanner.IScannedImportFile;
const ScannerState = node_api.file_scanner.ScannerState;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const path = node_utils.path;

//
// These are the old import loop's tests, moved onto the scanner that replaced it. The loop
// decided what to import and handed batches to a separate import task; the scanner decides the same
// things and pushes files at the one import task that now feeds on it.
//

//
// One page of a scripted listing, and the cursor that asks for it.
//
const IScriptedPage = struct {
    // The cursor that asks for the page ("" for the first page).
    cursor: []const u8,

    // The page.
    page: IMediaSourceListPage,
};

//
// A media source that answers from a script, so the scanner can be tested with no photo library.
//
// The files it "exports" are real, because the scanner puts every item through the same file scan a
// manual import uses, and that reads the file.
//
const FakeMediaSource = struct {
    // Allocates the recorded ids.
    allocator: std.mem.Allocator,

    // The item ids that were exported.
    exportedIds: std.ArrayList([]const u8) = .empty,

    // The item ids that were released.
    releasedIds: std.ArrayList([]const u8) = .empty,

    // The paths of the copies this source materialised, freed when it is deinited.
    exportedPaths: std.ArrayList([]const u8) = .empty,

    // The pages the source answers with, replaceable so a test can make a photo appear part way
    // through a run.
    pages: []const IScriptedPage,

    // Where the exported copies are written.
    exportDir: []const u8,

    // The item that cannot be opened, or null when they all can.
    unopenableId: ?[]const u8 = null,

    //
    // Gets the IMediaSource interface of this source.
    //
    fn mediaSource(self: *FakeMediaSource) IMediaSource {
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
        .canDeleteItem = canDeleteItem,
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
    // Answers the page scripted for the cursor, or an empty last page.
    //
    fn listPage(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, cursor: ?[]const u8, pageSize: usize) anyerror!IMediaSourceListPage {
        _ = log;
        _ = allocator;
        _ = io;
        _ = pageSize;
        const self: *FakeMediaSource = @ptrCast(@alignCast(ptr));
        for (self.pages) |scripted| {
            if (std.mem.eql(u8, scripted.cursor, cursor orelse "")) {
                return scripted.page;
            }
        }
        return .{
            .items = &.{},
            .nextCursor = null,
        };
    }

    //
    // Writes a copy of the item and returns its path.
    //
    fn openItem(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!IOpenedItem {
        const self: *FakeMediaSource = @ptrCast(@alignCast(ptr));
        if (self.unopenableId) |unopenableId| {
            if (std.mem.eql(u8, item.sourceId, unopenableId)) {
                return utils.errors.throwError("The item is damaged.", .{});
            }
        }
        try self.exportedIds.append(self.allocator, item.sourceId);
        const fileName = try std.fmt.allocPrint(allocator, "{s}.jpg", .{item.sourceId});
        defer allocator.free(fileName);
        const exportedPath = try path.join(allocator, &.{ self.exportDir, fileName });
        errdefer allocator.free(exportedPath);
        try self.exportedPaths.append(self.allocator, exportedPath);
        const contents = try std.fmt.allocPrint(allocator, "contents of {s}", .{item.sourceId});
        defer allocator.free(contents);
        try test_files.writeFile(io, exportedPath, contents);
        return .{
            .filePath = exportedPath,
            .logicalPath = item.sourceId,
        };
    }

    //
    // Frees the recorded ids.
    //
    fn deinit(self: *FakeMediaSource) void {
        for (self.exportedPaths.items) |exportedPath| {
            self.allocator.free(exportedPath);
        }
        self.exportedPaths.deinit(self.allocator);
        self.exportedIds.deinit(self.allocator);
        self.releasedIds.deinit(self.allocator);
    }

    //
    // Records the release.
    //
    fn closeItem(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, item: IMediaItem) anyerror!void {
        _ = allocator;
        _ = io;
        const self: *FakeMediaSource = @ptrCast(@alignCast(ptr));
        try self.releasedIds.append(self.allocator, item.sourceId);
    }

    //
    // Everything a test offers can be deleted.
    //
    fn canDeleteItem(_: *anyopaque, _: IMediaItem) bool {
        return true;
    }

    //
    // The scanner has nothing to do with deleting.
    //
    fn deleteItems(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, sourceIds: []const []const u8) anyerror!void {
        _ = ptr;
        _ = allocator;
        _ = io;
        _ = sourceIds;
        return utils.errors.throwError("The scanner has nothing to do with deleting.", .{});
    }
};

//
// One item the source offers.
//
fn makeItem(comptime sourceId: []const u8, createdAtMs: i64) IMediaItem {
    return .{
        .sourceId = sourceId,
        .filePath = "",
        .displayName = sourceId ++ ".jpg",
        .contentType = "image/jpeg",
        .size = 1024,
        .createdAt = createdAtMs,
    };
}

//
// The moment every test's clock starts at.
//
const TEST_START_MS = 1700000000000;

//
// What a test overrides in the deps, and what the hooks recorded.
//
const Hooks = struct {
    // Allocates what the hooks record.
    allocator: std.mem.Allocator,

    // Recognise every item as already imported.
    recogniseAll: bool = false,

    // Recognise only this item as already imported.
    recogniseOnly: ?[]const u8 = null,

    // The skippedAsAlreadyImported of every progress report.
    progressReports: std.ArrayList(u64) = .empty,

    // The sets of source ids onLibraryWalked was given.
    walkedLibraries: std.ArrayList([]const []const u8) = .empty,

    // How often the scanner slept.
    ticks: u64 = 0,

    // The source ids of the items reported as failed.
    failedIds: std.ArrayList([]const u8) = .empty,

    // How many items the source had been asked to open at each wait for room.
    openedAtEachWait: std.ArrayList(usize) = .empty,

    // The source openedAtEachWait counts, or null for a test that does not look at the waits.
    watchedSource: ?*FakeMediaSource = null,

    //
    // Never cancelled.
    //
    fn isCancelled(context: ?*anyopaque, _: std.Io, _: std.mem.Allocator) bool {
        _ = context;
        return false;
    }

    //
    // Counts the tick instead of waiting.
    //
    fn sleep(context: ?*anyopaque, io: std.Io, milliseconds: u64) anyerror!void {
        _ = io;
        _ = milliseconds;
        const self: *Hooks = @ptrCast(@alignCast(context.?));
        self.ticks += 1;
    }

    //
    // Recognises what the test asked it to.
    //
    fn alreadyImportedContentHash(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, _: ILog, item: IMediaItem) anyerror!?[]const u8 {
        _ = io;
        const self: *Hooks = @ptrCast(@alignCast(context.?));
        // The caller frees the hash it is given.
        if (self.recogniseAll) {
            return try allocator.dupe(u8, "some-hash");
        }
        if (self.recogniseOnly) |only| {
            if (std.mem.eql(u8, item.sourceId, only)) {
                return try allocator.dupe(u8, "hash-of-already-in");
            }
        }
        return null;
    }

    //
    // Records the library.
    //
    fn onLibraryWalked(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, _: ILog, liveSourceIds: []const []const u8) anyerror!void {
        _ = allocator;
        _ = io;
        const self: *Hooks = @ptrCast(@alignCast(context.?));
        try self.walkedLibraries.append(self.allocator, try self.allocator.dupe([]const u8, liveSourceIds));
    }

    //
    // Records the progress.
    //
    fn onFileSkipped(_: ?*anyopaque, _: std.Io, _: ILog, _: IMediaItem) void {}

    //
    // Records the item that could not be opened.
    //
    fn onFileFailed(context: ?*anyopaque, _: std.Io, _: ILog, item: IMediaItem, _: anyerror) void {
        const self: *Hooks = @ptrCast(@alignCast(context.?));
        self.failedIds.append(self.allocator, item.sourceId) catch |err| {
            std.debug.panic("The failed item could not be kept: {s}", .{@errorName(err)});
        };
    }

    //
    // Records how far the scan had got when it waited.
    //
    fn waitForRoom(context: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: @import("ziggy").timers.Timers, _: ILog) void {
        const self: *Hooks = @ptrCast(@alignCast(context.?));
        const source = self.watchedSource orelse {
            return;
        };
        self.openedAtEachWait.append(self.allocator, source.exportedIds.items.len) catch |err| {
            std.debug.panic("The wait could not be kept: {s}", .{@errorName(err)});
        };
    }

    fn onProgress(context: ?*anyopaque, _: std.Io, _: @import("ziggy").timers.Timers, _: ILog, progress: IMediaScannerProgress) void {
        const self: *Hooks = @ptrCast(@alignCast(context.?));
        self.progressReports.append(self.allocator, progress.skippedAsAlreadyImported) catch |err| {
            std.debug.panic("The progress report could not be kept: {s}", .{@errorName(err)});
        };
    }

    //
    // Frees the lists the hooks recorded.
    //
    fn deinit(self: *Hooks) void {
        for (self.walkedLibraries.items) |library| {
            self.allocator.free(library);
        }
        self.walkedLibraries.deinit(self.allocator);
        self.progressReports.deinit(self.allocator);
        self.failedIds.deinit(self.allocator);
        self.openedAtEachWait.deinit(self.allocator);
    }
};

//
// The state each test starts from.
//
const ScannerTest = struct {
    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // Names extracted files.
    generator: RandomUuidGenerator,

    // The hooks of the test.
    hooks: Hooks,

    //
    // Makes the directory.
    //
    fn init(self: *ScannerTest) !void {
        self.tempDir = try temp_dirs.makeTempDir(std.testing.allocator, std.testing.io, "media-scanner");
        self.generator = .{};
        self.hooks = .{
            .allocator = std.testing.allocator,
        };
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *ScannerTest) void {
        self.hooks.deinit();
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
    }

    //
    // A source offering the given pages.
    //
    fn sourceWithPages(self: *ScannerTest, pages: []const IScriptedPage) FakeMediaSource {
        return .{
            .allocator = std.testing.allocator,
            .pages = pages,
            .exportDir = self.tempDir,
        };
    }

    //
    // The deps a test starts from: a single pass over the given source, recognising nothing as
    // already imported, with each hook overridable through `hooks`.
    //
    fn makeDeps(self: *ScannerTest, source: *FakeMediaSource, queue: *ImportQueue) IMediaScannerDeps {
        // Nothing here cancels a scan. The scanner ends its own run once it has read the source to
        // the end, and a test that hangs is a test proving it no longer does.
        return .{
            .source = source.mediaSource(),
            .queue = queue,
            .isCancelled = .{
                .context = &self.hooks,
                .function = Hooks.isCancelled,
            },
            .sleep = .{
                .context = &self.hooks,
                .function = Hooks.sleep,
            },
            .sessionTempDir = self.tempDir,
            .uuidGenerator = self.generator.uuidGenerator(),
            .alreadyImportedContentHash = .{
                .context = &self.hooks,
                .function = Hooks.alreadyImportedContentHash,
            },
            .onFileSkipped = .{
                .context = &self.hooks,
                .function = Hooks.onFileSkipped,
            },
            .onFileFailed = .{
                .context = &self.hooks,
                .function = Hooks.onFileFailed,
            },
            .waitForRoom = .{
                .context = &self.hooks,
                .function = Hooks.waitForRoom,
            },
            .onLibraryWalked = .{
                .context = &self.hooks,
                .function = Hooks.onLibraryWalked,
            },
            .onProgress = .{
                .context = &self.hooks,
                .function = Hooks.onProgress,
            },
        };
    }

    //
    // Makes a scanner over a source with a fresh queue.
    //
    fn makeScanner(self: *ScannerTest, source: *FakeMediaSource) !MediaScanner {
        const allocator = std.testing.allocator;
        const queue = try allocator.create(ImportQueue);
        queue.* = ImportQueue.init(allocator);
        var scanner = MediaScanner.init(allocator, self.makeDeps(source, queue));
        scanner.ownedQueue = queue;
        return scanner;
    }
};

//
// Gathers what a scan pushes.
//
const Pushed = struct {
    // Allocates the copies.
    allocator: std.mem.Allocator,

    // What was pushed.
    files: std.ArrayList(IScannedImportFile) = .empty,

    //
    // Records one file.
    //
    fn visit(context: ?*anyopaque, _: ILog, result: IScannedImportFile) anyerror!void {
        const self: *Pushed = @ptrCast(@alignCast(context.?));
        var copy = result;
        copy.filePath = try self.allocator.dupe(u8, result.filePath);
        copy.logicalPath = try self.allocator.dupe(u8, result.logicalPath);
        try self.files.append(self.allocator, copy);
    }

    //
    // Frees the copies of every file pushed and the list of them.
    //
    fn deinit(self: *Pushed) void {
        for (self.files.items) |file| {
            self.allocator.free(file.filePath);
            self.allocator.free(file.logicalPath);
        }
        self.files.deinit(self.allocator);
    }
};

//
// Nothing watching progress here.
//
fn ignoreProgress(context: ?*anyopaque, _: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
    _ = context;
    _ = currentlyScanning;
    _ = state;
}

//
// Runs a scan to completion and returns the files it pushed.
//
fn runScan(log: ILog, allocator: std.mem.Allocator, scanner: *MediaScanner) !Pushed {
    var pushed: Pushed = .{
        .allocator = allocator,
    };
    try scanner.scan(allocator, std.testing.io, log, test_timers.timers(), .{
        .context = &pushed,
        .function = Pushed.visit,
    }, .{
        .context = null,
        .function = ignoreProgress,
    });
    return pushed;
}

//
// Checks a list of strings.
//
fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedString, actualString| {
        try std.testing.expectEqualStrings(expectedString, actualString);
    }
}

test "a single pass pushes the whole library and returns" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{
        .{
            .cursor = "",
            .page = .{
                .items = &.{ makeItem("one", 1), makeItem("two", 2) },
                .nextCursor = "10",
            },
        },
        .{
            .cursor = "10",
            .page = .{
                .items = &.{makeItem("three", 3)},
                .nextCursor = null,
            },
        },
    });
    defer source.deinit();

    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try expectStrings(&.{ "one", "two", "three" }, source.exportedIds.items);
    try std.testing.expectEqual(@as(usize, 3), pushed.files.items.len);
}


test "an item already in the database is never opened and never pushed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    // The whole point of asking before opening: on a mobile, opening an item copies the entire
    // photo out of the library, and hashing it reads that copy back.
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{ makeItem("already-in", 1), makeItem("new-one", 2) },
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    context.hooks.recogniseOnly = "already-in";

    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try expectStrings(&.{"new-one"}, source.exportedIds.items);
    try std.testing.expectEqual(@as(usize, 1), pushed.files.items.len);
    try std.testing.expectEqualStrings("new-one.jpg", path.basename(pushed.files.items[0].filePath));
}

test "nothing is opened at all when the whole library is already in the database" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{ makeItem("one", 1), makeItem("two", 2) },
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    context.hooks.recogniseAll = true;

    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try std.testing.expectEqual(@as(usize, 0), source.exportedIds.items.len);
    try std.testing.expectEqual(@as(usize, 0), pushed.files.items.len);
}

test "counts what it recognised as already imported, so the progress can say so" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{ makeItem("one", 1), makeItem("two", 2) },
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    context.hooks.recogniseAll = true;

    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    const reports = context.hooks.progressReports.items;
    try std.testing.expectEqual(@as(u64, 2), reports[reports.len - 1]);
}

test "releasing a pushed file releases the copy the source made for it" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{makeItem("one", 1)},
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);

    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();
    try scanner.release(allocator, std.testing.io, pushed.files.items[0].filePath);

    try expectStrings(&.{"one"}, source.releasedIds.items);
}

//
// An item that cannot be opened must be reported and passed over, with the items around it still imported.
//
test "an item that cannot be opened is reported as failed and the rest are pushed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{ makeItem("one", 1), makeItem("two", 2), makeItem("three", 3) },
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    source.unopenableId = "two";
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);

    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try expectStrings(&.{"two"}, context.hooks.failedIds.items);
    try std.testing.expectEqual(@as(usize, 2), pushed.files.items.len);
    try std.testing.expectEqualStrings("one", pushed.files.items[0].sourceId);
    try std.testing.expectEqualStrings("three", pushed.files.items[1].sourceId);
}

//
// The scan must wait for the import after each file, so that it never opens a second file before the import has had
// the chance to hold it back. The hook records how many items were open at each wait.
//
test "waits for room after each file it opens" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{ makeItem("one", 1), makeItem("two", 2), makeItem("three", 3) },
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    context.hooks.watchedSource = &source;
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);

    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, context.hooks.openedAtEachWait.items);
}

//
// The path to show for an item is the one its source gives, not the path of the copy the import reads.
//
test "a pushed file carries the logical path its source gives it" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{makeItem("one", 1)},
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);

    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try std.testing.expectEqualStrings("one", pushed.files.items[0].logicalPath);
    try std.testing.expectEqualStrings(source.exportedPaths.items[0], pushed.files.items[0].filePath);
}

test "releasing the same file twice releases the source item once" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{makeItem("one", 1)},
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);

    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();
    try scanner.release(allocator, std.testing.io, pushed.files.items[0].filePath);
    try scanner.release(allocator, std.testing.io, pushed.files.items[0].filePath);

    try expectStrings(&.{"one"}, source.releasedIds.items);
}

test "releasing something it never pushed does nothing" {
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{makeItem("one", 1)},
            .nextCursor = null,
        },
    }});
    defer source.deinit();
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);

    try scanner.release(allocator, std.testing.io, "/somewhere/else.jpg");

    try std.testing.expectEqual(@as(usize, 0), source.releasedIds.items.len);
}

test "reports the whole library once the run has read all of it" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{
        .{
            .cursor = "",
            .page = .{
                .items = &.{ makeItem("one", 1), makeItem("two", 2) },
                .nextCursor = "10",
            },
        },
        .{
            .cursor = "10",
            .page = .{
                .items = &.{makeItem("three", 3)},
                .nextCursor = null,
            },
        },
    });
    defer source.deinit();

    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try std.testing.expectEqual(@as(usize, 1), context.hooks.walkedLibraries.items.len);
    const walked = try allocator.dupe([]const u8, context.hooks.walkedLibraries.items[0]);
    defer allocator.free(walked);
    string_lists.sortStrings(walked);
    try expectStrings(&.{ "one", "three", "two" }, walked);
}

test "a scan returns once the library has run dry, rather than waiting for more" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{makeItem("one", 1)},
            .nextCursor = null,
        },
    }});
    defer source.deinit();

    // Nothing cancels this scan. If it did not end by itself the test would hang here, which is
    // the point: the app is what starts the next run, a short while after this one ends.
    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();

    try expectStrings(&.{"one"}, source.exportedIds.items);
}

test "a photo that arrives after the run has ended is taken in by the next run" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    var source = context.sourceWithPages(&.{.{
        .cursor = "",
        .page = .{
            .items = &.{makeItem("existing", 1)},
            .nextCursor = null,
        },
    }});
    defer source.deinit();

    var scanner = try context.makeScanner(&source);
    defer scanner.deinit(allocator);
    var pushed = try runScan(log, allocator, &scanner);
    defer pushed.deinit();
    try expectStrings(&.{"existing"}, source.exportedIds.items);

    // A photo is taken after that run finished. Nothing is watching for it: the next run is what
    // finds it, reading the listing from the beginning again.
    source.pages = &.{.{
        .cursor = "",
        .page = .{
            .items = &.{ makeItem("existing", 1), makeItem("just-taken", TEST_START_MS + 3600000) },
            .nextCursor = null,
        },
    }};

    var nextRun = try context.makeScanner(&source);
    defer nextRun.deinit(allocator);
    var pushedAgain = try runScan(log, allocator, &nextRun);
    defer pushedAgain.deinit();

    var found = false;
    for (source.exportedIds.items) |sourceId| {
        if (std.mem.eql(u8, sourceId, "just-taken")) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

//
// A photo library item is not a file until the scanner copies it out, and that copy is made
// during the import, so nothing the copy carries describes the photo. A photo with no EXIF takes
// its date from its file, so a copy's timestamp here dates every such photo to the import.
//

//
// `Date.parse("2024-06-15T09:30:00.000Z")`.
//
const CAPTURED_AT_MS: i64 = 1718443800000;

//
// Runs a scan over one library item captured at CAPTURED_AT_MS (or at the given time) and returns what it pushed.
//
fn scanOneLibraryItem(context: *ScannerTest, log: ILog, capturedAtMs: i64) !Pushed {
    const allocator = std.testing.allocator;
    const pages = try allocator.alloc(IScriptedPage, 1);
    defer allocator.free(pages);
    const items = try allocator.alloc(IMediaItem, 1);
    defer allocator.free(items);
    items[0] = makeItem("one", capturedAtMs);
    pages[0] = .{
        .cursor = "",
        .page = .{
            .items = items,
            .nextCursor = null,
        },
    };
    const source = try allocator.create(FakeMediaSource);
    defer allocator.destroy(source);
    defer source.deinit();
    source.* = context.sourceWithPages(pages);
    var scanner = try context.makeScanner(source);
    defer scanner.deinit(allocator);
    return runScan(log, allocator, &scanner);
}

test "carries the library's date, not the copy's" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();

    var pushed = try scanOneLibraryItem(&context, log, CAPTURED_AT_MS);
    defer pushed.deinit();

    try std.testing.expectEqual(CAPTURED_AT_MS, pushed.files.items[0].fileStat.lastModified);
}

test "is not the moment the copy was made" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    // The failure this guards against: every photo without EXIF filed under the day it was
    // imported, because the copy made during the import is what was measured.
    const startedScanningAtMs = std.Io.Clock.real.now(std.testing.io).toMilliseconds();

    var pushed = try scanOneLibraryItem(&context, log, CAPTURED_AT_MS);
    defer pushed.deinit();

    try std.testing.expect(pushed.files.items[0].fileStat.lastModified < startedScanningAtMs);
}

test "carries the library's size, not the copy's" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    // The fake writes a short string as the copy, nothing like the 1024 bytes the library
    // reports for the item.
    var pushed = try scanOneLibraryItem(&context, log, 1);
    defer pushed.deinit();

    try std.testing.expectEqual(@as(u64, 1024), pushed.files.items[0].fileStat.length);
}

test "keeps the content type the scan worked out" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit();
    // Only the size and the date come from the library. What the file turned out to be is
    // still what reading it said, because that is read from the bytes themselves.
    var pushed = try scanOneLibraryItem(&context, log, 1);
    defer pushed.deinit();

    try std.testing.expectEqualStrings("image/jpeg", pushed.files.items[0].fileStat.contentType.?);
}
