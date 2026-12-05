const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const cli = @import("cli-zig");
const helpers = @import("test-helpers.zig");
const directory_picker = cli.directory_picker;

//
// Creates a directory that looks like a media database (.db/files.dat).
//
fn makeDatabase(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const dir = try helpers.makeTempDir(allocator, name);
    const dbDir = try std.fs.path.join(allocator, &.{ dir, ".db" });
    defer allocator.free(dbDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, dbDir);
    const filesPath = try std.fs.path.join(allocator, &.{ dbDir, "files.dat" });
    defer allocator.free(filesPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = filesPath, .data = "x" });
    return dir;
}

test "isMediaDatabase detects files.dat or tree.dat under .db" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const database = try makeDatabase(allocator, "picker-db");
    defer allocator.free(database);
    defer std.Io.Dir.cwd().deleteTree(io, database) catch {};
    try std.testing.expect(try directory_picker.isMediaDatabase(allocator, io, database));

    const empty = try helpers.makeTempDir(allocator, "picker-empty");
    defer allocator.free(empty);
    defer std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    try std.testing.expect(!try directory_picker.isMediaDatabase(allocator, io, empty));
    const emptyDbDir = try std.fs.path.join(allocator, &.{ empty, ".db" });
    defer allocator.free(emptyDbDir);
    try std.Io.Dir.cwd().createDirPath(io, emptyDbDir);
    try std.testing.expect(!try directory_picker.isMediaDatabase(allocator, io, empty));
    const treePath = try std.fs.path.join(allocator, &.{ empty, ".db", "tree.dat" });
    defer allocator.free(treePath);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = treePath, .data = "x" });
    try std.testing.expect(try directory_picker.isMediaDatabase(allocator, io, empty));
}

test "validateExistingDatabase explains why a directory is not a database" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const database = try makeDatabase(allocator, "picker-validate");
    defer allocator.free(database);
    defer std.Io.Dir.cwd().deleteTree(io, database) catch {};
    try std.testing.expect(try directory_picker.validateExistingDatabase(allocator, io, database) == null);
    try std.testing.expectEqualStrings("Directory does not exist", (try directory_picker.validateExistingDatabase(allocator, io, "/no/such/dir/anywhere")).?);
    const parent = std.fs.path.dirname(database).?;
    _ = parent;
    const plain = try helpers.makeTempDir(allocator, "picker-plain");
    defer allocator.free(plain);
    defer std.Io.Dir.cwd().deleteTree(io, plain) catch {};
    try std.testing.expectEqualStrings("Directory is not a valid Photosphere media database", (try directory_picker.validateExistingDatabase(allocator, io, plain)).?);
}

test "getDirectoryForCommand returns the current directory when it is a database" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const database = try makeDatabase(allocator, "picker-current");
    defer allocator.free(database);
    defer std.Io.Dir.cwd().deleteTree(io, database) catch {};
    try std.testing.expectEqualStrings(database, try directory_picker.getDirectoryForCommand(allocator, io, log, .existing, true, database));

    const empty = try helpers.makeTempDir(allocator, "picker-init");
    defer allocator.free(empty);
    defer std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    try std.testing.expectEqualStrings(empty, try directory_picker.getDirectoryForCommand(allocator, io, log, .init, true, empty));
}

test "getDirectoryForCommand lets the user enter the path of a database" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try helpers.makeTempDir(allocator, "picker-full-path");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const database = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(database);
    const plain = try helpers.makeTempDir(allocator, "picker-cwd");
    defer allocator.free(plain);
    defer std.Io.Dir.cwd().deleteTree(io, plain) catch {};
    const created = try helpers.runPsiWithPromptsIn(allocator, .inherit, &.{ "init", "--db", database, "--yes" }, &.{});
    defer created.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), created.exitCode);

    // The current directory is not a database, so the options are: subdirectory, full path, cancel. The path typed is the
    // database the command goes on to open, which a command given the wrong path would not find.
    const keys = try std.mem.concat(allocator, u8, &.{ database, "\r" });
    defer allocator.free(keys);
    const result = try helpers.runPsiWithPromptsIn(allocator, .inherit, &.{ "summary", "--cwd", plain }, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = keys },
    });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Database Summary") != null);
}

test "pickDirectory creates a subdirectory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const parent = try helpers.makeTempDir(allocator, "picker-subdirectory");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};

    // `psi init` only shows the picker when its directory is not empty. The choices are subdirectory, full path, cancel.
    // An invalid name is rejected first, then the encryption question is declined.
    const occupiedPath = try std.fs.path.join(allocator, &.{ parent, "occupied" });
    defer allocator.free(occupiedPath);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = occupiedPath, .data = "x" });
    const result = try helpers.runPsiWithPromptsIn(allocator, .{ .path = parent }, &.{"init"}, &.{
        .{ .waitFor = "Select an empty directory for new media database:", .keys = "\r" },
        .{ .waitFor = "Enter name for subdirectory:", .keys = "a/b\r\x15photos\r" },
        .{ .waitFor = "Would you like to encrypt your database?", .keys = "n" },
    });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);

    // The path the picker gave back is the relative one, which is where the database was created.
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Created new media file database in ./photos\n") != null);
    const filesPath = try std.fs.path.join(allocator, &.{ parent, "photos", ".db", "files.dat" });
    defer allocator.free(filesPath);
    try std.testing.expect(@import("node-utils-zig").fs.pathExists(io, filesPath));
}

test "a command cancelled in the picker with Ctrl+C or by arrowing up to Cancel selects no directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const plain = try helpers.makeTempDir(allocator, "picker-psi-cancel");
    defer allocator.free(plain);
    defer std.Io.Dir.cwd().deleteTree(io, plain) catch {};

    // Ctrl+C at the prompt.
    const interrupted = try helpers.runPsiWithPromptsIn(allocator, .inherit, &.{ "summary", "--cwd", plain }, &.{.{ .waitFor = "Select an existing media database directory:", .keys = "\x03" }});
    defer interrupted.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, interrupted.stdout, "No directory selected") != null);
    try std.testing.expectEqual(@as(u8, 1), interrupted.exitCode);

    // Up from the first choice wraps round to the last, which is Cancel.
    const wrapped = try helpers.runPsiWithPromptsIn(allocator, .inherit, &.{ "summary", "--cwd", plain }, &.{.{ .waitFor = "Select an existing media database directory:", .keys = "\x1b[A\r" }});
    defer wrapped.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, wrapped.stdout, "No directory selected") != null);
    try std.testing.expectEqual(@as(u8, 1), wrapped.exitCode);
}

test "pickDirectory reports a failed mkdir with the message Node gives" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const parent = try helpers.makeTempDir(allocator, "picker-mkdir");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const filePath = try std.fs.path.join(allocator, &.{ parent, "afile" });
    defer allocator.free(filePath);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = filePath, .data = "x" });

    // A full path under an existing file: mkdir fails with ENOTDIR, naming the path it was given, and no directory is
    // picked.
    const keys = try std.mem.concat(allocator, u8, &.{ filePath, "/x\r" });
    defer allocator.free(keys);
    const failed = try helpers.runPsiWithPromptsIn(allocator, .inherit, &.{ "summary", "--cwd", parent }, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = keys },
    });
    defer failed.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, failed.stdout, "No directory selected") != null);
    try std.testing.expectEqual(@as(u8, 1), failed.exitCode);
    const missingPath = try std.fs.path.join(allocator, &.{ filePath, "x" });
    defer allocator.free(missingPath);
    const expected = try std.fmt.allocPrint(allocator, "Failed to create directory: ENOTDIR: not a directory, mkdir '{s}'", .{missingPath});
    defer allocator.free(expected);
    if (std.mem.indexOf(u8, failed.stdout, expected) == null) {
        std.debug.print("expected {s} in:\n{s}\n", .{ expected, failed.stdout });
        return error.TestUnexpectedResult;
    }
}
