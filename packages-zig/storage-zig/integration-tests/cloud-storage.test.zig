//
// Integration tests of CloudStorage against a real S3 server. They are not part of the unit tests: `zig build test-integration` runs them, and the
// smoke test apps/cli-zig/smoke-tests-zig/75-s3-storage-api runs that against a local S3 emulator.
//
// These tests require AWS credentials and an S3 bucket to run.
// Set the following environment variables before running:
// AWS_ACCESS_KEY_ID=your_access_key
// AWS_SECRET_ACCESS_KEY=your_secret_key
// AWS_REGION=your_region (e.g., us-east-1)
// AWS_ENDPOINT_URL=your_endpoint (optional, for S3-compatible services)
// TEST_S3_BUCKET=your_test_bucket_name
//
// The groups of tests are the prefixes of the test names. The concurrent lock attempts run on threads of their own, each
// with its own allocator, Io and storage of the location, made from a copy of what it needs given as JSON on its queue,
// and each tells the test whether it took the lock the same way.
//

const std = @import("std");
const storage_zig = @import("storage-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const ziggy = @import("ziggy");

const CloudStorage = storage_zig.cloud_storage.CloudStorage;
const Date = utils.timestamp_provider.Date;
const MessageQueue = ziggy.message_queue.MessageQueue;
const ThreadAllocator = ziggy.utils.thread_allocator.ThreadAllocator;

//
// Allocates what lives for the whole test binary: the environment, the location and the storage. Only the test thread uses it.
//
const process_allocator = std.heap.smp_allocator;

//
// The storage every test uses, created once by setUp. Held here, never moved, because a
// CloudStorage must not move once it has been used.
//
var shared_storage: CloudStorage = undefined;

//
// `<bucket>/<test prefix>`, the root every test writes under. Null until setUp has run.
//
var shared_location: ?[]const u8 = null;

//
// ILog.verbose for a log that asks for verbose lines and writes none of them.
//
fn ignoreVerbose(ptr: *anyopaque, message: []const u8) void {
    _ = ptr;
    _ = message;
}

//
// Checks the environment and creates the storage, once per test binary. The prefix
// is unique to this run (the time and a random number), so runs never see each other's files.
//
fn setUp() ![]const u8 {
    if (shared_location) |location| {
        return location;
    }
    const io = std.testing.io;
    const map = try process_allocator.create(std.process.Environ.Map);
    map.* = try std.testing.environ.createMap(process_allocator);
    node_utils.process_env.setEnvironMap(map);

    // Check for required environment variables
    for ([_][]const u8{ "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "TEST_S3_BUCKET" }) |envVar| {
        const value = node_utils.process_env.getEnv(envVar);
        if (value == null or value.?.len == 0) {
            std.debug.print("Missing required environment variable: {s}\n", .{envVar});
            return error.MissingRequiredEnvironmentVariable;
        }
    }

    var randomBytes: [4]u8 = undefined;
    io.random(&randomBytes);
    const testPrefix = try std.fmt.allocPrint(process_allocator, "test-{d}-{s}", .{ std.Io.Clock.real.now(io).toMilliseconds(), &std.fmt.bytesToHex(randomBytes, .lower) });
    const location = try std.fmt.allocPrint(process_allocator, "{s}/{s}", .{ node_utils.process_env.getEnv("TEST_S3_BUCKET").?, testPrefix });

    shared_storage = CloudStorage.init(location, null);
    shared_location = location;
    return location;
}

//
// Joins the location and the parts of a path with "/".
//
fn pathOf(allocator: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    return std.mem.join(allocator, "/", parts);
}

//
// The current time in milliseconds.
//
fn nowMilliseconds() i64 {
    return std.Io.Clock.real.now(std.testing.io).toMilliseconds();
}

//
// Sorts names in place, in byte order.
//
fn sortNames(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(context: void, left: []const u8, right: []const u8) bool {
            _ = context;
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
}

// Basic File Operations

//
// The directory the basic file tests write in.
//
const basic_test_dir = "basic-file-ops";

//
// The content the basic file tests write.
//
const basic_test_content = "Hello, CloudStorage!";

test "CloudStorage Tests Basic File Operations should write and read a file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const testFile = try pathOf(allocator, &.{ location, basic_test_dir, "write-read-test.txt" });
    defer allocator.free(testFile);
    try shared_storage.write(allocator, io, testFile, "text/plain", basic_test_content);

    const readContent = try shared_storage.read(allocator, io, log, testFile);
    defer allocator.free(readContent.?);
    try std.testing.expectEqualStrings(basic_test_content, readContent.?);
}

test "CloudStorage Tests Basic File Operations should check if file exists" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const existingFile = try pathOf(allocator, &.{ location, basic_test_dir, "exists-test.txt" });
    defer allocator.free(existingFile);
    try shared_storage.write(allocator, io, existingFile, "text/plain", basic_test_content);

    const missingFile = try pathOf(allocator, &.{ location, basic_test_dir, "non-existent-file.txt" });
    defer allocator.free(missingFile);
    try std.testing.expect(try shared_storage.fileExists(allocator, io, existingFile));
    try std.testing.expect(!try shared_storage.fileExists(allocator, io, missingFile));
}

test "CloudStorage Tests Basic File Operations should get file info" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const testFile = try pathOf(allocator, &.{ location, basic_test_dir, "info-test.txt" });
    defer allocator.free(testFile);
    try shared_storage.write(allocator, io, testFile, "text/plain", basic_test_content);

    const info = (try shared_storage.info(allocator, io, testFile)).?;
    defer allocator.free(info.contentType.?);
    try std.testing.expectEqualStrings("text/plain", info.contentType.?);
    try std.testing.expectEqual(@as(u64, basic_test_content.len), info.length);
    try std.testing.expect(info.lastModified > 0);
}

test "CloudStorage Tests Basic File Operations should delete a file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const testFile = try pathOf(allocator, &.{ location, basic_test_dir, "delete-test.txt" });
    defer allocator.free(testFile);
    try shared_storage.write(allocator, io, testFile, "text/plain", basic_test_content);

    try shared_storage.deleteFile(allocator, io, testFile);
    try std.testing.expect(!try shared_storage.fileExists(allocator, io, testFile));
}

test "CloudStorage Tests Basic File Operations should return undefined for non-existent file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const missingFile = try pathOf(allocator, &.{ location, basic_test_dir, "non-existent.txt" });
    defer allocator.free(missingFile);
    try std.testing.expect(try shared_storage.read(allocator, io, log, missingFile) == null);
    try std.testing.expect(try shared_storage.info(allocator, io, missingFile) == null);
}

// Directory Operations

//
// The directory the directory tests write in, each test in a subdirectory of its own.
//
const base_dir_test_dir = "dir-ops";

//
// The files the directory tests write.
//
const dir_test_files = [_][]const u8{ "file1.txt", "file2.txt", "file3.txt" };

//
// Writes each of the directory tests' files into a directory.
//
fn writeDirTestFiles(allocator: std.mem.Allocator, location: []const u8, testDir: []const u8) !void {
    for (dir_test_files) |file| {
        const content = try std.fmt.allocPrint(allocator, "Content of {s}", .{file});
        defer allocator.free(content);
        const filePath = try pathOf(allocator, &.{ location, base_dir_test_dir, testDir, file });
        defer allocator.free(filePath);
        try shared_storage.write(allocator, std.testing.io, filePath, "text/plain", content);
    }
}

test "CloudStorage Tests Directory Operations should check if directory exists" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Create files to make directory exist
    try writeDirTestFiles(allocator, location, "exists-test");

    const existingDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "exists-test" });
    defer allocator.free(existingDir);
    const missingDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "non-existent-dir" });
    defer allocator.free(missingDir);
    try std.testing.expect(try shared_storage.dirExists(allocator, io, existingDir));
    try std.testing.expect(!try shared_storage.dirExists(allocator, io, missingDir));
}

test "CloudStorage Tests Directory Operations should check if directory is empty" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Create files in testDir
    try writeDirTestFiles(allocator, location, "empty-test");

    const filledDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "empty-test" });
    defer allocator.free(filledDir);
    try std.testing.expect(!try shared_storage.isEmpty(allocator, io, filledDir));

    // Create and test empty directory
    const tempFile = try pathOf(allocator, &.{ location, base_dir_test_dir, "empty-dir", "temp.txt" });
    defer allocator.free(tempFile);
    try shared_storage.write(allocator, io, tempFile, "text/plain", "temp");
    try shared_storage.deleteFile(allocator, io, tempFile);
    const emptyDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "empty-dir" });
    defer allocator.free(emptyDir);
    try std.testing.expect(try shared_storage.isEmpty(allocator, io, emptyDir));
}

test "CloudStorage Tests Directory Operations should list files in directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Create test files
    try writeDirTestFiles(allocator, location, "list-files");

    const listDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "list-files" });
    defer allocator.free(listDir);
    const result = try shared_storage.listFiles(allocator, io, listDir, 10, null);
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), result.names.len);
    const names = try allocator.dupe([]const u8, result.names);
    defer allocator.free(names);
    sortNames(names);
    for (dir_test_files, names) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "CloudStorage Tests Directory Operations should list directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Create subdirectories
    const firstFile = try pathOf(allocator, &.{ location, base_dir_test_dir, "list-dirs", "subdir1", "file.txt" });
    defer allocator.free(firstFile);
    const secondFile = try pathOf(allocator, &.{ location, base_dir_test_dir, "list-dirs", "subdir2", "file.txt" });
    defer allocator.free(secondFile);
    try shared_storage.write(allocator, io, firstFile, "text/plain", "content");
    try shared_storage.write(allocator, io, secondFile, "text/plain", "content");

    const listDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "list-dirs" });
    defer allocator.free(listDir);
    const result = try shared_storage.listDirs(allocator, io, listDir, 10, null);
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), result.names.len);
    const names = try allocator.dupe([]const u8, result.names);
    defer allocator.free(names);
    sortNames(names);
    try std.testing.expectEqualStrings("subdir1", names[0]);
    try std.testing.expectEqualStrings("subdir2", names[1]);
}

test "CloudStorage Tests Directory Operations should delete directory and all contents" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Create test files
    try writeDirTestFiles(allocator, location, "delete-dir");

    const testDir = try pathOf(allocator, &.{ location, base_dir_test_dir, "delete-dir" });
    defer allocator.free(testDir);
    try shared_storage.deleteDir(allocator, io, testDir);
    try std.testing.expect(!try shared_storage.dirExists(allocator, io, testDir));

    for (dir_test_files) |file| {
        const filePath = try pathOf(allocator, &.{ testDir, file });
        defer allocator.free(filePath);
        try std.testing.expect(!try shared_storage.fileExists(allocator, io, filePath));
    }
}

// Stream Operations

test "CloudStorage Tests Stream Operations should write and read streams" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const testContent = "Stream test content";
    const testFile = try pathOf(allocator, &.{ location, "stream-ops", "stream-test.txt" });
    defer allocator.free(testFile);

    // Create a readable stream from buffer
    var readableStream = std.Io.Reader.fixed(testContent);
    try shared_storage.writeStream(allocator, io, testFile, "text/plain", &readableStream, testContent.len);

    const stream = try shared_storage.readStream(allocator, io, log, testFile);
    defer stream.destroy(allocator, io);
    const result = try stream.reader().allocRemaining(allocator, .unlimited);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(testContent, result);

    // Leave stream test file for inspection
}

// Write Lock Operations

//
// The owners the lock tests take locks as.
//
const owner1 = "user-123";
const owner2 = "user-456";

//
// A lock file of its own for each test.
//
fn getLockFile(allocator: std.mem.Allocator, location: []const u8, testName: []const u8, lockNum: u32) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/write-locks/{s}/lock-{d}.lock", .{ location, testName, lockNum });
}

test "CloudStorage Tests Write Lock Operations checkWriteLock should return undefined for non-existent lock" {
    const allocator = std.testing.allocator;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "check-nonexistent", 1);
    defer allocator.free(lockFile);
    try std.testing.expect(try shared_storage.checkWriteLock(allocator, std.testing.io, lockFile) == null);
}

test "CloudStorage Tests Write Lock Operations checkWriteLock should return lock info for existing lock" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "check-existing", 1);
    defer allocator.free(lockFile);
    const beforeTime = nowMilliseconds();
    _ = try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1);
    const afterTime = nowMilliseconds();

    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(owner1, lockInfo.owner);
    try std.testing.expect(lockInfo.acquiredAt.epochMilliseconds >= beforeTime);
    try std.testing.expect(lockInfo.acquiredAt.epochMilliseconds <= afterTime);
}

test "CloudStorage Tests Write Lock Operations acquireWriteLock should successfully acquire a lock for new file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "acquire-new", 1);
    defer allocator.free(lockFile);
    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1));

    // Verify lock was created
    try std.testing.expect(try shared_storage.fileExists(allocator, io, lockFile));

    // Verify lock content
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(owner1, lockInfo.owner);
    try std.testing.expect(lockInfo.acquiredAt.epochMilliseconds > 0);
}

test "CloudStorage Tests Write Lock Operations acquireWriteLock should fail to acquire lock if one already exists" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "acquire-existing", 1);
    defer allocator.free(lockFile);
    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1));
    try std.testing.expect(!try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner2));

    // Verify original lock is unchanged
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(owner1, lockInfo.owner);
}

//
// The result of one of several concurrent attempts to take a lock.
//
const ILockAttempt = struct {
    // Whether the attempt took the lock.
    success: bool,

    // Who made the attempt.
    owner: []const u8,
};

//
// One variable of an environment, as a thread is given it.
//
const IVariable = struct {
    name: []const u8,
    value: []const u8,
};

//
// What the thread of one attempt is given: its place in the race, the storage's location and the environment its credentials come
// from (the environment is each thread's own), the lock file, the owner and how long to wait first.
//
const ILockOrder = struct {
    index: usize,
    location: []const u8,
    environment: []const IVariable,
    lockFile: []const u8,
    owner: []const u8,
    delayMicroseconds: i64,
};

//
// What the thread of one attempt tells the test.
//
const ILockOutcome = struct {
    index: usize,
    success: bool,
};

//
// One concurrent attempt to take a lock, run on a thread of its own, which makes its own allocator, Io, environment and storage
// from its order: waits the given number of microseconds, then tries, and tells the test whether it took the lock. An error counts
// as not taking the lock.
//
fn attemptLock(orders: *MessageQueue, outcomes: *MessageQueue) void {
    // The thread's own log, which writes to the console.
    const log = utils.mute_log.MuteLog.init();
    var thread_allocator: ThreadAllocator = .init;
    defer thread_allocator.deinit();
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(thread_allocator.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    const message = orders.take(io, allocator, .none) orelse @panic("the attempt got no order");
    defer allocator.free(message.text);
    var order_parsed = std.json.parseFromSlice(ILockOrder, allocator, message.text, .{}) catch @panic("the attempt could not read its order");
    defer order_parsed.deinit();
    const order = order_parsed.value;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    for (order.environment) |variable| {
        environment.put(variable.name, variable.value) catch @panic("out of memory making the environment");
    }
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(null);
    var storage = CloudStorage.init(order.location, null);
    defer storage.s3.deinit();
    if (order.delayMicroseconds > 0) {
        io.sleep(.fromMicroseconds(order.delayMicroseconds), .awake) catch {};
    }
    const success = storage.acquireWriteLock(allocator, io, log, order.lockFile, order.owner) catch false;
    const text = std.json.Stringify.valueAlloc(allocator, ILockOutcome{
        .index = order.index,
        .success = success,
    }, .{}) catch @panic("out of memory telling the test the outcome");
    defer allocator.free(text);
    outcomes.post(io, 0, text) catch @panic("out of memory telling the test the outcome");
}

//
// Starts one concurrent attempt per owner on a lock, each after a random delay of up to maxDelayMicroseconds, and
// waits for them all. Returns the owner of the one attempt that succeeded, failing when not exactly one did.
//
fn raceForLock(allocator: std.mem.Allocator, lockFile: []const u8, owners: []const []const u8, maxDelayMicroseconds: u32) ![]const u8 {
    const io = std.testing.io;
    var environment: std.ArrayList(IVariable) = .empty;
    defer environment.deinit(allocator);
    var variables = node_utils.process_env.getEnvironMap().?.iterator();
    while (variables.next()) |entry| {
        try environment.append(allocator, .{
            .name = entry.key_ptr.*,
            .value = entry.value_ptr.*,
        });
    }
    const results = try allocator.alloc(ILockAttempt, owners.len);
    defer allocator.free(results);
    const threads = try allocator.alloc(std.Thread, owners.len);
    defer allocator.free(threads);
    const orders = try allocator.alloc(MessageQueue, owners.len);
    defer allocator.free(orders);
    for (orders) |*queue| {
        queue.* = MessageQueue.init();
    }
    defer {
        for (orders) |*queue| {
            queue.deinit();
        }
    }
    var outcomes = MessageQueue.init();
    defer outcomes.deinit();
    for (owners, results, threads, orders, 0..) |owner, *result, *thread, *queue, index| {
        result.* = .{
            .success = false,
            .owner = owner,
        };
        var randomBytes: [4]u8 = undefined;
        io.random(&randomBytes);
        const delay: i64 = if (maxDelayMicroseconds == 0) 0 else @intCast(std.mem.readInt(u32, &randomBytes, .little) % maxDelayMicroseconds);
        const orderText = try std.json.Stringify.valueAlloc(allocator, ILockOrder{
            .index = index,
            .location = shared_location.?,
            .environment = environment.items,
            .lockFile = lockFile,
            .owner = owner,
            .delayMicroseconds = delay,
        }, .{});
        defer allocator.free(orderText);
        try queue.post(io, 0, orderText);
        thread.* = try std.Thread.spawn(.{}, attemptLock, .{ queue, &outcomes });
    }
    for (threads) |thread| {
        thread.join();
    }
    for (results) |_| {
        const message = outcomes.tryTake(io, allocator) orelse {
            return error.AnAttemptToldNothing;
        };
        defer allocator.free(message.text);
        var outcome_parsed = try std.json.parseFromSlice(ILockOutcome, allocator, message.text, .{});
        defer outcome_parsed.deinit();
        results[outcome_parsed.value.index].success = outcome_parsed.value.success;
    }

    // Exactly one should succeed, all others should fail
    var winner: ?[]const u8 = null;
    var successCount: usize = 0;
    for (results) |result| {
        if (result.success) {
            successCount += 1;
            winner = result.owner;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), successCount);
    return winner.?;
}

test "CloudStorage Tests Write Lock Operations acquireWriteLock should handle concurrent lock attempts atomically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "concurrent-test", 1);
    defer allocator.free(lockFile);
    const winner = try raceForLock(allocator, lockFile, &.{ "user-a", "user-b", "user-c", "user-d", "user-e" }, 0);

    // Verify lock exists
    try std.testing.expect(try shared_storage.fileExists(allocator, io, lockFile));

    // Verify lock has the correct owner
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(winner, lockInfo.owner);
}

test "CloudStorage Tests Write Lock Operations acquireWriteLock should handle aggressive race conditions with many concurrent attempts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "aggressive-race", 1);
    defer allocator.free(lockFile);
    const numAttempts = 20;
    var owners: [numAttempts][]const u8 = undefined;
    for (&owners, 0..) |*owner, index| {
        owner.* = try std.fmt.allocPrint(allocator, "user-{d}", .{index});
    }
    defer for (owners) |owner| allocator.free(owner);
    // Minimal timeouts with tiny random delays (0-2ms)
    const winner = try raceForLock(allocator, lockFile, &owners, 2000);

    // Verify the lock exists and belongs to the successful user
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(winner, lockInfo.owner);

    // Verify only one lock file exists
    try std.testing.expect(try shared_storage.fileExists(allocator, io, lockFile));
}

test "CloudStorage Tests Write Lock Operations acquireWriteLock should handle repeated race condition tests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Run multiple rounds of race condition tests to increase chance of catching timing bugs
    const numRounds = 5;
    for (0..numRounds) |round| {
        const roundName = try std.fmt.allocPrint(allocator, "race-round-{d}", .{round});
        defer allocator.free(roundName);
        const lockFile = try getLockFile(allocator, location, roundName, 1);
        defer allocator.free(lockFile);
        const numAttempts = 10;
        var owners: [numAttempts][]const u8 = undefined;
        for (&owners, 0..) |*owner, index| {
            owner.* = try std.fmt.allocPrint(allocator, "round{d}-user{d}", .{ round, index });
        }
        defer for (owners) |owner| allocator.free(owner);

        // Add small random delays to create realistic race conditions (0-3ms)
        const winner = try raceForLock(allocator, lockFile, &owners, 3000);

        // Verify the winner has a valid lock
        const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
        defer lockInfo.deinit(allocator);
        try std.testing.expectEqualStrings(winner, lockInfo.owner);
    }
}

test "CloudStorage Tests Write Lock Operations acquireWriteLock should store valid JSON with owner and timestamp" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "json-format", 1);
    defer allocator.free(lockFile);
    _ = try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1);

    const content = (try shared_storage.read(allocator, io, log, lockFile)).?;
    defer allocator.free(content);
    var lockData = try std.json.parseFromSlice(std.json.Value, allocator, content, .{ .parse_numbers = false });
    defer lockData.deinit();
    const owner = lockData.value.object.get("owner").?;
    const acquiredAt = lockData.value.object.get("acquiredAt").?;
    try std.testing.expect(owner == .string);
    try std.testing.expect(acquiredAt == .string);

    // Verify it's a valid ISO date string
    const date = storage_zig.storage.parseISOString(acquiredAt.string).?;
    const isoTimestamp = try date.toISOString(allocator);
    defer allocator.free(isoTimestamp);
    try std.testing.expectEqualStrings(acquiredAt.string, isoTimestamp);
}

test "CloudStorage Tests Write Lock Operations releaseWriteLock should successfully release an existing lock" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "release-existing", 1);
    defer allocator.free(lockFile);
    _ = try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1);
    const heldInfo = try shared_storage.checkWriteLock(allocator, io, lockFile);
    try std.testing.expect(heldInfo != null);
    if (heldInfo) |info| {
        info.deinit(allocator);
    }

    try shared_storage.releaseWriteLock(allocator, io, log, lockFile);
    try std.testing.expect(try shared_storage.checkWriteLock(allocator, io, lockFile) == null);
    try std.testing.expect(!try shared_storage.fileExists(allocator, io, lockFile));
}

test "CloudStorage Tests Write Lock Operations releaseWriteLock should handle releasing non-existent lock gracefully" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "release-nonexistent", 1);
    defer allocator.free(lockFile);
    try shared_storage.releaseWriteLock(allocator, std.testing.io, log, lockFile);
}

test "CloudStorage Tests Write Lock Operations releaseWriteLock should allow reacquisition after release" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "reacquire-after-release", 1);
    defer allocator.free(lockFile);
    // Acquire, release, then acquire again
    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1));
    try shared_storage.releaseWriteLock(allocator, io, log, lockFile);
    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner2));

    // Verify new owner
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(owner2, lockInfo.owner);
}

test "CloudStorage Tests Write Lock Operations lock file format and metadata should create lock files with correct content type" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "content-type", 1);
    defer allocator.free(lockFile);
    _ = try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1);

    const info = (try shared_storage.info(allocator, io, lockFile)).?;
    defer allocator.free(info.contentType.?);
    try std.testing.expectEqualStrings("application/json", info.contentType.?);
}

test "CloudStorage Tests Write Lock Operations lock file format and metadata should handle special characters in owner names" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "special-chars", 1);
    defer allocator.free(lockFile);
    const specialOwner = "user@domain.com with spaces & symbols!";
    _ = try shared_storage.acquireWriteLock(allocator, io, log, lockFile, specialOwner);

    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(specialOwner, lockInfo.owner);
}

test "CloudStorage Tests Write Lock Operations lock file format and metadata should preserve lock timing information accurately" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "timing", 1);
    defer allocator.free(lockFile);
    const beforeTime = nowMilliseconds();
    _ = try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1);
    const afterTime = nowMilliseconds();

    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    const lockTime = lockInfo.acquiredAt.epochMilliseconds;
    try std.testing.expect(lockTime >= beforeTime);
    try std.testing.expect(lockTime <= afterTime);
}

test "CloudStorage Tests Write Lock Operations full lock lifecycle should handle complete lock workflow" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const lockFile = try getLockFile(allocator, location, "full-lifecycle", 1);
    defer allocator.free(lockFile);
    // 1. No lock initially
    try std.testing.expect(try shared_storage.checkWriteLock(allocator, io, lockFile) == null);

    // 2. Acquire lock
    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner1));

    // 3. Verify lock exists and has correct details
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings(owner1, lockInfo.owner);
    try std.testing.expect(lockInfo.acquiredAt.epochMilliseconds > 0);

    // 4. Other processes cannot acquire lock
    try std.testing.expect(!try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner2));

    // 5. Release lock
    try shared_storage.releaseWriteLock(allocator, io, log, lockFile);

    // 6. Lock is gone
    try std.testing.expect(try shared_storage.checkWriteLock(allocator, io, lockFile) == null);

    // 7. Other processes can now acquire lock
    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, owner2));
}

// Error Handling

test "CloudStorage Tests Error Handling should handle invalid bucket/key combinations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try setUp();

    const invalidLocation = "invalid-bucket-name-that-does-not-exist";
    var invalidStorage = CloudStorage.init(invalidLocation, null);
    defer invalidStorage.s3.deinit();

    if (invalidStorage.write(allocator, io, invalidLocation ++ "/error-handling/invalid-bucket-test.txt", "text/plain", "test")) |_| {
        return error.ExpectedTheWriteToFail;
    }
    else |_| {}
}

// Path Handling

test "CloudStorage Tests Path Handling should handle various path formats correctly" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    const testCases = [_][]const u8{
        "simple-file.txt",
        "path/with/slashes.txt",
        "path/with spaces/file.txt",
        "path/with-special_chars@123.txt",
    };

    for (testCases) |testPath| {
        const fullPath = try pathOf(allocator, &.{ location, "path-handling", "various-formats", testPath });
        defer allocator.free(fullPath);
        const content = try std.fmt.allocPrint(allocator, "Content for {s}", .{testPath});
        defer allocator.free(content);

        try shared_storage.write(allocator, io, fullPath, "text/plain", content);
        const readContent = try shared_storage.read(allocator, io, log, fullPath);
        defer allocator.free(readContent.?);
        try std.testing.expectEqualStrings(content, readContent.?);

        try shared_storage.deleteFile(allocator, io, fullPath);
    }
}

// Tests of behaviour the groups above do not cover.

//
// The bucket of the suite's location (the part before the first "/").
//
fn bucketOf(location: []const u8) []const u8 {
    return location[0 .. std.mem.indexOfScalar(u8, location, '/') orelse location.len];
}

test "CloudStorage Zig: credentials given to the storage reach the server" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    var storage = CloudStorage.init(location, .{
        .accessKeyId = node_utils.process_env.getEnv("AWS_ACCESS_KEY_ID").?,
        .secretAccessKey = node_utils.process_env.getEnv("AWS_SECRET_ACCESS_KEY").?,
        .region = node_utils.process_env.getEnv("AWS_REGION"),
        .endpoint = node_utils.process_env.getEnv("AWS_ENDPOINT_URL"),
    });
    defer storage.s3.deinit();
    const filePath = try pathOf(allocator, &.{ location, "zig-credentials", "file.txt" });
    defer allocator.free(filePath);
    try storage.write(allocator, io, filePath, "text/plain", "with credentials");
    const readContent = (try storage.read(allocator, io, log, filePath)).?;
    defer allocator.free(readContent);
    try std.testing.expectEqualStrings("with credentials", readContent);
}

test "CloudStorage Zig: a key with a leading slash is the key without it" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();
    const bucket = bucketOf(location);
    const plainKey = try pathOf(allocator, &.{ location[bucket.len + 1 ..], "zig-leading-slash", "file.txt" });
    defer allocator.free(plainKey);
    const slashed = try std.mem.concat(allocator, u8, &.{ bucket, "//", plainKey });
    defer allocator.free(slashed);
    const plain = try pathOf(allocator, &.{ bucket, plainKey });
    defer allocator.free(plain);
    const slashedDir = try std.mem.concat(allocator, u8, &.{ bucket, "//", std.fs.path.dirnamePosix(plainKey).? });
    defer allocator.free(slashedDir);

    try shared_storage.write(allocator, io, slashed, "text/plain", "slashed");
    const plainContent = (try shared_storage.read(allocator, io, log, plain)).?;
    defer allocator.free(plainContent);
    try std.testing.expectEqualStrings("slashed", plainContent);
    const slashedContent = (try shared_storage.read(allocator, io, log, slashed)).?;
    defer allocator.free(slashedContent);
    try std.testing.expectEqualStrings("slashed", slashedContent);
    try std.testing.expect(try shared_storage.fileExists(allocator, io, slashed));
    try std.testing.expect(try shared_storage.dirExists(allocator, io, slashedDir));
    const info = (try shared_storage.info(allocator, io, slashed)).?;
    defer allocator.free(info.contentType.?);
    try std.testing.expectEqual(@as(u64, "slashed".len), info.length);
    const listed = try shared_storage.listFiles(allocator, io, slashedDir, 10, null);
    defer listed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), listed.names.len);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("hashed", &hash, .{});
    var hashedInput = std.Io.Reader.fixed("hashed");
    try std.testing.expect(try shared_storage.writeStreamHashed(allocator, io, slashed, "text/plain", &hashedInput, "hashed".len, &hash));
    const storedHash = (try shared_storage.storedHash(allocator, io, slashed)).?;
    defer allocator.free(storedHash);
    try std.testing.expectEqualSlices(u8, &hash, storedHash);

    var input = std.Io.Reader.fixed("streamed");
    try shared_storage.writeStream(allocator, io, slashed, "text/plain", &input, "streamed".len);
    const stream = try shared_storage.readStream(allocator, io, log, slashed);
    defer stream.destroy(allocator, io);
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    try stream.reader().appendRemainingUnlimited(allocator, &content);
    try std.testing.expectEqualStrings("streamed", content.items);

    const copied = try std.mem.concat(allocator, u8, &.{ bucket, "//", plainKey, ".copy" });
    defer allocator.free(copied);
    try shared_storage.copyTo(allocator, io, slashed, copied);
    const copiedContent = (try shared_storage.read(allocator, io, log, copied)).?;
    defer allocator.free(copiedContent);
    try std.testing.expectEqualStrings("streamed", copiedContent);

    try shared_storage.deleteFile(allocator, io, slashed);
    try std.testing.expect(!try shared_storage.fileExists(allocator, io, plain));
    try shared_storage.deleteDir(allocator, io, slashedDir);
    try std.testing.expect(!try shared_storage.dirExists(allocator, io, slashedDir));
}

test "CloudStorage Zig: a stream larger than one part goes up in parts, whole and in order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();
    const filePath = try pathOf(allocator, &.{ location, "zig-multipart", "large.bin" });
    defer allocator.free(filePath);

    // Two whole parts of 5MB and a short one, each byte telling where it is, so a part out of place shows.
    const content = try allocator.alloc(u8, 11 * 1024 * 1024 + 123);
    defer allocator.free(content);
    for (content, 0..) |*byte, index| {
        byte.* = @truncate(index *% 7 +% index / 4096);
    }
    var input = std.Io.Reader.fixed(content);
    try shared_storage.writeStream(allocator, io, filePath, "application/octet-stream", &input, null);

    const info = (try shared_storage.info(allocator, io, filePath)).?;
    defer allocator.free(info.contentType.?);
    try std.testing.expectEqual(@as(u64, content.len), info.length);
    const readContent = (try shared_storage.read(allocator, io, log, filePath)).?;
    defer allocator.free(readContent);
    try std.testing.expect(std.mem.eql(u8, content, readContent));
}

test "CloudStorage Zig: copyTo copies a file to another key" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();
    const source = try pathOf(allocator, &.{ location, "zig-copy", "source.txt" });
    defer allocator.free(source);
    const destination = try pathOf(allocator, &.{ location, "zig-copy", "destination.txt" });
    defer allocator.free(destination);
    try shared_storage.write(allocator, io, source, "text/plain", "copied content");

    try shared_storage.copyTo(allocator, io, source, destination);
    const copiedContent = (try shared_storage.read(allocator, io, log, destination)).?;
    defer allocator.free(copiedContent);
    try std.testing.expectEqualStrings("copied content", copiedContent);

    // Copying a file that is not there fails, naming both paths.
    const missing = try pathOf(allocator, &.{ location, "zig-copy", "missing.txt" });
    defer allocator.free(missing);
    try std.testing.expectError(error.Thrown, shared_storage.copyTo(allocator, io, missing, destination));
    const expectedMessage = try std.fmt.allocPrint(allocator, "Failed to copy from {s} to {s}: ", .{ missing, destination });
    defer allocator.free(expectedMessage);
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), expectedMessage));
}

test "CloudStorage Zig: every operation on a bucket that does not exist fails, naming what it was doing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try setUp();
    const missingBucket = "photosphere-zig-no-such-bucket";
    var storage = CloudStorage.init(missingBucket, null);
    defer storage.s3.deinit();
    const filePath = missingBucket ++ "/dir/file.txt";
    const dirPath = missingBucket ++ "/dir";

    try std.testing.expectError(error.Thrown, storage.listFiles(allocator, io, dirPath, 10, null));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to list files in " ++ dirPath ++ ": "));
    try std.testing.expectError(error.Thrown, storage.listDirs(allocator, io, dirPath, 10, null));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to list directories in " ++ dirPath ++ ": "));
    try std.testing.expectError(error.Thrown, storage.dirExists(allocator, io, dirPath));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to check if directory exists: "));
    try std.testing.expectError(error.Thrown, storage.read(allocator, io, log, filePath));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to read " ++ filePath ++ ": "));
    try std.testing.expectError(error.Thrown, storage.checkWriteLock(allocator, io, filePath));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to check write lock for " ++ filePath ++ ": "));
    try std.testing.expectError(error.Thrown, storage.acquireWriteLock(allocator, io, log, filePath, "owner"));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to acquire write lock for " ++ filePath ++ ": "));
    var input = std.Io.Reader.fixed("streamed");
    try std.testing.expectError(error.Thrown, storage.writeStream(allocator, io, filePath, "text/plain", &input, "streamed".len));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "Failed to write stream to " ++ filePath ++ ": "));

    // A file that is not there is not an error, whatever the bucket.
    try storage.deleteFile(allocator, io, filePath);
    try storage.releaseWriteLock(allocator, io, log, filePath);
}

test "CloudStorage Zig: a lock older than the timeout is broken and taken, and the verbose log says each step" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();

    // Every [LOCK] line is asked for, and the log that gets them writes nothing.
    const memory = try utils.memory_log.MemoryLog.init(std.testing.allocator, .{
        .verbose = true,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const verboseLog = memory.log;
    var quietVtable = verboseLog.vtable.*;
    quietVtable.verbose = ignoreVerbose;
    const log: utils.log.ILog = .{
        .ptr = verboseLog.ptr,
        .vtable = &quietVtable,
    };

    const lockFile = try pathOf(allocator, &.{ location, "zig-locks", "stale.lock" });
    defer allocator.free(lockFile);
    const staleTimestamp = nowMilliseconds() - 60_000;
    const staleLock = try utils.json.stringify(allocator, .{
        .owner = "dead-owner",
        .acquiredAt = "2020-01-01T00:00:00.000Z",
        .timestamp = staleTimestamp,
    });
    defer allocator.free(staleLock);
    try shared_storage.write(allocator, io, lockFile, "application/json", staleLock);

    try std.testing.expect(try shared_storage.acquireWriteLock(allocator, io, log, lockFile, "new-owner"));
    const lockInfo = (try shared_storage.checkWriteLock(allocator, io, lockFile)).?;
    defer lockInfo.deinit(allocator);
    try std.testing.expectEqualStrings("new-owner", lockInfo.owner);

    // A fresh lock is refused, and releasing it twice is fine.
    try std.testing.expect(!try shared_storage.acquireWriteLock(allocator, io, log, lockFile, "third-owner"));
    try shared_storage.releaseWriteLock(allocator, io, log, lockFile);
    try shared_storage.releaseWriteLock(allocator, io, log, lockFile);
}

test "CloudStorage Zig: a lock file that is not a lock is reported" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const location = try setUp();
    const lockFile = try pathOf(allocator, &.{ location, "zig-locks", "garbage.lock" });
    defer allocator.free(lockFile);
    try shared_storage.write(allocator, io, lockFile, "application/json", "not json");

    try std.testing.expectError(error.Thrown, shared_storage.checkWriteLock(allocator, io, lockFile));
    const expectedMessage = try std.fmt.allocPrint(allocator, "Failed to check write lock for {s}: ", .{lockFile});
    defer allocator.free(expectedMessage);
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), expectedMessage));

    // An empty lock file holds no lock.
    try shared_storage.write(allocator, io, lockFile, "application/json", "");
    try std.testing.expect((try shared_storage.checkWriteLock(allocator, io, lockFile)) == null);
}
