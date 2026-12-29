const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const zip_file_reader = @import("zip-file-reader.zig");
const errors = utils.errors;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const path = node_utils.path;
const pathExists = node_utils.fs.pathExists;
const localeCompareNumeric = storage_zig.locale_compare.localeCompareNumeric;
const ZipFileReader = zip_file_reader.ZipFileReader;
const ZipMemberContent = zip_file_reader.ZipMemberContent;
const copyZipMember = zip_file_reader.copyZipMember;

//
// File statistics interface
//
pub const IFileStat = struct {
    // The content type of the file (optional).
    contentType: ?[]const u8 = null,

    // The length of the file in bytes.
    length: u64,

    // The last modified date of the file (milliseconds since the Unix epoch, like a JS Date).
    lastModified: i64,
};

//
// Scanner state that is passed through scanning operations
//
pub const ScannerState = struct {
    // The name of what is being scanned right now, for the progress callback.
    currentlyScanning: ?[]const u8,

    // How many files were ignored (not media, or not readable).
    numFilesIgnored: u64,

    // How many files failed (a zip that could not be read, an entry that extracted empty).
    numFilesFailed: u64,

    // Temporary directory for extracted files from this scanning session
    tempDir: []const u8,
};

//
// Progress callback for scanning operations.
// (A Zig closure: `function` is called with `context`; the state is only valid during the call.)
//
pub const ScanProgressCallback = struct {
    // The state of the callback, passed to function.
    context: ?*anyopaque,

    // The callback function.
    function: *const fn (context: ?*anyopaque, log: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void,

    //
    // Invokes the callback.
    //
    pub fn call(self: ScanProgressCallback, log: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
        self.function(self.context, log, currentlyScanning, state);
    }
};

//
// Result of scanning a single file
//
pub const FileScannedResult = struct {
    // Actual file path (temporary file path if extracted from zip, otherwise the original file path)
    filePath: []const u8,

    // The size and modified time of the file.
    fileStat: IFileStat,

    // The MIME type of the file.
    contentType: []const u8,

    // Labels to attach to the asset.
    labels: []const []const u8,

    // Logical path showing root zip file, parent zip names, and file name (always set - equals filePath for non-zip files)
    logicalPath: []const u8,
};

//
// Simple callback for visiting each file found during scanning
// (A Zig closure: `function` is called with `context`.)
//
pub const SimpleFileCallback = struct {
    // The state of the callback, passed to function.
    context: ?*anyopaque,

    // The callback function.
    function: *const fn (context: ?*anyopaque, log: ILog, result: FileScannedResult) anyerror!void,

    //
    // Invokes the callback.
    //
    pub fn call(self: SimpleFileCallback, log: ILog, result: FileScannedResult) anyerror!void {
        return self.function(self.context, log, result);
    }
};

//
// Scanner configuration options
//
pub const ScannerOptions = struct {
    //
    // Patterns to ignore during scanning (default: [/\.db/])
    // Every pattern Photosphere passes is literal text, which matches a name that contains that text anywhere,
    // so a pattern is written as the text itself.
    //
    ignorePatterns: ?[]const []const u8 = null,
};

//
// Determines if a file should be included based on its content type
//
fn shouldIncludeFile(contentType: []const u8) bool {
    if (std.mem.eql(u8, contentType, "video/mp2t")) {
        // TypeScript files get detected as video/mp2t, but we don't want to include them.
        // So we don't support .ts video files. If someone wants to add support for .ts files, they can change this later.
        return false;
    }

    if (std.mem.eql(u8, contentType, "image/vnd.fastbidsheet")) {
        // .fbs files are not supported.
        return false;
    }

    if (std.mem.eql(u8, contentType, "image/svg+xml")) {
        // SVG files are not supported yet, so we ignore them.
        return false;
    }

    if (std.mem.eql(u8, contentType, "application/zip")) {
        return true;
    }

    if (std.mem.startsWith(u8, contentType, "image/vnd.adobe.photoshop")) {
        // Don't yet know how to validate or process PSD files. This might come later.
        return false;
    }

    if (std.mem.startsWith(u8, contentType, "image")) {
        return true;
    }

    if (std.mem.startsWith(u8, contentType, "video")) {
        return true;
    }

    return false;
}

//
// Gets the MIME type of a path.
//
fn getMimeType(allocator: std.mem.Allocator, filePath: []const u8) !?[]const u8 {
    const mime = try @import("third-party/mime/index.zig").mime();
    return mime.getType(allocator, filePath);
}

//
// The content type of a file judged by what it holds, not only by its name: Google Takeout names some JPEGs with a
// .heic extension, and a HEIC content type sends the picture to FFmpeg's HEIF demuxer, which rejects the JPEG.
//
fn contentTypeForContent(io: std.Io, filePath: []const u8, contentType: []const u8) []const u8 {
    const isHeic = std.ascii.eqlIgnoreCase(contentType, "image/heic") or std.ascii.eqlIgnoreCase(contentType, "image/heif");
    if (!isHeic) {
        return contentType;
    }
    const file = std.Io.Dir.cwd().openFile(io, filePath, .{}) catch return contentType;
    defer file.close(io);
    var header: [3]u8 = undefined;
    const read = file.readPositionalAll(io, &header, 0) catch return contentType;
    if (read == header.len and header[0] == 0xFF and header[1] == 0xD8 and header[2] == 0xFF) {
        return "image/jpeg";
    }
    return contentType;
}

//
// A directory entry that the walk filters and sorts.
//
const IDirectoryEntry = struct {
    // The name of the entry.
    name: []const u8,
};

//
// Sort predicate for directory entries: `a.name.localeCompare(b.name, undefined, { numeric: true })`.
//
fn entryLessThan(context: void, left: IDirectoryEntry, right: IDirectoryEntry) bool {
    _ = context;
    return localeCompareNumeric(left.name, right.name) < 0;
}

//
// Whether a name matches one of the ignore patterns.
//
fn isIgnored(name: []const u8, ignorePatterns: []const []const u8) bool {
    for (ignorePatterns) |pattern| {
        if (std.mem.indexOf(u8, name, pattern) != null) {
            return true;
        }
    }
    return false;
}

//
// The patterns the walk ignores when it is given none.
//
const DEFAULT_WALK_IGNORE_PATTERNS = [_][]const u8{
    "node_modules",
    ".git",
    ".DS_Store",
};

//
// Formats the full zip path for log messages, showing all parents in the stack
//
fn formatZipDisplayPath(allocator: std.mem.Allocator, zipPathStack: []const []const u8) ![]const u8 {
    return std.mem.join(allocator, " / ", zipPathStack);
}

//
// Constructs a logical path showing root zip file, parent zip names, and file name
// zipPathStack should include the root zip file path as the first element, followed by nested zip names
//
pub fn constructLogicalPath(allocator: std.mem.Allocator, zipPathStack: []const []const u8, fileName: []const u8) ![]const u8 {
    const logicalPathParts = try allocator.alloc([]const u8, zipPathStack.len + 1);
    defer allocator.free(logicalPathParts);
    @memcpy(logicalPathParts[0..zipPathStack.len], zipPathStack);
    logicalPathParts[zipPathStack.len] = fileName;
    return std.mem.join(allocator, "/", logicalPathParts);
}

//
// Formats a truncated zip path for progress callbacks, showing only root and last nested zip
//
fn formatZipProgressPath(allocator: std.mem.Allocator, zipPathStack: []const []const u8) ![]const u8 {
    if (zipPathStack.len == 0) {
        return errors.throwError("zipPathStack cannot be empty", .{});
    }

    const rootZipName = path.basename(zipPathStack[0]);
    const truncatedRoot = try truncateUtf16(allocator, rootZipName, 50);

    if (zipPathStack.len == 1) {
        // Just the root zip
        return truncatedRoot;
    }
    defer allocator.free(truncatedRoot);
    if (zipPathStack.len == 2) {
        // Root + 1 nested zip, no "..."
        const lastNestedZip = path.basename(zipPathStack[1]);
        return std.fmt.allocPrint(allocator, "{s} / {s}", .{ truncatedRoot, lastNestedZip });
    }
    else {
        // More than two entries (root + at least 2 nested), show "..."
        const lastNestedZip = path.basename(zipPathStack[zipPathStack.len - 1]);
        return std.fmt.allocPrint(allocator, "{s} / ... / {s}", .{ truncatedRoot, lastNestedZip });
    }
}

//
// Cuts text to a maximum length, where the length counts UTF-16 code units. A cut that splits a character
// outside the Basic Multilingual Plane keeps its high surrogate, which is written out as U+FFFD, so that is
// what the cut part ends with.
//
fn truncateUtf16(allocator: std.mem.Allocator, text: []const u8, maximum: usize) ![]const u8 {
    var units: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const sequenceLength = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const characterUnits: usize = if (sequenceLength == 4) 2 else 1;
        if (units + characterUnits > maximum) {
            if (units < maximum) {
                return std.fmt.allocPrint(allocator, "{s}\u{FFFD}", .{text[0..index]});
            }
            return allocator.dupe(u8, text[0..index]);
        }
        units += characterUnits;
        index += @min(sequenceLength, text.len - index);
    }
    return allocator.dupe(u8, text);
}

//
// The kind, size and modified time of what a path leads to (following links), or the error the stat reports.
//
fn statPath(io: std.Io, filePath: []const u8) !std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, filePath, .{}) catch |err| {
        if (err == error.FileNotFound) {
            return errors.throwError("ENOENT: no such file or directory, stat '{s}'", .{filePath});
        }
        return err;
    };
}

//
// The modified time of a stat in whole milliseconds, truncated towards zero, so a time before 1970 rounds up.
//
fn statModifiedTime(stat: std.Io.File.Stat) i64 {
    return stat.mtime.toMilliseconds();
}

//
// Where a file inside a zip can be read from.
//
pub const FoundZipMember = struct {
    // The zip on disk that holds the file: a zip that was scanned, or the temporary copy of a zip found
    // inside another. Borrowed from the walker that found it.
    zipPath: []const u8,

    // Where the file is in that zip.
    content: ZipMemberContent,
};

//
// One media file found by a FileWalker. Nothing has been copied anywhere: a file inside a zip is still
// only in the zip.
//
pub const FoundFile = struct {
    // Logical path showing root zip file, parent zip names and file name. For a file that is not in a zip it is
    // the path on disk. The caller of next owns it.
    logicalPath: []const u8,

    // The size and modified time of the file. For a file in a zip they are the ones the zip records.
    fileStat: IFileStat,

    // The MIME type of the file.
    contentType: []const u8,

    // Where the file is in a zip, or null for a file that is not in one.
    zipMember: ?FoundZipMember,
};

//
// A directory part way through being walked: its files first, then its subdirectories.
//
const DirectoryWalk = struct {
    // The path of the directory.
    dirPath: []const u8,

    // The files directly in it, in order.
    files: []IDirectoryEntry,

    // The index of the next file to look at.
    nextFile: usize,

    // The directories directly in it, in order.
    dirs: []IDirectoryEntry,

    // The index of the next directory to walk.
    nextDir: usize,
};

//
// A zip part way through being listed.
//
const ZipWalk = struct {
    // Lists the files in the zip.
    reader: ZipFileReader,

    // The root zip's path and then the name of each zip inside the one before it, ending with this zip. This
    // walk owns the list, and the last name when the zip is a temporary copy. The other names belong to the
    // walks of the zips around it.
    zipPathStack: []const []const u8,
};

//
// One level of a walk.
//
const Walk = union(enum) {
    // A directory being walked.
    directory: DirectoryWalk,

    // A zip being listed.
    zip: ZipWalk,
};

//
// Frees the names of directory entries and the list of them.
//
fn freeDirectoryEntries(allocator: std.mem.Allocator, entries: []IDirectoryEntry) void {
    for (entries) |entry| {
        allocator.free(entry.name);
    }
    allocator.free(entries);
}

//
// Creates the directory temporary copies of zip members go in, and returns its path. The caller frees the path.
//
pub fn createScannerTempDir(allocator: std.mem.Allocator, io: std.Io, log: ILog, sessionTempDir: []const u8) ![]const u8 {
    const tempDir = try path.join(allocator, &.{ sessionTempDir, "file-scanner" });
    errdefer allocator.free(tempDir);

    try std.Io.Dir.cwd().createDirPath(io, tempDir);
    const message = try std.fmt.allocPrint(allocator, "Created temporary directory for file scanning: \"{s}\"", .{tempDir});
    defer allocator.free(message);

    log.verbose(message);
    return tempDir;
}

//
// Copies a file out of its zip into a new file in the directory, and returns the path of the copy. The copy keeps the
// extension of the original, which is what decides how it is read. The caller frees the path and deletes the copy.
//
pub fn copyFoundZipMember(allocator: std.mem.Allocator, io: std.Io, zipMember: FoundZipMember, logicalPath: []const u8, tempDir: []const u8, uuidGenerator: IUuidGenerator) ![]const u8 {
    const generatedId = try uuidGenerator.generate(allocator, io);
    defer allocator.free(generatedId);

    const copyName = try std.fmt.allocPrint(allocator, "{s}{s}", .{ generatedId, path.extname(logicalPath) });
    defer allocator.free(copyName);

    const copyPath = try path.join(allocator, &.{ tempDir, copyName });
    errdefer allocator.free(copyPath);

    try copyZipMember(allocator, io, zipMember.zipPath, zipMember.content, copyPath);
    return copyPath;
}

//
// Walks files, directories and the zips in them, handing back one media file at a time, so the caller can deal
// with each file before the next one is looked for.
//
// A zip is only listed. The one thing copied out is a zip inside a zip, which has to be a file of its own to be
// read. deleteFinishedZipCopies deletes those once the caller has finished with the files found in them.
//
pub const FileWalker = struct {
    // The files and directories to walk, borrowed from the caller.
    paths: []const []const u8,

    // The index of the next path to walk. The path being walked is the one before it.
    nextPath: usize = 0,

    // Text that leaves out any file or directory with it in its name.
    ignorePatterns: []const []const u8,

    // Where a zip found inside another is copied to, borrowed from the caller.
    tempDir: []const u8,

    // Names the copies.
    uuidGenerator: IUuidGenerator,

    // The counts reported with the progress.
    state: ScannerState,

    // The directories and zips being walked, each one inside the one before it.
    walks: std.ArrayList(Walk) = .empty,

    // The path of every zip listed so far. Kept until the end, because the files found borrow them.
    zipPaths: std.ArrayList([]const u8) = .empty,

    // The temporary copies that have been listed to the end, borrowed from zipPaths.
    finishedZipCopies: std.ArrayList([]const u8) = .empty,

    //
    // Creates a walker over the paths.
    //
    pub fn init(paths: []const []const u8, options: ScannerOptions, tempDir: []const u8, uuidGenerator: IUuidGenerator) FileWalker {
        return .{
            .paths = paths,
            .ignorePatterns = options.ignorePatterns orelse &DEFAULT_WALK_IGNORE_PATTERNS,
            .tempDir = tempDir,
            .uuidGenerator = uuidGenerator,
            .state = .{
                .currentlyScanning = null,
                .numFilesIgnored = 0,
                .numFilesFailed = 0,
                .tempDir = tempDir,
            },
        };
    }

    //
    // Closes any zip left open. The walk opens it again when it carries on, so a walk can be put aside part way
    // without holding a file open.
    //
    pub fn closeFiles(self: *FileWalker, io: std.Io) void {
        for (self.walks.items) |*walk| {
            switch (walk.*) {
                .directory => {},
                .zip => |*zipWalk| zipWalk.reader.closeFile(io),
            }
        }
    }

    //
    // Frees everything the walker holds, including the zip paths the files it found borrow. closeFiles must have
    // been called first.
    //
    pub fn deinit(self: *FileWalker, allocator: std.mem.Allocator) void {
        while (self.walks.pop()) |walk| {
            freeWalk(allocator, walk);
        }
        self.walks.deinit(allocator);
        self.finishedZipCopies.deinit(allocator);
        for (self.zipPaths.items) |zipPath| {
            allocator.free(zipPath);
        }
        self.zipPaths.deinit(allocator);
    }

    //
    // Frees what one level of the walk owns.
    //
    fn freeWalk(allocator: std.mem.Allocator, walk: Walk) void {
        switch (walk) {
            .directory => |directoryWalk| {
                allocator.free(directoryWalk.dirPath);
                freeDirectoryEntries(allocator, directoryWalk.files);
                freeDirectoryEntries(allocator, directoryWalk.dirs);
            },
            .zip => |zipWalk| {
                var reader = zipWalk.reader;
                reader.deinit(allocator);
                freeZipPathStack(allocator, zipWalk.zipPathStack);
            },
        }
    }

    //
    // Whether the zip with this path stack was found inside another, which makes the zip on disk a temporary copy.
    //
    fn isZipCopy(zipPathStack: []const []const u8) bool {
        return zipPathStack.len > 1;
    }

    //
    // Frees a zip's path stack, with the last name when the zip is a temporary copy.
    //
    fn freeZipPathStack(allocator: std.mem.Allocator, zipPathStack: []const []const u8) void {
        if (isZipCopy(zipPathStack)) {
            allocator.free(zipPathStack[zipPathStack.len - 1]);
        }
        allocator.free(zipPathStack);
    }

    //
    // Whether any temporary copy is waiting for deleteFinishedZipCopies.
    //
    pub fn hasFinishedZipCopies(self: *const FileWalker) bool {
        return self.finishedZipCopies.items.len > 0;
    }

    //
    // Deletes the temporary copies of zips that have been listed to the end. Call it only when the files found in
    // them so far are finished with.
    //
    pub fn deleteFinishedZipCopies(self: *FileWalker, io: std.Io, log: ILog) void {
        for (self.finishedZipCopies.items) |zipPath| {
            deleteZipCopy(io, log, zipPath);
        }
        self.finishedZipCopies.clearRetainingCapacity();
    }

    //
    // Deletes one temporary copy. A copy that cannot be deleted is logged and the walk goes on, because the
    // session's temporary directory is removed at the end.
    //
    fn deleteZipCopy(io: std.Io, log: ILog, zipPath: []const u8) void {
        std.Io.Dir.cwd().deleteFile(io, zipPath) catch |err| {
            log.exception("Could not delete the temporary copy of a zip", err);
        };
    }

    //
    // Returns the next media file, or null once everything has been walked.
    //
    pub fn next(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback) !?FoundFile {
        while (self.walks.items.len > 0 or self.nextPath < self.paths.len) {
            var found: ?FoundFile = null;
            if (self.walks.items.len == 0) {
                self.nextPath += 1;
                found = try self.startPath(allocator, io, log, progressCallback, self.paths[self.nextPath - 1]);
            }
            else {
                found = switch (self.walks.items[self.walks.items.len - 1]) {
                    .directory => |*directoryWalk| try self.nextInDirectory(allocator, io, log, progressCallback, directoryWalk),
                    .zip => |*zipWalk| try self.nextInZip(allocator, io, log, progressCallback, zipWalk),
                };
            }
            if (found != null) {
                return found;
            }
        }
        return null;
    }

    //
    // Reports what is being scanned.
    //
    fn reportProgress(self: *FileWalker, log: ILog, progressCallback: ?ScanProgressCallback, currentlyScanning: []const u8) void {
        if (progressCallback) |callback| {
            self.state.currentlyScanning = currentlyScanning;
            callback.call(log, currentlyScanning, &self.state);
            // The text belongs to the caller, so the state does not keep it.
            self.state.currentlyScanning = null;
        }
    }

    //
    // Starts on one of the paths the walker was given: returns it when it is a media file, and otherwise starts
    // walking the directory or the zip.
    //
    fn startPath(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback, unresolvedPath: []const u8) !?FoundFile {
        // Resolve to absolute path so workers (which may have different cwd) can access the file
        const currentPath = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(currentPath);

        const filePath = try std.fs.path.resolve(allocator, &.{ currentPath, unresolvedPath });
        const stats = statPath(io, filePath) catch |err| {
            defer allocator.free(filePath);
            const message = try std.fmt.allocPrint(allocator, "Path \"{s}\" does not exist: {s}", .{ filePath, errors.errorMessage(err) });
            defer allocator.free(message);
            log.verbose(message);
            return null;
        };

        if (stats.kind == .directory) {
            defer allocator.free(filePath);
            const message = try std.fmt.allocPrint(allocator, "Scanning directory \"{s}\" for media files.", .{filePath});
            defer allocator.free(message);
            log.verbose(message);
            self.reportProgress(log, progressCallback, path.basename(filePath));
            try self.startDirectory(allocator, io, filePath);
            return null;
        }
        return self.takeDiskFile(allocator, io, log, progressCallback, filePath);
    }

    //
    // Lists a directory and starts walking it.
    //
    fn startDirectory(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        if (!pathExists(io, dirPath)) {
            return;
        }

        var files: std.ArrayList(IDirectoryEntry) = .empty;
        errdefer {
            for (files.items) |file| {
                allocator.free(file.name);
            }
            files.deinit(allocator);
        }
        var dirs: std.ArrayList(IDirectoryEntry) = .empty;
        errdefer {
            for (dirs.items) |dir| {
                allocator.free(dir.name);
            }
            dirs.deinit(allocator);
        }
        {
            var directory = try std.Io.Dir.cwd().openDir(io, dirPath, .{ .iterate = true });
            defer directory.close(io);
            var entries = directory.iterate();
            while (try entries.next(io)) |entry| {
                if (isIgnored(entry.name, self.ignorePatterns)) {
                    continue;
                }
                const entryList = switch (entry.kind) {
                    .file => &files,
                    .directory => &dirs,
                    else => continue,
                };
                const name = try allocator.dupe(u8, entry.name);
                errdefer allocator.free(name);
                try entryList.append(allocator, .{
                    .name = name,
                });
            }
        }

        // Alphanumeric sort to simulate the order of file listing from S3
        std.mem.sort(IDirectoryEntry, files.items, {}, entryLessThan);
        std.mem.sort(IDirectoryEntry, dirs.items, {}, entryLessThan);

        // Everything that can fail comes before the lists are handed over, so each has one owner throughout.
        try self.walks.ensureUnusedCapacity(allocator, 1);
        const ownedDirPath = try allocator.dupe(u8, dirPath);
        errdefer allocator.free(ownedDirPath);
        const ownedFiles = try files.toOwnedSlice(allocator);
        errdefer freeDirectoryEntries(allocator, ownedFiles);
        const ownedDirs = try dirs.toOwnedSlice(allocator);
        self.walks.appendAssumeCapacity(.{
            .directory = .{
                .dirPath = ownedDirPath,
                .files = ownedFiles,
                .nextFile = 0,
                .dirs = ownedDirs,
                .nextDir = 0,
            },
        });
    }

    //
    // Takes the next file or subdirectory of the directory being walked. Returns null when that produced no media
    // file, which includes starting on a subdirectory or a zip and reaching the end of the directory.
    //
    fn nextInDirectory(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback, directoryWalk: *DirectoryWalk) !?FoundFile {
        if (directoryWalk.nextFile < directoryWalk.files.len) {
            const filePath = try path.join(allocator, &.{ directoryWalk.dirPath, directoryWalk.files[directoryWalk.nextFile].name });
            directoryWalk.nextFile += 1;
            self.reportProgress(log, progressCallback, path.basename(directoryWalk.dirPath));
            return self.takeDiskFile(allocator, io, log, progressCallback, filePath);
        }
        if (directoryWalk.nextDir < directoryWalk.dirs.len) {
            const subDirPath = try path.join(allocator, &.{ directoryWalk.dirPath, directoryWalk.dirs[directoryWalk.nextDir].name });
            defer allocator.free(subDirPath);
            directoryWalk.nextDir += 1;
            try self.startDirectory(allocator, io, subDirPath);
            return null;
        }

        // The outermost walk is the directory the walker was given.
        if (self.walks.items.len == 1) {
            const message = try std.fmt.allocPrint(allocator, "Finished scanning directory \"{s}\" for media files.", .{directoryWalk.dirPath});
            defer allocator.free(message);
            log.verbose(message);
        }
        freeWalk(allocator, self.walks.pop().?);
        return null;
    }

    //
    // Looks at one file on disk: returns it when it is a media file, starts listing it when it is a zip and ignores
    // anything else. Takes ownership of the path.
    //
    fn takeDiskFile(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback, filePath: []const u8) !?FoundFile {
        var pathIsHandedOver = false;
        defer if (!pathIsHandedOver) allocator.free(filePath);

        const contentTypeByName = try getMimeType(allocator, filePath) orelse {
            const message = try std.fmt.allocPrint(allocator, "Ignoring file \"{s}\" with unknown content type.", .{filePath});
            defer allocator.free(message);
            log.verbose(message);
            self.state.numFilesIgnored += 1;
            return null;
        };
        const contentType = contentTypeForContent(io, filePath, contentTypeByName);
        if (!shouldIncludeFile(contentType)) {
            const message = try std.fmt.allocPrint(allocator, "Ignoring file \"{s}\" with specific content type \"{s}\".", .{ filePath, contentType });
            defer allocator.free(message);
            log.verbose(message);
            self.state.numFilesIgnored += 1;
            return null;
        }

        const stats = statPath(io, filePath) catch |err| {
            const message = try std.fmt.allocPrint(allocator, "Could not get file info for \"{s}\", skipping: {s}", .{ filePath, errors.errorMessage(err) });
            defer allocator.free(message);
            log.verbose(message);
            self.state.numFilesIgnored += 1;
            return null;
        };
        if (stats.kind != .file) {
            const message = try std.fmt.allocPrint(allocator, "\"{s}\" is not a file, skipping.", .{filePath});
            defer allocator.free(message);
            log.verbose(message);
            self.state.numFilesIgnored += 1;
            return null;
        }

        if (std.mem.eql(u8, contentType, "application/zip")) {
            try self.zipPaths.append(allocator, filePath);
            pathIsHandedOver = true;
            const zipPathStack = try allocator.dupe([]const u8, &.{filePath});
            try self.startZip(allocator, io, log, progressCallback, filePath, zipPathStack);
            return null;
        }

        pathIsHandedOver = true;
        return .{
            .logicalPath = filePath,
            .fileStat = .{
                .contentType = contentType,
                .length = stats.size,
                .lastModified = statModifiedTime(stats),
            },
            .contentType = contentType,
            .zipMember = null,
        };
    }

    //
    // Starts listing a zip. One that cannot be read is logged and counted as failed. Takes ownership of the path
    // stack. The path of the zip must already be in zipPaths.
    //
    fn startZip(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback, zipPath: []const u8, zipPathStack: []const []const u8) !void {
        var stackIsHandedOver = false;
        defer if (!stackIsHandedOver) freeZipPathStack(allocator, zipPathStack);

        const displayPath = try formatZipDisplayPath(allocator, zipPathStack);
        defer allocator.free(displayPath);

        const message = try std.fmt.allocPrint(allocator, "Scanning zip file \"{s}\" for media files.", .{displayPath});
        defer allocator.free(message);
        log.verbose(message);

        const progressPath = try formatZipProgressPath(allocator, zipPathStack);
        defer allocator.free(progressPath);
        self.reportProgress(log, progressCallback, progressPath);

        // Room is made first, so nothing can fail between opening the zip and the walk owning it.
        try self.walks.ensureUnusedCapacity(allocator, 1);
        const reader = ZipFileReader.open(allocator, io, zipPath) catch |err| {
            try self.failZip(allocator, log, displayPath, err);
            if (isZipCopy(zipPathStack)) {
                deleteZipCopy(io, log, zipPath);
            }
            return;
        };
        stackIsHandedOver = true;
        self.walks.appendAssumeCapacity(.{
            .zip = .{
                .reader = reader,
                .zipPathStack = zipPathStack,
            },
        });
    }

    //
    // Logs that a zip could not be read and counts it as failed.
    //
    fn failZip(self: *FileWalker, allocator: std.mem.Allocator, log: ILog, displayPath: []const u8, err: anyerror) !void {
        const message = try std.fmt.allocPrint(allocator, "Failed to load zip file {s}", .{displayPath});
        defer allocator.free(message);
        log.exception(message, err);
        self.state.numFilesFailed += 1;
    }

    //
    // Finishes with the zip being listed. A temporary copy is left for deleteFinishedZipCopies, because the files
    // found in it may still have to be read.
    //
    fn finishZip(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io) !void {
        try self.finishedZipCopies.ensureUnusedCapacity(allocator, 1);
        var walk = self.walks.pop().?;
        if (isZipCopy(walk.zip.zipPathStack)) {
            self.finishedZipCopies.appendAssumeCapacity(walk.zip.reader.zipPath);
        }
        walk.zip.reader.closeFile(io);
        freeWalk(allocator, walk);
    }

    //
    // Takes the next file of the zip being listed. Returns null when that produced no media file, which includes
    // starting on a zip inside this one and reaching the end of the zip.
    //
    fn nextInZip(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback, zipWalk: *ZipWalk) !?FoundFile {
        const displayPath = try formatZipDisplayPath(allocator, zipWalk.zipPathStack);
        defer allocator.free(displayPath);

        const nextMember = zipWalk.reader.next(allocator, io) catch |err| {
            try self.failZip(allocator, log, displayPath, err);
            try self.finishZip(allocator, io);
            return null;
        };
        const member = nextMember orelse {
            try self.finishZip(allocator, io);
            return null;
        };
        defer allocator.free(member.name);

        const contentType = try getMimeType(allocator, member.name) orelse {
            const message = try std.fmt.allocPrint(allocator, "Ignoring file {s} in zip {s} with unknown content type.", .{ member.name, displayPath });
            defer allocator.free(message);
            log.verbose(message);
            self.state.numFilesIgnored += 1;
            return null;
        };
        if (!shouldIncludeFile(contentType)) {
            const message = try std.fmt.allocPrint(allocator, "Ignoring file {s} in zip {s} with content type \"{s}\".", .{ member.name, displayPath, contentType });
            defer allocator.free(message);
            log.verbose(message);
            self.state.numFilesIgnored += 1;
            return null;
        }
        if (member.content.size == 0) {
            const message = try std.fmt.allocPrint(allocator, "File \"{s}\" in zip {s} is empty (0 bytes), skipping", .{ member.name, displayPath });
            defer allocator.free(message);
            log.err(message);
            self.state.numFilesFailed += 1;
            return null;
        }

        const zipMember: FoundZipMember = .{
            .zipPath = zipWalk.reader.zipPath,
            .content = member.content,
        };
        if (std.mem.eql(u8, contentType, "application/zip")) {
            try self.startNestedZip(allocator, io, log, progressCallback, zipMember, zipWalk.zipPathStack, displayPath, member.name);
            return null;
        }

        const logicalPath = try constructLogicalPath(allocator, zipWalk.zipPathStack, member.name);
        return .{
            .logicalPath = logicalPath,
            .fileStat = .{
                .contentType = contentType,
                .length = member.content.size,
                .lastModified = member.date,
            },
            .contentType = contentType,
            .zipMember = zipMember,
        };
    }

    //
    // Copies a zip out of the zip that holds it and starts listing the copy. A zip that cannot be copied is logged
    // and counted as failed.
    //
    fn startNestedZip(self: *FileWalker, allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ScanProgressCallback, zipMember: FoundZipMember, parentStack: []const []const u8, parentDisplayPath: []const u8, name: []const u8) !void {
        const message = try std.fmt.allocPrint(allocator, "Extracting nested zip file \"{s}\" from {s} to a temporary file", .{ name, parentDisplayPath });
        defer allocator.free(message);
        log.verbose(message);

        const copyPath = copyFoundZipMember(allocator, io, zipMember, name, self.tempDir, self.uuidGenerator) catch |err| {
            const displayPath = try std.fmt.allocPrint(allocator, "{s} / {s}", .{ parentDisplayPath, name });
            defer allocator.free(displayPath);
            try self.failZip(allocator, log, displayPath, err);
            return;
        };
        {
            errdefer allocator.free(copyPath);
            try self.zipPaths.append(allocator, copyPath);
        }

        const ownedName = try allocator.dupe(u8, name);
        const zipPathStack = std.mem.concat(allocator, []const u8, &.{ parentStack, &.{ownedName} }) catch |err| {
            allocator.free(ownedName);
            return err;
        };
        try self.startZip(allocator, io, log, progressCallback, copyPath, zipPathStack);
    }
};

//
// Hands one file the walker found to the visitor, which owns the paths it is given. A file inside a zip is copied out
// first. One that cannot be copied is logged and counted as failed.
//
fn visitFoundFile(allocator: std.mem.Allocator, io: std.Io, log: ILog, walker: *FileWalker, found: FoundFile, visitFile: SimpleFileCallback) !void {
    const zipMember = found.zipMember orelse {
        return visitFile.call(log, .{
            .filePath = found.logicalPath,
            .fileStat = found.fileStat,
            .contentType = found.contentType,
            .labels = &.{},
            .logicalPath = found.logicalPath, // For non-zip files, logicalPath equals filePath
        });
    };

    const copyPath = copyFoundZipMember(allocator, io, zipMember, found.logicalPath, walker.tempDir, walker.uuidGenerator) catch |err| {
        defer allocator.free(found.logicalPath);
        const message = try std.fmt.allocPrint(allocator, "Failed to extract file {s}", .{found.logicalPath});
        defer allocator.free(message);
        log.exception(message, err);
        walker.state.numFilesFailed += 1;
        return;
    };
    const contentType = contentTypeForContent(io, copyPath, found.contentType);
    var fileStat = found.fileStat;
    fileStat.contentType = contentType;
    try visitFile.call(log, .{
        .filePath = copyPath, // Temporary file path
        .fileStat = fileStat,
        .contentType = contentType,
        .labels = &.{},
        .logicalPath = found.logicalPath, // Logical path showing root zip, parent zips, and file name
    });
}

//
// TODO: a file name that is not valid UTF-8 keeps its bytes, where decoding it would give U+FFFD (the hash cache keys
// and zip entry names likewise).
//
// Scans a list of files or directories
//
pub fn scanPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    paths: []const []const u8,
    visitFile: SimpleFileCallback,
    progressCallback: ?ScanProgressCallback,
    options: ScannerOptions,
    sessionTempDir: []const u8,
    uuidGenerator: IUuidGenerator,
) !void {
    const tempDir = try createScannerTempDir(allocator, io, log, sessionTempDir);
    defer allocator.free(tempDir);

    var walker = FileWalker.init(paths, options, tempDir, uuidGenerator);
    defer {
        walker.closeFiles(io);
        walker.deinit(allocator);
    }

    while (try walker.next(allocator, io, log, progressCallback)) |found| {
        try visitFoundFile(allocator, io, log, &walker, found, visitFile);
        walker.deleteFinishedZipCopies(io, log);
    }
    walker.deleteFinishedZipCopies(io, log);
}

//
// Convenience function to scan a single path
//
pub fn scanPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    filePath: []const u8,
    visitFile: SimpleFileCallback,
    progressCallback: ?ScanProgressCallback,
    options: ScannerOptions,
    sessionTempDir: []const u8,
    uuidGenerator: IUuidGenerator,
) !void {
    try scanPaths(allocator, io, log, &.{filePath}, visitFile, progressCallback, options, sessionTempDir, uuidGenerator);
}
