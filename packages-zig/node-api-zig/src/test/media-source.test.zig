const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const string_lists = @import("string-lists.zig");
const zip_fixture = @import("zip-fixture.zig");
const buildZip = zip_fixture.buildZip;
const FolderMediaSource = node_api.folder_media_source.FolderMediaSource;
const IMediaItem = node_api.media_source.IMediaItem;
const MediaSourceDeleteError = node_api.media_source.MediaSourceDeleteError;
const IFolderImportSource = api.import_settings.IFolderImportSource;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const path = node_utils.path;

//
// Makes a folder source entry for a path.
//
fn folderSource(folderPath: []const u8, recurse: bool) IFolderImportSource {
    return .{
        .path = folderPath,
        .recurse = recurse,
    };
}

//
// Drains every page of a source into one list, so a test can assert on the whole listing.
//
fn listAll(log: ILog, allocator: std.mem.Allocator, source: *FolderMediaSource, pageSize: usize) ![]IMediaItem {
    var items: std.ArrayList(IMediaItem) = .empty;
    var cursor: ?[]const u8 = null;
    var pages: usize = 0;
    while (true) {
        const page = try source.listPage(allocator, std.testing.io, log, cursor, pageSize);
        try items.appendSlice(allocator, page.items);
        cursor = page.nextCursor;
        pages += 1;
        if (pages > 100) {
            return error.PagingDidNotTerminate;
        }
        if (cursor == null) {
            break;
        }
    }
    return items.toOwnedSlice(allocator);
}

//
// The display names of items.
//
fn displayNames(allocator: std.mem.Allocator, items: []const IMediaItem) ![][]const u8 {
    const names = try allocator.alloc([]const u8, items.len);
    for (items, 0..) |item, index| {
        names[index] = item.displayName;
    }
    return names;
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

//
// The state each test starts from.
//
const SourceTest = struct {
    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // The watched folder.
    photosDir: []const u8,

    // Where zips are extracted.
    sessionTempDir: []const u8,

    // Names extracted files.
    generator: RandomUuidGenerator,

    //
    // Makes the directories.
    //
    fn init(self: *SourceTest) !void {
        const allocator = std.testing.allocator;
        self.tempDir = try temp_dirs.makeTempDir(allocator, std.testing.io, "folder-media-source");
        self.photosDir = try path.join(allocator, &.{ self.tempDir, "photos" });
        self.sessionTempDir = try path.join(allocator, &.{ self.tempDir, "session" });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, self.photosDir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, self.sessionTempDir);
        self.generator = .{};
    }

    //
    // Removes the directories.
    //
    fn deinit(self: *SourceTest) void {
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.photosDir);
        std.testing.allocator.free(self.sessionTempDir);
    }

    //
    // Writes a file in the photos folder, creating parent directories as needed.
    //
    fn writePhoto(self: *SourceTest, relativePath: []const u8, contents: []const u8) ![]const u8 {
        const filePath = try path.join(std.testing.allocator, &.{ self.photosDir, relativePath });
        try test_files.writeFile(std.testing.io, filePath, contents);
        return filePath;
    }

    //
    // Writes a zip of the entries in the photos folder and returns its path.
    //
    fn writeZip(self: *SourceTest, relativePath: []const u8, entries: []const zip_fixture.IZipEntry) ![]const u8 {
        const zipData = try buildZip(std.testing.allocator, entries);
        defer std.testing.allocator.free(zipData);
        return self.writePhoto(relativePath, zipData);
    }

    //
    // Counts the files copied out of zips that are on the disk.
    //
    fn copyCount(self: *SourceTest) !usize {
        const copiesDir = try path.join(std.testing.allocator, &.{ self.sessionTempDir, "file-scanner" });
        defer std.testing.allocator.free(copiesDir);
        var directory = try std.Io.Dir.cwd().openDir(std.testing.io, copiesDir, .{ .iterate = true });
        defer directory.close(std.testing.io);
        var entries = directory.iterate();
        var count: usize = 0;
        while (try entries.next(std.testing.io)) |_| {
            count += 1;
        }
        return count;
    }

    //
    // Makes a source over the given folders.
    //
    fn source(self: *SourceTest, folders: []const IFolderImportSource) !*FolderMediaSource {
        const allocator = std.testing.allocator;
        const ownedFolders = try allocator.dupe(IFolderImportSource, folders);
        errdefer allocator.free(ownedFolders);
        const mediaSource = try allocator.create(FolderMediaSource);
        mediaSource.* = FolderMediaSource.init(allocator, ownedFolders, self.sessionTempDir, self.generator.uuidGenerator());
        return mediaSource;
    }
};

test "lists the media files in a folder" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    allocator.free(try context.writePhoto("a.jpg", "first"));
    allocator.free(try context.writePhoto("b.png", "second"));

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const page = try source.listPage(allocator, std.testing.io, log, null, 10);

    const names = try displayNames(allocator, page.items);
    defer allocator.free(names);
    try expectStrings(&.{ "a.jpg", "b.png" }, names);
    try std.testing.expect(page.nextCursor == null);
}

test "reports the details of each item" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const filePath = try context.writePhoto("a.jpg", "0123456789");
    defer allocator.free(filePath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const page = try source.listPage(allocator, std.testing.io, log, null, 10);

    try std.testing.expectEqual(@as(usize, 1), page.items.len);
    const item = page.items[0];
    try std.testing.expectEqualStrings(filePath, item.sourceId);
    try std.testing.expectEqualStrings(filePath, item.filePath);
    try std.testing.expectEqualStrings("a.jpg", item.displayName);
    try std.testing.expectEqualStrings("image/jpeg", item.contentType);
    try std.testing.expectEqual(@as(u64, 10), item.size);
    try std.testing.expect(item.createdAt > 0);
}

test "filters out files that are not media" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    allocator.free(try context.writePhoto("a.jpg", "photo"));
    allocator.free(try context.writePhoto("notes.txt", "text"));
    allocator.free(try context.writePhoto("drawing.svg", "vector"));

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);

    const names = try displayNames(allocator, items);
    defer allocator.free(names);
    try expectStrings(&.{"a.jpg"}, names);
}

test "pages through a listing" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg" }) |name| {
        allocator.free(try context.writePhoto(name, name));
    }

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);

    const firstPage = try source.listPage(allocator, io, log, null, 2);
    const firstNameList = try displayNames(allocator, firstPage.items);
    defer allocator.free(firstNameList);
    try expectStrings(&.{ "a.jpg", "b.jpg" }, firstNameList);
    const expectedCursor = try path.join(allocator, &.{ context.photosDir, "b.jpg" });
    defer allocator.free(expectedCursor);
    try std.testing.expectEqualStrings(expectedCursor, firstPage.nextCursor.?);

    const secondPage = try source.listPage(allocator, io, log, firstPage.nextCursor, 2);
    const secondNameList = try displayNames(allocator, secondPage.items);
    defer allocator.free(secondNameList);
    try expectStrings(&.{ "c.jpg", "d.jpg" }, secondNameList);

    const thirdPage = try source.listPage(allocator, io, log, secondPage.nextCursor, 2);
    const thirdNameList = try displayNames(allocator, thirdPage.items);
    defer allocator.free(thirdNameList);
    try expectStrings(&.{"e.jpg"}, thirdNameList);
    try std.testing.expect(thirdPage.nextCursor == null);
}

test "every item is listed exactly once across pages" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const names = [_][]const u8{ "a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg", "f.jpg", "g.jpg" };
    for (names) |name| {
        allocator.free(try context.writePhoto(name, name));
    }

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 3);
    defer allocator.free(items);

    const listedNames = try displayNames(allocator, items);
    defer allocator.free(listedNames);
    try expectStrings(&names, listedNames);
}

//
// A cursor from some other listing must be refused, because the walk cannot be started part way through.
//
test "refuses a cursor that its last page did not return" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "a.jpg", "b.jpg", "c.jpg" }) |name| {
        allocator.free(try context.writePhoto(name, name));
    }

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const firstPage = try source.listPage(allocator, io, log, null, 1);
    const firstCursor = firstPage.nextCursor.?;
    _ = try source.listPage(allocator, io, log, firstCursor, 1);

    try std.testing.expectError(error.Thrown, source.listPage(allocator, io, log, firstCursor, 1));

    const freshSource = try context.source(&.{folderSource(context.photosDir, true)});
    defer freshSource.deinit(allocator);
    try std.testing.expectError(error.Thrown, freshSource.listPage(allocator, io, log, firstCursor, 1));
}

test "a recursive folder includes files in subfolders" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    allocator.free(try context.writePhoto("a.jpg", "top"));
    allocator.free(try context.writePhoto("holiday/b.jpg", "nested"));

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);
    const names = try displayNames(allocator, items);
    defer allocator.free(names);
    string_lists.sortStrings(names);

    try expectStrings(&.{ "a.jpg", "b.jpg" }, names);
}

test "a non-recursive folder takes only the files directly in it" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    allocator.free(try context.writePhoto("a.jpg", "top"));
    allocator.free(try context.writePhoto("holiday/b.jpg", "nested"));

    const source = try context.source(&.{folderSource(context.photosDir, false)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);

    const names = try displayNames(allocator, items);
    defer allocator.free(names);
    try expectStrings(&.{"a.jpg"}, names);
}

test "lists across several folders" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const otherDir = try path.join(allocator, &.{ context.tempDir, "more-photos" });
    defer allocator.free(otherDir);
    allocator.free(try context.writePhoto("a.jpg", "one"));
    const otherPhotoPath = try path.join(allocator, &.{ otherDir, "b.jpg" });
    defer allocator.free(otherPhotoPath);
    try test_files.writeFile(std.testing.io, otherPhotoPath, "two");

    const source = try context.source(&.{
        folderSource(context.photosDir, true),
        folderSource(otherDir, true),
    });
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);
    const names = try displayNames(allocator, items);
    defer allocator.free(names);
    string_lists.sortStrings(names);

    try expectStrings(&.{ "a.jpg", "b.jpg" }, names);
}

test "a folder that does not exist yields nothing rather than throwing" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const absentDir = try path.join(allocator, &.{ context.tempDir, "absent" });
    defer allocator.free(absentDir);
    const source = try context.source(&.{folderSource(absentDir, true)});
    defer source.deinit(allocator);
    const page = try source.listPage(allocator, std.testing.io, log, null, 10);

    try std.testing.expectEqual(@as(usize, 0), page.items.len);
    try std.testing.expect(page.nextCursor == null);
}

test "openItem returns the file path unchanged and closeItem does nothing" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const filePath = try context.writePhoto("a.jpg", "photo");
    defer allocator.free(filePath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const page = try source.listPage(allocator, io, log, null, 10);

    const openedItem = try source.openItem(allocator, io, page.items[0]);
    try std.testing.expectEqualStrings(filePath, openedItem.filePath);
    try std.testing.expectEqualStrings(filePath, openedItem.logicalPath);
    try source.closeItem(allocator, io, page.items[0]);
    try std.testing.expect(test_files.fileExists(io, filePath));
}

test "a file added later shows up in the next listing, which is how each run finds new photos" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    allocator.free(try context.writePhoto("a.jpg", "photo"));

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), (try source.listPage(allocator, std.testing.io, log, null, 10)).items.len);

    allocator.free(try context.writePhoto("b.jpg", "another"));

    // A fresh source, because a run that has ended takes its source with it: this is what the
    // next run does, and it is the only thing that finds a photo that arrived in between.
    const nextRun = try context.source(&.{folderSource(context.photosDir, true)});
    defer nextRun.deinit(allocator);
    const items = try listAll(log, allocator, nextRun, 10);
    defer allocator.free(items);

    const names = try displayNames(allocator, items);
    defer allocator.free(names);
    try expectStrings(&.{ "a.jpg", "b.jpg" }, names);
}

test "deleteItems removes the source files" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const firstPath = try context.writePhoto("a.jpg", "one");
    defer allocator.free(firstPath);
    const secondPath = try context.writePhoto("b.jpg", "two");
    defer allocator.free(secondPath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);

    try source.deleteItems(allocator, io, &.{items[0].sourceId});

    try std.testing.expect(!test_files.fileExists(io, firstPath));
    try std.testing.expect(test_files.fileExists(io, secondPath));
}

test "deleting an item that is already gone is not an error" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const filePath = try context.writePhoto("a.jpg", "one");
    defer allocator.free(filePath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);
    try std.Io.Dir.cwd().deleteFile(io, filePath);

    try source.deleteItems(allocator, io, &.{items[0].sourceId});
}

test "deleting an item the source has never listed names it in the error" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    allocator.free(try context.writePhoto("a.jpg", "one"));

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);

    const result = source.deleteItems(allocator, io, &.{"/somewhere/else.jpg"});
    try std.testing.expectError(error.Thrown, result);
    try std.testing.expect(MediaSourceDeleteError.isInstance(error.Thrown));
    try expectStrings(&.{"/somewhere/else.jpg"}, MediaSourceDeleteError.sourceIds());
}

//
// Listing a zip must read only its index: the files are described, and none is copied out.
//
test "listing a zip copies nothing out of it" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const zipPath = try context.writeZip("photos.zip", &.{
        .{
            .name = "a.jpg",
            .data = "first",
        },
        .{
            .name = "trip/b.jpg",
            .data = "second photo",
        },
    });
    defer allocator.free(zipPath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const items = try listAll(log, allocator, source, 10);
    defer allocator.free(items);

    try std.testing.expectEqual(@as(usize, 2), items.len);
    const secondSourceId = try std.fmt.allocPrint(allocator, "{s}/trip/b.jpg", .{zipPath});
    defer allocator.free(secondSourceId);
    try std.testing.expectEqualStrings(secondSourceId, items[1].sourceId);
    try std.testing.expectEqualStrings("b.jpg", items[1].displayName);
    try std.testing.expectEqualStrings("", items[1].filePath);
    try std.testing.expectEqual(@as(u64, 12), items[1].size);
    try std.testing.expectEqual(@as(usize, 0), try context.copyCount());
}

//
// Several files of a zip can be open at once, each as its own copy, and closing one deletes that copy alone.
//
test "files in a zip are copied out when they are opened and deleted when they are closed" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const zipPath = try context.writeZip("photos.zip", &.{
        .{
            .name = "a.jpg",
            .data = "first",
        },
        .{
            .name = "b.jpg",
            .data = "second",
        },
        .{
            .name = "c.jpg",
            .data = "third",
        },
    });
    defer allocator.free(zipPath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const page = try source.listPage(allocator, io, log, null, 10);
    const firstOpened = try source.openItem(allocator, io, page.items[0]);
    const secondOpened = try source.openItem(allocator, io, page.items[1]);

    try std.testing.expectEqual(@as(usize, 2), try context.copyCount());
    try std.testing.expectEqualStrings(page.items[1].sourceId, secondOpened.logicalPath);
    const contents = try test_files.readFile(allocator, io, secondOpened.filePath);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("second", contents);

    try source.closeItem(allocator, io, page.items[1]);
    try std.testing.expectEqual(@as(usize, 1), try context.copyCount());
    try std.testing.expect(test_files.fileExists(io, firstOpened.filePath));
    try source.closeItem(allocator, io, page.items[0]);
    try std.testing.expectEqual(@as(usize, 0), try context.copyCount());
    try std.testing.expect(test_files.fileExists(io, zipPath));
}

//
// A zip inside a zip inside a zip: the files at every level are listed and can be opened, and the temporary copies of
// the inner zips are gone once the listing has moved past them.
//
test "lists and opens files in nested zips, and deletes the copies of the inner zips" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const deepestZip = try buildZip(allocator, &.{.{
        .name = "deepest.jpg",
        .data = "deepest",
    }});
    defer allocator.free(deepestZip);
    const middleZip = try buildZip(allocator, &.{
        .{
            .name = "deepest.zip",
            .data = deepestZip,
        },
        .{
            .name = "middle.jpg",
            .data = "middle",
        },
    });
    defer allocator.free(middleZip);
    const zipPath = try context.writeZip("outer.zip", &.{
        .{
            .name = "middle.zip",
            .data = middleZip,
        },
        .{
            .name = "outer.jpg",
            .data = "outer",
        },
    });
    defer allocator.free(zipPath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    var found: std.ArrayList(u8) = .empty;
    defer found.deinit(allocator);
    var cursor: ?[]const u8 = null;
    var pageCount: usize = 0;
    while (pageCount < 10) : (pageCount += 1) {
        const page = try source.listPage(allocator, io, log, cursor, 10);
        for (page.items) |item| {
            const openedItem = try source.openItem(allocator, io, item);
            const contents = try test_files.readFile(allocator, io, openedItem.filePath);
            defer allocator.free(contents);
            try found.print(allocator, "{s}={s}\n", .{ openedItem.logicalPath[zipPath.len..], contents });
            try source.closeItem(allocator, io, item);
        }
        cursor = page.nextCursor;
        if (cursor == null) {
            break;
        }
    }

    try std.testing.expectEqualStrings(
        "/middle.zip/deepest.zip/deepest.jpg=deepest\n/middle.zip/middle.jpg=middle\n/outer.jpg=outer\n",
        found.items,
    );
    // The last inner zip is finished with the outer photo's page, and the next listing clears it.
    try std.testing.expectEqual(@as(usize, 0), try context.copyCount());
}

//
// The first files must come back before the rest of the folder has been looked at. A photo added to a later folder after
// the first page was returned can only be listed if that folder had not been read yet.
//
test "a page is returned before the rest of the folder has been walked" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    allocator.free(try context.writePhoto("a.jpg", "one"));
    allocator.free(try context.writePhoto("later/b.jpg", "two"));

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const firstPage = try source.listPage(allocator, io, log, null, 1);
    try std.testing.expectEqualStrings("a.jpg", firstPage.items[0].displayName);

    allocator.free(try context.writePhoto("later/c.jpg", "three"));
    const secondPage = try source.listPage(allocator, io, log, firstPage.nextCursor, 10);
    const names = try displayNames(allocator, secondPage.items);
    defer allocator.free(names);
    try expectStrings(&.{ "b.jpg", "c.jpg" }, names);
}

//
// A file inside a zip has no file of its own, so it can be neither offered for deletion nor deleted.
//
test "a file in a zip cannot be deleted" {
    const log = utils.mute_log.MuteLog.init();
    var context: SourceTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    allocator.free(try context.writePhoto("a.jpg", "one"));
    const zipPath = try context.writeZip("b.zip", &.{.{
        .name = "inside.jpg",
        .data = "two",
    }});
    defer allocator.free(zipPath);

    const source = try context.source(&.{folderSource(context.photosDir, true)});
    defer source.deinit(allocator);
    const page = try source.listPage(allocator, io, log, null, 10);

    try std.testing.expect(source.canDeleteItem(page.items[0]));
    try std.testing.expect(!source.canDeleteItem(page.items[1]));
    try std.testing.expectError(error.Thrown, source.deleteItems(allocator, io, &.{page.items[1].sourceId}));
    try expectStrings(&.{page.items[1].sourceId}, MediaSourceDeleteError.sourceIds());
    try std.testing.expect(test_files.fileExists(io, zipPath));
}
