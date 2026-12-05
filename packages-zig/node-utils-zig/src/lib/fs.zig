const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils-zig");
const errors = utils.errors;
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");
const process_env = @import("ziggy").utils.process_env;
const path = @import("ziggy").utils.path;
const node_fs = @import("node-fs.zig");

//
// Sleeps for the given number of milliseconds. It takes fractional milliseconds, which the randomized backoff passes.
//
fn sleep(io: std.Io, timeMs: f64) !void {
    try io.sleep(.fromNanoseconds(@intFromFloat(timeMs * std.time.ns_per_ms)), .awake);
}

//
// The base delay before an optimistic update retries after losing to another writer. Retrying
// immediately makes things worse: the losers re-read and re-write straight away, which keeps the
// file changing and starves everyone, so a burst of concurrent writers exhausts its retries
// instead of making progress. The wait doubles with each attempt and is randomized, so writers
// that collided spread out rather than colliding again in lockstep.
//
const UPDATE_BACKOFF_BASE_MS = 5;

//
// The longest a single backoff waits, so a busy file never stalls a writer for long.
//
const UPDATE_BACKOFF_MAX_MS = 250;

//
// How long an update lock may sit untouched before it is treated as abandoned by a process that
// died holding it, and broken. Far longer than any read-modify-write takes.
//
const LOCK_STALE_MS = 30000;

//
// How many times to poll for the update lock before giving up on it. Waiting for the lock is not
// the same as losing a write race: the holder is making progress and we simply have to wait our
// turn, so this is deliberately generous and is counted separately from the caller's retry budget.
// Spending the caller's retries on waiting would make a slow write by one process look like a
// failure to every other process.
//
const LOCK_WAIT_ATTEMPTS = 50;

//
// How many times a rename into place is retried when the operating system refuses it, and the base
// wait between tries. The waits grow, so ten attempts cover a little over a second in total.
//
const RENAME_RETRY_ATTEMPTS = 10;

//
// The base wait between tries of a refused rename (see RENAME_RETRY_ATTEMPTS).
//
const RENAME_RETRY_DELAY_MS = 20;

//
// Equivalent of `crypto.randomUUID()`: a random version 4 UUID.
//
fn randomUUID(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    return generator.generate(allocator, io);
}

//
// Renames a file over its target on Windows the way Zig 0.16 std's rename does (dirRenameWindowsInner
// in lib/std/Io/Threaded.zig), mapping every status to the error std maps it to, with one difference:
// STATUS_SHARING_VIOLATION is error.FileBusy. std returns error.Unexpected for it, and it is what a rename
// gets while another handle holds the target open without sharing delete access, so the retry in
// renameIntoPlace would never happen for it. libuv reports the same refusal as EBUSY and the TypeScript
// retries it.
//
fn renameWindows(tempPath: []const u8, filePath: []const u8) !void {
    const windows = std.os.windows;
    const cwdHandle = std.Io.Dir.cwd().handle;
    const tempPathSpace = try std.Io.Threaded.sliceToPrefixedFileW(cwdHandle, tempPath, .{});
    const tempPathWide = tempPathSpace.span();
    const filePathSpace = try std.Io.Threaded.sliceToPrefixedFileW(cwdHandle, filePath, .{});
    const filePathWide = filePathSpace.span();

    // The source is opened with delete access, which a rename needs, and without following a symlink,
    // as std opens it.
    var sourceHandle: windows.HANDLE = undefined;
    var openStatusBlock: windows.IO_STATUS_BLOCK = undefined;
    const openStatus = windows.ntdll.NtCreateFile(
        &sourceHandle,
        .{
            .GENERIC = .{
                .WRITE = true,
            },
            .STANDARD = .{
                .RIGHTS = .{
                    .DELETE = true,
                },
                .SYNCHRONIZE = true,
            },
        },
        &.{
            .RootDirectory = if (std.fs.path.isAbsoluteWindowsWtf16(tempPathWide)) null else cwdHandle,
            .ObjectName = @constCast(&windows.UNICODE_STRING.init(tempPathWide)),
        },
        &openStatusBlock,
        null,
        .{
            .NORMAL = true,
        },
        .VALID_FLAGS,
        .OPEN,
        .{
            .IO = .ASYNCHRONOUS,
            .OPEN_REPARSE_POINT = true,
        },
        null,
        0,
    );
    switch (openStatus) {
        .SUCCESS => {},
        // std retries these two a few times for a kernel bug and then returns FileBusy, which
        // renameIntoPlace retries anyway.
        .SHARING_VIOLATION => return error.FileBusy,
        .DELETE_PENDING => return error.FileBusy,
        .OBJECT_NAME_INVALID => return error.BadPathName,
        .OBJECT_NAME_NOT_FOUND => return error.FileNotFound,
        .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .BAD_NETWORK_PATH => return error.NetworkNotFound,
        .BAD_NETWORK_NAME => return error.NetworkNotFound,
        .NO_MEDIA_IN_DEVICE => return error.NoDevice,
        .ACCESS_DENIED => return error.AccessDenied,
        .PIPE_BUSY => return error.PipeBusy,
        .PIPE_NOT_AVAILABLE => return error.NoDevice,
        // std's rename turns its PathAlreadyExists into Unexpected.
        .OBJECT_NAME_COLLISION => return windows.unexpectedStatus(openStatus),
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .NOT_A_DIRECTORY => return error.NotDir,
        .USER_MAPPED_FILE => return error.AccessDenied,
        .VIRUS_INFECTED, .VIRUS_DELETED => return error.AntivirusInterference,
        .INVALID_PARAMETER, .OBJECT_PATH_SYNTAX_BAD, .INVALID_HANDLE => return windows.statusBug(openStatus),
        else => return windows.unexpectedStatus(openStatus),
    }
    defer windows.CloseHandle(sourceHandle);

    // FileRenameInformationEx is tried first, and FileRenameInformation without the extra flags where
    // the filesystem or the operating system does not support it, as std does.
    var renameStatus = setRenameInformation(sourceHandle, cwdHandle, filePathWide, .{
        .REPLACE_IF_EXISTS = true,
        .POSIX_SEMANTICS = true,
        .IGNORE_READONLY_ATTRIBUTE = true,
    }, .RenameEx);
    if (renameStatus == .INVALID_PARAMETER or renameStatus == .INVALID_INFO_CLASS or renameStatus == .NOT_SUPPORTED) {
        renameStatus = setRenameInformation(sourceHandle, cwdHandle, filePathWide, .{
            .REPLACE_IF_EXISTS = true,
        }, .Rename);
    }
    switch (renameStatus) {
        .SUCCESS => {},
        .SHARING_VIOLATION => return error.FileBusy,
        .INVALID_HANDLE, .INVALID_PARAMETER, .OBJECT_PATH_SYNTAX_BAD => return windows.statusBug(renameStatus),
        .ACCESS_DENIED => return error.AccessDenied,
        .OBJECT_NAME_NOT_FOUND => return error.FileNotFound,
        .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .NOT_SAME_DEVICE => return error.CrossDevice,
        // std's rename turns its PathAlreadyExists into Unexpected.
        .OBJECT_NAME_COLLISION => return windows.unexpectedStatus(renameStatus),
        .DIRECTORY_NOT_EMPTY => return error.DirNotEmpty,
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .NOT_A_DIRECTORY => return error.NotDir,
        else => return windows.unexpectedStatus(renameStatus),
    }
}

//
// Asks Windows to rename the file behind a handle to a path, through the given rename information class.
//
fn setRenameInformation(
    sourceHandle: std.os.windows.HANDLE,
    cwdHandle: std.os.windows.HANDLE,
    filePathWide: []const u16,
    flags: std.os.windows.FILE.RENAME_INFORMATION.FLAGS,
    informationClass: std.os.windows.FILE.INFORMATION_CLASS,
) std.os.windows.NTSTATUS {
    const windows = std.os.windows;
    var renameInformation: windows.FILE.RENAME_INFORMATION = .init(.{
        .Flags = flags,
        .RootDirectory = if (std.fs.path.isAbsoluteWindowsWtf16(filePathWide)) null else cwdHandle,
        .FileName = filePathWide,
    });
    const renameInformationBuffer = renameInformation.toBuffer();
    var statusBlock: windows.IO_STATUS_BLOCK = undefined;
    return windows.ntdll.NtSetInformationFile(
        sourceHandle,
        &statusBlock,
        renameInformationBuffer.ptr,
        @intCast(renameInformationBuffer.len),
        informationClass,
    );
}

//
// Renames a freshly written temporary file over its target, retrying the refusals Windows gives while
// something else has the target open.
//
// Writing to a temporary file and renaming it over the target is atomic on POSIX whatever else is
// reading, and is how every write here is made safe. Windows does not allow it: a rename onto a path
// another handle has open fails outright with EPERM, and virus scanners and the search indexer open
// files behind your back, so the refusal is transient and arrives without warning.
//
// The desktop app hit exactly that on the windows-latest runner, failing a smoke test with
// "EPERM: operation not permitted, rename 'databases.toml.tmp-...' -> 'databases.toml'" while opening
// a database. The update lock beside the file does not help, because it only keeps writers apart and
// this is a reader, or the operating system itself, holding the target.
//
// Only the refusals that come of contention are retried. Anything else, a missing directory or a bad
// path, is thrown on the first attempt as it always was.
//
fn renameIntoPlace(io: std.Io, tempPath: []const u8, filePath: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        // On Windows std 0.16 returns error.Unexpected for STATUS_SHARING_VIOLATION on rename, so a target
        // held open without delete sharing would never be retried, where libuv reports it as EBUSY and the
        // TypeScript retries it. renameWindows renames as std does but reports that refusal as FileBusy.
        const renamed = if (builtin.os.tag == .windows) renameWindows(tempPath, filePath) else cwd.rename(tempPath, cwd, filePath, io);
        renamed catch |err| {
            // EPERM is PermissionDenied, EACCES is AccessDenied and EBUSY is FileBusy.
            const refusedForContention = err == error.PermissionDenied or err == error.AccessDenied or err == error.FileBusy;
            if (!refusedForContention or attempt >= RENAME_RETRY_ATTEMPTS) {
                return err;
            }
            try sleep(io, @floatFromInt(RENAME_RETRY_DELAY_MS * (attempt + 1)));
            continue;
        };
        return;
    }
}

//
// Ensures that the directory exists. If the directory structure does not exist, it is created.
// Like fs-extra's ensureDir, but using native fs.promises.
//
pub fn ensureDir(io: std.Io, dirPath: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dirPath) catch |err| {
        // With recursive: true, mkdir should not throw EEXIST if directory exists
        // But if it does, or if path exists as a file, handle it
        // (Zig reports a path that exists as a file as NotDir where Node reports EEXIST.)
        if (err == error.PathAlreadyExists or err == error.NotDir) {
            // Verify it's actually a directory
            const stats = try cwd.statFile(io, dirPath, .{});
            if (stats.kind != .directory) {
                return errors.throwError("Path exists but is not a directory: {s}", .{dirPath});
            }
        }
        else {
            return err;
        }
    };
}

//
// Ensures that the directory containing the file exists. If the directory structure does not exist, it is created.
//
pub fn ensureFileDir(io: std.Io, filePath: []const u8) !void {
    const dirPath = std.fs.path.dirname(filePath) orelse ".";
    return ensureDir(io, dirPath);
}

//
// Checks if a path exists (file or directory).
//
pub fn pathExists(io: std.Io, filePath: []const u8) bool {
    std.Io.Dir.cwd().access(io, filePath, .{}) catch {
        return false;
    };
    return true;
}

//
// Removes a file or directory. Works like fs-extra's remove.
//
pub fn remove(io: std.Io, targetPath: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const stats = cwd.statFile(io, targetPath, .{}) catch |err| {
        // If file/directory doesn't exist, that's fine (like fs-extra behavior)
        if (err == error.FileNotFound) {
            return;
        }
        return err;
    };

    if (stats.kind == .directory) {
        try cwd.deleteTree(io, targetPath);
    }
    else {
        cwd.deleteFile(io, targetPath) catch |err| {
            if (err != error.FileNotFound) {
                return err;
            }
        };
    }
}

//
// Outputs a file ensuring the directory exists. Like fs-extra's outputFile.
// The write is atomic: data is written to a unique temporary file in the same
// directory and then renamed into place. Because rename is atomic, a concurrent
// reader never sees a half-written file and two concurrent writers cannot
// interleave their bytes into a corrupt result (the last rename wins, and every
// intermediate state is a complete file). The temp name uses a fresh UUID so
// overlapping writes to the same target never share a temp file.
// There are no options for encoding or mode: data is written as given with default permissions.
//
pub fn outputFile(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, data: []const u8) !void {
    try ensureFileDir(io, filePath);

    const uuid = try randomUUID(allocator, io);
    defer allocator.free(uuid);
    const tempPath = try std.mem.concat(allocator, u8, &.{ filePath, ".tmp-", uuid });
    defer allocator.free(tempPath);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tempPath, .data = data });
    try renameIntoPlace(io, tempPath, filePath);
}

//
// Reads a JSON file and parses it. Like fs-extra's readJson.
// There are no options for encoding or flag: the file is read as UTF-8.
//
pub fn readJson(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !std.json.Value {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
    defer allocator.free(data);

    // JSON.parse keeps the last value of a repeated key. The parse allocates in an arena of its own, which std.json frees
    // wholesale; the cloned value is copied into the allocator so the caller owns and frees all of it.
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, data, .{ .duplicate_field_behavior = .use_last });
    defer parsed.deinit();
    return try cloneJsonValue(allocator, parsed.value);
}

//
// Copies a parsed JSON value into an allocator: its objects, arrays, keys and strings. Every string is copied, so
// deinitJsonValue can free the copy, and the parsed value's own memory is freed by its owner.
//
fn cloneJsonValue(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    switch (value) {
        .string => |text| return .{ .string = try allocator.dupe(u8, text) },
        .number_string => |text| return .{ .number_string = try allocator.dupe(u8, text) },
        .array => |array| {
            var copied = std.json.Array.init(allocator);
            errdefer {
                var partial: std.json.Value = .{ .array = copied };
                deinitJsonValue(allocator, &partial);
            }
            try copied.ensureTotalCapacity(array.items.len);
            for (array.items) |item| {
                copied.appendAssumeCapacity(try cloneJsonValue(allocator, item));
            }
            return .{ .array = copied };
        },
        .object => |object| {
            var copied: std.json.ObjectMap = .empty;
            errdefer {
                var partial: std.json.Value = .{ .object = copied };
                deinitJsonValue(allocator, &partial);
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                var item = try cloneJsonValue(allocator, entry.value_ptr.*);
                errdefer deinitJsonValue(allocator, &item);
                try copied.put(allocator, key, item);
            }
            return .{ .object = copied };
        },
        else => return value,
    }
}

//
// Frees a value parsed by readJson: its objects, arrays, strings and their keys. Call it only on a value readJson parsed,
// which copies every string; a value built from string literals must not be freed, because its strings belong to the code
// that wrote them.
//
pub fn deinitJsonValue(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .string => |text| allocator.free(text),
        .number_string => |text| allocator.free(text),
        .array => |*array| {
            for (array.items) |*item| {
                deinitJsonValue(allocator, item);
            }
            array.deinit();
        },
        .object => |*object| {
            for (object.keys(), object.values()) |key, *item| {
                allocator.free(key);
                deinitJsonValue(allocator, item);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}

//
// Reads a TOML file and parses it.
//
pub fn readToml(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !toml.TomlValue {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
    defer allocator.free(data);
    return toml.parse(allocator, data);
}

//
// Writes an object to a TOML file, creating parent directories as needed.
//
pub fn writeToml(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, object: toml.TomlValue) !void {
    const tomlString = try toml.stringify(allocator, object);
    defer allocator.free(tomlString);
    try outputFile(allocator, io, filePath, tomlString);
}

//
// Reads a YAML file and parses it, returning undefined when the file does not exist.
//
// Absence is not an error here, unlike readToml, because the one YAML file the app keeps is its
// configuration and that file does not exist until something writes it. Every caller would otherwise
// have to check for the file first, and a check followed by a read is two steps a concurrent writer
// can arrive between.
//
// An empty file parses to undefined rather than to an object, which is what js-yaml returns for a
// document with nothing in it.
//
pub fn readYaml(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?std.json.Value {
    const data = std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited) catch |err| {
        if (err == error.FileNotFound) {
            return null;
        }
        return err;
    };
    defer allocator.free(data);

    const parsed = try yaml.load(allocator, data);
    if (parsed == .null) {
        return null;
    }
    return parsed;
}

//
// Writes an object to a YAML file, creating parent directories as needed.
//
// It goes through outputFile, so the bytes land in a temporary file that is then renamed over the
// target. That is what stops a crash part way through a write leaving half a config behind, and on
// Windows it is what retries the rename the operating system refuses while a reader or a virus
// scanner still holds the target open.
//
pub fn writeYaml(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, object: std.json.Value) !void {
    const yamlString = try yaml.dump(allocator, object);
    defer allocator.free(yamlString);
    try outputFile(allocator, io, filePath, yamlString);
}

//
// The parse and serialize functions updateYaml hands to updateFileOptimistic.
//
const YamlParse = struct {
    // The value an empty document parses to.
    fallback: std.json.Value,

    // True when run returned a document it parsed and allocated; false when it returned the caller's fallback.
    owned: bool = false,

    //
    // Parses the text (`yaml.load(raw)`), using the fallback for an empty document.
    //
    pub fn run(self: *YamlParse, allocator: std.mem.Allocator, raw: []const u8) !std.json.Value {
        const parsed = try yaml.load(allocator, raw);
        if (parsed == .null) {
            self.owned = false;
            return self.fallback;
        }
        self.owned = true;
        return parsed;
    }

    //
    // Frees the value run parsed, and never the fallback, which the caller owns.
    //
    pub fn freeValue(self: *YamlParse, allocator: std.mem.Allocator, value: *std.json.Value) void {
        if (self.owned) {
            yaml.deinit(allocator, value);
        }
    }
};

//
// Serializes the value (`yaml.dump(value)`).
//
const YamlSerialize = struct {
    //
    // Dumps the value.
    //
    pub fn run(self: *const YamlSerialize, allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
        _ = self;
        return yaml.dump(allocator, value);
    }
};

//
// Updates a YAML file as an optimistic read-modify-write. Same semantics as updateToml: it reads the
// current parsed contents (or `fallback` when the file does not exist yet), passes them to `mutator`,
// and writes the returned value back atomically, reloading and re-applying if another writer got
// there first, up to `retries` times before throwing.
//
// In Zig the mutator is a value with a method `run(self, allocator, current: std.json.Value) !std.json.Value`.
//
pub fn updateYaml(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, fallback: std.json.Value, mutator: anytype, retries: u32) !void {
    var parse: YamlParse = .{ .fallback = fallback };
    const serialize: YamlSerialize = .{};
    try updateFileOptimistic(std.json.Value, allocator, io, filePath, fallback, mutator, &parse, &serialize, retries);
}

//
// How writeJson indents the JSON it writes: `.minified` writes it on one line, and the others indent each level by
// that many spaces or a tab.
//
pub const IJsonWhitespace = @FieldType(std.json.Stringify.Options, "whitespace");

//
// Writes an object to a JSON file. Like fs-extra's writeJson.
// There are no options for encoding or mode: the file is written as UTF-8 with default permissions. `spaces` is how
// the JSON is indented, where `.minified` writes it on one line.
//
pub fn writeJson(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, object: std.json.Value, spaces: IJsonWhitespace) !void {
    const jsonString = try std.json.Stringify.valueAlloc(allocator, object, .{
        .whitespace = spaces,
    });
    defer allocator.free(jsonString);
    try outputFile(allocator, io, filePath, jsonString);
}

//
// Reads a file's raw bytes, or null when it does not exist yet.
//
fn readRawFileBytes(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
    if (!pathExists(io, filePath)) {
        return null;
    }
    return try std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
}

//
// A cheap fingerprint of a file used to detect whether it changed between our read and our write
// without re-reading its contents. Undefined when the file does not exist. It uses only fields
// available on every platform we target (Node on Linux/macOS/Windows and the mobile stat shim):
// size and last-modified time. It deliberately avoids inode/nanosecond fields, which are absent on
// mobile and unreliable on Windows. The trade-off is that two writes producing an identical size in
// the same millisecond would not be told apart, which the optimistic retry accepts.
//
const IFileFingerprint = struct {
    // Last-modified time in milliseconds since the epoch.
    modifiedMs: i64,

    // File size in bytes.
    size: u64,
};

//
// Returns a fingerprint of the file at the given path, or null when it does not exist.
// The single stat is deliberate: checking for the file and then stat'ing it would be two steps,
// and a file that is deleted in between (an update lock being released, for instance) would make
// the stat fail even though "it is not there" is an answer this is meant to return.
//
fn fileFingerprint(io: std.Io, filePath: []const u8) !?IFileFingerprint {
    const stats = std.Io.Dir.cwd().statFile(io, filePath, .{}) catch |err| {
        if (err == error.FileNotFound) {
            return null;
        }
        return err;
    };
    // The modification time in whole milliseconds, truncated towards zero.
    return .{
        .modifiedMs = stats.mtime.toMilliseconds(),
        .size = stats.size,
    };
}

//
// Reports whether two fingerprints describe the same file state. Two absent files (both
// undefined) count as unchanged.
//
fn fingerprintsMatch(before: ?IFileFingerprint, after: ?IFileFingerprint) bool {
    if (before == null or after == null) {
        return before == null and after == null;
    }
    return before.?.modifiedMs == after.?.modifiedMs and before.?.size == after.?.size;
}

//
// Equivalent of `fs.rm(targetPath, { force: true })` for a file: a missing file is not an error.
//
fn removeFileForce(io: std.Io, targetPath: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io, targetPath) catch |err| {
        if (err != error.FileNotFound) {
            return err;
        }
    };
}

//
// Tries to take the exclusive lock guarding updates to a file, without waiting. Creating the lock
// file with the 'wx' flag is a single atomic operation in the filesystem: exactly one caller can
// create it, and everyone else gets EEXIST. That is what makes the update safe. A check-then-create
// would not be, because two callers could both pass the check before either created the file.
//
// A lock left behind by a process that died while holding it would otherwise block every later
// update forever, so a lock older than LOCK_STALE_MS is broken. The threshold is far longer than
// any read-modify-write takes, so a live holder is never robbed of its lock.
//
fn tryTakeUpdateLock(io: std.Io, lockPath: []const u8) !bool {
    if (std.Io.Dir.cwd().createFile(io, lockPath, .{ .exclusive = true })) |lockHandle| {
        lockHandle.close(io);
        return true;
    }
    else |err| {
        // Anything other than "someone else holds it" is a real problem.
        if (err != error.PathAlreadyExists) {
            return err;
        }
    }

    const lockFingerprint = try fileFingerprint(io, lockPath);
    if (lockFingerprint != null and std.Io.Timestamp.now(io, .real).toMilliseconds() - lockFingerprint.?.modifiedMs > LOCK_STALE_MS) {
        try removeFileForce(io, lockPath);
    }

    return false;
}

//
// Equivalent of `Math.random()`: a random number in [0, 1).
//
pub fn mathRandom(io: std.Io) f64 {
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const random_bits = std.mem.readInt(u64, &random_bytes, .little) >> 11;
    return @as(f64, @floatFromInt(random_bits)) / @as(f64, @floatFromInt(@as(u64, 1) << 53));
}

//
// Returns how long to wait before another attempt: a randomized delay that grows with each one.
//
fn updateBackoffMs(io: std.Io, attempt: u32) f64 {
    return mathRandom(io) * @min(@as(f64, UPDATE_BACKOFF_MAX_MS), UPDATE_BACKOFF_BASE_MS * std.math.pow(f64, 2, @floatFromInt(attempt)));
}

//
// Waits for the exclusive lock guarding updates to a file, and reports whether it was taken.
//
fn takeUpdateLock(io: std.Io, lockPath: []const u8) !bool {
    var attempt: u32 = 0;
    while (attempt < LOCK_WAIT_ATTEMPTS) : (attempt += 1) {
        if (try tryTakeUpdateLock(io, lockPath)) {
            return true;
        }

        try sleep(io, updateBackoffMs(io, attempt));
    }

    return false;
}

//
// One pass of the body of updateFileRawOptimistic, run while the update lock is held. Returns true when the result was published.
//
fn updateFileRawAttempt(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, mutator: anytype) !bool {
    const fingerprintBefore = try fileFingerprint(io, filePath);

    const currentBytes = try readRawFileBytes(allocator, io, filePath);
    defer if (currentBytes) |bytes| allocator.free(bytes);

    // The mutator owns what it returns: it is freed once it has been written, because this attempt may be discarded.
    const updatedBytes = try mutator.run(allocator, currentBytes);
    defer allocator.free(updatedBytes);

    const uuid = try randomUUID(allocator, io);
    defer allocator.free(uuid);
    const tempPath = try std.mem.concat(allocator, u8, &.{ filePath, ".tmp-", uuid });
    defer allocator.free(tempPath);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tempPath, .data = updatedBytes });

    // If the file is unchanged since we read it, publish our version atomically.
    // Otherwise a writer that ignored the lock won; drop the temp and start over.
    const fingerprintAfter = try fileFingerprint(io, filePath);
    if (fingerprintsMatch(fingerprintBefore, fingerprintAfter)) {
        try renameIntoPlace(io, tempPath, filePath);
        return true;
    }
    try removeFileForce(io, tempPath);
    return false;
}

//
// Updates a file's raw bytes as a read-modify-write that is safe against other processes doing the
// same thing at the same time. It takes an exclusive lock beside the file, reads the current bytes
// (or passes `undefined` to the mutator when the file does not exist yet), applies `mutator`,
// writes the result to a temp file whose name carries a fresh UUID, and moves it into place. The
// lock is what makes concurrent updates lossless: without it two writers can both read the same
// contents and both publish, and whichever renames second silently discards the other's work.
//
// Holding the lock is not enough on its own, because a writer that does not take the lock can
// still change the file underneath us, so just before the atomic move it re-checks a cheap
// fingerprint (a stat, not a second full read) and retries from the fresh contents if the file
// moved on. `retries` bounds those conflicts only, not the wait for the lock, which is bounded
// separately: a slow write by one process is not a failure for the others, it is just their turn
// coming later. Waiting and retrying both back off with a randomized, growing delay, so writers
// that collide spread out instead of colliding again in lockstep.
//
// Zig has no closures, so the mutator is a value with a method
// `run(self, allocator, current: ?[]const u8) ![]const u8`.
//
pub fn updateFileRawOptimistic(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, mutator: anytype, retries: u32) !void {
    // The lock lives beside the file, so the directory has to exist before we can take it.
    try ensureFileDir(io, filePath);
    const lockPath = try std.mem.concat(allocator, u8, &.{ filePath, ".lock" });
    defer allocator.free(lockPath);

    var attempt: u32 = 0;
    while (attempt <= retries) : (attempt += 1) {
        if (!try takeUpdateLock(io, lockPath)) {
            return errors.throwError("Failed to update {s}: could not take the update lock after {d} attempts.", .{ filePath, LOCK_WAIT_ATTEMPTS });
        }

        const published = updateFileRawAttempt(allocator, io, filePath, mutator);

        // Released on the way out however we leave, so a failed mutator does not strand the
        // lock and make every other writer wait out the staleness timeout.
        try removeFileForce(io, lockPath);

        if (try published) {
            return;
        }

        // Back off before trying again so the writers that collided do not collide again.
        try sleep(io, updateBackoffMs(io, attempt));
    }
    return errors.throwError("Failed to update {s}: the file kept changing under concurrent writers after {d} retries.", .{ filePath, retries });
}

//
// Whether the parser of an update has a freeValue method, which the update calls to free the value it parsed.
//
fn hasFreeValue(comptime ParseT: type) bool {
    const ParseChildT = switch (@typeInfo(ParseT)) {
        .pointer => |pointer| pointer.child,
        else => ParseT,
    };
    return @hasDecl(ParseChildT, "freeValue");
}

//
// The mutator updateFileOptimistic hands to updateFileRawOptimistic: it parses the current bytes,
// applies the caller's mutator and serializes the result.
//
fn OptimisticMutator(comptime ContentType: type, comptime MutatorT: type, comptime ParseT: type, comptime SerializeT: type) type {
    return struct {
        // The value to use when the file does not exist yet.
        fallback: ContentType,

        // The caller's mutator.
        mutator: MutatorT,

        // Parses the file's text.
        parse: ParseT,

        // Serializes the mutated value.
        serialize: SerializeT,

        //
        // Parses the current bytes (or uses the fallback), mutates and serializes them.
        //
        pub fn run(self: *const @This(), allocator: std.mem.Allocator, currentBytes: ?[]const u8) ![]const u8 {
            var current = if (currentBytes) |bytes| try self.parse.run(allocator, bytes) else self.fallback;
            // A value the parser allocated is freed once it has been mutated and serialized. The fallback belongs to the
            // caller, and is never freed here.
            defer if (currentBytes != null and comptime hasFreeValue(ParseT)) {
                self.parse.freeValue(allocator, &current);
            };
            var mutated = try self.mutator.run(allocator, current);
            // A value the mutator allocated is freed once it has been serialized. A mutator with nothing to add hands
            // back the value it was given, which belongs to whoever produced it and is not freed here.
            defer if (comptime hasFreeValue(MutatorT)) {
                self.mutator.freeValue(allocator, &mutated);
            };
            return self.serialize.run(allocator, mutated);
        }
    };
}

//
// Updates a file as an optimistic read-modify-write, with no cross-call locking or shared state.
// It reads and parses the current text (or uses `fallback` when absent), applies `mutator`, and
// publishes the serialized result through `updateFileRawOptimistic`, so a concurrent writer causes
// a reload and re-apply rather than a lost update. After `retries` such conflicts it throws.
//
// In Zig `mutator`, `parse` and `serialize` are values with a method `run(self, allocator, input)`:
// `mutator.run` takes and returns a ContentType, `parse.run` takes the text and returns a ContentType
// and `serialize.run` takes a ContentType and returns the text.
//
pub fn updateFileOptimistic(comptime ContentType: type, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, fallback: ContentType, mutator: anytype, parse: anytype, serialize: anytype, retries: u32) !void {
    const raw_mutator: OptimisticMutator(ContentType, @TypeOf(mutator), @TypeOf(parse), @TypeOf(serialize)) = .{
        .fallback = fallback,
        .mutator = mutator,
        .parse = parse,
        .serialize = serialize,
    };
    try updateFileRawOptimistic(allocator, io, filePath, &raw_mutator, retries);
}

//
// The parse and serialize functions updateToml hands to updateFileOptimistic.
//
const TomlParse = struct {
    //
    // Parses the text (`tomlParse(raw)`).
    //
    pub fn run(self: *const TomlParse, allocator: std.mem.Allocator, raw: []const u8) !toml.TomlValue {
        _ = self;
        return toml.parse(allocator, raw);
    }

    //
    // Frees the value run parsed.
    //
    pub fn freeValue(self: *const TomlParse, allocator: std.mem.Allocator, value: *toml.TomlValue) void {
        _ = self;
        toml.deinit(allocator, value);
    }
};

//
// Serializes the value (`tomlStringify(value)`).
//
const TomlSerialize = struct {
    //
    // Stringifies the value.
    //
    pub fn run(self: *const TomlSerialize, allocator: std.mem.Allocator, value: toml.TomlValue) ![]const u8 {
        _ = self;
        return toml.stringify(allocator, value);
    }
};

//
// Updates a TOML file as an optimistic read-modify-write: reads the current parsed contents
// (or `fallback` when the file does not exist yet), passes them to `mutator`, and writes the
// returned value back atomically. If another writer changed the file first, it reloads and
// re-applies the mutator, up to `retries` times (default 3) before throwing.
//
// In Zig the mutator is a value with a method `run(self, allocator, current: toml.TomlValue) !toml.TomlValue`.
//
pub fn updateToml(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, fallback: toml.TomlValue, mutator: anytype, retries: u32) !void {
    const parse: TomlParse = .{};
    const serialize: TomlSerialize = .{};
    try updateFileOptimistic(toml.TomlValue, allocator, io, filePath, fallback, mutator, &parse, &serialize, retries);
}

//
// The parse and serialize functions updateJson hands to updateFileOptimistic.
//
const JsonParse = struct {
    //
    // Parses the text (`JSON.parse(raw)`), which keeps the last value of a repeated key.
    //
    pub fn run(self: *const JsonParse, allocator: std.mem.Allocator, raw: []const u8) !std.json.Value {
        _ = self;
        // The parse allocates in an arena of its own, which std.json frees wholesale; the cloned value is copied into the
        // allocator so freeValue can free all of it.
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .duplicate_field_behavior = .use_last });
        defer parsed.deinit();
        return try cloneJsonValue(allocator, parsed.value);
    }

    //
    // Frees the value run parsed.
    //
    pub fn freeValue(self: *const JsonParse, allocator: std.mem.Allocator, value: *std.json.Value) void {
        _ = self;
        deinitJsonValue(allocator, value);
    }
};

//
// Serializes the value (`JSON.stringify(value)`).
//
const JsonSerialize = struct {
    //
    // Writes the value on one line.
    //
    pub fn run(self: *const JsonSerialize, allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
        _ = self;
        return std.json.Stringify.valueAlloc(allocator, value, .{});
    }
};

//
// Updates a JSON file as an optimistic read-modify-write. Same semantics as updateToml,
// but for JSON files.
//
// In Zig the mutator is a value with a method `run(self, allocator, current: std.json.Value) !std.json.Value`.
//
pub fn updateJson(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, fallback: std.json.Value, mutator: anytype, retries: u32) !void {
    const parse: JsonParse = .{};
    const serialize: JsonSerialize = .{};
    try updateFileOptimistic(std.json.Value, allocator, io, filePath, fallback, mutator, &parse, &serialize, retries);
}

//
// Ensures a directory is empty. Deletes directory contents if it exists. Like fs-extra's emptyDir.
//
pub fn emptyDir(allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
    const exists = pathExists(io, dirPath);
    if (!exists) {
        try ensureDir(io, dirPath);
        return;
    }

    const entries = try node_fs.readdir(allocator, io, dirPath);
    defer node_fs.deinitReaddir(allocator, entries);
    for (entries) |entry| {
        const entryPath = try path.join(allocator, &.{ dirPath, entry });
        defer allocator.free(entryPath);
        try remove(io, entryPath);
    }
}

//
// Copies a file or directory. Works like fs-extra's copy.
//
pub fn copy(allocator: std.mem.Allocator, io: std.Io, src: []const u8, dest: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const srcStats = try cwd.statFile(io, src, .{});

    if (srcStats.kind == .directory) {
        // Copy directory recursively
        try ensureDir(io, dest);
        const entries = try node_fs.readdir(allocator, io, src);
        defer node_fs.deinitReaddir(allocator, entries);
        for (entries) |entry| {
            const srcPath = try path.join(allocator, &.{ src, entry });
            defer allocator.free(srcPath);
            const destPath = try path.join(allocator, &.{ dest, entry });
            defer allocator.free(destPath);
            try copy(allocator, io, srcPath, destPath);
        }
    }
    else {
        // Copy file
        try ensureFileDir(io, dest);
        try cwd.copyFile(src, cwd, dest, io, .{});
    }
}

//
// Synchronous version: Ensures that the directory exists.
//
pub fn ensureDirSync(io: std.Io, dirPath: []const u8) !void {
    return ensureDir(io, dirPath);
}

//
// Synchronous version: Removes a file or directory.
//
pub fn removeSync(io: std.Io, targetPath: []const u8) !void {
    return remove(io, targetPath);
}

//
// Synchronous version: Copies a file or directory.
//
pub fn copySync(allocator: std.mem.Allocator, io: std.Io, src: []const u8, dest: []const u8) !void {
    return copy(allocator, io, src, dest);
}

//
// Equivalent of Node's `os.tmpdir()`.
// On POSIX: TMPDIR, TMP or TEMP (without a trailing slash), else /tmp.
// On Windows: TEMP, TMP, else %SystemRoot%\temp (or %windir%\temp), without a trailing backslash unless the
// path is a drive root.
//
pub fn osTmpDir(allocator: std.mem.Allocator) ![]const u8 {
    if (builtin.os.tag == .windows) {
        var windowsPath: []const u8 = "";
        const windowsNames = [_][]const u8{ "TEMP", "TMP" };
        for (windowsNames) |name| {
            if (windowsPath.len == 0) {
                windowsPath = process_env.getEnv(name) orelse "";
            }
        }
        if (windowsPath.len == 0) {
            var systemRoot: []const u8 = process_env.getEnv("SystemRoot") orelse "";
            if (systemRoot.len == 0) {
                systemRoot = process_env.getEnv("windir") orelse "undefined";
            }
            windowsPath = try std.mem.concat(allocator, u8, &.{ systemRoot, "\\temp" });
        }
        if (windowsPath.len > 1 and std.mem.endsWith(u8, windowsPath, "\\") and !std.mem.endsWith(u8, windowsPath, ":\\")) {
            return windowsPath[0 .. windowsPath.len - 1];
        }
        return windowsPath;
    }
    const names = [_][]const u8{ "TMPDIR", "TMP", "TEMP" };
    for (names) |name| {
        if (process_env.getEnv(name)) |value| {
            if (value.len == 0) {
                continue;
            }
            if (value.len > 1 and value[value.len - 1] == '/') {
                return value[0 .. value.len - 1];
            }
            return value;
        }
    }
    return "/tmp";
}

//
// Returns the temp directory to use for this process, the system temp directory by default.
//
// The returned slice is owned by the caller, who must free it with `allocator.free`.
//
// PHOTOSPHERE_TMP_DIR overrides it, and names a directory Photosphere may use as it likes: the
// process temp goes in a "tmp" subdirectory of it, so whatever else lives at that path is left
// alone. Point it at a larger disk when the system temp directory is small, at a location with a
// different retention policy, or at a directory of your own so several Photosphere processes on one
// machine do not share scratch space.
//
// That last use is why the smoke tests set it: each test gets a directory of its own and passes it
// down, so the app writes inside the test's directory and no two tests can reach each other's files.
//
pub fn getProcessTmpDir(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (process_env.getEnv("PHOTOSPHERE_TMP_DIR")) |photosphereTmpDir| {
        if (photosphereTmpDir.len > 0) {
            const currentPath = try std.process.currentPathAlloc(io, allocator);
            defer allocator.free(currentPath);
            return std.fs.path.resolve(allocator, &.{ currentPath, photosphereTmpDir, "tmp" });
        }
    }
    const systemTmpDir = try osTmpDir(allocator);
    // osTmpDir allocates the Windows %SystemRoot%\temp fallback, which is the path taken when neither TEMP nor TMP
    // is set, and returns borrowed memory everywhere else. Return that allocation as it is rather than copying it,
    // which would leak the original.
    const windowsTemp: []const u8 = process_env.getEnv("TEMP") orelse "";
    const windowsTmp: []const u8 = process_env.getEnv("TMP") orelse "";
    if (builtin.os.tag == .windows and windowsTemp.len == 0 and windowsTmp.len == 0) {
        return systemTmpDir;
    }
    return allocator.dupe(u8, systemTmpDir);
}

//
// Returns the user's home directory: $HOME, or when that is unset or empty the home directory of the user's passwd
// entry (an empty string when there is none). On Windows %USERPROFILE%, or an empty string when it is not set (the
// profile directory that Windows itself reports is not looked up).
//
pub fn osHomedir() []const u8 {
    if (builtin.os.tag == .windows) {
        return process_env.getEnv("USERPROFILE") orelse "";
    }
    if (process_env.getEnv("HOME")) |home| {
        if (home.len > 0) {
            return home;
        }
    }
    const entry = std.c.getpwuid(std.c.getuid()) orelse return "";
    const homeDir = entry.dir orelse return "";
    return std.mem.span(homeDir);
}

//
// Returns the directory Photosphere keeps its settings in: config.toml and the databases list.
//
// The same Unix-style path on every desktop platform, Windows included, so one support answer covers
// every machine. PHOTOSPHERE_CONFIG_DIR overrides it, which is how a test run stays off the
// developer's real data.
//
// A device keeps everything inside the app's storage sandbox. An empty home directory means the sandbox root, and an Android app's
// home directory is the sandbox itself (its shell sets HOME to it), so there the home directory is the answer.
//
// Rebuildable data does not belong here. See getCacheDir.
//
// The returned slice is owned by the caller, who must free it with `allocator.free`.
//
pub fn getConfigDir(allocator: std.mem.Allocator) ![]const u8 {
    if (process_env.getEnv("PHOTOSPHERE_CONFIG_DIR")) |configDir| {
        if (configDir.len > 0) {
            return allocator.dupe(u8, configDir);
        }
    }
    const homeDir = osHomedir();
    // An Android app's home directory is its storage sandbox, which the shell sets as HOME, and the sandbox root is the config
    // directory there. Every database the app makes sits in the sandbox, so it is the directory that "reset device" empties.
    if (builtin.abi.isAndroid() and homeDir.len > 0) {
        return allocator.dupe(u8, homeDir);
    }
    if (homeDir.len > 0) {
        return path.join(allocator, &.{ homeDir, ".config", "photosphere" });
    }
    return allocator.dupe(u8, ".");
}

//
// Returns the directory Photosphere keeps data it could rebuild in: today, the hash caches.
//
// Each platform's own cache location, which is the one thing here not shared with the config. The
// config uses one Unix-style path everywhere on purpose; a cache is the opposite case, because the
// operating system, the backup tool and the disk cleaner all have opinions about where caches live
// and each looks in its own place.
//
//  - macOS: ~/Library/Caches/photosphere.
//  - Windows: LOCALAPPDATA\photosphere\cache. Local, not Roaming: a cache must not follow a roaming
//    profile around a network.
//  - Every other Unix: XDG_CACHE_HOME, else ~/.cache, then "photosphere" under it.
//  - A device: the app's storage sandbox, which goes when the app is uninstalled.
//
// PHOTOSPHERE_CACHE_DIR overrides it, separately from PHOTOSPHERE_CONFIG_DIR.
//
// The returned slice is owned by the caller, who must free it with `allocator.free`.
//
pub fn getCacheDir(allocator: std.mem.Allocator) ![]const u8 {
    if (process_env.getEnv("PHOTOSPHERE_CACHE_DIR")) |cacheDir| {
        if (cacheDir.len > 0) {
            return allocator.dupe(u8, cacheDir);
        }
    }

    // A device, answered first and never by asking the platform.
    const homeDir = osHomedir();
    if (homeDir.len == 0) {
        return allocator.dupe(u8, ".");
    }

    // An Android app's home directory is its storage sandbox, which is where a device keeps its caches.
    if (builtin.abi.isAndroid()) {
        return allocator.dupe(u8, homeDir);
    }

    if (builtin.os.tag == .macos) {
        return path.join(allocator, &.{ homeDir, "Library", "Caches", "photosphere" });
    }

    if (builtin.os.tag == .windows) {
        const localAppData: []const u8 = process_env.getEnv("LOCALAPPDATA") orelse "";
        if (localAppData.len > 0) {
            return path.join(allocator, &.{ localAppData, "photosphere", "cache" });
        }
        const fallbackLocalAppData = try path.join(allocator, &.{ homeDir, "AppData", "Local" });
        defer allocator.free(fallbackLocalAppData);
        return path.join(allocator, &.{ fallbackLocalAppData, "photosphere", "cache" });
    }

    // Linux, and every other Unix that is not macOS. XDG_CACHE_HOME says where caches go; ~/.cache is
    // what to use when it does not say, which is the usual case.
    if (process_env.getEnv("XDG_CACHE_HOME")) |xdgCacheHome| {
        if (xdgCacheHome.len > 0) {
            return path.join(allocator, &.{ xdgCacheHome, "photosphere" });
        }
    }
    return path.join(allocator, &.{ homeDir, ".cache", "photosphere" });
}

//
// Reads the first `byteCount` bytes of a file, or the whole file when it is shorter.
//
// This exists for reading a photo's EXIF header. Reading the whole photo to get at it costs a full
// crossing of the engine bridge on a mobile, and the header sits in the first few kilobytes of the file.
//
pub fn readFileHead(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, byteCount: usize) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, filePath, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var head: std.ArrayList(u8) = .empty;
    errdefer head.deinit(allocator);
    reader.interface.appendRemaining(allocator, &head, .limited(byteCount)) catch |err| switch (err) {
        error.StreamTooLong => {},
        // The reader says only that the read failed; the file reader kept the error that made it fail (EISDIR for a
        // directory, as fs.read reports it).
        error.ReadFailed => return reader.err orelse err,
        else => return err,
    };
    return try head.toOwnedSlice(allocator);
}
