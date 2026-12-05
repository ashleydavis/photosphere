const std = @import("std");
const utils = @import("utils-zig");
const storage_factory = @import("storage-factory.zig");

const ILog = utils.log.ILog;
const retry = utils.retry.retry;
const IStorage = @import("storage.zig").IStorage;
const IListResult = @import("storage.zig").IListResult;
const pathJoin = storage_factory.pathJoin;

//
// How long one page of a directory listing is allowed to take, in milliseconds.
//
// `retry`'s default of thirty seconds was what applied, and a walk of a real database's index
// directories failed on it: measured on a Pixel 6 filling in a partial replica of an 8,231-photo
// database, a pass ran for 35 minutes 30 seconds, fetched 8,231 thumbnails and 106 of the 116
// missing index files, and then ended on "Operation timed out after 30000ms: () =>
// storage.listDirs(dirPath, 1000, next)".
//
// The listing was not slow. The walk runs interleaved with the copies it feeds, and on the mobile
// those copies held the thread inside long blocking calls: the failing task
// reported 193 seconds of run time with 81 milliseconds of pumping and 14 of waiting for events, so
// for most of those three minutes the walk did not run at all. A wall-clock timeout then measures time
// the listing was never given, and all three of `retry`'s attempts expired inside the same 80
// milliseconds, one after another, without the listing having had a chance between them.
//
// So this is slack for a thread that stops running the walk while it moves bytes, not an estimate
// of how long a listing takes. It is minutes rather than the ninety of LARGE_FILE_TIMEOUT because a
// listing that genuinely never answers should still be given up on inside a pass rather than holding
// one open for an hour and a half.
//
const DIRECTORY_LISTING_TIMEOUT = 5 * 60 * 1_000;

//
// Represents a file that has been ordered by where it was found in the file system.
//
pub const IOrderedFile = struct {
    // The path of the file (the directory path joined with the file name).
    fileName: []const u8,
};

//
// A pattern that paths are tested against. Zig has no regular expressions, so each pattern is a function that
// returns true when the path matches.
//
pub const IgnorePattern = *const fn (fullPath: []const u8) bool;

//
// Matches /node_modules/.
//
pub fn matchesNodeModules(fullPath: []const u8) bool {
    return std.mem.indexOf(u8, fullPath, "node_modules") != null;
}

//
// Matches /\.git/.
//
pub fn matchesGit(fullPath: []const u8) bool {
    return std.mem.indexOf(u8, fullPath, ".git") != null;
}

//
// Matches /\.DS_Store/.
//
pub fn matchesDsStore(fullPath: []const u8) bool {
    return std.mem.indexOf(u8, fullPath, ".DS_Store") != null;
}

//
// The default ignore patterns: [/node_modules/, /\.git/, /\.DS_Store/].
//
pub const default_ignore_patterns = [_]IgnorePattern{ matchesNodeModules, matchesGit, matchesDsStore };

//
// The retried file listing.
//
const ListFilesOperation = struct {
    // The text that names this operation in the retry timeout message (read by retryOnce).
    pub const source = "() => storage.listFiles(dirPath, 1000, next)";

    // The storage to list.
    storage: IStorage,

    // The directory to list.
    dirPath: []const u8,

    // The continuation token.
    next: ?[]const u8,

    //
    // Lists one batch of files.
    //
    pub fn run(self: *ListFilesOperation, allocator: std.mem.Allocator, io: std.Io, _: ILog) !IListResult {
        return self.storage.listFiles(allocator, io, self.dirPath, 1000, self.next);
    }
};

//
// The retried directory listing.
//
const ListDirsOperation = struct {
    // The text that names this operation in the retry timeout message (read by retryOnce).
    pub const source = "() => storage.listDirs(dirPath, 1000, next)";

    // The storage to list.
    storage: IStorage,

    // The directory to list.
    dirPath: []const u8,

    // The continuation token.
    next: ?[]const u8,

    //
    // Lists one batch of directories.
    //
    pub fn run(self: *ListDirsOperation, allocator: std.mem.Allocator, io: std.Io, _: ILog) !IListResult {
        return self.storage.listDirs(allocator, io, self.dirPath, 1000, self.next);
    }
};

//
// The progress through one directory of the walk (one level of the recursion).
//
const WalkFrame = struct {
    // The directory being walked.
    dirPath: []const u8,

    // True when dirPath was allocated for this frame and is freed when the frame is popped.
    ownsPath: bool,

    // True once the files have been yielded and the subdirectories are being walked.
    walkingDirs: bool,

    // True when `names` holds the current batch.
    fetched: bool,

    // The names in the current batch.
    names: []const []const u8,

    // True when the batch's names were allocated for this frame, so they are freed when it moves on.
    ownsNames: bool,

    // The index of the next name in the batch.
    index: usize,

    // The continuation token for the next batch.
    next: ?[]const u8,

    // True when next was allocated for this frame and is freed when it moves on.
    ownsNext: bool,
};

//
// Walks a directory structure; call `next` for each file.
//
pub const DirectoryWalker = struct {
    // Allocates paths and listings.
    allocator: std.mem.Allocator,

    // Used for the storage calls.
    io: std.Io,

    // The storage being walked.
    storage: IStorage,

    // Paths that match any of these patterns are skipped.
    ignorePatterns: []const IgnorePattern,

    // The directories being walked, innermost last.
    stack: std.ArrayList(WalkFrame),

    //
    // Starts walking a directory.
    //
    fn pushDirectory(self: *DirectoryWalker, dirPath: []const u8, ownsPath: bool) !void {
        try self.stack.append(self.allocator, .{
            .dirPath = dirPath,
            .ownsPath = ownsPath,
            .walkingDirs = false,
            .fetched = false,
            .names = &.{},
            .ownsNames = false,
            .index = 0,
            .next = null,
            .ownsNext = false,
        });
    }

    //
    // Frees the batch of names and the continuation token a frame holds when the storage allocated them for it.
    //
    fn freeBatch(allocator: std.mem.Allocator, frame: *WalkFrame) void {
        if (frame.ownsNames) {
            for (frame.names) |name| {
                allocator.free(name);
            }
            allocator.free(frame.names);
        }
        frame.names = &.{};
        frame.ownsNames = false;
        if (frame.ownsNext) {
            if (frame.next) |nextToken| {
                allocator.free(nextToken);
            }
        }
        frame.next = null;
        frame.ownsNext = false;
    }

    //
    // Frees the directories still on the walk's stack. The walker is finished with when this returns.
    //
    pub fn deinit(self: *DirectoryWalker) void {
        while (self.stack.items.len > 0) {
            var frame = self.stack.pop().?;
            freeBatch(self.allocator, &frame);
            if (frame.ownsPath) {
                self.allocator.free(frame.dirPath);
            }
        }
        self.stack.deinit(self.allocator);
    }

    //
    // Returns true if the path matches any ignore pattern.
    //
    fn shouldIgnore(self: *DirectoryWalker, fullPath: []const u8) bool {
        for (self.ignorePatterns) |pattern| {
            if (pattern(fullPath)) {
                return true;
            }
        }
        return false;
    }

    //
    // Returns the next file, or null when the walk is complete.
    //
    pub fn next(self: *DirectoryWalker, log: ILog) !?IOrderedFile {
        while (self.stack.items.len > 0) {
            const frame = &self.stack.items[self.stack.items.len - 1];
            if (!frame.fetched) {
                var batch: IListResult = undefined;
                if (frame.walkingDirs) {
                    var operation: ListDirsOperation = .{
                        .storage = self.storage,
                        .dirPath = frame.dirPath,
                        .next = frame.next,
                    };
                    const message = try std.fmt.allocPrint(self.allocator, "Failed to list the directories in {s}", .{frame.dirPath});
                    defer self.allocator.free(message);
                    batch = try retry(self.allocator, self.io, log, &operation, 3, 1_000, 2, DIRECTORY_LISTING_TIMEOUT, message);
                }
                else {
                    var operation: ListFilesOperation = .{
                        .storage = self.storage,
                        .dirPath = frame.dirPath,
                        .next = frame.next,
                    };
                    const message = try std.fmt.allocPrint(self.allocator, "Failed to list the files in {s}", .{frame.dirPath});
                    defer self.allocator.free(message);
                    batch = try retry(self.allocator, self.io, log, &operation, 3, 1_000, 2, DIRECTORY_LISTING_TIMEOUT, message);
                }
                freeBatch(self.allocator, frame);
                frame.names = batch.names;
                frame.ownsNames = batch.ownsNames;
                frame.index = 0;
                frame.next = batch.next;
                frame.ownsNext = batch.ownsNext;
                frame.fetched = true;
            }

            if (frame.index < frame.names.len) {
                const name = frame.names[frame.index];
                frame.index += 1;
                const fullPath = try pathJoin(self.allocator, &.{ frame.dirPath, name });

                // Check if path matches any ignore patterns
                if (self.shouldIgnore(fullPath)) {
                    const ignoreMessage = try std.fmt.allocPrint(self.allocator, "Ignoring {s}", .{fullPath});
                    defer self.allocator.free(ignoreMessage);
                    log.verbose(ignoreMessage);
                    self.allocator.free(fullPath);
                    continue;
                }

                if (!frame.walkingDirs) {
                    return .{
                        .fileName = fullPath,
                    };
                }

                // Recursively walk subdirectories
                try self.pushDirectory(fullPath, true);
                continue;
            }

            // An empty continuation token ends the listing like a missing one.
            if (frame.next != null and frame.next.?.len > 0) {
                // The next batch of this listing.
                frame.fetched = false;
                continue;
            }

            if (!frame.walkingDirs) {
                // The files are done: list the directories.
                frame.walkingDirs = true;
                frame.fetched = false;
                continue;
            }

            var finished = self.stack.pop().?;
            freeBatch(self.allocator, &finished);
            if (finished.ownsPath) {
                self.allocator.free(finished.dirPath);
            }
        }
        return null;
    }
};

//
// Recursively walks a directory structure and adds file paths to the provided queue
// @param dirPath Directory path to start walking from
// @param queue Queue to add file paths to
// @param ignorePatterns Patterns of paths to ignore
// Returns a walker whose `next` yields the files; pass default_ignore_patterns for the usual ignore list.
//
pub fn walkDirectory(allocator: std.mem.Allocator, io: std.Io, storage: IStorage, dirPath: []const u8, ignorePatterns: []const IgnorePattern) !DirectoryWalker {
    var walker: DirectoryWalker = .{
        .allocator = allocator,
        .io = io,
        .storage = storage,
        .ignorePatterns = ignorePatterns,
        .stack = .empty,
    };
    try walker.pushDirectory(dirPath, false);
    return walker;
}
