const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const recording_task_context = @import("recording-task-context.zig");
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const media_tools = @import("media-tools-zig");
const temp_dirs = @import("temp-dirs.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const test_files = @import("test-files.zig");
const console_capture = @import("console-capture.zig");
const test_environment = @import("test-environment.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const upload_asset_worker = node_api.upload_asset_worker;
const uploadAssetHandler = upload_asset_worker.uploadAssetHandler;
const IUploadAssetData = upload_asset_worker.IUploadAssetData;
const IUploadAssetResult = upload_asset_worker.IUploadAssetResult;
const decodeAssetRecord = upload_asset_worker.decodeAssetRecord;
const MediaTools = media_tools.MediaTools;
const BsonDocument = serialization_zig.bson.BsonDocument;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const errors = utils.errors;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// These tests run the handler over a real photo, a real database directory and the real media tools, and check
// what it wrote and returned.
//

//
// Whether the task sent an event of the given type.
//
fn sentType(recording: *RecordingTaskContext, messageType: []const u8) bool {
    for (recording.events()) |message| {
        if (std.mem.eql(u8, message.object.get("type").?.string, messageType)) {
            return true;
        }
    }
    return false;
}

//
// The state each test starts from.
//
const UploadTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // The database the asset is uploaded into.
    databaseDir: []const u8,

    // The photo that is uploaded (a copy of test.jpg).
    filePath: []const u8,

    // The bytes of the photo.
    contents: []const u8,

    // Generates ids.
    uuidGenerator: TestUuidGenerator,

    // Provides the time.
    timestampProvider: TestTimestampProvider,

    // The task the handler runs as.
    context: RecordingTaskContext,

    // The tools built into the program, which these tests use to read what the handler wrote.
    mediaTools: MediaTools,

    //
    // Copies the test photo into a directory of the test's own.
    //
    fn init(self: *UploadTest) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "upload-asset-worker");
        self.databaseDir = try std.fs.path.join(allocator, &.{ self.tempDir, "db" });
        try std.Io.Dir.cwd().createDirPath(io, self.databaseDir);
        self.contents = try test_files.readFile(allocator, io, "../test/test.jpg");
        self.filePath = try std.fs.path.join(allocator, &.{ self.tempDir, "photos", "img.jpg" });
        try test_files.writeFile(io, self.filePath, self.contents);
        self.uuidGenerator = try TestUuidGenerator.init(allocator);
        self.timestampProvider = .{};
        try self.context.init(allocator, null, null);
        self.context.useUuidGenerator(self.uuidGenerator.uuidGenerator());
        self.mediaTools = try MediaTools.init();
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *UploadTest, log: ILog) void {
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.databaseDir);
        std.testing.allocator.free(self.filePath);
        std.testing.allocator.free(self.contents);
        self.context.deinit();
        self.uuidGenerator.deinit(std.testing.allocator);
        self.mediaTools.deinit();
        self.test_env.deinit(log);
    }

    //
    // Builds a minimal IUploadAssetData for testing.
    //
    fn makeUploadAssetData(self: *UploadTest) IUploadAssetData {
        return .{
            .filePath = self.filePath,
            .fileStat = .{
                .length = self.contents.len,
                .lastModified = 1704067200000,
            },
            .contentType = "image/jpeg",
            .storageDescriptor = .{
                .databasePath = self.databaseDir,
            },
            .logicalPath = "/test/photos/img.jpg",
            .assetId = "asset-1",
            .labels = &.{"photos"},
            .sessionId = "session-1",
            .dryRun = false,
            .expectedHash = "aabbcc",
        };
    }

    //
    // Runs the handler and returns its JSON output.
    //
    fn runRaw(self: *UploadTest, log: ILog, data: IUploadAssetData) !std.json.Parsed(std.json.Value) {
        const allocator = std.testing.allocator;
        const text = try std.json.Stringify.valueAlloc(allocator, data, .{ .emit_null_optional_fields = false });
        defer allocator.free(text);
        const taskData_parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer taskData_parsed.deinit();
        const taskData = taskData_parsed.value;
        var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
        virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
        defer virtual_time.deinit();
        const resultJson = try uploadAssetHandler(self.context.services(log), test_timers.timers(), virtual_time.io(), allocator, self.context.context(), taskData) orelse {
            return errors.throwError("The upload returned no result.", .{});
        };
        defer allocator.free(resultJson);
        return test_environment.parseResult(allocator, resultJson);
    }

    //
    // Runs the handler and reads its result.
    //
    fn run(self: *UploadTest, log: ILog, data: IUploadAssetData) !std.json.Parsed(IUploadAssetResult) {
        const output = try self.runRaw(log, data);
        defer output.deinit();
        return std.json.parseFromValue(IUploadAssetResult, std.testing.allocator, output.value, .{});
    }

    //
    // The asset record of a result.
    //
    fn record(_: *UploadTest, result: IUploadAssetResult) !BsonDocument {
        return decodeAssetRecord(std.testing.allocator, result.assetData.assetRecord);
    }

    //
    // Whether a file exists in the database.
    //
    fn databaseHas(self: *UploadTest, relativePath: []const u8) bool {
        const filePath = std.fs.path.join(std.testing.allocator, &.{ self.databaseDir, relativePath }) catch {
            return false;
        };
        defer std.testing.allocator.free(filePath);
        return test_files.fileExists(std.testing.io, filePath);
    }
};

test "returns undefined when cancelled" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    context.context.cancel();

    const output = try context.runRaw(log, context.makeUploadAssetData());
    defer output.deinit();

    try std.testing.expect(output.value == .null);
}

test "returns IUploadAssetResult with assetData in dry-run mode without writing to storage" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqualStrings("asset-1", result.assetData.assetId);
    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("asset-1", record.get("_id").?.string);
    try std.testing.expect(!context.databaseHas("asset/asset-1"));
}

test "sends import-pending message at start" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;

    const result_parsed = try context.run(log, data);
    result_parsed.deinit();

    const pending = context.context.events()[0].object;
    try std.testing.expectEqualStrings("import-pending", pending.get("type").?.string);
    try std.testing.expectEqualStrings("asset-1", pending.get("assetId").?.string);
    try std.testing.expectEqualStrings("/test/photos/img.jpg", pending.get("logicalPath").?.string);
}

test "does not send import-success or import-skipped messages" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;

    const result_parsed = try context.run(log, data);
    result_parsed.deinit();

    try std.testing.expect(!sentType(&context.context, "import-success"));
    try std.testing.expect(!sentType(&context.context, "import-skipped"));
}

test "does not acquire write lock or write to database" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);

    const result_parsed = try context.run(log, context.makeUploadAssetData());
    result_parsed.deinit();

    // Storage writes happened, but nothing of the database itself was touched.
    try std.testing.expect(context.databaseHas("asset/asset-1"));
    try std.testing.expect(!context.databaseHas(".db/write.lock"));
    try std.testing.expect(!context.databaseHas(".db/bson"));
    try std.testing.expect(!context.databaseHas(".db/files.dat"));
}

test "returns correct assetRecord hash" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;
    data.expectedHash = "aabbcc";

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("aabbcc", record.get("hash").?.string);
}

//
// A file extracted from a zip is uploaded from a temporary file whose name is a UUID, while its
// logical path holds the zip's path and the entry's own name. The test uploads from a temporary
// file under a different logical path and checks that the record's name, path and folder labels
// all come from the logical path.
//
test "the asset record's name, path and labels come from the logical path, not the file uploaded" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;
    data.logicalPath = "/photos/holiday.zip/beach.jpg";
    try std.testing.expect(!std.mem.eql(u8, std.fs.path.basename(data.filePath), "beach.jpg"));

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    var assetRecord = try context.record(result);
    defer assetRecord.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("beach.jpg", assetRecord.get("origFileName").?.string);
    try std.testing.expectEqualStrings("/photos/holiday.zip", assetRecord.get("origPath").?.string);
    const labels = assetRecord.get("labels").?.array;
    try std.testing.expectEqual(@as(usize, 3), labels.len);
    try std.testing.expectEqualStrings("photos", labels[0].string);
    try std.testing.expectEqualStrings("photos", labels[1].string);
    try std.testing.expectEqualStrings("holiday.zip", labels[2].string);
}

test "the asset record carries the size of the original file" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    const properties = record.get("properties").?.document;
    try std.testing.expectEqual(@as(f64, @floatFromInt(data.fileStat.length)), properties.get("fileSize").?.number);
}

test "in non-dry-run mode, storage.writeStream is called for the asset, thumbnail, and display file" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);

    const result_parsed = try context.run(log, context.makeUploadAssetData());
    result_parsed.deinit();

    try std.testing.expect(context.databaseHas("asset/asset-1"));
    try std.testing.expect(context.databaseHas("thumb/asset-1"));
    try std.testing.expect(context.databaseHas("display/asset-1"));
}

test "result.totalSize equals the sum of asset + thumbnail + display byte lengths" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;
    data.fileStat.length = 500;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    // In dry-run mode each of the three uploads uses fileStat.length.
    try std.testing.expectEqual(@as(u64, 500 * 3), result.totalSize);
}

test "returned IAssetDatabaseData includes display fields when a display version is produced" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.assetData.displayPath != null);
    try std.testing.expect(result.assetData.displayHash != null);
    try std.testing.expect(result.assetData.displayLength != null);
    try std.testing.expect(result.assetData.displayLastModified != null);
}

test "returned IAssetDatabaseData includes thumb fields when a thumbnail is produced" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    // (A video has a thumbnail and no display version.)
    var data = context.makeUploadAssetData();
    data.dryRun = true;
    data.contentType = "video/mp4";
    const video = try test_files.readFile(std.testing.allocator, std.testing.io, "../test/multiple-files/test.mp4");
    defer std.testing.allocator.free(video);
    try test_files.writeFile(std.testing.io, context.filePath, video);
    data.fileStat.length = video.len;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.assetData.thumbPath != null);
    try std.testing.expect(result.assetData.thumbHash != null);
    try std.testing.expect(result.assetData.thumbLength != null);
    try std.testing.expect(result.assetData.thumbLastModified != null);
    try std.testing.expect(result.assetData.displayPath == null);
}

test "when contentType starts with image/, getImageDetails is called" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    // The details of an image: a display version, and no duration.
    try std.testing.expect(result.assetData.displayPath != null);
    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    try std.testing.expect(record.get("duration") == null);
    try std.testing.expectEqual(false, result.isVideo);
}

test "when contentType starts with video/, getVideoDetails is called" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.dryRun = true;
    data.contentType = "video/mp4";
    const video = try test_files.readFile(std.testing.allocator, std.testing.io, "../test/multiple-files/test.mp4");
    defer std.testing.allocator.free(video);
    try test_files.writeFile(std.testing.io, context.filePath, video);
    data.fileStat.length = video.len;

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    // The details of a video: a duration, and no display version.
    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    try std.testing.expect(record.get("duration") != null);
    try std.testing.expect(result.assetData.displayPath == null);
    try std.testing.expectEqual(true, result.isVideo);
}

test "sends import-failed and cleans up on upload error" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;

    // The failure is logged on the console; captured so nothing reaches the test program's stderr.
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    console_capture.captureStderr(&stderr_capture.writer);
    defer console_capture.endConsoleCapture();
    // A file where the asset directory should be, so writing the asset fails.
    const assetPath = try std.fs.path.join(allocator, &.{ context.databaseDir, "asset" });
    defer allocator.free(assetPath);
    try test_files.writeFile(std.testing.io, assetPath, "in the way");
    var data = context.makeUploadAssetData();
    // (Not an image or a video, so the failure is the upload's.)
    data.contentType = "application/octet-stream";

    try std.testing.expectError(error.Thrown, context.run(log, data));

    try std.testing.expect(sentType(&context.context, "import-failed"));
    try std.testing.expect(!context.databaseHas("thumb/asset-1"));
    try std.testing.expect(!context.databaseHas("display/asset-1"));
}

test "fails naming the file when the file to upload is not there" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;

    // The failure is logged on the console; captured so nothing reaches the test program's stderr.
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    console_capture.captureStderr(&stderr_capture.writer);
    defer console_capture.endConsoleCapture();
    var data = context.makeUploadAssetData();
    const missingPath = try std.fs.path.join(allocator, &.{ context.tempDir, "photos", "gone.jpg" });
    defer allocator.free(missingPath);
    data.filePath = missingPath;
    // (Not an image or a video, so nothing reads the file before it is uploaded.)
    data.contentType = "application/octet-stream";

    try std.testing.expectError(error.Thrown, context.run(log, data));

    try std.testing.expect(sentType(&context.context, "import-failed"));
    const expectedMessage = try std.fmt.allocPrint(allocator, "ENOENT: no such file or directory, open '{s}'", .{data.filePath});
    defer allocator.free(expectedMessage);
    try std.testing.expect(std.mem.endsWith(u8, utils.errors.lastErrorMessage(), expectedMessage));
}

//
// Reading the three copies back out of the store to learn their hashes was the unaccounted half
// of every import into an encrypted database: the bytes came back through software decryption and
// SHA-256, which is slow, as long again as writing them.
//
test "hashes the thumbnail and display from the files on disk, and never reads the store back" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    const allocator = std.testing.allocator;

    const result_parsed = try context.run(log, context.makeUploadAssetData());
    defer result_parsed.deinit();
    const result = result_parsed.value;

    // The hashes recorded are the hashes of the files as written, which in an unencrypted store are the files.
    const thumbPath = try std.fs.path.join(allocator, &.{ context.databaseDir, "thumb", "asset-1" });
    defer allocator.free(thumbPath);
    const thumbContents = try test_files.readFile(allocator, std.testing.io, thumbPath);
    defer allocator.free(thumbContents);
    var thumbDigest: [32]u8 = undefined;
    Sha256.hash(thumbContents, &thumbDigest, .{});
    const displayPath = try std.fs.path.join(allocator, &.{ context.databaseDir, "display", "asset-1" });
    defer allocator.free(displayPath);
    const displayContents = try test_files.readFile(allocator, std.testing.io, displayPath);
    defer allocator.free(displayContents);
    var displayDigest: [32]u8 = undefined;
    Sha256.hash(displayContents, &displayDigest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(thumbDigest, .lower), result.assetData.thumbHash.?);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(displayDigest, .lower), result.assetData.displayHash.?);
}

test "the asset's hash is the one the import already had, so its file is not hashed again" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);

    const result_parsed = try context.run(log, context.makeUploadAssetData());
    defer result_parsed.deinit();
    const result = result_parsed.value;

    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("aabbcc", record.get("hash").?.string);
    try std.testing.expectEqualStrings("aabbcc", result.assetData.assetHash);
}

//
// What a store can say about the copy without reading it, it is asked: one that hands out what it
// holds is checked by length, and one that cannot say (an encrypted store) is not checked here.
//
test "a store that holds a different length than was written refuses the asset" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);

    // The failure is logged on the console; captured so nothing reaches the test program's stderr.
    var stderr_capture = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr_capture.deinit();
    console_capture.captureStderr(&stderr_capture.writer);
    defer console_capture.endConsoleCapture();
    var data = context.makeUploadAssetData();
    // The stat says 1000 bytes; the store holds what the file really has.
    data.fileStat.length = 1000;

    try std.testing.expectError(error.Thrown, context.run(log, data));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "asset/asset-1") != null);
}

test "a store that cannot say what length its copy reads is not checked by length" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var data = context.makeUploadAssetData();
    data.fileStat.length = 1000;
    // An encrypted store cannot say what its copy reads without reading it.
    data.storageDescriptor.encryptionKey = fixture_dirs.KEYS_DIR ++ "/ts-private.pem";

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    var record = try context.record(result);
    defer record.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("aabbcc", record.get("hash").?.string);
}

//
// A timestamp provider that records, when the upload date is asked for, whether the display file is already in
// the database, which is how a test can tell the date was read after the uploads.
//
const UploadDateWitness = struct {
    // The database the asset is uploaded into.
    databaseDir: []const u8,

    // Whether the display file existed when dateNow was called, or null when it was never called.
    displayExisted: ?bool = null,

    //
    // `Date.now()`.
    //
    fn now(ptr: *anyopaque, io: std.Io) i64 {
        _ = ptr;
        _ = io;
        return 1700000000000;
    }

    //
    // `new Date()`, noting whether the display file had been uploaded yet.
    //
    fn dateNow(ptr: *anyopaque, io: std.Io) utils.timestamp_provider.Date {
        const self: *UploadDateWitness = @ptrCast(@alignCast(ptr));
        var buffer: [4096]u8 = undefined;
        const displayPath = std.fmt.bufPrint(&buffer, "{s}/display/asset-1", .{self.databaseDir}) catch unreachable;
        self.displayExisted = test_files.fileExists(io, displayPath);
        return .{
            .epochMilliseconds = 1700000000000,
        };
    }

    // The provider's functions.
    const vtable: utils.timestamp_provider.ITimestampProvider.VTable = .{
        .now = now,
        .dateNow = dateNow,
    };
};

test "the upload date is read once the files are uploaded" {
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);
    var witness: UploadDateWitness = .{
        .databaseDir = context.databaseDir,
    };
    context.context.useTimestampProvider(.{
        .ptr = &witness,
        .vtable = &UploadDateWitness.vtable,
    });

    const result_parsed = try context.run(log, context.makeUploadAssetData());
    result_parsed.deinit();

    try std.testing.expectEqual(@as(?bool, true), witness.displayExisted);
}

//
// Reads the width, height and format of a file the upload wrote to the database, with the ImageMagick built into the program, as
// "<w> <h> <format>".
//
fn describeStoredImage(context: *UploadTest, log: ILog, relativePath: []const u8) ![]const u8 {
    const allocator = std.testing.allocator;
    const runner = context.mediaTools.runner();
    const filePath = try std.fs.path.join(allocator, &.{ context.databaseDir, relativePath });
    defer allocator.free(filePath);
    const result = try runner.run(runner.context, std.testing.io, log, allocator, "magick", &.{ "identify", "-format", "%w %h %m", filePath });
    if (result.exit_code != 0) {
        std.debug.print("ImageMagick could not read {s}: exit code {d}\n{s}\n", .{ filePath, result.exit_code, result.output });
        allocator.free(result.output);
        return error.TestUnexpectedResult;
    }
    // The caller frees the description by its exact size.
    return result.output;
}

test "makes the thumbnail of a photo and of a video with the tools built into the program" {
    const log = utils.mute_log.MuteLog.init();
    // The 2560x1920 photo's thumbnail is 300 on its short side.
    var photo: UploadTest = undefined;
    try photo.init();
    defer photo.deinit(log);
    const photoResult_parsed = try photo.run(log, photo.makeUploadAssetData());
    defer photoResult_parsed.deinit();
    const photoResult = photoResult_parsed.value;
    try std.testing.expect(photoResult.assetData.thumbPath != null);
    const photoThumbDescription = try describeStoredImage(&photo, log, "thumb/asset-1");
    defer std.testing.allocator.free(photoThumbDescription);
    try std.testing.expectEqualStrings("400 300 JPEG", photoThumbDescription);

    // The 1280x720 video's thumbnail is a frame of it, 300 on its short side.
    var video: UploadTest = undefined;
    try video.init();
    defer video.deinit(log);
    var data = video.makeUploadAssetData();
    data.contentType = "video/mp4";
    const videoContents = try test_files.readFile(std.testing.allocator, std.testing.io, "../test/multiple-files/test.mp4");
    defer std.testing.allocator.free(videoContents);
    try test_files.writeFile(std.testing.io, video.filePath, videoContents);
    data.fileStat.length = videoContents.len;
    const videoResult_parsed = try video.run(log, data);
    defer videoResult_parsed.deinit();
    const videoResult = videoResult_parsed.value;
    try std.testing.expect(videoResult.isVideo);
    try std.testing.expect(videoResult.assetData.thumbPath != null);
    const videoThumbDescription = try describeStoredImage(&video, log, "thumb/asset-1");
    defer std.testing.allocator.free(videoThumbDescription);
    try std.testing.expectEqualStrings("533 300 JPEG", videoThumbDescription);
}

test "the content type storage.info allocates for the caller is freed" {
    // CloudStorage allocates the content type it returns (see CloudStorage.info), and the caller frees it. A local
    // database's FileStorage returns null, so this uses a memory store that allocates one the same way. The test
    // allocator fails the test while the content type that uploadAndDescribe drops stays allocated.
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var memory = MemoryStorage.init(allocator);
    defer memory.deinit(allocator);
    memory.infoContentType = "image/jpeg";

    const data = context.makeUploadAssetData();
    const hashBuffer = try allocator.alloc(u8, data.expectedHash.len / 2);
    defer allocator.free(hashBuffer);
    _ = try std.fmt.hexToBytes(hashBuffer, data.expectedHash);

    var tools = media_tools.ThreadTools.init();
    var uploadMs: f64 = 0;
    var geocodeMs: f64 = 0;
    var dominantColorMs: f64 = 0;
    const uploaded = try upload_asset_worker.uploadAndDescribe(
        allocator,
        io,
        log,
        data,
        context.context.services(log),
        tools.runner(),
        null,
        memory.asStorage(),
        hashBuffer,
        "asset/asset-1",
        "thumb/asset-1",
        "display/asset-1",
        false,
        null,
        &uploadMs,
        &geocodeMs,
        &dominantColorMs,
    ) orelse return error.NoResult;
    const assetData = uploaded;
    defer allocator.free(assetData.assetRecord);
    defer allocator.free(assetData.assetHash);
    defer if (assetData.thumbHash) |hash| allocator.free(hash);
    defer if (assetData.displayHash) |hash| allocator.free(hash);
}

test "the content types storage.info allocates for the thumbnail and display are freed" {
    // The same leak as the test above, at the two derivative uploads: a cloud store allocates each content type and the
    // upload drops it.
    const log = utils.mute_log.MuteLog.init();
    var context: UploadTest = undefined;
    try context.init();
    defer context.deinit(log);

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var memory = MemoryStorage.init(allocator);
    defer memory.deinit(allocator);
    memory.infoContentType = "image/jpeg";

    const data = context.makeUploadAssetData();
    const hashBuffer = try allocator.alloc(u8, data.expectedHash.len / 2);
    defer allocator.free(hashBuffer);
    _ = try std.fmt.hexToBytes(hashBuffer, data.expectedHash);

    const details: node_api.media_file_database.IAssetDetails = .{
        .resolution = .{ .width = 2560, .height = 1920 },
        .detailTimings = .{},
        .microPath = context.filePath,
        .thumbnailPath = context.filePath,
        .thumbnailContentType = "image/jpeg",
        .displayPath = context.filePath,
        .displayContentType = "image/jpeg",
    };

    var tools = media_tools.ThreadTools.init();
    var uploadMs: f64 = 0;
    var geocodeMs: f64 = 0;
    var dominantColorMs: f64 = 0;
    const uploaded = try upload_asset_worker.uploadAndDescribe(
        allocator,
        io,
        log,
        data,
        context.context.services(log),
        tools.runner(),
        details,
        memory.asStorage(),
        hashBuffer,
        "asset/asset-1",
        "thumb/asset-1",
        "display/asset-1",
        false,
        null,
        &uploadMs,
        &geocodeMs,
        &dominantColorMs,
    ) orelse return error.NoResult;
    const assetData = uploaded;
    defer allocator.free(assetData.assetRecord);
    defer allocator.free(assetData.assetHash);
    defer if (assetData.thumbHash) |hash| allocator.free(hash);
    defer if (assetData.displayHash) |hash| allocator.free(hash);
}
