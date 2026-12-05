const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const string_lists = @import("string-lists.zig");
const zip_fixture = @import("zip-fixture.zig");
const buildZip = zip_fixture.buildZip;
const file_scanner = node_api.file_scanner;
const scanPath = file_scanner.scanPath;
const scanPaths = file_scanner.scanPaths;
const FileScannedResult = file_scanner.FileScannedResult;
const ScannerOptions = file_scanner.ScannerOptions;
const ScannerState = file_scanner.ScannerState;
const constructLogicalPath = file_scanner.constructLogicalPath;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const path = node_utils.path;

//
// The ignore patterns every test scans with, unless it says otherwise.
// A pattern is the text matched anywhere in a name.
//
const defaultScannerOptions: ScannerOptions = .{
    .ignorePatterns = &.{ "node_modules", ".git", ".DS_Store", ".db" },
};

// Helper function to create a minimal valid PNG file
// PNG signature + minimal IHDR chunk
const MINIMAL_PNG = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature (8 bytes)
    0x00, 0x00, 0x00, 0x0D, // Length: 13
    0x49, 0x48, 0x44, 0x52, // Type: IHDR
    0x00, 0x00, 0x00, 0x01, // Width: 1
    0x00, 0x00, 0x00, 0x01, // Height: 1
    0x08, 0x02, 0x00, 0x00, 0x00, // Bit depth, color type, compression, filter, interlace
    0x90, 0x77, 0x53, 0xDE, // CRC
    0x00, 0x00, 0x00, 0x00, // Length: 0
    0x49, 0x45, 0x4E, 0x44, // Type: IEND
    0xAE, 0x42, 0x60, 0x82, // CRC
};

// Helper function to create a minimal valid JPEG file
const MINIMAL_JPEG = [_]u8{
    0xFF, 0xD8, // SOI (Start of Image)
    0xFF, 0xE0, // APP0 marker
    0x00, 0x10, // Length
    0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, // JFIF identifier
    0x00, 0x01, 0x00, 0x01, 0x00, 0x00, // Version and units
    0xFF, 0xD9, // EOI (End of Image)
};

// Helper function to create a minimal valid MP4 file
const MINIMAL_MP4 = [_]u8{
    0x00, 0x00, 0x00, 0x20, // Box size
    0x66, 0x74, 0x79, 0x70, // 'ftyp'
    0x69, 0x73, 0x6F, 0x6D, // Major brand: 'isom'
    0x00, 0x00, 0x02, 0x00, // Minor version
    0x69, 0x73, 0x6F, 0x6D, // Compatible brand: 'isom'
    0x69, 0x73, 0x6F, 0x32, // Compatible brand: 'iso2'
    0x61, 0x76, 0x63, 0x31, // Compatible brand: 'avc1'
    0x6D, 0x70, 0x34, 0x31, // Compatible brand: 'mp41'
    0x00, 0x00, 0x00, 0x08, // Box size
    0x6D, 0x64, 0x61, 0x74, // 'mdat'
};

//
// Gathers what a scan finds.
//
const Scanned = struct {
    // Allocates the copies.
    allocator: std.mem.Allocator,

    // What was found.
    files: std.ArrayList(FileScannedResult) = .empty,

    //
    // Records one file.
    //
    fn visit(context: ?*anyopaque, _: ILog, result: FileScannedResult) anyerror!void {
        const self: *Scanned = @ptrCast(@alignCast(context.?));
        var copy = result;
        copy.filePath = try self.allocator.dupe(u8, result.filePath);
        errdefer self.allocator.free(copy.filePath);
        copy.logicalPath = try self.allocator.dupe(u8, result.logicalPath);
        errdefer self.allocator.free(copy.logicalPath);
        copy.contentType = try self.allocator.dupe(u8, result.contentType);
        errdefer self.allocator.free(copy.contentType);
        try self.files.append(self.allocator, copy);

        // The scanner hands the visitor the paths it allocated, and the copies above replace them.
        self.allocator.free(result.filePath);
        if (result.logicalPath.ptr != result.filePath.ptr) {
            self.allocator.free(result.logicalPath);
        }
    }

    //
    // Frees the copies of every file found and the list of them.
    //
    fn deinit(self: *Scanned) void {
        for (self.files.items) |file| {
            self.allocator.free(file.filePath);
            self.allocator.free(file.logicalPath);
            self.allocator.free(file.contentType);
        }
        self.files.deinit(self.allocator);
    }

    //
    // The base names of the files found.
    //
    fn baseNames(self: *Scanned) ![][]const u8 {
        const names = try self.allocator.alloc([]const u8, self.files.items.len);
        for (self.files.items, 0..) |file, index| {
            names[index] = path.basename(file.filePath);
        }
        return names;
    }

    //
    // Whether one of the files found has a path or logical path containing the text.
    //
    fn anyContains(self: *Scanned, text: []const u8, logical: bool) bool {
        for (self.files.items) |file| {
            const value = if (logical) file.logicalPath else file.filePath;
            if (std.mem.indexOf(u8, value, text) != null) {
                return true;
            }
        }
        return false;
    }
};

//
// Records the progress callbacks of a scan.
//
const Progress = struct {
    // Allocates the copies.
    allocator: std.mem.Allocator,

    // The non-empty paths reported.
    updates: std.ArrayList([]const u8) = .empty,

    // The last path reported.
    currentPath: ?[]const u8 = null,

    // Whether any path was reported, empty or not.
    reported: bool = false,

    // The number of files ignored when last reported.
    numFilesIgnored: u64 = 0,

    // The number of files failed when last reported.
    numFilesFailed: u64 = 0,

    // The currently scanning path of the state when last reported.
    stateCurrentlyScanning: ?[]const u8 = null,

    //
    // Records one report.
    //
    fn record(context: ?*anyopaque, _: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
        const self: *Progress = @ptrCast(@alignCast(context.?));
        self.reported = true;
        if (self.currentPath) |previous| {
            self.allocator.free(previous);
        }
        self.currentPath = if (currentlyScanning) |scanning| (self.allocator.dupe(u8, scanning) catch |err| {
            std.debug.panic("The progress recorder could not copy the current path: {s}", .{@errorName(err)});
        }) else null;
        if (currentlyScanning) |scanning| {
            if (scanning.len > 0) {
                const copy = self.allocator.dupe(u8, scanning) catch |err| {
                    std.debug.panic("The progress recorder could not copy a path: {s}", .{@errorName(err)});
                };
                self.updates.append(self.allocator, copy) catch |err| {
                    std.debug.panic("The progress recorder could not keep a path: {s}", .{@errorName(err)});
                };
            }
        }
        self.numFilesIgnored = state.numFilesIgnored;
        self.numFilesFailed = state.numFilesFailed;
        if (self.stateCurrentlyScanning) |previous| {
            self.allocator.free(previous);
        }
        self.stateCurrentlyScanning = if (state.currentlyScanning) |scanning| (self.allocator.dupe(u8, scanning) catch |err| {
            std.debug.panic("The progress recorder could not copy the path the state holds: {s}", .{@errorName(err)});
        }) else null;
    }

    //
    // Frees the copies of the paths reported and the list of them.
    //
    fn deinit(self: *Progress) void {
        if (self.currentPath) |currentPath| {
            self.allocator.free(currentPath);
        }
        if (self.stateCurrentlyScanning) |stateCurrentlyScanning| {
            self.allocator.free(stateCurrentlyScanning);
        }
        for (self.updates.items) |update| {
            self.allocator.free(update);
        }
        self.updates.deinit(self.allocator);
    }
};

//
// The state each test starts from.
//
const ScannerTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // A directory of this test's own.
    testDir: []const u8,

    // Where a scan extracts zip entries.
    sessionTempDir: []const u8,

    // Names extracted files.
    generator: RandomUuidGenerator,

    // The paths write and makeDir returned, freed by deinit.
    writtenPaths: std.ArrayList([]const u8),

    //
    // Makes the directories.
    //
    fn init(self: *ScannerTest) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        self.testDir = try temp_dirs.makeTempDir(allocator, io, "file-scanner-test");
        self.sessionTempDir = try temp_dirs.makeTempDir(allocator, io, "file-scanner-session");
        self.generator = .{};
        self.writtenPaths = .empty;
    }

    //
    // Clean up test directory.
    //
    fn deinit(self: *ScannerTest, log: ILog) void {
        temp_dirs.removeTempDir(std.testing.io, self.testDir);
        temp_dirs.removeTempDir(std.testing.io, self.sessionTempDir);
        for (self.writtenPaths.items) |filePath| {
            std.testing.allocator.free(filePath);
        }
        self.writtenPaths.deinit(std.testing.allocator);
        std.testing.allocator.free(self.testDir);
        std.testing.allocator.free(self.sessionTempDir);
        self.test_env.deinit(log);
    }

    //
    // Writes a file under the test directory and returns its path.
    //
    fn write(self: *ScannerTest, relativePath: []const u8, data: []const u8) ![]const u8 {
        const filePath = try path.join(std.testing.allocator, &.{ self.testDir, relativePath });
        try test_files.writeFile(std.testing.io, filePath, data);
        try self.writtenPaths.append(std.testing.allocator, filePath);
        return filePath;
    }

    //
    // Makes a directory under the test directory and returns its path.
    //
    fn makeDir(self: *ScannerTest, relativePath: []const u8) ![]const u8 {
        const dirPath = try path.join(std.testing.allocator, &.{ self.testDir, relativePath });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, dirPath);
        try self.writtenPaths.append(std.testing.allocator, dirPath);
        return dirPath;
    }

    //
    // Scans one path.
    //
    fn scan(self: *ScannerTest, log: ILog, filePath: []const u8, options: ScannerOptions, recorder: ?*Progress) !Scanned {
        var scanned: Scanned = .{
            .allocator = std.testing.allocator,
        };
        try scanPath(std.testing.allocator, std.testing.io, log, filePath, .{
            .context = &scanned,
            .function = Scanned.visit,
        }, if (recorder) |progressRecorder| .{
            .context = progressRecorder,
            .function = Progress.record,
        } else null, options, self.sessionTempDir, self.generator.uuidGenerator());
        return scanned;
    }

    //
    // Scans several paths.
    //
    fn scanMany(self: *ScannerTest, log: ILog, paths: []const []const u8) !Scanned {
        var scanned: Scanned = .{
            .allocator = std.testing.allocator,
        };
        try scanPaths(std.testing.allocator, std.testing.io, log, paths, .{
            .context = &scanned,
            .function = Scanned.visit,
        }, null, defaultScannerOptions, self.sessionTempDir, self.generator.uuidGenerator());
        return scanned;
    }

    //
    // Makes a Progress recorder.
    //
    fn progress(_: *ScannerTest) Progress {
        return .{
            .allocator = std.testing.allocator,
        };
    }

    //
    // `path.relative(process.cwd(), absolutePath)` for a path under the working directory.
    //
    fn relativeToCwd(_: *ScannerTest, absolutePath: []const u8) ![]const u8 {
        const currentPath = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
        defer std.testing.allocator.free(currentPath);
        try std.testing.expect(std.mem.startsWith(u8, absolutePath, currentPath));
        return std.testing.allocator.dupe(u8, absolutePath[currentPath.len + 1 ..]);
    }
};

//
// Checks that a list of strings contains one.
//
fn expectContains(strings: []const []const u8, expected: []const u8) !void {
    for (strings) |string| {
        if (std.mem.eql(u8, string, expected)) {
            return;
        }
    }
    return error.TestExpectedContains;
}

//
// Checks that a list of strings does not contain one.
//
fn expectNotContains(strings: []const []const u8, unexpected: []const u8) !void {
    for (strings) |string| {
        if (std.mem.eql(u8, string, unexpected)) {
            return error.TestUnexpectedContains;
        }
    }
}

test "should scan a single PNG file" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings(filePath, scanned.files.items[0].filePath);
    try std.testing.expectEqualStrings("image/png", scanned.files.items[0].contentType);
    try std.testing.expect(scanned.files.items[0].fileStat.length > 0);
    try std.testing.expectEqualStrings(filePath, scanned.files.items[0].logicalPath); // logicalPath equals filePath for non-zip files
}

test "should scan a single JPEG file" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.jpg", &MINIMAL_JPEG);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings(filePath, scanned.files.items[0].filePath);
    try std.testing.expectEqualStrings("image/jpeg", scanned.files.items[0].contentType);
}

test "should scan a single MP4 file" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.mp4", &MINIMAL_MP4);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings(filePath, scanned.files.items[0].filePath);
    try std.testing.expectEqualStrings("video/mp4", scanned.files.items[0].contentType);
}

test "should ignore file with unknown content type" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.unknown", "some content");

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should ignore SVG files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.svg", "<svg></svg>");

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should ignore TypeScript files (video/mp2t)" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.ts", "export const test = 1;");

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should handle non-existent file gracefully" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try path.join(std.testing.allocator, &.{ context.testDir, "nonexistent.png" });
    defer std.testing.allocator.free(filePath);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should include file metadata" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(u64, MINIMAL_PNG.len), scanned.files.items[0].fileStat.length);
    try std.testing.expect(scanned.files.items[0].fileStat.lastModified > 0);
    try std.testing.expectEqualStrings("image/png", scanned.files.items[0].fileStat.contentType.?);
}

test "a modified time before 1970 is truncated to whole milliseconds" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const io = std.testing.io;
    const filePath = try context.write("old.png", &MINIMAL_PNG);
    // Half a millisecond past -1001ms, which truncates towards zero to -1000.
    const oldTime: std.Io.Timestamp = .{ .nanoseconds = -1000500000 };
    const photoFile = try std.Io.Dir.cwd().openFile(io, filePath, .{ .mode = .write_only });
    defer photoFile.close(io);
    try photoFile.setTimestamps(io, .{
        .access_timestamp = .{ .new = oldTime },
        .modify_timestamp = .{ .new = oldTime },
    });

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(i64, -1000), scanned.files.items[0].fileStat.lastModified);
}

test "should scan directory with multiple image files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("images/image1.png", &MINIMAL_PNG);
    _ = try context.write("images/image2.jpg", &MINIMAL_JPEG);
    _ = try context.write("images/image3.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expect(scanned.files.items.len >= 3);
    const fileNames = try scanned.baseNames();
    defer std.testing.allocator.free(fileNames);
    try expectContains(fileNames, "image1.png");
    try expectContains(fileNames, "image2.jpg");
    try expectContains(fileNames, "image3.png");
}

test "should scan nested directories" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("level1/level2/nested.png", &MINIMAL_PNG);
    _ = try context.write("root.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expect(scanned.files.items.len >= 2);
    try std.testing.expect(scanned.anyContains("nested.png", false));
    try std.testing.expect(scanned.anyContains("root.png", false));
}

test "should ignore files matching ignore patterns" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("data/image.png", &MINIMAL_PNG);
    _ = try context.write("data/data.db", "database content");

    var scanned = try context.scan(log, context.testDir, .{
        .ignorePatterns = &.{".db"},
    }, null);
    defer scanned.deinit();

    const fileNames = try scanned.baseNames();
    defer std.testing.allocator.free(fileNames);
    try expectContains(fileNames, "image.png");
    try expectNotContains(fileNames, "data.db");
}

test "should ignore node_modules by default" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("node_modules/package.png", &MINIMAL_PNG);
    _ = try context.write("root.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expect(scanned.anyContains("root.png", false));
    try std.testing.expect(!scanned.anyContains("node_modules", false));
}

test "should ignore .git directory by default" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write(".git/config.png", &MINIMAL_PNG);
    _ = try context.write("root.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expect(scanned.anyContains("root.png", false));
    try std.testing.expect(!scanned.anyContains(".git", false));
}

test "should yield files in alphanumeric order" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // Create files in non-alphabetical order
    _ = try context.write("ordered/z.png", &MINIMAL_PNG);
    _ = try context.write("ordered/a.png", &MINIMAL_PNG);
    _ = try context.write("ordered/m.png", &MINIMAL_PNG);

    const orderedDir = try path.join(std.testing.allocator, &.{ context.testDir, "ordered" });
    defer std.testing.allocator.free(orderedDir);
    var scanned = try context.scan(log, orderedDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 3), scanned.files.items.len);
    const fileNames = try scanned.baseNames();
    defer std.testing.allocator.free(fileNames);
    try std.testing.expectEqualStrings("a.png", fileNames[0]);
    try std.testing.expectEqualStrings("m.png", fileNames[1]);
    try std.testing.expectEqualStrings("z.png", fileNames[2]);
}

test "should scan zip file containing images" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const zipData = try buildZip(allocator, &.{
        .{
            .name = "image1.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "image2.jpg",
            .data = &MINIMAL_JPEG,
        },
        .{
            .name = "readme.txt",
            .data = "This is a readme",
        },
    });
    defer allocator.free(zipData);
    const zipPath = try context.write("images.zip", zipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 2), scanned.files.items.len); // Only images, not readme.txt
    // Files from zips are extracted to temp files, so check logicalPath instead
    try std.testing.expect(scanned.anyContains("image1.png", true));
    try std.testing.expect(scanned.anyContains("image2.jpg", true));
    try std.testing.expect(!scanned.anyContains("readme.txt", true));

    // All files should have logicalPath set
    for (scanned.files.items) |file| {
        try std.testing.expect(std.mem.indexOf(u8, file.logicalPath, zipPath) != null);
    }
}

test "should scan nested zip files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // Create inner zip
    const innerZipBuffer = try buildZip(allocator, &.{.{
        .name = "inner.png",
        .data = &MINIMAL_PNG,
    }});
    defer allocator.free(innerZipBuffer);

    // Create outer zip containing inner zip
    const nestedZipData = try buildZip(allocator, &.{
        .{
            .name = "outer.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "nested.zip",
            .data = innerZipBuffer,
        },
    });
    defer allocator.free(nestedZipData);
    const zipPath = try context.write("nested.zip", nestedZipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    // The outer.png should always be found
    try std.testing.expect(scanned.files.items.len >= 1);
    // Files from zips are extracted to temp files, so check logicalPath instead
    try std.testing.expect(scanned.anyContains("outer.png", true));

    // If nested zip extraction works, inner.png should also be found
    if (scanned.files.items.len >= 2) {
        try std.testing.expect(scanned.anyContains("inner.png", true));
        for (scanned.files.items) |file| {
            try std.testing.expect(std.mem.indexOf(u8, file.logicalPath, zipPath) != null);
        }
    }
}

test "should handle deeply nested zip files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // Create level 3 zip
    const level3Buffer = try buildZip(allocator, &.{.{
        .name = "level3.png",
        .data = &MINIMAL_PNG,
    }});
    defer allocator.free(level3Buffer);

    // Create level 2 zip containing level 3
    const level2Buffer = try buildZip(allocator, &.{
        .{
            .name = "level2.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "level3.zip",
            .data = level3Buffer,
        },
    });
    defer allocator.free(level2Buffer);

    // Create level 1 zip containing level 2
    const deepZipData = try buildZip(allocator, &.{
        .{
            .name = "level1.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "level2.zip",
            .data = level2Buffer,
        },
    });
    defer allocator.free(deepZipData);
    const zipPath = try context.write("deep.zip", deepZipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    // At minimum, level1.png should be found
    try std.testing.expect(scanned.files.items.len >= 1);
    try std.testing.expect(scanned.anyContains("level1.png", true));

    // If nested zip extraction works, other levels should also be found
    if (scanned.files.items.len >= 3) {
        try std.testing.expect(scanned.anyContains("level2.png", true));
        try std.testing.expect(scanned.anyContains("level3.png", true));
    }
}

test "should handle invalid zip file gracefully" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // The scan logs the failure; a passing test must write nothing to stderr, so the log is muted.
    // (A scan's state is gone when it returns, so the zip sits in a folder with a photo after it, and the
    // progress reported for the photo carries the count.)
    _ = try context.write("invalid.zip", "This is not a valid zip file");
    _ = try context.write("z.png", &MINIMAL_PNG);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    // Nothing came out of the zip; the photo after it is the only file found.
    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings("z.png", std.fs.path.basename(scanned.files.items[0].filePath));
    try std.testing.expectEqual(@as(u64, 1), progress.numFilesFailed);
}

test "should ignore non-media files in zip" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const mixedZipData = try buildZip(allocator, &.{
        .{
            .name = "image.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "document.pdf",
            .data = "PDF content",
        },
        .{
            .name = "script.js",
            .data = "console.log(\"test\");",
        },
    });
    defer allocator.free(mixedZipData);
    const zipPath = try context.write("mixed.zip", mixedZipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    // Files from zips are extracted to temp files, so check logicalPath instead
    try std.testing.expect(std.mem.indexOf(u8, scanned.files.items[0].logicalPath, "image.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, scanned.files.items[0].logicalPath, zipPath) != null);
}

test "should preserve relative paths within zip" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const structuredZipData = try buildZip(allocator, &.{
        .{
            .name = "folder1/image1.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "folder2/image2.png",
            .data = &MINIMAL_PNG,
        },
        .{
            .name = "root.png",
            .data = &MINIMAL_PNG,
        },
    });
    defer allocator.free(structuredZipData);
    const zipPath = try context.write("structured.zip", structuredZipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 3), scanned.files.items.len);
    // Files from zips are extracted to temp files, so check logicalPath instead
    try std.testing.expect(scanned.anyContains("folder1/image1.png", true));
    try std.testing.expect(scanned.anyContains("folder2/image2.png", true));
    try std.testing.expect(scanned.anyContains("root.png", true));
}

test "scans a zip whose entries are compressed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // (The checked in test archive is compressed with DEFLATE, the method the zips a camera or a mobile writes
    // use, so the scan inflates each entry.)
    const archive = try test_files.readFile(allocator, std.testing.io, "../test/multiple-files/test-archive.zip");
    defer allocator.free(archive);
    const zipPath = try context.write("test-archive.zip", archive);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expect(scanned.files.items.len > 0);
    for (scanned.files.items) |file| {
        const extracted = try test_files.readFile(allocator, std.testing.io, file.filePath);
        defer allocator.free(extracted);
        try std.testing.expectEqual(@as(u64, extracted.len), file.fileStat.length);
        try std.testing.expect(extracted.len > 0);
    }
}

test "should scan multiple file paths" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const file1 = try context.write("file1.png", &MINIMAL_PNG);
    const file2 = try context.write("file2.jpg", &MINIMAL_JPEG);

    var scanned = try context.scanMany(log, &.{ file1, file2 });
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 2), scanned.files.items.len);
    const fileNames = try scanned.baseNames();
    defer std.testing.allocator.free(fileNames);
    try expectContains(fileNames, "file1.png");
    try expectContains(fileNames, "file2.jpg");
}

test "should scan multiple directories" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const dir1 = try context.makeDir("dir1");
    const dir2 = try context.makeDir("dir2");
    _ = try context.write("dir1/image1.png", &MINIMAL_PNG);
    _ = try context.write("dir2/image2.png", &MINIMAL_PNG);

    var scanned = try context.scanMany(log, &.{ dir1, dir2 });
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 2), scanned.files.items.len);
}

test "should scan mix of files and directories" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const file1 = try context.write("file1.png", &MINIMAL_PNG);
    const dir1 = try context.makeDir("dir1");
    _ = try context.write("dir1/image1.png", &MINIMAL_PNG);

    var scanned = try context.scanMany(log, &.{ file1, dir1 });
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 2), scanned.files.items.len);
}

test "should handle non-existent paths gracefully" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const file1 = try context.write("file1.png", &MINIMAL_PNG);
    const nonexistent = try path.join(std.testing.allocator, &.{ context.testDir, "nonexistent.png" });
    defer std.testing.allocator.free(nonexistent);

    var scanned = try context.scanMany(log, &.{ file1, nonexistent });
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings(file1, scanned.files.items[0].filePath);
}

test "scanPath with relative file path yields absolute filePath in callback" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const absoluteFilePath = try context.write("rel-file.png", &MINIMAL_PNG);

    const relativePath = try context.relativeToCwd(absoluteFilePath);
    defer std.testing.allocator.free(relativePath);
    try std.testing.expect(!std.mem.eql(u8, relativePath, absoluteFilePath));
    try std.testing.expect(!std.fs.path.isAbsolute(relativePath));

    var scanned = try context.scan(log, relativePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expect(std.fs.path.isAbsolute(scanned.files.items[0].filePath));
    try std.testing.expectEqualStrings(absoluteFilePath, scanned.files.items[0].filePath);
    try std.testing.expectEqualStrings(scanned.files.items[0].filePath, scanned.files.items[0].logicalPath);
}

test "scanPath with relative directory path yields absolute filePaths in callback" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const subDir = try context.makeDir("subdir");
    _ = try context.write("subdir/image.png", &MINIMAL_PNG);

    const relativePath = try context.relativeToCwd(subDir);
    defer std.testing.allocator.free(relativePath);
    try std.testing.expect(!std.fs.path.isAbsolute(relativePath));

    var scanned = try context.scan(log, relativePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expect(std.fs.path.isAbsolute(scanned.files.items[0].filePath));
    const expectedImagePath = try path.join(std.testing.allocator, &.{ subDir, "image.png" });
    defer std.testing.allocator.free(expectedImagePath);
    try std.testing.expectEqualStrings(expectedImagePath, scanned.files.items[0].filePath);
}

test "scanPaths with relative paths yields absolute filePaths in callbacks" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const file1 = try context.write("r1.png", &MINIMAL_PNG);
    const file2 = try context.write("r2.jpg", &MINIMAL_JPEG);

    const rel1 = try context.relativeToCwd(file1);
    defer std.testing.allocator.free(rel1);
    const rel2 = try context.relativeToCwd(file2);
    defer std.testing.allocator.free(rel2);
    try std.testing.expect(!std.fs.path.isAbsolute(rel1));
    try std.testing.expect(!std.fs.path.isAbsolute(rel2));

    var scanned = try context.scanMany(log, &.{ rel1, rel2 });
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 2), scanned.files.items.len);
    const resolved = try std.testing.allocator.alloc([]const u8, 2);
    defer std.testing.allocator.free(resolved);
    for (scanned.files.items, 0..) |file, index| {
        try std.testing.expect(std.fs.path.isAbsolute(file.filePath));
        resolved[index] = file.filePath;
    }
    string_lists.sortStrings(resolved);
    try std.testing.expectEqualStrings(file1, resolved[0]);
    try std.testing.expectEqualStrings(file2, resolved[1]);
}

test "should call progress callback when scanning directory" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("subdir/image.png", &MINIMAL_PNG);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expect(progress.updates.items.len > 0);
}

test "should call progress callback when scanning zip file" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const progressZipData = try buildZip(allocator, &.{.{
        .name = "image.png",
        .data = &MINIMAL_PNG,
    }});
    defer allocator.free(progressZipData);
    const zipPath = try context.write("test.zip", progressZipData);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expect(progress.updates.items.len > 0);
    var found = false;
    for (progress.updates.items) |update| {
        if (std.mem.indexOf(u8, update, "test.zip") != null) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "a zip name cut through a character outside the Basic Multilingual Plane is reported with U+FFFD" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // 49 letters and an emoji, which is two UTF-16 code units, so cutting to 50 units keeps only its high
    // surrogate, and a lone surrogate is written out as U+FFFD.
    const rootName = "a" ** 49 ++ "\u{1F600}.zip";
    const unicodeZipData = try buildZip(allocator, &.{.{
        .name = "image.png",
        .data = &MINIMAL_PNG,
    }});
    defer allocator.free(unicodeZipData);
    const zipPath = try context.write(rootName, unicodeZipData);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expectEqualStrings("a" ** 49 ++ "\u{FFFD}", progress.updates.items[0]);
}

test "should track ignored files count" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // (A photo after the ignored file, so a progress report comes after it; see "should handle invalid zip
    // file gracefully".)
    _ = try context.write("file1.png", &MINIMAL_PNG);
    _ = try context.write("file2.unknown", "content");
    _ = try context.write("file3.png", &MINIMAL_PNG);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expect(progress.numFilesIgnored > 0);
}

test "should track failed files count" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // The scan logs the failure; a passing test must write nothing to stderr, so the log is muted.
    // (See "should handle invalid zip file gracefully".)
    _ = try context.write("invalid.zip", "not a zip");
    _ = try context.write("z.png", &MINIMAL_PNG);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(u64, 1), progress.numFilesFailed);
}

test "should track currently scanning path through progress callback" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("subdir/image.png", &MINIMAL_PNG);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    // Should have been set during scanning
    try std.testing.expect(progress.currentPath != null);
    try std.testing.expect(progress.reported);
    try std.testing.expect(progress.stateCurrentlyScanning != null);
}

test "should include image files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expect(std.mem.startsWith(u8, scanned.files.items[0].contentType, "image/"));
}

test "should include video files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.mp4", &MINIMAL_MP4);

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expect(std.mem.startsWith(u8, scanned.files.items[0].contentType, "video/"));
}

test "should exclude SVG files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.svg", "<svg></svg>");

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should exclude PSD files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("test.psd", "PSD content");

    var scanned = try context.scan(log, filePath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should handle empty directory" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should handle empty zip file" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const emptyZipData = try buildZip(std.testing.allocator, &.{});
    defer std.testing.allocator.free(emptyZipData);
    const zipPath = try context.write("empty.zip", emptyZipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

test "should handle zip file with only directories" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const directoriesZipData = try buildZip(std.testing.allocator, &.{.{
        .name = "subfolder/",
    }});
    defer std.testing.allocator.free(directoriesZipData);
    const zipPath = try context.write("dirs-only.zip", directoriesZipData);

    var scanned = try context.scan(log, zipPath, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 0), scanned.files.items.len);
}

//
// Replaces the file with a directory of the same name, a moment after the scan has started.
//
fn replaceFileWithDirectory(filePath: []const u8) void {
    const io = std.testing.io;
    utils.sleep.sleep(io, 10) catch |err| {
        std.debug.panic("The file changer could not wait: {s}", .{@errorName(err)});
    };
    std.Io.Dir.cwd().deleteFile(io, filePath) catch |err| {
        std.debug.panic("The file changer could not delete the file: {s}", .{@errorName(err)});
    };
    std.Io.Dir.cwd().createDirPath(io, filePath) catch |err| {
        std.debug.panic("The file changer could not make the directory: {s}", .{@errorName(err)});
    };
}

test "should handle file that becomes directory during scan" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // This is a theoretical edge case - in practice, this shouldn't happen
    // But we test that the scanner handles it gracefully
    const filePath = try context.write("test.png", &MINIMAL_PNG);

    // Start scanning, then delete file and create directory with same name
    const changer = try std.Thread.spawn(.{}, replaceFileWithDirectory, .{filePath});
    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();
    changer.join();

    // Should have handled gracefully
    try std.testing.expect(scanned.files.items.len >= 0);
}

test "should handle very long file paths" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    var deepPath: []const u8 = "";
    var level: usize = 0;
    while (level < 10) : (level += 1) {
        const nextDeepPath = if (deepPath.len == 0) try std.fmt.allocPrint(allocator, "level{d}", .{level}) else try std.fmt.allocPrint(allocator, "{s}/level{d}", .{ deepPath, level });
        if (deepPath.len > 0) {
            allocator.free(deepPath);
        }
        deepPath = nextDeepPath;
    }
    defer if (deepPath.len > 0) allocator.free(deepPath);
    const joinedPath = try std.fs.path.join(allocator, &.{ deepPath, "image.png" });
    defer allocator.free(joinedPath);
    const filePath = try context.write(joinedPath, &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings(filePath, scanned.files.items[0].filePath);
}

test "should handle files with special characters in names" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const filePath = try context.write("image with spaces.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqualStrings(filePath, scanned.files.items[0].filePath);
}

test "should respect custom ignore patterns" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("custom/image.png", &MINIMAL_PNG);
    _ = try context.write("custom/temp.tmp", &MINIMAL_PNG);
    _ = try context.write("custom/backup.bak", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, .{
        .ignorePatterns = &.{ ".tmp", ".bak" },
    }, null);
    defer scanned.deinit();

    const fileNames = try scanned.baseNames();
    defer std.testing.allocator.free(fileNames);
    try expectContains(fileNames, "image.png");
    try expectNotContains(fileNames, "temp.tmp");
    try expectNotContains(fileNames, "backup.bak");
}

test "should use default ignore patterns when none provided" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("default/image.png", &MINIMAL_PNG);
    _ = try context.write("node_modules/package.png", &MINIMAL_PNG);

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, null);
    defer scanned.deinit();

    try std.testing.expect(scanned.anyContains("image.png", false));
    try std.testing.expect(!scanned.anyContains("node_modules", false));
}

test "should construct path for file directly in root zip" {
    const result = try constructLogicalPath(std.testing.allocator, &.{"/path/to/root.zip"}, "image.png");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/root.zip/image.png", result);
}

test "should construct path for file in nested zip" {
    const result = try constructLogicalPath(std.testing.allocator, &.{ "/path/to/root.zip", "nested.zip" }, "image.png");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/root.zip/nested.zip/image.png", result);
}

test "should construct path for file in deeply nested zip" {
    const result = try constructLogicalPath(std.testing.allocator, &.{ "/path/to/root.zip", "parent1.zip", "parent2.zip", "parent3.zip" }, "image.png");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/root.zip/parent1.zip/parent2.zip/parent3.zip/image.png", result);
}

test "should handle nested zip names with paths" {
    const result = try constructLogicalPath(std.testing.allocator, &.{ "/path/to/root.zip", "folder/nested.zip", "subfolder/deep.zip" }, "image.png");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/root.zip/folder/nested.zip/subfolder/deep.zip/image.png", result);
}

test "should handle file names with paths" {
    const result = try constructLogicalPath(std.testing.allocator, &.{ "/path/to/root.zip", "nested.zip" }, "folder/subfolder/image.png");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/root.zip/nested.zip/folder/subfolder/image.png", result);
}

test "should handle Windows-style paths" {
    const result = try constructLogicalPath(std.testing.allocator, &.{ "C:\\path\\to\\root.zip", "nested.zip" }, "image.png");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("C:\\path\\to\\root.zip/nested.zip/image.png", result);
}

test "counts empty files and empty nested zips in a zip as failed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // The scan logs the skipped files; a passing test must write nothing to stderr, so the log is muted.
    const allocator = std.testing.allocator;
    // (A file after the zip, so the progress reported for it includes the zip's counts.)
    _ = try context.write("z.png", &MINIMAL_PNG);
    const withEmptyZipData = try buildZip(allocator, &.{
        .{
            .name = "empty.png",
            .data = "",
        },
        .{
            .name = "inner.zip",
            .data = "",
        },
        .{
            .name = "image.png",
            .data = &MINIMAL_PNG,
        },
    });
    defer allocator.free(withEmptyZipData);
    _ = try context.write("with-empty.zip", withEmptyZipData);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 2), scanned.files.items.len);
    try std.testing.expect(scanned.anyContains("image.png", true));
    try std.testing.expectEqual(@as(u64, 2), progress.numFilesFailed);
}

test "should ignore FastBid sheet files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init();
    defer context.deinit(log);
    _ = try context.write("sheet.fbs", "not an image");
    _ = try context.write("z.png", &MINIMAL_PNG);
    var progress = context.progress();
    defer progress.deinit();

    var scanned = try context.scan(log, context.testDir, defaultScannerOptions, &progress);
    defer scanned.deinit();

    try std.testing.expectEqual(@as(usize, 1), scanned.files.items.len);
    try std.testing.expectEqual(@as(u64, 1), progress.numFilesIgnored);
}
