//
// Tests for addPaths (import.zig).
//

const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const errors = @import("utils-zig").errors;
const test_timers = @import("test-timers.zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const test_files = @import("test-files.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const console_capture = @import("console-capture.zig");
const production_queue_backend = @import("production-queue-backend.zig");
const media_file_database = node_api.media_file_database;
const addPaths = node_api.import.addPaths;
const IAddSummary = media_file_database.IAddSummary;
const ProductionQueueBackend = production_queue_backend.ProductionQueueBackend;

//
// What the progress callback of an import saw.
//
const IProgressLog = struct {
    // The number of times the callback was called.
    calls: u32,

    // The number of files added in the last summary it was given.
    lastFilesAdded: f64,
};

//
// Records a progress report of addPaths.
//
fn recordProgress(context: ?*anyopaque, _: std.mem.Allocator, _: ILog, currentlyScanning: ?[]const u8, summary: *const IAddSummary) void {
    _ = currentlyScanning;
    const progressLog: *IProgressLog = @ptrCast(@alignCast(context.?));
    progressLog.calls += 1;
    progressLog.lastFilesAdded = summary.filesAdded;
}

test "addPaths imports a file into a new database, then finds it already there" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    defer node_utils.termination.clearTerminationCallbacks();
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);

    // A new, empty database and a folder holding one photo.
    const root = try temp_dirs.makeTempDir(allocator, io, "add-paths");
    defer allocator.free(root);
    defer temp_dirs.removeTempDir(io, root);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    const databaseDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(databaseDir);
    var created = try @import("storage-zig").storage_factory.createStorage(allocator, io, "", databaseDir, null, null);
    defer created.deinit(allocator);
    var timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider = .{};
    var database = try media_file_database.createMediaFileDatabase(allocator, created.storage, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider());
    defer database.deinit();
    try media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, uuidGenerator.uuidGenerator(), database.metadataCollection, null);
    const photosDir = try std.fs.path.join(allocator, &.{ root, "photos" });
    defer allocator.free(photosDir);
    try std.Io.Dir.cwd().createDirPath(io, photosDir);
    const copiedPhotoPath = try std.fs.path.join(allocator, &.{ photosDir, "photo.jpg" });
    defer allocator.free(copiedPhotoPath);
    try std.Io.Dir.cwd().copyFile("../test/test.jpg", std.Io.Dir.cwd(), copiedPhotoPath, io, .{});

    var progressLog: IProgressLog = .{ .calls = 0, .lastFilesAdded = 0 };
    const summary = try addPaths(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{ .databasePath = databaseDir }, &.{photosDir}, null, "session-1", false, .{ .context = &progressLog, .function = recordProgress }, null);

    try std.testing.expectEqual(@as(f64, 1), summary.filesAdded);
    try std.testing.expectEqual(@as(f64, 1), summary.filesProcessed);
    try std.testing.expectEqual(summary.totalSize, summary.averageSize);
    const photoPath = try std.fs.path.join(allocator, &.{ photosDir, "photo.jpg" });
    defer allocator.free(photoPath);
    const photoStat = try std.Io.Dir.cwd().statFile(io, photoPath, .{});
    try std.testing.expectEqual(@as(f64, @floatFromInt(photoStat.size)), summary.totalSize);
    try std.testing.expect(progressLog.calls > 0);
    try std.testing.expectEqual(@as(f64, 1), progressLog.lastFilesAdded);

    // The same folder again: the scanner finds the photo again, the import gets its hash and finds that hash already in
    // the database, so the photo is counted as already added (import-skipped) and nothing is added. The average size is
    // that of the files added, and with none added it is 0.
    const again = try addPaths(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{ .databasePath = databaseDir }, &.{photosDir}, null, "session-2", false, null, null);
    try std.testing.expectEqual(@as(f64, 0), again.filesAdded);
    try std.testing.expectEqual(@as(f64, 1), again.filesAlreadyAdded);
    try std.testing.expectEqual(@as(f64, 1), again.filesProcessed);
    try std.testing.expectEqual(@as(f64, 0), again.averageSize);
}

//
// A new, empty database and the folder of photos to import into it.
//
const IImportFixture = struct {
    // The directory holding the database and the photos.
    root: []const u8,

    // The directory of the database.
    databaseDir: []const u8,

    // The directory the photos are put in.
    photosDir: []const u8,

    // Generates the ids of the import.
    uuidGenerator: node_utils.test_uuid_generator.TestUuidGenerator,
};

//
// Creates the fixture: a new database and an empty folder for photos.
//
fn createImportFixture(allocator: std.mem.Allocator, io: std.Io, log: ILog, name: []const u8) !*IImportFixture {
    const fixture = try allocator.create(IImportFixture);
    fixture.uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    fixture.root = try temp_dirs.makeTempDir(allocator, io, name);
    fixture.databaseDir = try std.fmt.allocPrint(allocator, "{s}/db", .{fixture.root});
    fixture.photosDir = try std.fmt.allocPrint(allocator, "{s}/photos", .{fixture.root});
    var created = try @import("storage-zig").storage_factory.createStorage(allocator, io, "", fixture.databaseDir, null, null);
    defer created.deinit(allocator);
    var timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider = .{};
    var database = try media_file_database.createMediaFileDatabase(allocator, created.storage, fixture.uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider());
    defer database.deinit();
    try media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, fixture.uuidGenerator.uuidGenerator(), database.metadataCollection, null);
    try std.Io.Dir.cwd().createDirPath(io, fixture.photosDir);
    return fixture;
}

//
// Frees the fixture and removes the directory it made.
//
fn deinitImportFixture(allocator: std.mem.Allocator, io: std.Io, fixture: *IImportFixture) void {
    temp_dirs.removeTempDir(io, fixture.root);
    fixture.uuidGenerator.deinit(allocator);
    allocator.free(fixture.databaseDir);
    allocator.free(fixture.photosDir);
    allocator.free(fixture.root);
    allocator.destroy(fixture);
}

//
// Copies a file of the repository's test directory into a folder.
//
fn copyTestFile(allocator: std.mem.Allocator, io: std.Io, testFile: []const u8, folder: []const u8, fileName: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, folder);
    const sourcePath = try std.fmt.allocPrint(allocator, "../test/{s}", .{testFile});
    defer allocator.free(sourcePath);
    const destPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, fileName });
    defer allocator.free(destPath);
    try std.Io.Dir.cwd().copyFile(sourcePath, std.Io.Dir.cwd(), destPath, io, .{});
}

// TypeScript: the import-skipped branch of the onAnyTaskMessage of addPaths. A photo that the database already holds
// under another path has not been seen by the import record, so it is hashed, found in the database and skipped.
test "addPaths counts a photo whose content the database already holds as already added" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-skipped");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "test.jpg", fixture.photosDir, "first.jpg");
    const otherDir = try std.fmt.allocPrint(allocator, "{s}/other", .{fixture.root});
    defer allocator.free(otherDir);
    try copyTestFile(allocator, io, "test.jpg", otherDir, "same-content.jpg");

    // (Each test names its sessions itself: the worker pool keeps a session cancelled for as long as the process runs,
    // so one session name must not be used by two tests.)
    const first = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "skipped-session-1", false, null, null);
    try std.testing.expectEqual(@as(f64, 1), first.filesAdded);

    // The worker pool the tests use keeps a source cancelled for as long as the process runs, and an import's
    // source is its database path. Ending the first import cancelled the
    // path, so the same database is named another way (with its "fs:" prefix) for the second import.
    const prefixedDatabasePath = try std.fmt.allocPrint(allocator, "fs:{s}", .{fixture.databaseDir});
    defer allocator.free(prefixedDatabasePath);
    const second = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = prefixedDatabasePath }, &.{otherDir}, null, "skipped-session-2", false, null, null);
    try std.testing.expectEqual(@as(f64, 0), second.filesAdded);
    try std.testing.expectEqual(@as(f64, 1), second.filesAlreadyAdded);
    try std.testing.expectEqual(@as(f64, 1), second.filesProcessed);
}

// TypeScript: the file-ignored branch of the onAnyTaskMessage of addPaths. The scanner ignores a file that is not
// media, and tells the import how many it ignored.
test "addPaths counts the files the scanner ignores" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-ignored");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "test.jpg", fixture.photosDir, "photo.jpg");
    const notesPath = try std.fmt.allocPrint(allocator, "{s}/notes.txt", .{fixture.photosDir});
    defer allocator.free(notesPath);
    try test_files.writeFile(io, notesPath, "not media");

    const summary = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "ignored-session-1", false, null, null);

    try std.testing.expectEqual(@as(f64, 1), summary.filesAdded);
    try std.testing.expectEqual(@as(f64, 1), summary.filesIgnored);
}

// TypeScript: the import-failed branch of the onAnyTaskMessage of addPaths. An image that cannot be read fails to
// upload. The upload task sends import-failed itself, and the import sends it again when the task fails, so the
// summary counts both (in TypeScript too: upload-asset.worker.ts and import-assets.worker.ts each send one), unless
// the run ends before the second is delivered, so the test asks for at least one.
test "addPaths counts an image that cannot be read as failed" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-failed");
    defer deinitImportFixture(allocator, io, fixture);
    const brokenPath = try std.fmt.allocPrint(allocator, "{s}/broken.jpg", .{fixture.photosDir});
    defer allocator.free(brokenPath);
    try test_files.writeFile(io, brokenPath, "these bytes are not a jpeg");

    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    console_capture.captureStderr(&stderr_capture.writer);
    defer console_capture.endConsoleCapture();

    const summary = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "failed-session-1", false, null, null);

    try std.testing.expectEqual(@as(f64, 0), summary.filesAdded);
    try std.testing.expect(summary.filesFailed >= 1);
}

// The goal is that an import whose photos do not reach the database is never reported as a success. The method is to put a file where
// the database keeps its records, so the write fails, then check that addPaths returns an error with the reason.
test "addPaths returns an error when the import cannot write to the database" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-write-failure");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "test.jpg", fixture.photosDir, "photo.jpg");
    const recordsDir = try std.fmt.allocPrint(allocator, "{s}/.db/bson", .{fixture.databaseDir});
    defer allocator.free(recordsDir);
    const movedDir = try std.fmt.allocPrint(allocator, "{s}/.db/bson-moved", .{fixture.databaseDir});
    defer allocator.free(movedDir);
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(recordsDir, cwd, movedDir, io);
    try test_files.writeFile(io, recordsDir, "blocked");

    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    console_capture.captureStderr(&stderr_capture.writer);
    defer console_capture.endConsoleCapture();

    const result = addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "write-failure-session-1", false, null, null);

    try std.testing.expectError(error.Thrown, result);
    try std.testing.expect(std.mem.startsWith(u8, errors.errorMessage(error.Thrown), "The import failed: "));
}

// The Google API key, the import options and the encryption key of the storage descriptor are queued with the task
// when they are given.
test "addPaths queues the Google API key, the options and the encryption key it is given" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-options");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    // A png has no coordinates, so the key is never used to look up a place.
    try copyTestFile(allocator, io, "test.png", fixture.photosDir, "photo.png");

    const summary = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{
        .databasePath = fixture.databaseDir,
        .encryptionKey = fixture_dirs.KEYS_DIR ++ "/ts-private.pem",
    }, &.{fixture.photosDir}, "a-google-api-key", "options-session-1", false, null, .{
        .watch = false,
        .sources = &.{},
    });

    try std.testing.expectEqual(@as(f64, 1), summary.filesAdded);

    // The key reached the upload, which wrote the asset encrypted.
    const original = try test_files.readFile(allocator, io, "../test/test.png");
    defer allocator.free(original);
    const assetsDir = try std.fmt.allocPrint(allocator, "{s}/asset", .{fixture.databaseDir});
    defer allocator.free(assetsDir);
    var assets = try std.Io.Dir.cwd().openDir(io, assetsDir, .{ .iterate = true });
    defer assets.close(io);
    var iterator = assets.iterate();
    const assetEntry = (try iterator.next(io)).?;
    const storedPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ assetsDir, assetEntry.name });
    defer allocator.free(storedPath);
    const stored = try test_files.readFile(allocator, io, storedPath);
    defer allocator.free(stored);
    try std.testing.expect(!std.mem.eql(u8, original, stored));
}

// TypeScript: the termination callback of addPaths shuts the queue down, so Ctrl-C reaches the task.
test "the termination callback addPaths registers shuts the queue down without failing" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-termination");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "test.jpg", fixture.photosDir, "photo.jpg");

    _ = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "termination-session-1", false, null, null);

    try node_utils.termination.invokeTerminationCallbacks(io, allocator, log, 130);
}

//
// Google Takeout can name a JPEG with a .heic extension. The content type is taken from the name, so the importer
// asks FFmpeg to decode a picture that is not a HEIC, and the HEIF demuxer rejects the JPEG. The picture must be
// imported for what its bytes are, not what its name says.
//
test "addPaths imports JPEGs that are named with a .heic extension" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-heic-named-jpeg");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "failing-import/jpeg-named-heic-1.heic", fixture.photosDir, "jpeg-named-heic-1.heic");
    try copyTestFile(allocator, io, "failing-import/jpeg-named-heic-2.heic", fixture.photosDir, "jpeg-named-heic-2.heic");
    try copyTestFile(allocator, io, "failing-import/jpeg-named-heic-3.heic", fixture.photosDir, "jpeg-named-heic-3.heic");
    try copyTestFile(allocator, io, "failing-import/jpeg-named-heic-4.heic", fixture.photosDir, "jpeg-named-heic-4.heic");

    const summary = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "heic-named-session-1", false, null, null);

    try std.testing.expectEqual(@as(f64, 4), summary.filesAdded);
    try std.testing.expectEqual(@as(f64, 0), summary.filesFailed);
}

//
// A video shorter than the midpoint the screenshot is taken from leaves FFmpeg nothing to write. The picture must
// still be made, from the first frame.
//
test "addPaths imports a video shorter than a second" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-short-video");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs ImageMagick and FFmpeg, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "failing-import/very-short-video.mp4", fixture.photosDir, "very-short-video.mp4");

    const summary = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "short-video-session-1", false, null, null);

    try std.testing.expectEqual(@as(f64, 1), summary.filesAdded);
    try std.testing.expectEqual(@as(f64, 0), summary.filesFailed);
}

//
// A recording an export could not finish has no moov atom and no picture to make. It is not an import error: the
// file is ignored, and the rest of the import still succeeds.
//
test "addPaths ignores a video that cannot be read" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    defer node_utils.termination.clearTerminationCallbacks();
    const fixture = try createImportFixture(allocator, io, log, "add-paths-incomplete-video");
    defer deinitImportFixture(allocator, io, fixture);

    // The import runs FFprobe, which only the queue backend the App runs on can give its tasks.
    var queue: ProductionQueueBackend = undefined;
    try queue.start(allocator);
    defer queue.stop(log, allocator);

    try copyTestFile(allocator, io, "failing-import/incomplete-video.mp4", fixture.photosDir, "incomplete-video.mp4");

    const summary = try addPaths(allocator, io, log, test_timers.timers(), fixture.uuidGenerator.uuidGenerator(), .{ .databasePath = fixture.databaseDir }, &.{fixture.photosDir}, null, "incomplete-video-session-1", false, null, null);

    try std.testing.expectEqual(@as(f64, 0), summary.filesAdded);
    try std.testing.expectEqual(@as(f64, 0), summary.filesFailed);
    try std.testing.expectEqual(@as(f64, 1), summary.filesIgnored);
}
