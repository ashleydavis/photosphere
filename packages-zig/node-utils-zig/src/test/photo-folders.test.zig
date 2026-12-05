const std = @import("std");
const node_utils = @import("node-utils-zig");
const photo_folders = node_utils.photo_folders;
const path = node_utils.path;
const filterExistingFolders = photo_folders.filterExistingFolders;
const getDefaultPhotoFolders = photo_folders.getDefaultPhotoFolders;
const getPhotoFolderCandidates = photo_folders.getPhotoFolderCandidates;
const parseXdgPicturesDir = photo_folders.parseXdgPicturesDir;
const readXdgPicturesDir = photo_folders.readXdgPicturesDir;

const io = std.testing.io;

//
// Asserts that two lists of paths are equal.
//
fn expectPaths(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedPath, actualPath| {
        try std.testing.expectEqualStrings(expectedPath, actualPath);
    }
}

//
// Gets the absolute path of a directory made by std.testing.tmpDir.
//
fn tempDirPath(allocator: std.mem.Allocator, tmpDir: std.testing.TmpDir) ![]const u8 {
    const currentPath = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(currentPath);
    return path.join(allocator, &.{ currentPath, ".zig-cache", "tmp", &tmpDir.sub_path });
}

//
// Frees a list of paths and the list itself.
//
fn freePaths(allocator: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |candidate| {
        allocator.free(candidate);
    }
    allocator.free(paths);
}

test "Windows offers Pictures and Camera Roll" {
    const allocator = std.testing.allocator;
    const homeDir = try path.join(allocator, &.{ "C:", "Users", "someone" });
    defer allocator.free(homeDir);
    const candidates = try getPhotoFolderCandidates(allocator, "win32", homeDir, null);
    defer freePaths(allocator, candidates);
    const expectedPictures = try path.join(allocator, &.{ "C:", "Users", "someone", "Pictures" });
    defer allocator.free(expectedPictures);
    const expectedCameraRoll = try path.join(allocator, &.{ "C:", "Users", "someone", "Pictures", "Camera Roll" });
    defer allocator.free(expectedCameraRoll);
    try expectPaths(&.{ expectedPictures, expectedCameraRoll }, candidates);
}

test "macOS offers Pictures only" {
    const allocator = std.testing.allocator;
    const candidates = try getPhotoFolderCandidates(allocator, "darwin", "/Users/someone", null);
    defer freePaths(allocator, candidates);
    const expected = try path.join(allocator, &.{ "/Users/someone", "Pictures" });
    defer allocator.free(expected);
    try expectPaths(&.{expected}, candidates);
}

test "Linux uses the XDG pictures directory when there is one" {
    const allocator = std.testing.allocator;
    const candidates = try getPhotoFolderCandidates(allocator, "linux", "/home/someone", "/home/someone/Bilder");
    defer freePaths(allocator, candidates);
    try expectPaths(&.{"/home/someone/Bilder"}, candidates);
}

test "Linux falls back to Pictures under the home directory" {
    const allocator = std.testing.allocator;
    const candidates = try getPhotoFolderCandidates(allocator, "linux", "/home/someone", null);
    defer freePaths(allocator, candidates);
    const expected = try path.join(allocator, &.{ "/home/someone", "Pictures" });
    defer allocator.free(expected);
    try expectPaths(&.{expected}, candidates);
}

test "a duplicate candidate appears once" {
    const allocator = std.testing.allocator;
    const picturesDir = try path.join(allocator, &.{ "/home/someone", "Pictures" });
    defer allocator.free(picturesDir);
    const candidates = try getPhotoFolderCandidates(allocator, "linux", "/home/someone", picturesDir);
    defer freePaths(allocator, candidates);
    const expected = try path.join(allocator, &.{ "/home/someone", "Pictures" });
    defer allocator.free(expected);
    try expectPaths(&.{expected}, candidates);
}

test "expands $HOME in the value" {
    const allocator = std.testing.allocator;
    const contents = "XDG_DESKTOP_DIR=\"$HOME/Desktop\"\nXDG_PICTURES_DIR=\"$HOME/Bilder\"\n";
    const result = (try parseXdgPicturesDir(allocator, contents, "/home/someone")).?;
    defer allocator.free(result);
    const expected = try path.join(allocator, &.{ "/home/someone", "Bilder" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "accepts an absolute value" {
    const allocator = std.testing.allocator;
    const result = (try parseXdgPicturesDir(allocator, "XDG_PICTURES_DIR=\"/mnt/photos\"\n", "/home/someone")).?;
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/mnt/photos", result);
}

test "accepts the home directory itself" {
    const allocator = std.testing.allocator;
    const result = (try parseXdgPicturesDir(allocator, "XDG_PICTURES_DIR=\"$HOME\"\n", "/home/someone")).?;
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/home/someone", result);
}

test "ignores comments and other keys" {
    const allocator = std.testing.allocator;
    const contents = "# XDG_PICTURES_DIR=\"$HOME/Wrong\"\nXDG_VIDEOS_DIR=\"$HOME/Videos\"\n";
    try std.testing.expect((try parseXdgPicturesDir(allocator, contents, "/home/someone")) == null);
}

test "an empty value is not a directory" {
    const allocator = std.testing.allocator;
    try std.testing.expect((try parseXdgPicturesDir(allocator, "XDG_PICTURES_DIR=\"\"\n", "/home/someone")) == null);
}

test "an empty file names nothing" {
    const allocator = std.testing.allocator;
    try std.testing.expect((try parseXdgPicturesDir(allocator, "", "/home/someone")) == null);
}

test "reads the pictures directory from the user-dirs file" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();
    const homeDir = try tempDirPath(allocator, tmpDir);
    defer allocator.free(homeDir);
    try tmpDir.dir.createDirPath(io, ".config");
    try tmpDir.dir.writeFile(io, .{
        .sub_path = ".config/user-dirs.dirs",
        .data = "XDG_PICTURES_DIR=\"$HOME/Bilder\"\n",
    });

    const result = (try readXdgPicturesDir(allocator, io, homeDir)).?;
    defer allocator.free(result);
    const expected = try path.join(allocator, &.{ homeDir, "Bilder" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "returns undefined rather than throwing when there is no user-dirs file" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();
    const homeDir = try tempDirPath(allocator, tmpDir);
    defer allocator.free(homeDir);

    try std.testing.expect((try readXdgPicturesDir(allocator, io, homeDir)) == null);
}

test "keeps only folders that exist" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();
    const tempDir = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempDir);
    const presentDir = try path.join(allocator, &.{ tempDir, "Pictures" });
    defer allocator.free(presentDir);
    const absentDir = try path.join(allocator, &.{ tempDir, "Nowhere" });
    defer allocator.free(absentDir);
    try tmpDir.dir.createDirPath(io, "Pictures");

    const existing = try filterExistingFolders(allocator, io, &.{ presentDir, absentDir });
    defer freePaths(allocator, existing);
    try expectPaths(&.{presentDir}, existing);
}

test "a file is not a folder" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();
    const tempDir = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempDir);
    const filePath = try path.join(allocator, &.{ tempDir, "Pictures" });
    defer allocator.free(filePath);
    try tmpDir.dir.writeFile(io, .{
        .sub_path = "Pictures",
        .data = "not a directory",
    });

    const existing = try filterExistingFolders(allocator, io, &.{filePath});
    defer freePaths(allocator, existing);
    try expectPaths(&.{}, existing);
}

test "returns an empty list rather than throwing when none exist" {
    const allocator = std.testing.allocator;
    const existing = try filterExistingFolders(allocator, io, &.{ "/definitely/not/here", "/nor/here" });
    defer freePaths(allocator, existing);
    try expectPaths(&.{}, existing);
}

test "returns only folders that exist on this machine" {
    const allocator = std.testing.allocator;
    const folders = try getDefaultPhotoFolders(allocator, io);
    defer freePaths(allocator, folders);
    for (folders) |folder| {
        const stat = try std.Io.Dir.cwd().statFile(io, folder, .{});
        try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    }
}

//
// The line is trimmed and matched with /\s*/, both of which take the Unicode spaces and line separators as
// whitespace.
//
test "treats Unicode spaces around the key and the value as whitespace" {
    const contents = "\u{00A0}XDG_PICTURES_DIR\u{3000}=\u{3000}\"$HOME/Pics\"\u{2028}\n";
    const allocator = std.testing.allocator;
    const result = (try parseXdgPicturesDir(allocator, contents, "/home/user")).?;
    defer allocator.free(result);
    const expected = try path.join(allocator, &.{ "/home/user", "Pics" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "a line that is not a quoted XDG_PICTURES_DIR assignment names nothing" {
    const allocator = std.testing.allocator;

    // No "=", a value that is not quoted, and a value whose quote is not closed at the end of the line.
    for ([_][]const u8{ "XDG_PICTURES_DIR\n", "XDG_PICTURES_DIR \"$HOME/Pics\"\n", "XDG_PICTURES_DIR=$HOME/Pics\n", "XDG_PICTURES_DIR=\"$HOME/Pics\n", "XDG_PICTURES_DIR=\n" }) |contents| {
        errdefer std.debug.print("case: {s}\n", .{contents});
        try std.testing.expect((try parseXdgPicturesDir(allocator, contents, "/home/someone")) == null);
    }
}

test "readXdgPicturesDir reports running out of memory instead of reading it as not configured" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();
    const homeDir = try tempDirPath(allocator, tmpDir);
    defer allocator.free(homeDir);
    try tmpDir.dir.createDirPath(io, ".config");
    try tmpDir.dir.writeFile(io, .{ .sub_path = ".config/user-dirs.dirs", .data = "XDG_PICTURES_DIR=\"$HOME/Bilder\"\n" });

    // Every allocation fails in turn, the read of the file among them, until one run gets through.
    var failIndex: usize = 0;
    while (true) : (failIndex += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = failIndex });
        if (readXdgPicturesDir(failing.allocator(), io, homeDir)) |picturesDir| {
            defer failing.allocator().free(picturesDir.?);
            const expected = try path.join(allocator, &.{ homeDir, "Bilder" });
            defer allocator.free(expected);
            try std.testing.expectEqualStrings(expected, picturesDir.?);
            break;
        }
        else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(failIndex > 1);
}

//
// `.` in the regular expression matches no line terminator, so a value holding one does not match and
// the search carries on to the next line.
//
test "a value holding a line terminator does not match" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try parseXdgPicturesDir(allocator, "XDG_PICTURES_DIR=\"/a\rb\"", "/home/user") == null);
    try std.testing.expect(try parseXdgPicturesDir(allocator, "XDG_PICTURES_DIR=\"/a\u{2028}b\"", "/home/user") == null);
    const result = (try parseXdgPicturesDir(allocator, "XDG_PICTURES_DIR=\"/a\u{2029}b\"\nXDG_PICTURES_DIR=\"/c\"", "/home/user")).?;
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/c", result);
}
