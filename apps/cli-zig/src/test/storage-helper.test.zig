const std = @import("std");
const cli = @import("cli-zig");
const helpers = @import("test-helpers.zig");
const node_utils = @import("node-utils-zig");
const utils = @import("utils-zig");
const storage_helper = cli.storage_helper;

test "local paths never fetch S3 credentials" {
    try std.testing.expect(try storage_helper.fetchS3CredentialsForPath(std.testing.allocator, std.testing.io, "/some/local/path") == null);
    try std.testing.expect(try storage_helper.fetchS3CredentialsForPath(std.testing.allocator, std.testing.io, "fs:/data") == null);
}

test "createStorageForPath creates file storage for a local path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "storage-helper");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    var result = try storage_helper.createStorageForPath(allocator, io, tmpDir, null);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("fs", result.type);
    try result.storage.write(allocator, io, "hello.txt", null, "hi");
    try std.testing.expect(try result.storage.fileExists(allocator, io, "hello.txt"));
}

//
// Makes a database at the given directory, as far as the CLI's check for one goes: a `.db` folder holding files.dat.
//
fn makeDatabaseAt(allocator: std.mem.Allocator, io: std.Io, databaseDir: []const u8) !void {
    const dbDir = try std.fs.path.join(allocator, &.{ databaseDir, ".db" });
    defer allocator.free(dbDir);
    try std.Io.Dir.cwd().createDirPath(io, dbDir);
    const filesPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "files.dat" });
    defer allocator.free(filesPath);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = filesPath,
        .data = "",
    });
}

test "resolveDatabasePath keeps a simple name that names a database in the working directory, before the data directory's" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dataDir = try helpers.makeTempDir(allocator, "resolve-cwd");
    defer allocator.free(dataDir);
    defer std.Io.Dir.cwd().deleteTree(io, dataDir) catch {};
    // The same name in the working directory and in the data directory: the working directory's is the one opened.
    const name = std.fs.path.basename(dataDir);
    try makeDatabaseAt(allocator, io, name);
    defer std.Io.Dir.cwd().deleteTree(io, name) catch {};
    const dataDatabaseDir = try std.fs.path.join(allocator, &.{ dataDir, "dbs", name });
    defer allocator.free(dataDatabaseDir);
    try makeDatabaseAt(allocator, io, dataDatabaseDir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", dataDir);
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    try std.testing.expectEqualStrings(name, try storage_helper.resolveDatabasePath(allocator, io, name));
}

test "resolveDatabasePath does not work out the data directory for a simple name the working directory has a database of" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "resolve-cwd-only");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    const name = std.fs.path.basename(tmpDir);
    try makeDatabaseAt(allocator, io, name);
    defer std.Io.Dir.cwd().deleteTree(io, name) catch {};
    // An environment that holds no home directory and no data directory, so working the data directory out would fail the call.
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    try std.testing.expectEqualStrings(name, try storage_helper.resolveDatabasePath(allocator, io, name));
}

test "resolveDatabasePath keeps ., ./x and a relative path with folders, which mean the working directory, even when the data directory has a database there" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dataDir = try helpers.makeTempDir(allocator, "resolve-multi");
    defer allocator.free(dataDir);
    defer std.Io.Dir.cwd().deleteTree(io, dataDir) catch {};
    const fooBarDir = try std.fs.path.join(allocator, &.{ dataDir, "dbs", "foo", "bar" });
    defer allocator.free(fooBarDir);
    try makeDatabaseAt(allocator, io, fooBarDir);
    const xDir = try std.fs.path.join(allocator, &.{ dataDir, "dbs", "x" });
    defer allocator.free(xDir);
    try makeDatabaseAt(allocator, io, xDir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", dataDir);
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    try std.testing.expectEqualStrings("foo/bar", try storage_helper.resolveDatabasePath(allocator, io, "foo/bar"));
    try std.testing.expectEqualStrings("./x", try storage_helper.resolveDatabasePath(allocator, io, "./x"));
    try std.testing.expectEqualStrings(".", try storage_helper.resolveDatabasePath(allocator, io, "."));
}

test "resolveDatabasePath opens a database in the dbs directory of the data directory when the working directory has none at the path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dataDir = try helpers.makeTempDir(allocator, "resolve-data-dir");
    defer allocator.free(dataDir);
    defer std.Io.Dir.cwd().deleteTree(io, dataDir) catch {};
    const name = std.fs.path.basename(dataDir);
    const databaseDir = try std.fs.path.join(allocator, &.{ dataDir, "dbs", name });
    defer allocator.free(databaseDir);
    try makeDatabaseAt(allocator, io, databaseDir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", dataDir);
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    const resolvedDataDirPath = try storage_helper.resolveDatabasePath(allocator, io, name);
    defer allocator.free(resolvedDataDirPath);
    try std.testing.expectEqualStrings(databaseDir, resolvedDataDirPath);
}

test "resolveDatabasePath keeps a relative path that names a database in neither place, so a new one is made in the working directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dataDir = try helpers.makeTempDir(allocator, "resolve-neither");
    defer allocator.free(dataDir);
    defer std.Io.Dir.cwd().deleteTree(io, dataDir) catch {};
    const name = std.fs.path.basename(dataDir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", dataDir);
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    try std.testing.expectEqualStrings(name, try storage_helper.resolveDatabasePath(allocator, io, name));
}

test "resolveDatabasePath keeps an absolute or s3 path as it is" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);
    const cwdPath = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwdPath);
    const absolutePath = try std.fs.path.join(allocator, &.{ cwdPath, "no-such-database" });
    defer allocator.free(absolutePath);

    try std.testing.expectEqualStrings(absolutePath, try storage_helper.resolveDatabasePath(allocator, io, absolutePath));
    try std.testing.expectEqualStrings("s3:bucket/photos", try storage_helper.resolveDatabasePath(allocator, io, "s3:bucket/photos"));
}

test "resolveDatabaseTarget resolves a simple name to its directory, and a named record to its path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dataDir = try helpers.makeTempDir(allocator, "resolve-option");
    defer allocator.free(dataDir);
    defer std.Io.Dir.cwd().deleteTree(io, dataDir) catch {};
    const configDir = try std.fs.path.join(allocator, &.{ dataDir, "config" });
    defer allocator.free(configDir);
    try std.Io.Dir.cwd().createDirPath(io, configDir);
    const name = std.fs.path.basename(dataDir);
    const databaseDir = try std.fs.path.join(allocator, &.{ dataDir, "dbs", name });
    defer allocator.free(databaseDir);
    try makeDatabaseAt(allocator, io, databaseDir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", dataDir);
    try environment.put("PHOTOSPHERE_CONFIG_DIR", configDir);
    try environment.put("PHOTOSPHERE_STATE_DIR", configDir);
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    // No database record yet: the simple name is found in the data directory's dbs directory.
    const resolvedDirectory = try storage_helper.resolveDatabaseTarget(allocator, io, log, name, null);
    defer resolvedDirectory.deinit(allocator);
    try std.testing.expectEqualStrings(databaseDir, resolvedDirectory.path);
    try std.testing.expect(resolvedDirectory.keyName == null);

    // A database record named the same, in another letter case: the record's path is used.
    const toml = try std.fmt.allocPrint(allocator, "[[databases]]\nname = \"{s}\"\ndescription = \"\"\npath = \"/elsewhere\"\n", .{name});
    defer allocator.free(toml);
    const tomlPath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(tomlPath);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = tomlPath,
        .data = toml,
    });
    const upperName = try std.ascii.allocUpperString(allocator, name);
    defer allocator.free(upperName);
    const resolvedRecord = try storage_helper.resolveDatabaseTarget(allocator, io, log, upperName, null);
    defer resolvedRecord.deinit(allocator);
    try std.testing.expectEqualStrings("/elsewhere", resolvedRecord.path);
}
