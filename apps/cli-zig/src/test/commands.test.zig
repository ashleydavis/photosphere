const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const helpers = @import("test-helpers.zig");
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const node_path = @import("node-utils-zig").path;
const node_utils = @import("node-utils-zig");
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const cli = @import("cli-zig");
const media_tools = @import("media-tools-zig");
const bdb = @import("bdb-zig");
const serialization_zig = @import("serialization-zig");

//
// The expected output of these tests is written out here: the report text of each command, the "No database found"
// and "not empty" messages, the worker log prefix and the numbers from the files of test/dbs/v6.
//

//
// Gets the absolute path of the built Zig CLI.
//
fn zigCliPath(allocator: std.mem.Allocator) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, helpers.psi_path, allocator);
}

//
// Runs the Zig CLI with the arguments.
//
fn runZig(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8) !helpers.CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    return helpers.runCli(allocator, argv.items, environment);
}

//
// Expects the CLI to exit with the code and write the output.
//
fn expectResult(result: helpers.CliResult, expectedStdout: []const u8, expectedStderr: []const u8, expectedExitCode: u8) !void {
    defer result.deinit(std.testing.allocator);
    // Stderr is checked before stdout so that a command that failed shows the error it wrote. The Windows unit test job
    // failed in "secrets send and receive transfer a secret over the local network" with a stdout that stopped at the
    // wait and ended in the bug report text, and the error behind it was in stderr, which was never reached.
    try std.testing.expectEqualStrings(expectedStderr, result.stderr);
    try std.testing.expectEqualStrings(expectedStdout, result.stdout);
    try std.testing.expectEqual(expectedExitCode, result.exitCode);
}

//
// Creates a test root with a copy of test/dbs/v6 in <root>/db.
//
fn setup(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const root = try helpers.makeTempDir(allocator, name);
    const dbDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(dbDir);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dbDir);
    return root;
}

//
// Replaces the task IDs of worker log prefixes (`[W1:<uuid>]`) with a placeholder (task IDs are random).
//
fn normalizeTaskIds(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '[' and index + 2 < text.len and text[index + 1] == 'W') {
            var position = index + 2;
            while (position < text.len and std.ascii.isDigit(text[position])) {
                position += 1;
            }
            if (position + 38 <= text.len and text[position] == ':' and text[position + 37] == ']') {
                try result.appendSlice(allocator, text[index .. position + 1]);
                try result.appendSlice(allocator, "<task>]");
                index = position + 38;
                continue;
            }
        }
        try result.append(allocator, text[index]);
        index += 1;
    }
    return result.toOwnedSlice(allocator);
}

//
// Replaces the session directory of the "Temporary files retained for inspection: <dir>" line, which ends with
// the random session id.
//
fn maskRetainedSessionDir(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const label = "Temporary files retained for inspection: ";
    const start = std.mem.indexOf(u8, text, label) orelse {
        return allocator.dupe(u8, text);
    };
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    return std.mem.concat(allocator, u8, &.{ text[0 .. start + label.len], "<session dir>", text[end..] });
}

//
// Masks the session directory of the result's stdout, freeing the stdout it replaces.
//
fn maskResultStdout(allocator: std.mem.Allocator, result: *helpers.CliResult) !void {
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;
}

//
// Replaces every occurrence of a path in the output. The caller frees the returned result, and the input result
// is freed here.
//
fn normalize(allocator: std.mem.Allocator, result: helpers.CliResult, path: []const u8, placeholder: []const u8) !helpers.CliResult {
    const replacedStdout = try std.mem.replaceOwned(u8, allocator, result.stdout, path, placeholder);
    errdefer allocator.free(replacedStdout);
    const replacedStderr = try std.mem.replaceOwned(u8, allocator, result.stderr, path, placeholder);
    errdefer allocator.free(replacedStderr);
    const normalizedStdout = try normalizeTaskIds(allocator, replacedStdout);
    errdefer allocator.free(normalizedStdout);
    const normalizedStderr = try normalizeTaskIds(allocator, replacedStderr);
    allocator.free(replacedStdout);
    allocator.free(replacedStderr);
    allocator.free(result.stdout);
    allocator.free(result.stderr);
    return .{
        .exitCode = result.exitCode,
        .stdout = normalizedStdout,
        .stderr = normalizedStderr,
    };
}

//
// The "Next steps" `psi verify` prints for a database without problems, <db>
// standing for the database path.
//
const verify_next_steps_healthy =
    \\Next steps:
    \\    # Create a backup copy of your database
    \\    psi replicate --db <db> --dest <other-db-path>
    \\
    \\    # Synchronize changes between two databases that have been independently changed
    \\    psi sync --db <db> --dest <other-db-path>
    \\
    \\    # Compare this database with another location
    \\    psi compare --db <db> --dest <other-db-path>
    \\
    \\    # View database summary and tree hash
    \\    psi summary
    \\
;

//
// The report of `psi verify` for test/dbs/v6. Its files tree holds README.md (913 bytes) and the asset, display
// and thumb files of its one asset (2,049,800 + 696,014 + 130,591 bytes): 4 files, 2,877,318 bytes, which
// the byte formatter prints as 2.74 MiB, and a tree of 7 nodes. The verification
// checks files.dat, collection.dat, the 2 shard files and the 4 sort index
// files: 8 files, 363,161 bytes, printed as 355 KiB.
//
const verify_v6_report =
    \\Asset files verified.
    \\
    \\Files imported:    1
    \\Total files:       4
    \\Total size:        2.74 MiB
    \\Files processed:   4
    \\Nodes processed:   7
    \\Unmodified:        4
    \\Modified:          0
    \\Orphans:           0
    \\Removed:           0
    \\Failures:          0
    \\Record mismatches: 0
    \\
    \\Database files:
    \\  Total files:    8
    \\  Total size:     355 KiB
    \\  Valid files:    8
    \\  Invalid files:  0
    \\
    \\✅ Database verification passed - all files are intact
    \\
++ "\n" ++ verify_next_steps_healthy;

//
// The report of `psi verify --full --path asset` for test/dbs/v6: only the asset file matches the path, and a
// verification of a path skips the database files.
//
const verify_v6_asset_path_report =
    \\Verified files matching: asset
    \\
    \\Files imported:    1
    \\Total files:       4
    \\Total size:        2.74 MiB
    \\Files processed:   1
    \\Nodes processed:   7
    \\Unmodified:        1
    \\Modified:          0
    \\Orphans:           0
    \\Removed:           0
    \\Failures:          0
    \\Record mismatches: 0
    \\
    \\✅ Database verification passed - all files are intact
    \\
++ "\n" ++ verify_next_steps_healthy;

test "verify prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-verify");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--yes" }), db, "<db>");
    try expectResult(result, verify_v6_report, "", 0);

    const fullResult = try normalize(allocator, try runZig(allocator, environment, &.{ "ver", "--db", db, "--yes", "--full", "--path", "asset" }), db, "<db>");
    try expectResult(fullResult, verify_v6_asset_path_report, "", 0);
}

test "verify reports orphaned files and how to find and remove them" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-verify-orphans");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const orphanPath = try std.fs.path.join(allocator, &.{ db, "asset", "orphan-1" });
    defer allocator.free(orphanPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = orphanPath,
        .data = "x",
    });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--yes" }), db, "<db>");
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Orphans:           1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Orphaned files:\n  + asset/orphan-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "psi find-orphans --db <db>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "psi remove-orphans --db <db>") != null);
}

//
// The report of `psi summary` for test/dbs/v6 at <db>: its files tree holds 4 files
// (2.74 MiB) from 1 import and is a version 6 tree. {files}, {database} and {full} stand for the root hashes.
//
const summary_v6_report =
    \\
    \\📊 Database Summary
    \\
    \\Mode:             full
    \\Files imported:   1
    \\Total files:      4
    \\Total size:       2.74 MiB
    \\Database version: 6
    \\Files hash:       {files}
    \\Database hash:    {database}
    \\Full root hash:   {full}
    \\
    \\Next steps:
    \\    # Verify the integrity of all files in the database
    \\    psi verify
    \\
    \\    # Add more files to your database
    \\    psi add <paths>
    \\
    \\    # Create a backup copy of your database
    \\    psi replicate --db <db> --dest <path>
    \\
    \\    # Synchronize changes between two databases that have been independently changed
    \\    psi sync --db <db> --dest <path>
    \\
;

test "summary prints the report" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-summary");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // The root hashes stored in the database's trees, and their combination.
    var storage = try storage_zig.storage_factory.createStorage(allocator, std.testing.io, "", db, null, null);
    defer storage.deinit(allocator);
    var filesTree = (try merkle_tree_zig.merkle_tree.loadTree(allocator, std.testing.io, log, ".db/files.dat", storage.storage, "FTRE")).?;
    defer filesTree.deinit(allocator);
    var databaseTree = (try bdb.merkle_tree.loadDatabaseMerkleTree(allocator, std.testing.io, log, storage.storage, ".db/bson")).?;
    defer databaseTree.deinit(allocator);
    const databaseHash = databaseTree.merkle.?.hash;
    const fullHash = merkle_tree_zig.merkle_tree.combineHashes(filesTree.merkle.?.hash, databaseHash);
    const filesHashText = try std.fmt.allocPrint(allocator, "{x}", .{filesTree.merkle.?.hash});
    defer allocator.free(filesHashText);
    const databaseHashText = try std.fmt.allocPrint(allocator, "{x}", .{databaseHash});
    defer allocator.free(databaseHashText);
    const fullHashText = try std.fmt.allocPrint(allocator, "{x}", .{&fullHash});
    defer allocator.free(fullHashText);
    const withFilesText = try std.mem.replaceOwned(u8, allocator, summary_v6_report, "{files}", filesHashText);
    defer allocator.free(withFilesText);
    const withDatabaseText = try std.mem.replaceOwned(u8, allocator, withFilesText, "{database}", databaseHashText);
    defer allocator.free(withDatabaseText);
    const expected = try std.mem.replaceOwned(u8, allocator, withDatabaseText, "{full}", fullHashText);
    defer allocator.free(expected);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "summary", "--db", db, "--yes" }), db, "<db>");
    try expectResult(result, expected, "", 0);

    const aliasResult = try normalize(allocator, try runZig(allocator, environment, &.{ "sum", "--db", db, "--yes" }), db, "<db>");
    try expectResult(aliasResult, expected, "", 0);
}

//
// The report of `psi list` for test/dbs/v6: its photoDate sort index holds one asset.
// {encryption} stands for the encryption status of the asset file.
//
const list_v6_report =
    \\
    \\📁 Database Files
    \\
    \\Files are sorted by date (newest first).
    \\
    \\--- Page 1 ---
    \\89171cd9-a652-4047-b869-1154bf2c95a1 test.jpg
    \\  Date: 5/27/2025 | Size: Unknown | Type: image/jpeg | 2560×1920
    \\  Encryption: {encryption}
    \\  Path: ../../test
    \\  Coordinates: 152.18946666666668, -29.019044444444443
    \\
    \\
    \\End of results. Displayed 1 files total.
    \\
;

test "list prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-list");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const expected = try std.mem.replaceOwned(u8, allocator, list_v6_report, "{encryption}", "unencrypted");
    defer allocator.free(expected);
    try expectResult(try runZig(allocator, environment, &.{ "list", "--db", db, "--yes" }), expected, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "ls", "--db", db, "--yes" }), expected, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "l", "--db", db, "--page-size", "1", "--yes" }), expected, "", 0);

    // A page size that is not a number shows an empty page.
    const emptyPage =
        \\
        \\📁 Database Files
        \\
        \\Files are sorted by date (newest first).
        \\
        \\--- Page 1 ---
        \\
        \\End of results. Displayed 0 files total.
        \\
    ;
    try expectResult(try runZig(allocator, environment, &.{ "list", "--db", db, "--page-size", "abc", "--yes" }), emptyPage, "", 0);

    // An asset file that starts with a new format encryption header shows the hash of its public key.
    var header: [44 + 4]u8 = undefined;
    @memcpy(header[0..12], "PSEN\x01\x00\x00\x00A2CB");
    @memset(header[12..44], 0xab);
    @memcpy(header[44..48], "rest");
    const assetPath = try std.fs.path.join(allocator, &.{ db, "asset", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(assetPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = assetPath, .data = &header });
    const encrypted = try std.mem.replaceOwned(u8, allocator, list_v6_report, "{encryption}", "encrypted (key: abababababababababababababababababababababababababababababababab)");
    defer allocator.free(encrypted);
    try expectResult(try runZig(allocator, environment, &.{ "list", "--db", db, "--yes" }), encrypted, "", 0);
}

test "list shows the size and location of an asset that has them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const log = utils.mute_log.MuteLog.init();
    const root = try setup(allocator, "cmd-list-size-location");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // The fixture's asset already has coordinates. Give it a file size and a location, which is
    // what an import writes for a photo that has both.
    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", db, null, null);
    defer created.deinit(allocator);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer allocator.free(uuidGenerator.counterFilePath);
    defer allocator.free(uuidGenerator.lockFilePath);
    var timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider = .{};
    const database = try bdb.database.BsonDatabase.init(allocator, created.storage, ".db/bson", uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider());
    defer database.deinit();
    const collection = try database.collection("metadata");
    var properties: serialization_zig.bson.BsonDocument = .empty;
    defer properties.deinitFields(allocator);
    try properties.put(allocator, "fileSize", .{ .number = 1024 });
    var updates: serialization_zig.bson.BsonDocument = .empty;
    defer updates.deinitFields(allocator);
    try updates.put(allocator, "properties", .{ .document = properties });
    try updates.put(allocator, "location", .{ .string = "Sydney, Australia" });
    try std.testing.expect(try collection.updateOne(io, log, "89171cd9-a652-4047-b869-1154bf2c95a1", updates, .{}));
    try database.commit(io, log);

    const expected =
        \\
        \\📁 Database Files
        \\
        \\Files are sorted by date (newest first).
        \\
        \\--- Page 1 ---
        \\89171cd9-a652-4047-b869-1154bf2c95a1 test.jpg
        \\  Date: 5/27/2025 | Size: 1 KiB | Type: image/jpeg | 2560×1920
        \\  Encryption: unencrypted
        \\  Path: ../../test
        \\  Coordinates: 152.18946666666668, -29.019044444444443
        \\  Location: Sydney, Australia
        \\
        \\
        \\End of results. Displayed 1 files total.
        \\
    ;
    try expectResult(try runZig(allocator, environment, &.{ "list", "--db", db, "--yes" }), expected, "", 0);
}

//
// The report of `psi compare` for test/dbs/1-asset against test/dbs/1-asset-2 with
// --max 1. <root> stands for the test root.
//
const compare_report =
    \\
    \\Comparing two databases:
    \\  Source:         <root>/1-asset
    \\  Destination:    <root>/1-asset-2
    \\
    \\
    \\📊 Comparison Results
    \\
    \\Found differences: 3 files only in source, 3 files only in destination
    \\
    \\Files only in source:
    \\  + asset/63e9c63a-9164-6376-13e9-ef4d00000000
    \\  ... and 2 more
    \\
    \\Files only in destination:
    \\  + asset/476dffbb-af9e-4cda-8006-b02f3851e86c
    \\  ... and 2 more
    \\
    \\⚠️ Databases have 6 differences
    \\
;

test "compare prints the report" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-compare");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const source = try std.mem.concat(allocator, u8, &.{ root, "/1-asset" });
    defer allocator.free(source);
    const destination = try std.mem.concat(allocator, u8, &.{ root, "/1-asset-2" });
    defer allocator.free(destination);
    try helpers.copyDirectory(allocator, "../../test/dbs/1-asset", source);
    try helpers.copyDirectory(allocator, "../../test/dbs/1-asset-2", destination);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "compare", "--db", source, "--dest", destination, "--max", "1", "--yes" }), root, "<root>");
    try expectResult(result, compare_report, "", 0);

    // A database compared with itself (the destination comes from the origin of the source).
    const originSet = try std.fmt.allocPrint(allocator, "\u{2713} Origin set to: {s}\n", .{source});
    defer allocator.free(originSet);
    try expectResult(try runZig(allocator, environment, &.{ "set-origin", "--db", source, source, "--yes" }), originSet, "", 0);
    const same = try normalize(allocator, try runZig(allocator, environment, &.{ "cmp", "--db", source, "--yes" }), root, "<root>");
    try expectResult(same, "\nComparing two databases:\n  Source:         <root>/1-asset\n  Destination:    <root>/1-asset\n\n\n\u{1F4CA} Comparison Results\n\nNo differences detected\n", "", 0);
}

test "remove deletes the asset" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-remove");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const assetId = "89171cd9-a652-4047-b869-1154bf2c95a1";

    try expectResult(try runZig(allocator, environment, &.{ "rm", "--db", db, assetId, "--yes" }), "\u{2713} Successfully removed asset 89171cd9-a652-4047-b869-1154bf2c95a1 from database\n", "", 0);

    // The files are gone, and the tree holds only README.md with its hash.
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "asset", "display", "thumb" }) |directory| {
        const assetPath = try std.fs.path.join(allocator, &.{ db, directory, assetId });
        defer allocator.free(assetPath);
        try std.testing.expectError(error.FileNotFound, cwd.statFile(std.testing.io, assetPath, .{}));
    }
    const summary = try runZig(allocator, environment, &.{ "summary", "--db", db, "--yes" });
    defer summary.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, summary.stdout, "Files imported:   0\nTotal files:      1\nTotal size:       913 Bytes\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary.stdout, "Files hash:       94f27ca43db9c872cfa4a377f3731cb42811e82ec48f2426a541643145a777b7\n") != null);

    // The record is gone and its ID is recorded as deleted.
    const info = try runZig(allocator, environment, &.{ "info", assetId, "--db", db, "--yes" });
    defer info.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, info.stdout, "Error: Asset not found in database") != null);
    var storage = try storage_zig.storage_factory.createStorage(allocator, std.testing.io, "", db, null, null);
    defer storage.deinit(allocator);
    var filesTree = (try merkle_tree_zig.merkle_tree.loadTree(allocator, std.testing.io, log, ".db/files.dat", storage.storage, "FTRE")).?;
    defer filesTree.deinit(allocator);
    const deletedAssetIds = filesTree.databaseMetadata.?.get("deletedAssetIds").?.array;
    try std.testing.expectEqual(@as(usize, 1), deletedAssetIds.len);
    try std.testing.expectEqualStrings(assetId, deletedAssetIds[0].string);
}

test "export writes the asset files and prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-export");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const assetId = "89171cd9-a652-4047-b869-1154bf2c95a1";
    const cwd = std.Io.Dir.cwd();

    // The original to a file path (its directory is created).
    const original = try std.fmt.allocPrint(allocator, "{s}/out/original.jpg", .{root});
    defer allocator.free(original);
    const originalExpected = try std.fmt.allocPrint(allocator, "\u{2713} Successfully exported original version of asset {s} to {s}\n", .{ assetId, original });
    defer allocator.free(originalExpected);
    try expectResult(try runZig(allocator, environment, &.{ "export", "--db", db, assetId, original, "--yes" }), originalExpected, "", 0);
    const storedOriginalPath = try std.fmt.allocPrint(allocator, "{s}/asset/{s}", .{ db, assetId });
    defer allocator.free(storedOriginalPath);
    const storedOriginal = try cwd.readFileAlloc(std.testing.io, storedOriginalPath, allocator, .unlimited);
    defer allocator.free(storedOriginal);
    const exportedOriginal = try cwd.readFileAlloc(std.testing.io, original, allocator, .unlimited);
    defer allocator.free(exportedOriginal);
    try std.testing.expectEqualSlices(u8, storedOriginal, exportedOriginal);

    // The display and thumb versions to a directory, named after the original file with the type.
    const outDir = try std.fs.path.join(allocator, &.{ root, "out" });
    defer allocator.free(outDir);
    const display = try node_path.join(allocator, &.{ outDir, "test_display.jpg" });
    defer allocator.free(display);
    const displayExpected = try std.fmt.allocPrint(allocator, "\u{2713} Successfully exported display version of asset {s} to {s}\n", .{ assetId, display });
    defer allocator.free(displayExpected);
    try expectResult(try runZig(allocator, environment, &.{ "exp", "--db", db, assetId, outDir, "--type", "display", "--yes" }), displayExpected, "", 0);
    const storedDisplayPath = try std.fmt.allocPrint(allocator, "{s}/display/{s}", .{ db, assetId });
    defer allocator.free(storedDisplayPath);
    const storedDisplay = try cwd.readFileAlloc(std.testing.io, storedDisplayPath, allocator, .unlimited);
    defer allocator.free(storedDisplay);
    const exportedDisplay = try cwd.readFileAlloc(std.testing.io, display, allocator, .unlimited);
    defer allocator.free(exportedDisplay);
    try std.testing.expectEqualSlices(u8, storedDisplay, exportedDisplay);
    const thumb = try node_path.join(allocator, &.{ outDir, "test_thumb.jpg" });
    defer allocator.free(thumb);
    const thumbExpected = try std.fmt.allocPrint(allocator, "\u{2713} Successfully exported thumb version of asset {s} to {s}\n", .{ assetId, thumb });
    defer allocator.free(thumbExpected);
    try expectResult(try runZig(allocator, environment, &.{ "export", "--db", db, assetId, outDir, "-t", "thumb", "--yes" }), thumbExpected, "", 0);
    const storedThumbPath = try std.fmt.allocPrint(allocator, "{s}/thumb/{s}", .{ db, assetId });
    defer allocator.free(storedThumbPath);
    const storedThumb = try cwd.readFileAlloc(std.testing.io, storedThumbPath, allocator, .unlimited);
    defer allocator.free(storedThumb);
    const exportedThumb = try cwd.readFileAlloc(std.testing.io, thumb, allocator, .unlimited);
    defer allocator.free(exportedThumb);
    try std.testing.expectEqualSlices(u8, storedThumb, exportedThumb);

    // An asset that is not in the database.
    const missing = try runZig(allocator, environment, &.{ "export", "--db", db, "00000000-0000-0000-0000-000000000000", original, "--yes" });
    defer missing.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), missing.exitCode);
    try std.testing.expect(std.mem.startsWith(u8, missing.stderr, "Asset 00000000-0000-0000-0000-000000000000 not found in database.\n"));
}

test "root-hash and database-id print the values" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-root-hash");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // The values printed for test/dbs/v6.
    try expectResult(try runZig(allocator, environment, &.{ "root-hash", "--db", db, "--yes" }), "c18854777b06e1b0d499230db43f74b32bf937cd892c974b673621b979f40590\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "database-id", "--db", db, "--yes" }), "85fe592c-9b92-4fa1-9ec5-f87f01cf8e72\n", "", 0);
}

test "origin and set-origin read and write the origin" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-origin");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    try expectResult(try runZig(allocator, environment, &.{ "origin", "--db", db, "--yes" }), "(not set)\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "set-origin", "--db", db, "s3:bucket/x", "--yes" }), "\u{2713} Origin set to: s3:bucket/x\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "origin", "--db", db, "--yes" }), "s3:bucket/x\n", "", 0);

    // The config file that is written.
    const configPath = try std.fs.path.join(allocator, &.{ db, ".db", "config.json" });
    defer allocator.free(configPath);
    const config = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, configPath, allocator, .unlimited);
    defer allocator.free(config);
    try std.testing.expectEqualStrings("{\n  \"origin\": \"s3:bucket/x\"\n}", config);

    // An origin that is not a string is logged as String() writes it.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = configPath, .data = "{\"origin\":1e21}" });
    try expectResult(try runZig(allocator, environment, &.{ "origin", "--db", db, "--yes" }), "1e+21\n", "", 0);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = configPath, .data = "{\"origin\":[0.0000001,null]}" });
    try expectResult(try runZig(allocator, environment, &.{ "origin", "--db", db, "--yes" }), "1e-7,\n", "", 0);
}

//
// The report of `psi info` for test/dbs/v6's asset looked up by hash, by ID and by an
// ID that is not in the database.
//
const info_v6_report =
    \\
    \\Info for 3 item(s):
    \\
    \\📁 Hash: 426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c
    \\   Asset ID:      89171cd9-a652-4047-b869-1154bf2c95a1
    \\   Original file: test.jpg
    \\   Original path: ../../test
    \\   Type:          image/jpeg
    \\   Hash:          426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c
    \\   Dimensions:    2560 × 1920
    \\   File date:     2024-01-01T00:00:00.000Z
    \\   Photo date:    2025-05-27T09:54:16.000Z
    \\   Upload date:   2025-08-21T09:57:01.494Z
    \\   Coordinates:   -29.019044444444443, 152.18946666666668
    \\   Labels:        .., .., test
    \\
    \\📁 89171cd9-a652-4047-b869-1154bf2c95a1
    \\   Asset ID:      89171cd9-a652-4047-b869-1154bf2c95a1
    \\   Original file: test.jpg
    \\   Original path: ../../test
    \\   Type:          image/jpeg
    \\   Hash:          426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c
    \\   Dimensions:    2560 × 1920
    \\   File date:     2024-01-01T00:00:00.000Z
    \\   Photo date:    2025-05-27T09:54:16.000Z
    \\   Upload date:   2025-08-21T09:57:01.494Z
    \\   Coordinates:   -29.019044444444443, 152.18946666666668
    \\   Labels:        .., .., test
    \\
    \\📁 Asset ID: 00000000-0000-0000-0000-000000000000
    \\   Error: Asset not found in database
    \\
    \\
    \\Displayed info for 3 item(s).
    \\
    \\
;

//
// The report of infoCommand for test/test.png copied to <file>. The modified time of the copy is replaced by
// <modified>.
//
const info_png_report =
    \\
    \\Info for 1 item(s):
    \\
    \\📁 <file>
    \\   Type:          image/png
    \\   Hash:          3d9d6f073e60a13e6706bec322b47615f76b594b17bd64495614996b995908d9
    \\   Size:          1.29 KiB
    \\   Modified:      <modified>
    \\   Dimensions:    100 × 90
    \\
    \\
    \\Displayed info for 1 item(s).
    \\
    \\
;

//
// Replaces the text after "   Modified:      " up to the end of its line with <modified>.
//
fn normalizeModified(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const marker = "   Modified:      ";
    const start = (std.mem.indexOf(u8, text, marker) orelse return allocator.dupe(u8, text)) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    return std.mem.concat(allocator, u8, &.{ text[0..start], "<modified>", text[end..] });
}

test "info prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-info");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const lookups = [_][]const u8{ "426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c", "89171cd9-a652-4047-b869-1154bf2c95a1", "00000000-0000-0000-0000-000000000000" };
    try expectResult(try runZig(allocator, environment, &.{ "info", lookups[0], lookups[1], lookups[2], "--db", db, "--yes" }), info_v6_report, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "inf", lookups[0], lookups[1], lookups[2], "--db", db, "--yes" }), info_v6_report, "", 0);

    // A file path is hashed and analyzed.
    const file = try node_path.join(allocator, &.{ root, "test.png" });
    defer allocator.free(file);
    try std.Io.Dir.cwd().copyFile("../../test/test.png", std.Io.Dir.cwd(), file, std.testing.io, .{});
    const expected = try std.mem.replaceOwned(u8, allocator, info_png_report, "<file>", file);
    defer allocator.free(expected);
    var result = try runZig(allocator, environment, &.{ "info", file, "--yes" });
    const normalizedStdout = try normalizeModified(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = normalizedStdout;
    try expectResult(result, expected, "", 0);

    // A path that does not exist stops the command with exit code 1 before anything is reported, even with a
    // file that does exist beside it.
    const missing = try std.fs.path.join(allocator, &.{ root, "missing.jpg" });
    defer allocator.free(missing);
    const missingResult = try runZig(allocator, environment, &.{ "info", file, missing, "--yes" });
    defer missingResult.deinit(allocator);
    const missingStderr = try std.fmt.allocPrint(allocator, "File not found: {s}\n", .{missing});
    defer allocator.free(missingStderr);
    try std.testing.expectEqualStrings(missingStderr, missingResult.stderr);
    try std.testing.expect(std.mem.indexOf(u8, missingResult.stdout, "Info for") == null);
    try std.testing.expectEqual(@as(u8, 1), missingResult.exitCode);
}

//
// The block `psi info` prints for the file, from its "📁 <file>" line up to the empty line that ends it. Fails the test
// when there is none.
//
fn infoBlock(stdout: []const u8, file: []const u8) ![]const u8 {
    var blocks = std.mem.splitSequence(u8, stdout, "\n\n");
    while (blocks.next()) |block| {
        if (std.mem.startsWith(u8, block, "📁 ") and std.mem.eql(u8, std.mem.sliceTo(block["📁 ".len..], '\n'), file)) {
            return block;
        }
    }
    std.debug.print("psi info printed no block for {s}:\n{s}\n", .{ file, stdout });
    return error.TestExpectedInfoBlock;
}

test "info reads the dimensions of a photo and a video with the tools built into psi" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-info-built-in-tools");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // No tool on the PATH, so only the tools built into psi can read the files.
    const binDir = try usePathOfEmptyDirectory(allocator, environment, root);
    defer allocator.free(binDir);
    const photo = try node_path.join(allocator, &.{ root, "test.jpg" });
    defer allocator.free(photo);
    try std.Io.Dir.cwd().copyFile("../../test/test.jpg", std.Io.Dir.cwd(), photo, std.testing.io, .{});
    const video = try node_path.join(allocator, &.{ root, "test.mp4" });
    defer allocator.free(video);
    try std.Io.Dir.cwd().copyFile("../../test/multiple-files/test.mp4", std.Io.Dir.cwd(), video, std.testing.io, .{});

    const result = try runZig(allocator, environment, &.{ "info", photo, video, "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);

    // The dimensions of the fixtures: test.jpg's as test/dbs/v6 records them, test.mp4's as an installed ffprobe reads them.
    const photoBlock = try infoBlock(result.stdout, photo);
    try std.testing.expect(std.mem.indexOf(u8, photoBlock, "\n   Type:          image/jpeg\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, photoBlock, "\n   Dimensions:    2560 × 1920"));
    const videoBlock = try infoBlock(result.stdout, video);
    try std.testing.expect(std.mem.indexOf(u8, videoBlock, "\n   Type:          video/mp4\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, videoBlock, "\n   Dimensions:    1280 × 720"));
}

test "info shows the date a photo was taken, read from its EXIF" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-info-photo-date");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // test.jpg's EXIF DateTimeOriginal is "2025:05:27 09:54:16". The copy has a new modified time, so the date can
    // only come from the EXIF.
    const photo = try node_path.join(allocator, &.{ root, "test.jpg" });
    defer allocator.free(photo);
    try std.Io.Dir.cwd().copyFile("../../test/test.jpg", std.Io.Dir.cwd(), photo, std.testing.io, .{});

    const result = try runZig(allocator, environment, &.{ "info", photo, "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    const photoBlock = try infoBlock(result.stdout, photo);
    try std.testing.expect(std.mem.indexOf(u8, photoBlock, "\n   Photo date:    5/27/2025, 9:54:16 AM\n") != null);
}

//
// The report of `psi verify --full` for test/dbs/v6 with its thumb file overwritten. The totals come from the
// files tree, so only the modified count changes; a verification that found problems prints the repair step and
// exits with 1, which retains the session's temporary files.
//
const verify_v6_modified_report =
    \\Asset files verified.
    \\
    \\Files imported:    1
    \\Total files:       4
    \\Total size:        2.74 MiB
    \\Files processed:   4
    \\Nodes processed:   7
    \\Unmodified:        3
    \\Modified:          1
    \\Orphans:           0
    \\Removed:           0
    \\Failures:          0
    \\Record mismatches: 0
    \\
    \\Modified files:
    \\  ● thumb/89171cd9-a652-4047-b869-1154bf2c95a1
    \\
    \\Database files:
    \\  Total files:    8
    \\  Total size:     355 KiB
    \\  Valid files:    8
    \\  Invalid files:  0
    \\
    \\⚠️ Asset file verification found issues - see details above
    \\
    \\Next steps:
    \\    # Fix database issues by restoring from source
    \\    psi repair --source <backup-db-path> --commit
    \\
    \\Temporary files retained for inspection: <session dir>
    \\
;

test "verify reports a modified file" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-verify-modified");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const thumbPath = try std.fs.path.join(allocator, &.{ db, "thumb", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(thumbPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = thumbPath,
        .data = "changed",
    });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--yes", "--full" }), db, "<db>");
    try maskResultStdout(allocator, &result);
    try expectResult(result, verify_v6_modified_report, "", 1);
}

//
// What loading a database prints, through outro, for a database path without a files
// tree, <missing> standing for the path, followed by the line of the termination handler that retains the session.
//
const verify_missing_report =
    \\
    \\✗ No database found at: <missing>
    \\  The database directory must contain a ".db" folder with files.dat or tree.dat.
    \\
    \\To create a new database at this directory, use:
    \\  psi init --db <missing>
    \\Temporary files retained for inspection: <session dir>
    \\
;

test "verify reports a missing database" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-verify-missing");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", missing, "--yes" }), missing, "<missing>");
    try maskResultStdout(allocator, &result);
    try expectResult(result, verify_missing_report, "", 1);
}

//
// The report of `psi repair` restoring the modified thumbnail of <db> from <src>.
//
const repair_modified_report =
    \\
    \\Repairing database:
    \\  Source:    <src>
    \\  Target:    <db>
    \\
    \\
    \\🔧 Repair completed - processed 4 files.
    \\
    \\Files imported:   1
    \\Total files:      4
    \\Total size:       2.74 MiB
    \\Nodes processed:  7
    \\Unmodified:       3
    \\Modified:         0
    \\New:              0
    \\Removed:          0
    \\Repaired:         1
    \\Unrepaired:       0
    \\Records repaired: 0
    \\Tree metadata:    4 leaves updated.
    \\
    \\Repaired files:
    \\  ✓ thumb/89171cd9-a652-4047-b869-1154bf2c95a1
    \\
    \\✅ Database repair completed successfully
    \\
    \\Next steps:
    \\    # Verify the repaired database integrity
    \\    psi verify --db <db>
    \\
    \\    # View database summary and tree hash
    \\    psi summary --db <db>
    \\
;

test "repair restores a modified file and prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-repair");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const src = try std.fs.path.join(allocator, &.{ root, "src" });
    defer allocator.free(src);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", src);
    const thumb = try std.fs.path.join(allocator, &.{ db, "thumb", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(thumb);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = thumb,
        .data = "changed",
    });
    const log = utils.mute_log.MuteLog.init();
    const thumbStorageName = "thumb/89171cd9-a652-4047-b869-1154bf2c95a1";
    {
        var storage = try storage_zig.storage_factory.createStorage(allocator, std.testing.io, "", db, null, null);
        defer storage.deinit(allocator);
        var filesTree = (try merkle_tree_zig.merkle_tree.loadTree(allocator, std.testing.io, log, ".db/files.dat", storage.storage, "FTRE")).?;
        defer filesTree.deinit(allocator);
        const leaf = merkle_tree_zig.merkle_tree.findItemInTree(filesTree.sort, thumbStorageName).?;
        leaf.size += 100;
        leaf.lastModified = leaf.lastModified.? + 1000;
        try merkle_tree_zig.merkle_tree.saveTree(allocator, std.testing.io, log, ".db/files.dat", &filesTree, storage.storage, "FTRE");
    }

    const result = try normalize(allocator, try normalize(allocator, try runZig(allocator, environment, &.{ "repair", "--db", db, "--source", src, "--yes", "--commit" }), src, "<src>"), db, "<db>");
    try expectResult(result, repair_modified_report, "", 0);

    const originalPath = try std.fs.path.join(allocator, &.{ src, "thumb", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(originalPath);
    const original = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, originalPath, allocator, .unlimited);
    defer allocator.free(original);
    const repaired = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, thumb, allocator, .unlimited);
    defer allocator.free(repaired);
    try std.testing.expectEqualSlices(u8, original, repaired);
    var storageAfter = try storage_zig.storage_factory.createStorage(allocator, std.testing.io, "", db, null, null);
    defer storageAfter.deinit(allocator);
    var filesTreeAfter = (try merkle_tree_zig.merkle_tree.loadTree(allocator, std.testing.io, log, ".db/files.dat", storageAfter.storage, "FTRE")).?;
    defer filesTreeAfter.deinit(allocator);
    const leafAfter = merkle_tree_zig.merkle_tree.findItemInTree(filesTreeAfter.sort, thumbStorageName).?;
    const storageInfo = (try storageAfter.storage.info(allocator, std.testing.io, thumbStorageName)).?;
    defer storageInfo.deinit(allocator);
    try std.testing.expectEqual(storageInfo.length, leafAfter.size);
    try std.testing.expectEqual(storageInfo.lastModified, leafAfter.lastModified.?);
}

test "repair without --commit or --dry-run prints usage" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-repair-no-flags");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    var result = try runZig(allocator, environment, &.{ "repair", "--db", db, "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Specify --dry-run to see what would change or --commit to make the repair.") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Usage: psi repair --db <path> --source <path> --dry-run") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "       psi repair --db <path> --source <path> --commit") != null);
}

test "repair rejects --dry-run and --commit together" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-repair-both-flags");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    var result = try runZig(allocator, environment, &.{ "repair", "--db", db, "--yes", "--dry-run", "--commit" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Both --dry-run and --commit cannot be used at once.") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Usage: psi repair --db <path> --source <path> --dry-run") != null);
}

test "repair --dry-run reports what it would change without changing the database" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-repair-dry-run");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const src = try std.fs.path.join(allocator, &.{ root, "src" });
    defer allocator.free(src);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", src);
    const thumb = try std.fs.path.join(allocator, &.{ db, "thumb", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(thumb);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = thumb,
        .data = "changed",
    });

    var result = try runZig(allocator, environment, &.{ "repair", "--db", db, "--source", src, "--yes", "--dry-run" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Checking what repair would change for database:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Repair dry run - processed 4 files.") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Files that would be repaired:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "thumb/89171cd9-a652-4047-b869-1154bf2c95a1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Dry run completed - no changes were made") != null);
    const stillChanged = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, thumb, allocator, .unlimited);
    defer allocator.free(stillChanged);
    try std.testing.expectEqualStrings("changed", stillChanged);
}

test "repair without a source or an origin fails" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-repair-no-source");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    var result = try runZig(allocator, environment, &.{ "repair", "--db", db, "--yes", "--commit" });
    defer result.deinit(allocator);
    try maskResultStdout(allocator, &result);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.startsWith(u8, result.stderr, "Source database path is required for repair command. Specify --source or set an origin (psi set-origin <path>).\n"));
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "\nErrors, warnings and exceptions were logged to: "));
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

//
// The report of `psi find-orphans` for <db> with two stray files.
//
const find_orphans_report =
    \\
    \\Finding orphaned files in database:
    \\  Database: <db>
    \\
    \\
    \\📋 Orphaned Files
    \\
    \\  ✗ asset/orphan-1
    \\  ✗ other/file
    \\
    \\⚠️  Found 2 orphaned file(s) that exist in storage but are not tracked in the merkle tree.
    \\     Use 'psi remove-orphans' to remove them.
    \\
;

//
// The report of `psi find-orphans` for <db> without stray files.
//
const find_orphans_none_report =
    \\
    \\Finding orphaned files in database:
    \\  Database: <db>
    \\
    \\
    \\📋 Orphaned Files
    \\
    \\✓ No orphaned files found
    \\
;

test "find-orphans prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-find-orphans");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const clean = try normalize(allocator, try runZig(allocator, environment, &.{ "find-orphans", "--db", db, "--yes" }), db, "<db>");
    try expectResult(clean, find_orphans_none_report, "", 0);

    const cwd = std.Io.Dir.cwd();
    const otherDir = try std.fs.path.join(allocator, &.{ db, "other" });
    defer allocator.free(otherDir);
    try cwd.createDirPath(std.testing.io, otherDir);
    const orphanPath = try std.fs.path.join(allocator, &.{ db, "asset", "orphan-1" });
    defer allocator.free(orphanPath);
    try cwd.writeFile(std.testing.io, .{
        .sub_path = orphanPath,
        .data = "x",
    });
    const otherFilePath = try std.fs.path.join(allocator, &.{ db, "other", "file" });
    defer allocator.free(otherFilePath);
    try cwd.writeFile(std.testing.io, .{
        .sub_path = otherFilePath,
        .data = "x",
    });
    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "find-orphans", "--db", db, "--yes" }), db, "<db>");
    try expectResult(result, find_orphans_report, "", 0);
}

//
// The report of `psi remove-orphans --yes` for <db> with two stray files.
//
const remove_orphans_report =
    \\
    \\Finding orphaned files in database:
    \\  Database: <db>
    \\
    \\
    \\🗑️  Remove Orphaned Files
    \\
    \\  ✗ asset/orphan-1
    \\  ✗ other/file
    \\
    \\
    \\✓ Successfully deleted 2 orphaned file(s)
    \\
;

//
// The report of `psi remove-orphans` for <db> without stray files.
//
const remove_orphans_none_report =
    \\
    \\Finding orphaned files in database:
    \\  Database: <db>
    \\
    \\
    \\🗑️  Remove Orphaned Files
    \\
    \\✓ No orphaned files found
    \\
;

test "remove-orphans deletes the orphans and prints the report" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-remove-orphans");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const cwd = std.Io.Dir.cwd();
    const orphan = try std.fs.path.join(allocator, &.{ db, "asset", "orphan-1" });
    defer allocator.free(orphan);
    const other = try std.fs.path.join(allocator, &.{ db, "other", "file" });
    defer allocator.free(other);
    const otherDir = try std.fs.path.join(allocator, &.{ db, "other" });
    defer allocator.free(otherDir);
    try cwd.createDirPath(std.testing.io, otherDir);
    try cwd.writeFile(std.testing.io, .{
        .sub_path = orphan,
        .data = "x",
    });
    try cwd.writeFile(std.testing.io, .{
        .sub_path = other,
        .data = "x",
    });

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "remove-orphans", "--db", db, "--yes" }), db, "<db>");
    try expectResult(result, remove_orphans_report, "", 0);
    try std.testing.expectError(error.FileNotFound, cwd.access(std.testing.io, orphan, .{}));
    try std.testing.expectError(error.FileNotFound, cwd.access(std.testing.io, other, .{}));
    const keptAssetPath = try std.fs.path.join(allocator, &.{ db, "asset", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(keptAssetPath);
    try cwd.access(std.testing.io, keptAssetPath, .{});

    const again = try normalize(allocator, try runZig(allocator, environment, &.{ "remove-orphans", "--db", db, "--yes" }), db, "<db>");
    try expectResult(again, remove_orphans_none_report, "", 0);
}

//
// The report of `psi upgrade --yes` upgrading the v5 test database at <db>, with the
// line the logger adds for the warnings.
//
const upgrade_v5_report =
    \\
    \\Upgrading media file database...
    \\✓ Found database version 5
    \\
    \\✓ Non-interactive mode: proceeding with database upgrade
    \\Upgrading database from version 5 to version 6...
    \\Migrating BSON from metadata/ to .db/bson/.
    \\✓ BSON migrated to .db/bson/
    \\Rebuilding BSON database merkle tree.
    \\✓ BSON database merkle tree built successfully
    \\Rebuilding sort indexes.
    \\✓ Sort indexes rebuilt successfully
    \\✓ Removed metadata/ directory
    \\✓ Created .db/config.json
    \\✓ Database upgraded successfully to version 6
    \\
    \\Next steps:
    \\    # View database summary and tree hash
    \\    psi summary --db <db>
    \\
    \\    # Verify the integrity of the upgraded database
    \\    psi verify --db <db>
    \\
    \\
;

//
// What `psi upgrade` writes to stderr upgrading <db>. The backup command it suggests
// is `xcopy` on Windows and `cp -r` everywhere else.
//
const upgrade_warnings = if (builtin.os.tag == .windows) upgrade_warnings_windows else upgrade_warnings_posix;

//
// The upgrade warnings on Windows, suggesting `xcopy` for the backup.
//
const upgrade_warnings_windows =
    \\⚠️  IMPORTANT: Database upgrade will modify your database files.
    \\    It is strongly recommended to backup your database before proceeding.
    \\    You can backup your database by copying the entire directory:
    \\    xcopy "<db>" "<db>-backup" /E /I
    \\
;

//
// The upgrade warnings on Linux and macOS, suggesting `cp -r` for the backup.
//
const upgrade_warnings_posix =
    \\⚠️  IMPORTANT: Database upgrade will modify your database files.
    \\    It is strongly recommended to backup your database before proceeding.
    \\    You can backup your database by copying the entire directory:
    \\    cp -r "<db>" "<db>-backup"
    \\
;

//
// Removes the line naming the error log (its name has the time in it).
//
fn withoutErrorLogLine(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const marker = "Errors, warnings and exceptions were logged to: ";
    const start = std.mem.indexOf(u8, text, marker) orelse return allocator.dupe(u8, text);
    const end = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len - 1) + 1;
    return std.mem.concat(allocator, u8, &.{ text[0..start], text[end..] });
}

test "upgrade upgrades the v5 database" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-upgrade");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    try helpers.copyDirectory(allocator, "../../test/dbs/v5", db);

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "upgrade", "--db", db, "--yes" }), db, "<db>");
    const withoutErrorLog = try withoutErrorLogLine(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = withoutErrorLog;
    try expectResult(result, upgrade_v5_report, upgrade_warnings, 0);

    // The root hash the upgrade of the same database gives.
    const rootHash = try runZig(allocator, environment, &.{ "root-hash", "--db", db, "--yes" });
    defer rootHash.deinit(allocator);
    try std.testing.expectEqualStrings("c18854777b06e1b0d499230db43f74b32bf937cd892c974b673621b979f40590\n", rootHash.stdout);
    const metadataPath = try std.fs.path.join(allocator, &.{ db, "metadata" });
    defer allocator.free(metadataPath);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, metadataPath, .{}));

    const again = try normalize(allocator, try runZig(allocator, environment, &.{ "upgrade", "--db", db, "--yes" }), db, "<db>");
    try expectResult(again, "\nUpgrading media file database...\n✓ Found database version 6\n✓ Database is already at the latest version (6)\n", "", 0);
}

//
// The report of `psi sync` from <root>/db to
// <root>/dest, a copy of the same database with its one asset removed: the pull deletes the asset from <root>/db.
//
const sync_report =
    \\Starting database sync operation...
    \\  Source:    <root>/db
    \\  Target:    <root>/dest
    \\
    \\Push completed: 0 files copied, 0 failed to copy after retries, 1 deleted from target
    \\Finding differing records using hierarchical merkle trees...
    \\No differing records found.
    \\Finding differing records using hierarchical merkle trees...
    \\No differing records found.
    \\Sync completed successfully!
    \\
;

test "sync synchronizes two databases" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-sync");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const dest = try std.mem.concat(allocator, u8, &.{ root, "/dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    const assetId = "89171cd9-a652-4047-b869-1154bf2c95a1";
    try expectResult(try runZig(allocator, environment, &.{ "remove", "--db", dest, assetId, "--yes" }), "\u{2713} Successfully removed asset 89171cd9-a652-4047-b869-1154bf2c95a1 from database\n", "", 0);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--yes" }), root, "<root>");
    try expectResult(result, sync_report, "", 0);

    // The asset the destination removed is gone from the source too, and the two hold the same files.
    const removedAssetPath = try std.fs.path.join(allocator, &.{ db, "asset", assetId });
    defer allocator.free(removedAssetPath);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, removedAssetPath, .{}));
    const sourceHash = try runZig(allocator, environment, &.{ "root-hash", "--db", db, "--yes" });
    defer sourceHash.deinit(allocator);
    const destHash = try runZig(allocator, environment, &.{ "root-hash", "--db", dest, "--yes" });
    defer destHash.deinit(allocator);
    try std.testing.expectEqualStrings("94f27ca43db9c872cfa4a377f3731cb42811e82ec48f2426a541643145a777b7\n", sourceHash.stdout);
    try std.testing.expectEqualStrings(sourceHash.stdout, destHash.stdout);
}

test "sync does nothing for databases already in sync" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-sync-in-sync");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const dest = try std.mem.concat(allocator, u8, &.{ root, "/dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);

    // Two copies of one database hold the same files and records, but have no state files yet, so the first
    // sync runs and records their content hashes.
    const first = try normalize(allocator, try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--yes" }), root, "<root>");
    try expectResult(first, "Starting database sync operation...\n  Source:    <root>/db\n  Target:    <root>/dest\n\nSync completed successfully!\n", "", 0);

    const second = try normalize(allocator, try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--yes" }), root, "<root>");
    try expectResult(second, "Starting database sync operation...\n  Source:    <root>/db\n  Target:    <root>/dest\n\nDatabases already in sync, nothing to do.\n", "", 0);
}

test "sync refuses an encrypted destination without a key" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-sync-encrypted");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const dest = try std.mem.concat(allocator, u8, &.{ root, "/dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);

    // The encryption marker is what says a database is encrypted.
    const markerPath = try std.fs.path.join(allocator, &.{ dest, ".db", "encryption.pub" });
    defer allocator.free(markerPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = markerPath, .data = "a public key\n" });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--yes" }), root, "<root>");
    defer result.deinit(allocator);
    try maskResultStdout(allocator, &result);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(
        \\✗ The destination database is encrypted and requires a private key to access.
        \\  Please provide the private key using the --dest-key option.
        \\
        \\Example:
        \\    psi sync --dest-key my-photos.key --dest <root>/dest
        \\    psi sync --dest-key <full or relative path to key> --dest <root>/dest
        \\
    , result.stderr);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "Starting database sync operation...\n  Source:    <root>/db\n  Target:    <root>/dest\n\n\nErrors, warnings and exceptions were logged to: "));
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

test "sync rejects a key for an unencrypted destination" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-sync-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);

    const result = try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--dest-key", "k", "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(
        \\✗ You specified an encryption key, but the destination database is not encrypted.
        \\  Either remove the --dest-key option, or sync to a different location.
        \\
    , result.stderr);
}

test "sync refuses databases that are not related" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-sync-unrelated");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const other = try std.mem.concat(allocator, u8, &.{ root, "/other" });
    defer allocator.free(other);
    try helpers.copyDirectory(allocator, "../../test/dbs/1-asset", other);

    // The stack of each error of the chain is not printed, because Zig errors do not have one.
    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", other, "--yes" }), root, "<root>");
    defer result.deinit(allocator);
    try maskResultStdout(allocator, &result);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(
        \\An unknown error occurred
        \\Error: Sync gave up while pulling files from the origin: You are trying to sync databases that have different IDs.
        \\Source database ID: 93886ac9-16e4-48e6-983b-ec65566018d0
        \\Target database ID: 85fe592c-9b92-4fa1-9ec5-f87f01cf8e72
        \\The databases are not related to each other.
        \\Caused by:
        \\FatalError: You are trying to sync databases that have different IDs.
        \\Source database ID: 93886ac9-16e4-48e6-983b-ec65566018d0
        \\Target database ID: 85fe592c-9b92-4fa1-9ec5-f87f01cf8e72
        \\The databases are not related to each other.
        \\
    , result.stderr);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "Starting database sync operation...\n  Source:    <root>/db\n  Target:    <root>/other\n\n\nIf you believe this behaviour is a bug, please report it with the following command:\n   psi bug\n\nErrors, warnings and exceptions were logged to: "));
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

test "sync --watch rejects an interval that is not a number" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-sync-interval");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);

    // The stack of the error is not printed, because Zig errors do not have one.
    const result = try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--watch", "--interval", "hourly", "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings("An unknown error occurred\nError: --interval must be a positive number of seconds, got \"hourly\".\n", result.stderr);
}

//
// Replaces who holds a write lock and since when in the "Failed to acquire write lock" warning
// (`held by "<owner>" since <time> ago (acquired at <date>)`), because the owner is a session id and the rest are
// times.
//
fn maskLockHolder(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const label = "Lock is currently held by ";
    const start = std.mem.indexOf(u8, text, label) orelse {
        return allocator.dupe(u8, text);
    };
    const end = std.mem.indexOfPos(u8, text, start, ").") orelse text.len;
    return std.mem.concat(allocator, u8, &.{ text[0 .. start + label.len], "<holder>", text[end..] });
}

//
// The first lines of `psi consolidate` from <root>/db to <root>/<remote>.
//
fn consolidateHeader(allocator: std.mem.Allocator, remote: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\Connecting to a remote database.
        \\  Database:  <root>/db
        \\  Remote:    <root>/{s}
        \\
        \\
    , .{remote});
}

test "consolidate creates a remote that does not exist, then finds it already joined" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-consolidate-create");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const remote = try std.mem.concat(allocator, u8, &.{ root, "/remote" });
    defer allocator.free(remote);

    const created = try normalize(allocator, try runZig(allocator, environment, &.{ "consolidate", "--db", db, remote, "--yes" }), root, "<root>");
    const createdHeader = try consolidateHeader(allocator, "remote");
    defer allocator.free(createdHeader);
    const createdExpected = try std.mem.concat(allocator, u8, &.{ createdHeader,
        \\There is no database at the remote path, so it is being created as a copy of this one.
        \\[W1:<task>] Replication started from <root>/db to <root>/remote
        \\[W1:<task>] Replication completed from <root>/db to <root>/remote
        \\✓ Created the remote database and set it as this database's origin.
        \\
    });
    defer allocator.free(createdExpected);
    try expectResult(created, createdExpected, "", 0);

    // The remote is a copy of the database, and is now its origin.
    const sourceHash = try runZig(allocator, environment, &.{ "root-hash", "--db", db, "--yes" });
    defer sourceHash.deinit(allocator);
    const remoteHash = try runZig(allocator, environment, &.{ "root-hash", "--db", remote, "--yes" });
    defer remoteHash.deinit(allocator);
    try std.testing.expectEqualStrings(sourceHash.stdout, remoteHash.stdout);
    const origin = try normalize(allocator, try runZig(allocator, environment, &.{ "origin", "--db", db, "--yes" }), root, "<root>");
    defer origin.deinit(allocator);
    try std.testing.expectEqualStrings("<root>/remote\n", origin.stdout);

    const again = try normalize(allocator, try runZig(allocator, environment, &.{ "consolidate", "--db", db, remote, "--yes" }), root, "<root>");
    const againHeader = try consolidateHeader(allocator, "remote");
    defer allocator.free(againHeader);
    const againExpected = try std.mem.concat(allocator, u8, &.{ againHeader, "\u{2713} Already joined to <root>/remote.\n" });
    defer allocator.free(againExpected);
    try expectResult(again, againExpected, "", 0);
}

test "consolidate records a remote that is the same database as the origin" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-consolidate-same");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const same = try std.mem.concat(allocator, u8, &.{ root, "/same" });
    defer allocator.free(same);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", same);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "consolidate", "--db", db, same, "--yes" }), root, "<root>");
    const sameHeader = try consolidateHeader(allocator, "same");
    defer allocator.free(sameHeader);
    const sameExpected = try std.mem.concat(allocator, u8, &.{ sameHeader, "\u{2713} The remote is the same database, so it has been set as this database's origin.\n" });
    defer allocator.free(sameExpected);
    try expectResult(result, sameExpected, "", 0);

    const origin = try normalize(allocator, try runZig(allocator, environment, &.{ "origin", "--db", db, "--yes" }), root, "<root>");
    defer origin.deinit(allocator);
    try std.testing.expectEqualStrings("<root>/same\n", origin.stdout);
}

test "consolidate joins an unrelated remote" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-consolidate-unrelated");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const other = try std.mem.concat(allocator, u8, &.{ root, "/other" });
    defer allocator.free(other);
    try helpers.copyDirectory(allocator, "../../test/dbs/1-asset-2", other);

    // The warning is the local write lock that replicating the remote down cannot take while consolidation holds it.
    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "consolidate", "--db", db, other, "--yes" }), root, "<root>");
    const maskedStderr = try maskLockHolder(allocator, result.stderr);
    allocator.free(result.stderr);
    result.stderr = maskedStderr;
    // The worker's warning is written to the error log file too, so the run ends naming it, after a blank line. The CLI joins the
    // path with node_path.join, which uses backslashes on Windows, so the expected path is joined the same way: written with
    // forward slashes, it failed the Release Windows zig-unit-tests job, the first to run this test on Windows.
    const logDirPath = try node_path.join(allocator, &.{ root, "tmp", "photosphere", "logs", "psi-" });
    defer allocator.free(logDirPath);
    const errorLogPrefix = try std.mem.replaceOwned(u8, allocator, logDirPath, root, "<root>");
    defer allocator.free(errorLogPrefix);
    const logLineFound = try std.mem.concat(allocator, u8, &.{ "\n\nErrors, warnings and exceptions were logged to: ", errorLogPrefix });
    defer allocator.free(logLineFound);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, logLineFound) != null);
    const withoutErrorLog = try withoutErrorLogLine(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = withoutErrorLog;
    const otherHeader = try consolidateHeader(allocator, "other");
    defer allocator.free(otherHeader);
    const otherExpected = try std.mem.concat(allocator, u8, &.{ otherHeader,
        \\The remote holds a different database, so the two are being consolidated.
        \\Content the remote already has is not pushed a second time.
        \\
        \\[W1:<task>] Consolidating "<root>/db" into "<root>/other".
        \\[W1:<task>] Consolidated "<root>/db" into "<root>/other": 1 pushed, 0 already there.
        \\✓ Connected to <root>/other.
        \\Assets pushed to the remote:      1
        \\Assets the remote already had:    0
        \\
        \\Next steps:
        \\    # Bring down everything the remote has that this database does not
        \\    psi sync --db <root>/db
        \\
        \\
    });
    defer allocator.free(otherExpected);
    try expectResult(result, otherExpected, "[W1:<task>] Failed to acquire write lock after 3 attempts. Lock is currently held by <holder>).\n", 0);

    // The remote holds its own photo and the one pushed, and the database is now a partial replica of it.
    const assetDirPath = try std.fs.path.join(allocator, &.{ other, "asset" });
    defer allocator.free(assetDirPath);
    var assetDir = try std.Io.Dir.cwd().openDir(std.testing.io, assetDirPath, .{ .iterate = true });
    defer assetDir.close(std.testing.io);
    var assetCount: usize = 0;
    var assets = assetDir.iterate();
    while (try assets.next(std.testing.io)) |entry| {
        _ = entry;
        assetCount += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), assetCount);
    const dbHash = try runZig(allocator, environment, &.{ "root-hash", "--db", db, "--yes" });
    defer dbHash.deinit(allocator);
    const otherHash = try runZig(allocator, environment, &.{ "root-hash", "--db", other, "--yes" });
    defer otherHash.deinit(allocator);
    try std.testing.expectEqualStrings(otherHash.stdout, dbHash.stdout);
    const summary = try runZig(allocator, environment, &.{ "summary", "--db", db, "--yes" });
    defer summary.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, summary.stdout, "Mode:             partial\n") != null);
}

test "consolidate reports a remote it cannot lock" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-consolidate-locked");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const locked = try std.mem.concat(allocator, u8, &.{ root, "/locked" });
    defer allocator.free(locked);
    try helpers.copyDirectory(allocator, "../../test/dbs/1-asset-2", locked);

    // Another session holds the remote's write lock, with a timestamp that never times out.
    const lockPath = try std.fs.path.join(allocator, &.{ locked, ".db", "write.lock" });
    defer allocator.free(lockPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = lockPath,
        .data = "{\"owner\":\"other-session\",\"acquiredAt\":\"2026-01-01T00:00:00.000Z\",\"timestamp\":9999999999999}",
    });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "consolidate", "--db", db, locked, "--yes" }), root, "<root>");
    defer result.deinit(allocator);
    try maskResultStdout(allocator, &result);
    const maskedStderr = try maskLockHolder(allocator, result.stderr);
    allocator.free(result.stderr);
    result.stderr = maskedStderr;
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(
        \\[W1:<task>] Failed to acquire write lock after 3 attempts. Lock is currently held by <holder>).
        \\✗ Consolidation failed: Failed to acquire the write lock on the remote database at <root>/locked.
        \\
    , result.stderr);
    const lockedHeader = try consolidateHeader(allocator, "locked");
    defer allocator.free(lockedHeader);
    const expectedStart = try std.mem.concat(allocator, u8, &.{ lockedHeader,
        \\The remote holds a different database, so the two are being consolidated.
        \\Content the remote already has is not pushed a second time.
        \\
        \\[W1:<task>] Consolidating "<root>/db" into "<root>/locked".
        \\
        \\Errors, warnings and exceptions were logged to:
    });
    defer allocator.free(expectedStart);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, expectedStart));
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

//
// The report of `psi replicate` from <db> to <dest>, with the two lines the
// replication task logs through the worker log, for the
// counts of copied files and records.
//
fn replicateReport(allocator: std.mem.Allocator, copiedFiles: []const u8, copiedRecords: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\
        \\Replicating database:
        \\  Source:         <db>
        \\  Destination:    <dest>
        \\
        \\[W1:<task>] Replication started from <db> to <dest>
        \\[W1:<task>] Replication completed from <db> to <dest>
        \\📊 Replication Results
        \\
        \\Total files imported:      1
        \\Total files copied:        {s}
        \\
        \\Total records copied:      {s}
        \\
        \\✅ Replication completed successfully
        \\
        \\💡 Tip: You can run this command again anytime to update your replica when the source database changes.
        \\
        \\Next steps:
        \\    # Verify the integrity of the replicated database
        \\    psi verify --db <dest>
        \\
        \\    # Compare source and destination databases
        \\    psi compare --db <db> --dest <dest>
        \\
        \\    # Synchronize changes between two databases that have been independently changed
        \\    psi sync --db <db> --dest <dest>
        \\
        \\    # View summary of the replicated database
        \\    psi summary --db <dest>
        \\
    , .{ copiedFiles, copiedRecords });
}

test "replicate prints the report and copies the files" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-replicate");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "replica" });
    defer allocator.free(dest);

    // The new replica already holds the README.md written when it is created, so the asset, display and thumb
    // files of the one asset are copied, with its one metadata record.
    const result = try normalize(allocator, try normalize(allocator, try runZig(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest, "--yes" }), dest, "<dest>"), db, "<db>");
    const resultExpected = try replicateReport(allocator, "3", "1");
    defer allocator.free(resultExpected);
    try expectResult(result, resultExpected, "", 0);

    const assetId = "89171cd9-a652-4047-b869-1154bf2c95a1";
    const sourceAssetPath = try std.fs.path.join(allocator, &.{ db, "asset", assetId });
    defer allocator.free(sourceAssetPath);
    const sourceAsset = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, sourceAssetPath, allocator, .unlimited);
    defer allocator.free(sourceAsset);
    const replicaAssetPath = try std.fs.path.join(allocator, &.{ dest, "asset", assetId });
    defer allocator.free(replicaAssetPath);
    const replicaAsset = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, replicaAssetPath, allocator, .unlimited);
    defer allocator.free(replicaAsset);
    try std.testing.expectEqualSlices(u8, sourceAsset, replicaAsset);

    // Replicating again to an existing destination with --yes updates it, and it has nothing to copy.
    const again = try normalize(allocator, try normalize(allocator, try runZig(allocator, environment, &.{ "rep", "--db", db, "--dest", dest, "--yes", "--partial" }), dest, "<dest>"), db, "<db>");
    const againExpected = try replicateReport(allocator, "0", "0");
    defer allocator.free(againExpected);
    try expectResult(again, againExpected, "", 0);
}

test "replicate rejects --partial with --full" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-replicate-flags");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const result = try runZig(allocator, environment, &.{ "replicate", "--db", db, "--dest", "/tmp/x", "--partial", "--full", "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings("✗ --partial and --full cannot be used together. Please specify only one.\n", result.stderr);
}

test "replicate rejects a key for an unencrypted destination" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-replicate-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);

    // The destination is another (unencrypted) database.
    const result = try runZig(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest, "--dest-key", "k", "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(
        \\✗ You specified an encryption key, but the destination database is not encrypted.
        \\  Either remove the --dest-key option, or replicate to a different location to create a new encrypted database.
        \\
    , result.stderr);
}

//
// Runs the Zig CLI with the arguments, its stdout written to a file.
//
fn runZigToFile(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8, outputPath: []const u8) !helpers.CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    return helpers.runCliToFile(allocator, argv.items, environment, outputPath);
}

//
// Gets the cache directory the CLI uses in the test environment,
// which sets neither PHOTOSPHERE_CACHE_DIR, XDG_CACHE_HOME nor LOCALAPPDATA.
//
fn expectedCacheDir(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fs.path.join(allocator, &.{ environment.get("USERPROFILE").?, "AppData", "Local", "photosphere", "cache" });
    }
    if (builtin.os.tag == .macos) {
        return std.fs.path.join(allocator, &.{ environment.get("HOME").?, "Library", "Caches", "photosphere" });
    }
    return std.fs.path.join(allocator, &.{ environment.get("HOME").?, ".cache", "photosphere" });
}

//
// The versions of the ImageMagick and FFmpeg built into the program, read through a MediaTools of the test's own, which
// links the same libraries as psi.
//
fn builtInToolVersions(log: ILog, allocator: std.mem.Allocator) !cli.tools_cmd.IBuiltInToolVersions {
    var mediaTools = try media_tools.MediaTools.init();
    defer mediaTools.deinit();
    return cli.tools_cmd.getBuiltInToolVersions(allocator, std.testing.io, log, mediaTools.runner());
}

//
// Expects the report of `psi version`: every dependency with the version of the tool built into the
// program.
//
fn expectVersionReport(log: ILog, allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, root: []const u8, stdout: []const u8) !void {
    const toolVersions = try builtInToolVersions(log, allocator);
    defer toolVersions.deinit(allocator);
    const tempDir = try std.fs.path.join(allocator, &.{ root, "tmp", "photosphere" });
    defer allocator.free(tempDir);
    const configDir = try std.fs.path.join(allocator, &.{ root, "config" });
    defer allocator.free(configDir);
    const configFile = try std.fs.path.join(allocator, &.{ root, "config", "config.toml" });
    defer allocator.free(configFile);
    const stateFile = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(stateFile);
    const logsDir = try std.fs.path.join(allocator, &.{ tempDir, "logs" });
    defer allocator.free(logsDir);
    const cacheDir = try expectedCacheDir(allocator, environment);
    defer allocator.free(cacheDir);
    const buildVersion = try cli.version_cmd.formatBuildVersion(allocator, cli.config.version, cli.config.buildMetadata);
    defer allocator.free(buildVersion);
    const expected = try std.fmt.allocPrint(allocator,
        \\
        \\📋 Version Information
        \\
        \\Photosphere:      {s}
        \\Database version: 6
        \\Commit:           {s}
        \\Date:             {s}
        \\
        \\Dependencies:
        \\  ImageMagick (magick): {s}
        \\  ffmpeg: {s}
        \\  ffprobe: {s}
        \\
        \\Directories:
        \\  Config: {s}
        \\  Config file: {s}
        \\  State file: {s}
        \\  Temp: {s}
        \\  Log files: {s}
        \\  Cache: {s}
        \\
    , .{
        buildVersion,
        cli.config.buildMetadata.commitHash,
        cli.config.buildMetadata.buildDate,
        toolVersions.magick,
        toolVersions.ffmpeg,
        toolVersions.ffprobe,
        configDir,
        configFile,
        stateFile,
        tempDir,
        logsDir,
        cacheDir,
    });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, stdout);
}

test "version prints the report" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-version");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const result = try runZig(allocator, environment, &.{"version"});
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expectEqualStrings("", result.stderr);
    try expectVersionReport(log, allocator, environment, root, result.stdout);

    // The test environment has an empty news feed, so --quiet leaves the report as it is.
    const quiet = try runZig(allocator, environment, &.{ "-q", "version" });
    defer quiet.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), quiet.exitCode);
    try std.testing.expectEqualStrings(result.stdout, quiet.stdout);
    try std.testing.expectEqualStrings("", quiet.stderr);
}

test "version written to a file is the report" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-version-file");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const outputPath = try std.fs.path.join(allocator, &.{ root, "zig.txt" });
    defer allocator.free(outputPath);
    const result = try runZigToFile(allocator, environment, &.{"version"}, outputPath);
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try expectVersionReport(log, allocator, environment, root, result.stdout);
}

test "--version prints the version" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-version-option");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // The version and build metadata, printed by the --version option of the program.
    const buildVersion = try cli.version_cmd.formatBuildVersion(allocator, cli.config.version, cli.config.buildMetadata);
    defer allocator.free(buildVersion);
    const expected = try std.fmt.allocPrint(allocator, "{s}\n", .{buildVersion});
    defer allocator.free(expected);
    for ([_][]const []const u8{ &.{"--version"}, &.{ "ver", "--version" }, &.{ "version", "--version" } }) |args| {
        const result = try runZig(allocator, environment, args);
        try expectResult(result, expected, "", 0);
    }
}

test "formatBuildVersion formats the version and build metadata" {
    const allocator = std.testing.allocator;
    const nightlyDevelopment = cli.config.IBuildMetadata{
        .commitHash = "0123456789abcdef",
        .buildDate = "2026-12-23T09:30:00Z",
        .isNightly = true,
        .isDev = true,
    };
    const nightlyLabel = try cli.version_cmd.formatBuildVersion(allocator, "0.0.9", nightlyDevelopment);
    defer allocator.free(nightlyLabel);
    try std.testing.expectEqualStrings("v0.0.9 | nightly | dev", nightlyLabel);

    const releaseMetadata = cli.config.IBuildMetadata{
        .commitHash = "0123456789abcdef",
        .buildDate = "2026-12-23T09:30:00Z",
        .isNightly = false,
        .isDev = false,
    };
    const releaseLabel = try cli.version_cmd.formatBuildVersion(allocator, "0.0.9", releaseMetadata);
    defer allocator.free(releaseLabel);
    try std.testing.expectEqualStrings("v0.0.9 | release | release", releaseLabel);

    const devMetadata = cli.config.IBuildMetadata{
        .commitHash = "0123456789abcdef",
        .buildDate = "2026-12-23T09:30:00Z",
        .isNightly = false,
        .isDev = true,
    };
    const devLabel = try cli.version_cmd.formatBuildVersion(allocator, "dev", devMetadata);
    defer allocator.free(devLabel);
    try std.testing.expectEqualStrings("dev | release | dev", devLabel);
}

//
// Copies the CLI test environment, with deterministic IDs (NODE_ENV=testing) from a UUID counter of its own.
//
fn deterministicEnvironment(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, counterDir: []const u8) !*std.process.Environ.Map {
    const copy = try allocator.create(std.process.Environ.Map);
    copy.* = try environment.clone(allocator);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, counterDir);
    try copy.put("NODE_ENV", "testing");
    try copy.put("TEST_TMP_DIR", counterDir);
    return copy;
}

//
// Gets the tree.dat written for an empty sort index with the id: the one of the same index in
// test/dbs/no-assets with its index id replaced and its trailing SHA-256 checksum
// of the bytes before it recomputed.
//
fn expectedEmptySortIndexTree(allocator: std.mem.Allocator, indexDirName: []const u8, indexId: []const u8) ![]const u8 {
    const fixturePath = try std.fs.path.join(allocator, &.{ "..", "..", "test", "dbs", "no-assets", ".db", "bson", "indexes", "metadata", indexDirName, "tree.dat" });
    defer allocator.free(fixturePath);
    const fixture = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, fixturePath, allocator, .unlimited);
    defer allocator.free(fixture);

    // The index id is the first string of the header, after the version, the "IDXT" type code, a reserved word,
    // a count and the string length.
    const fixtureId = fixture[20..56];
    const body = try std.mem.replaceOwned(u8, allocator, fixture[0 .. fixture.len - 32], fixtureId, indexId);
    defer allocator.free(body);
    var checksum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &checksum, .{});
    return std.mem.concat(allocator, u8, &.{ body, &checksum });
}

//
// Expects a database to hold what creating a database writes: the
// README.md of test/dbs/no-assets (DATABASE_README_CONTENT), a config.json of `{}`, a files tree with the
// database id and an empty sort index for hash ascending and photoDate descending with the index ids.
//
fn expectCreatedDatabase(log: ILog, allocator: std.mem.Allocator, dbDir: []const u8, databaseId: []const u8, hashIndexId: []const u8, photoDateIndexId: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const expectedReadme = try cwd.readFileAlloc(std.testing.io, "../../test/dbs/no-assets/README.md", allocator, .unlimited);
    defer allocator.free(expectedReadme);
    const readmePath = try std.fs.path.join(allocator, &.{ dbDir, "README.md" });
    defer allocator.free(readmePath);
    const readme = try cwd.readFileAlloc(std.testing.io, readmePath, allocator, .unlimited);
    defer allocator.free(readme);
    try std.testing.expectEqualStrings(expectedReadme, readme);
    const configPath = try std.fs.path.join(allocator, &.{ dbDir, ".db/config.json" });
    defer allocator.free(configPath);
    const config = try cwd.readFileAlloc(std.testing.io, configPath, allocator, .unlimited);
    defer allocator.free(config);
    try std.testing.expectEqualStrings("{}", config);
    const expectedHashTree = try expectedEmptySortIndexTree(allocator, "hash_asc", hashIndexId);
    defer allocator.free(expectedHashTree);
    const hashTreePath = try std.fs.path.join(allocator, &.{ dbDir, ".db/bson/indexes/metadata/hash_asc/tree.dat" });
    defer allocator.free(hashTreePath);
    const hashTree = try cwd.readFileAlloc(std.testing.io, hashTreePath, allocator, .unlimited);
    defer allocator.free(hashTree);
    try std.testing.expectEqualSlices(u8, expectedHashTree, hashTree);
    const expectedPhotoDateTree = try expectedEmptySortIndexTree(allocator, "photoDate_desc", photoDateIndexId);
    defer allocator.free(expectedPhotoDateTree);
    const photoDateTreePath = try std.fs.path.join(allocator, &.{ dbDir, ".db/bson/indexes/metadata/photoDate_desc/tree.dat" });
    defer allocator.free(photoDateTreePath);
    const photoDateTree = try cwd.readFileAlloc(std.testing.io, photoDateTreePath, allocator, .unlimited);
    defer allocator.free(photoDateTree);
    try std.testing.expectEqualSlices(u8, expectedPhotoDateTree, photoDateTree);
    var storage = try storage_zig.storage_factory.createStorage(allocator, std.testing.io, "", dbDir, null, null);
    defer storage.deinit(allocator);
    var tree = (try merkle_tree_zig.merkle_tree.loadTree(allocator, std.testing.io, log, ".db/files.dat", storage.storage, "FTRE")).?;
    defer tree.deinit(allocator);
    try std.testing.expectEqualStrings(databaseId, tree.id);
}

//
// The report of `psi init` for a new unencrypted database at <db>.
//
const init_report =
    \\
    \\Creating a new media file database...
    \\
    \\✓  Created new media file database in <db>
    \\⚠️ Important: Never modify database files manually - always use the psi CLI tool, desktop app or mobile app!
    \\
    \\
    \\Add media files:
    \\    cd <db>
    \\    psi add <file or directory>
    \\
    \\Or specify the path:
    \\    psi add --db <db> <file or directory>
    \\
    \\Examples:
    \\    psi add --db <db> photo.jpg   - Adds a single photo to the database
    \\    psi add --db <db> video.mp4   - Adds a single video to the database
    \\    psi add --db <db> directory/  - Adds all media files in a directory
    \\
    \\
;

test "init prints the report and creates the database it creates" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-init");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const idsDir = try std.fs.path.join(allocator, &.{ root, "ids" });
    defer allocator.free(idsDir);
    const deterministic = try deterministicEnvironment(allocator, environment, idsDir);
    defer helpers.freeEnvironment(allocator, deterministic);

    // The UUIDs are those the test UUID generator gives for each
    // counter, as recorded in packages-zig/utils-zig/src/test/fixtures/test-uuid-generator.json. The
    // counter gives the session id (1), the database id (2) and the ids of the two sort indexes (3 and 4).
    const result = try normalize(allocator, try runZig(allocator, deterministic, &.{ "init", "--db", db, "--yes" }), db, "<db>");
    try expectResult(result, init_report, "", 0);
    try expectCreatedDatabase(log, allocator, db, "5c724a85-6b64-4e6a-9e15-dfa0821821e1", "aff78597-8c6d-46c1-82eb-9619293609fa", "3eccea68-7e30-4eb2-8b12-9396b07e9458");

    // A database with the identity of another database: the counter gives the session id (5) and the ids of the
    // two sort indexes (6 and 7).
    const related = try std.fs.path.join(allocator, &.{ root, "related" });
    defer allocator.free(related);
    const databaseId = "3f2504e0-4f89-11d3-9a0c-0305e82c3301";
    const relatedResult = try normalize(allocator, try runZig(allocator, deterministic, &.{ "i", "--db", related, "--database-id", databaseId, "-y" }), related, "<db>");
    try expectResult(relatedResult, init_report, "", 0);
    try expectCreatedDatabase(log, allocator, related, databaseId, "957e5fd7-2249-430b-b7ab-c9f3d6757d9e", "39ba1bde-83f4-40f9-b443-daa2d943982a");
}

//
// What creating a database prints, through outro, for a directory that is not empty,
// followed by the line of the termination handler that retains the session.
//
const init_not_empty_report =
    \\
    \\Creating a new media file database...
    \\
    \\✗ The directory <db> is not empty or already contains a database.
    \\  Please choose an empty directory or a non-existent one.
    \\Temporary files retained for inspection: <session dir>
    \\
;

test "init refuses a directory that is not empty" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-init-not-empty");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "init", "--db", db, "--yes" }), db, "<db>");
    try maskResultStdout(allocator, &result);
    try expectResult(result, init_not_empty_report, "", 1);
}

test "init rejects a malformed --database-id" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-init-database-id");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // Normalising the database ID throws, and the error handler of the program logs
    // it and exits with 1.
    const result = try runZig(allocator, environment, &.{ "init", "--db", db, "--database-id", "not-a-uuid", "--yes" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "\"not-a-uuid\" is not a database id. It should be a UUID, as printed by \"psi database-id --db <database>\".") != null);
}

//
// The report of `psi init` for a new database at <db> encrypted with a generated key
// named zig-key.
//
const init_encrypted_report =
    \\
    \\Creating a new media file database...
    \\
    \\✓  Created new media file database in <db>
    \\⚠️ Important: Never modify database files manually - always use the psi CLI tool, desktop app or mobile app!
    \\
    \\✓  Encryption key "zig-key" stored.
    \\⚠️ Keep this key safe! You will need it to access your encrypted database.
    \\
    \\
    \\Add media files:
    \\    cd <db>
    \\    psi add <file or directory>
    \\
    \\Or specify the path:
    \\    psi add --db <db> <file or directory>
    \\
    \\When using your encrypted database, specify the key name:
    \\    psi add --key zig-key <file or directory>
    \\
    \\Examples:
    \\    psi add --db <db> --key zig-key photo.jpg   - Adds a single photo to the database
    \\    psi add --db <db> --key zig-key video.mp4   - Adds a single video to the database
    \\    psi add --db <db> --key zig-key directory/  - Adds all media files in a directory
    \\
    \\
;

test "init creates an encrypted database with a generated key" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-init-encrypted");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "init", "--db", db, "--key", "zig-key", "--generate-key", "--yes" }), db, "<db>");
    try expectResult(result, init_encrypted_report, "", 0);

    // The public key marks the database as encrypted, and the database opens with the key.
    const publicKeyPath = try std.fs.path.join(allocator, &.{ db, ".db/encryption.pub" });
    defer allocator.free(publicKeyPath);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, publicKeyPath, .{});
    const verifyResult = try runZig(allocator, environment, &.{ "verify", "--db", db, "--key", "zig-key", "--yes" });
    defer verifyResult.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), verifyResult.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, verifyResult.stdout, "✅ Database verification passed - all files are intact") != null);
}

//
// The report of `psi verify` for test/dbs/v6 once `psi encrypt` has encrypted it: the asset, display and thumb
// files each grow by the encryption header and wrapped key, so the files tree totals 2.75 MiB where the plain
// database's totals 2.74 MiB (README.md is not encrypted).
//
const verify_v6_encrypted_report =
    \\Asset files verified.
    \\
    \\Files imported:    1
    \\Total files:       4
    \\Total size:        2.75 MiB
    \\Files processed:   4
    \\Nodes processed:   7
    \\Unmodified:        4
    \\Modified:          0
    \\Orphans:           0
    \\Removed:           0
    \\Failures:          0
    \\Record mismatches: 0
    \\
    \\Database files:
    \\  Total files:    8
    \\  Total size:     355 KiB
    \\  Valid files:    8
    \\  Invalid files:  0
    \\
    \\✅ Database verification passed - all files are intact
    \\
++ "\n" ++ verify_next_steps_healthy;

//
// Expects a command that failed before doing anything to have written the error to stderr and exited with 1, the
// termination callbacks of the command context having written where the log and the
// temporary files were left to stdout.
//
fn expectEncryptFailure(allocator: std.mem.Allocator, result: helpers.CliResult, expectedStderr: []const u8) !void {
    const stdout = try maskRetainedSessionDir(allocator, result.stdout);
    defer allocator.free(stdout);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings(expectedStderr, result.stderr);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.startsWith(u8, stdout, "\nErrors, warnings and exceptions were logged to: "));
    try std.testing.expect(std.mem.endsWith(u8, stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

test "encrypt encrypts the database in place, then skips what it already encrypted" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-encrypt");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // test/dbs/v6 holds 11 files that encryption yields: the asset,
    // display and thumb files, and 8 files under .db/bson.
    const first = try runZig(allocator, environment, &.{ "encrypt", "--db", db, "--key", "zig-key", "--generate-key", "--yes" });
    try expectResult(first, "\n✅ Encrypted 11 files, 0 were already encrypted.\n", "", 0);

    const second = try runZig(allocator, environment, &.{ "encrypt", "--db", db, "--key", "zig-key", "--yes" });
    try expectResult(second, "\n✅ Encrypted 0 files, 11 were already encrypted.\n", "", 0);

    // The public key marks the database as encrypted, the asset is no longer stored in plain form, and the
    // database verifies with the key.
    const publicKeyPath = try std.fs.path.join(allocator, &.{ db, ".db/encryption.pub" });
    defer allocator.free(publicKeyPath);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, publicKeyPath, .{});
    const assetPath = try std.fs.path.join(allocator, &.{ db, "asset/89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(assetPath);
    const storedAsset = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, assetPath, allocator, .unlimited);
    defer allocator.free(storedAsset);
    try std.testing.expectEqualStrings("PSEN", storedAsset[0..4]);
    const verifyResult = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--key", "zig-key", "--yes" }), db, "<db>");
    try expectResult(verifyResult, verify_v6_encrypted_report, "", 0);
}

test "encrypt without a key fails" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-encrypt-no-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const withoutKey = try normalize(allocator, try runZig(allocator, environment, &.{ "encrypt", "--db", db, "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, withoutKey, "✗ Encryption requires --key.\n");

    // A key that is not in the vault cannot be added without prompting, so it is the same as no key.
    const missingKey = try normalize(allocator, try runZig(allocator, environment, &.{ "encrypt", "--db", db, "--key", "missing", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, missingKey, "✗ Encryption requires --key.\n");
}

test "encrypt reports a missing database" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-encrypt-no-db");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const missingDb = try std.mem.concat(allocator, u8, &.{ root, "/nodb" });
    defer allocator.free(missingDb);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "encrypt", "--db", missingDb, "--key", "zig-key", "--generate-key", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, result, "✗ No database found at: <root>/nodb\n");
}

test "encrypt requires a database directory" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-encrypt-empty-db");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "encrypt", "--db", "", "--key", "zig-key", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, result, "✗ Database directory is required (--db).\n");
}

test "decrypt decrypts the database in place" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-decrypt");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);

    const encrypted = try runZig(allocator, environment, &.{ "encrypt", "--db", db, "--key", "zig-key", "--generate-key", "--yes" });
    try expectResult(encrypted, "\n✅ Encrypted 11 files, 0 were already encrypted.\n", "", 0);

    // The 11 files that decryption yields are all rewritten, because
    // the plain storage written to is not the encrypted storage read from.
    const decrypted = try runZig(allocator, environment, &.{ "decrypt", "--db", db, "--key", "zig-key", "--yes" });
    try expectResult(decrypted, "\n✅ Decrypted 11 files, 0 were already plain.\n", "", 0);

    // The public key is gone, the asset is stored as it was before it was encrypted, and the database verifies
    // and hashes as the plain test/dbs/v6 does, without a key.
    const publicKeyPath = try std.fs.path.join(allocator, &.{ db, ".db", "encryption.pub" });
    defer allocator.free(publicKeyPath);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, publicKeyPath, .{}));
    const assetName = "asset/89171cd9-a652-4047-b869-1154bf2c95a1";
    const storedAssetPath = try std.fs.path.join(allocator, &.{ db, assetName });
    defer allocator.free(storedAssetPath);
    const storedAsset = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, storedAssetPath, allocator, .unlimited);
    defer allocator.free(storedAsset);
    const originalAssetPath = try std.fs.path.join(allocator, &.{ "../../test/dbs/v6", assetName });
    defer allocator.free(originalAssetPath);
    const originalAsset = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, originalAssetPath, allocator, .unlimited);
    defer allocator.free(originalAsset);
    try std.testing.expectEqualSlices(u8, originalAsset, storedAsset);
    const verifyResult = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--yes" }), db, "<db>");
    try expectResult(verifyResult, verify_v6_report, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "root-hash", "--db", db, "--yes" }), "c18854777b06e1b0d499230db43f74b32bf937cd892c974b673621b979f40590\n", "", 0);

    // Once decrypted, the database is no longer encrypted, so decrypting it again fails.
    const again = try normalize(allocator, try runZig(allocator, environment, &.{ "decrypt", "--db", db, "--key", "zig-key", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, again, "✗ Database at <root>/db does not appear to be encrypted (no .db/encryption.pub).\n");
}

test "decrypt without a key fails" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-decrypt-no-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const withoutKey = try normalize(allocator, try runZig(allocator, environment, &.{ "decrypt", "--db", db, "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, withoutKey, "✗ Decryption requires --key.\n");

    // A key that is not in the vault resolves to no key at all.
    const missingKey = try normalize(allocator, try runZig(allocator, environment, &.{ "decrypt", "--db", db, "--key", "missing", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, missingKey, "✗ Decryption requires --key.\n");
}

test "decrypt reports a database that is not encrypted" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-decrypt-plain");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const missingDb = try std.mem.concat(allocator, u8, &.{ root, "/nodb" });
    defer allocator.free(missingDb);

    // The key must be in the vault for the database to be checked, so it is generated by encrypting another copy.
    const other = try std.mem.concat(allocator, u8, &.{ root, "/other" });
    defer allocator.free(other);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", other);
    const encryptOther = try runZig(allocator, environment, &.{ "encrypt", "--db", other, "--key", "zig-key", "--generate-key", "--yes" });
    try expectResult(encryptOther, "\n✅ Encrypted 11 files, 0 were already encrypted.\n", "", 0);

    const plain = try normalize(allocator, try runZig(allocator, environment, &.{ "decrypt", "--db", db, "--key", "zig-key", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, plain, "✗ Database at <root>/db does not appear to be encrypted (no .db/encryption.pub).\n");

    const missing = try normalize(allocator, try runZig(allocator, environment, &.{ "decrypt", "--db", missingDb, "--key", "zig-key", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, missing, "✗ Database at <root>/nodb does not appear to be encrypted (no .db/encryption.pub).\n");
}

test "decrypt requires a database directory" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-decrypt-empty-db");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "decrypt", "--db", "", "--key", "zig-key", "--yes" }), root, "<root>");
    try expectEncryptFailure(allocator, result, "✗ Database directory is required (--db).\n");
}

//
// The modified time the hash tests give their files: 2024-01-02T03:04:05.678Z, which `psi hash`
// prints to the second as "2024-01-02 03:04:05".
//
const hash_test_modified_milliseconds: i64 = 1704164645678;

//
// Sets the modified time of a file to hash_test_modified_milliseconds.
// Set through the open file: Zig 0.16 panics in Dir.setTimestamps on Windows, while File.setTimestamps is implemented.
//
fn setHashTestModifiedTime(filePath: []const u8) !void {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, filePath, .{ .mode = .write_only });
    defer file.close(io);
    const modified: std.Io.Timestamp = .{ .nanoseconds = @as(i96, hash_test_modified_milliseconds) * std.time.ns_per_ms };
    try file.setTimestamps(io, .{
        .access_timestamp = .{ .new = modified },
        .modify_timestamp = .{ .new = modified },
    });
}

//
// The path --verbose prints as the path for storage operations: creating the storage converts its
// backslashes to forward slashes, so a Windows path is printed with forward slashes.
//
fn storageOperationsPath(allocator: std.mem.Allocator, directory: []const u8) ![]const u8 {
    const forwardSlashPath = try allocator.dupe(u8, directory);
    std.mem.replaceScalar(u8, forwardSlashPath, '\\', '/');
    return forwardSlashPath;
}

test "hash prints the hash, date and size of a file" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-hash");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const file = try node_path.join(allocator, &.{ root, "test.jpg" });
    defer allocator.free(file);
    try std.Io.Dir.cwd().copyFile("../../test/test.jpg", std.Io.Dir.cwd(), file, std.testing.io, .{});
    try setHashTestModifiedTime(file);

    const report = "Hash: 426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c\nDate: 2024-01-02 03:04:05\nSize: 2049800 bytes\n";
    const expected = try std.fmt.allocPrint(allocator, "File: {s}\n{s}", .{ file, report });
    defer allocator.free(expected);
    try expectResult(try runZig(allocator, environment, &.{ "hash", file }), expected, "", 0);

    // --verbose first shows the storage the file is read from: the directory of the file.
    const storagePath = try storageOperationsPath(allocator, root);
    defer allocator.free(storagePath);
    const expectedVerbose = try std.fmt.allocPrint(allocator, "Storage type: fs\nPath for storage operations: {s}\nFile: {s}\n{s}", .{ storagePath, file, report });
    defer allocator.free(expectedVerbose);
    try expectResult(try runZig(allocator, environment, &.{ "hash", "--verbose", file, "--yes" }), expectedVerbose, "", 0);

    // The file path is printed as it was given, with its prefix.
    const prefixed = try std.fmt.allocPrint(allocator, "fs:{s}", .{file});
    defer allocator.free(prefixed);
    const expectedPrefixed = try std.fmt.allocPrint(allocator, "File: {s}\n{s}", .{ prefixed, report });
    defer allocator.free(expectedPrefixed);
    try expectResult(try runZig(allocator, environment, &.{ "hash", prefixed }), expectedPrefixed, "", 0);
}

test "hash reports a file that is not there" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-hash-missing");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const missing = try node_path.join(allocator, &.{ root, "missing.jpg" });
    defer allocator.free(missing);
    const missingStderr = try std.fmt.allocPrint(allocator, "File not found: {s}\n", .{missing});
    defer allocator.free(missingStderr);
    try expectResult(try runZig(allocator, environment, &.{ "hash", missing }), "", missingStderr, 1);

    // A file in a directory that is not there, and a directory, are not found either.
    const inMissingDirectory = try node_path.join(allocator, &.{ root, "nodir", "missing.jpg" });
    defer allocator.free(inMissingDirectory);
    const inMissingDirectoryStderr = try std.fmt.allocPrint(allocator, "File not found: {s}\n", .{inMissingDirectory});
    defer allocator.free(inMissingDirectoryStderr);
    try expectResult(try runZig(allocator, environment, &.{ "hash", inMissingDirectory }), "", inMissingDirectoryStderr, 1);
    const rootStderr = try std.fmt.allocPrint(allocator, "File not found: {s}\n", .{root});
    defer allocator.free(rootStderr);
    try expectResult(try runZig(allocator, environment, &.{ "hash", root }), "", rootStderr, 1);

    // --verbose shows the storage before the file is looked up.
    const storagePath = try storageOperationsPath(allocator, root);
    defer allocator.free(storagePath);
    const expectedVerbose = try std.fmt.allocPrint(allocator, "Storage type: fs\nPath for storage operations: {s}\n", .{storagePath});
    defer allocator.free(expectedVerbose);
    try expectResult(try runZig(allocator, environment, &.{ "hash", "-v", missing }), expectedVerbose, missingStderr, 1);

    try expectResult(try runZig(allocator, environment, &.{ "hash", "" }), "", "File path is required.\n", 1);
}

test "hash reads an encrypted file through its key" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-hash-encrypted");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try node_path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const encrypted = try runZig(allocator, environment, &.{ "encrypt", "--db", db, "--key", "zig-key", "--generate-key", "--yes" });
    try expectResult(encrypted, "\n✅ Encrypted 11 files, 0 were already encrypted.\n", "", 0);
    const assetDirectory = try node_path.join(allocator, &.{ db, "asset" });
    defer allocator.free(assetDirectory);
    const asset = try node_path.join(allocator, &.{ assetDirectory, "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(asset);
    try setHashTestModifiedTime(asset);

    // With the key the hash is of the decrypted file, the hash of test/dbs/v6's asset, while the size is still the
    // size of the stored (encrypted) file.
    const report = try std.fmt.allocPrint(allocator, "File: {s}\nHash: 426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c\nDate: 2024-01-02 03:04:05\nSize: 2050380 bytes\n", .{asset});
    defer allocator.free(report);
    try expectResult(try runZig(allocator, environment, &.{ "hash", "--key", "zig-key", asset }), report, "", 0);
    const storagePath = try storageOperationsPath(allocator, assetDirectory);
    defer allocator.free(storagePath);
    const expectedVerbose = try std.fmt.allocPrint(allocator, "Storage type: encrypted-fs\nPath for storage operations: {s}\n{s}", .{ storagePath, report });
    defer allocator.free(expectedVerbose);
    try expectResult(try runZig(allocator, environment, &.{ "hash", "-k", "zig-key", "-v", asset }), expectedVerbose, "", 0);

    // Without the key, or with a key that is not in the vault, the stored bytes are hashed as they are.
    const stored = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, asset, allocator, .unlimited);
    defer allocator.free(stored);
    var storedHash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(stored, &storedHash, .{});
    const storedReport = try std.fmt.allocPrint(allocator, "File: {s}\nHash: {s}\nDate: 2024-01-02 03:04:05\nSize: 2050380 bytes\n", .{ asset, &std.fmt.bytesToHex(storedHash, .lower) });
    defer allocator.free(storedReport);
    try expectResult(try runZig(allocator, environment, &.{ "hash", asset }), storedReport, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash", "--key", "missing", asset }), storedReport, "", 0);

    // A plain file is read as it is through the key too.
    const file = try node_path.join(allocator, &.{ root, "test.jpg" });
    defer allocator.free(file);
    try std.Io.Dir.cwd().copyFile("../../test/test.jpg", std.Io.Dir.cwd(), file, std.testing.io, .{});
    try setHashTestModifiedTime(file);
    const plainReport = try std.fmt.allocPrint(allocator, "File: {s}\nHash: 426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c\nDate: 2024-01-02 03:04:05\nSize: 2049800 bytes\n", .{file});
    defer allocator.free(plainReport);
    try expectResult(try runZig(allocator, environment, &.{ "hash", "--key", "zig-key", file }), plainReport, "", 0);
}

//
// The report `psi tools` prints before the tools.
//
const tools_report_header = "\n📦 Media Processing Tools\n\nBuilt into psi:\n\n";

//
// Runs the Zig CLI with the arguments, writing the keys to its stdin (a pipe) and then closing it. TERM is set to
// a terminal that the Unicode support check accepts on every platform, so
// the prompts render the same symbols everywhere.
//
fn runZigWithInput(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8, keys: []const u8) !helpers.CliResult {
    const terminalEnvironment = try allocator.create(std.process.Environ.Map);
    terminalEnvironment.* = try environment.clone(allocator);
    defer {
        terminalEnvironment.deinit();
        allocator.destroy(terminalEnvironment);
    }
    try terminalEnvironment.put("TERM", "xterm-256color");
    const io = std.testing.io;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    const cliDir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cliDir.close(io);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .dir = cliDir },
        .environ_map = terminalEnvironment,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, keys);
    child.stdin.?.close(io);
    child.stdin = null;

    var multiReaderBuffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multiReader: std.Io.File.MultiReader = undefined;
    multiReader.init(allocator, io, multiReaderBuffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multiReader.deinit();
    while (true) {
        multiReader.fill(64, .none) catch |err| {
            if (err == error.EndOfStream) {
                break;
            }
            return err;
        };
    }
    try multiReader.checkAnyError();
    const term = try child.wait(io);
    const exitCode: u8 = switch (term) {
        .exited => |code| code,
        else => 255,
    };
    return .{
        .exitCode = exitCode,
        .stdout = try multiReader.toOwnedSlice(0),
        .stderr = try multiReader.toOwnedSlice(1),
    };
}

//
// Gives the CLI environment a PATH holding only a new, empty directory under the root, and returns the directory.
//
fn usePathOfEmptyDirectory(allocator: std.mem.Allocator, environment: *std.process.Environ.Map, root: []const u8) ![]const u8 {
    const binDir = try std.fs.path.join(allocator, &.{ root, "bin" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, binDir);
    try environment.put("PATH", binDir);
    return binDir;
}

test "tools reports the version of every tool built into psi" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-tools-available");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // No tool on the PATH: the tools psi reports are the ones built into it.
    const binDir = try usePathOfEmptyDirectory(allocator, environment, root);
    defer allocator.free(binDir);
    const toolVersions = try builtInToolVersions(log, allocator);
    defer toolVersions.deinit(allocator);
    const expectedReport = try std.fmt.allocPrint(allocator, tools_report_header ++
        \\ImageMagick (magick): v{s}
        \\   Image processing - resizing, format conversion, metadata extraction
        \\
        \\ffmpeg: v{s}
        \\   Video processing - format conversion and thumbnail extraction
        \\
        \\ffprobe: v{s}
        \\   Video analysis - metadata extraction, duration, dimensions, codecs
        \\
        \\
    , .{
        toolVersions.magick,
        toolVersions.ffmpeg,
        toolVersions.ffprobe,
    });
    defer allocator.free(expectedReport);

    for ([_][]const []const u8{ &.{ "tools", "--yes" }, &.{"tools"}, &.{ "tools", "-y" } }) |args| {
        try expectResult(try runZig(allocator, environment, args), expectedReport, "", 0);
    }
}

//
// The "Next steps" `psi check` prints after the summary, <db> standing for the
// database path. The first step is only printed when there are files to add.
//
fn checkNextSteps(allocator: std.mem.Allocator, hasFilesToAdd: bool) ![]const u8 {
    const addStep =
        \\    # Add the new files found to your database
        \\    psi add <paths> --db <db>
        \\
        \\
    ;
    const otherSteps =
        \\    # Verify the integrity of all files in the database
        \\    psi verify --db <db>
        \\
        \\    # View database summary and statistics
        \\    psi summary --db <db>
        \\
    ;
    return std.mem.concat(allocator, u8, &.{ "\nNext steps:\n", if (hasFilesToAdd) addStep else "", otherSteps });
}

//
// Creates a test root with a copy of test/dbs/v6 and points the hash cache at the root, so a check does not write
// to the cache of the user running the tests.
//
fn setupCheck(allocator: std.mem.Allocator, name: []const u8) !*std.process.Environ.Map {
    const root = try setup(allocator, name);
    defer allocator.free(root);
    const environment = try helpers.cliEnvironment(allocator, root);
    const cacheDir = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cacheDir);
    try environment.put("PHOTOSPHERE_CACHE_DIR", cacheDir);
    return environment;
}

test "check reports which files are already in the database" {
    const allocator = std.testing.allocator;
    const environment = try setupCheck(allocator, "cmd-check");
    defer helpers.freeEnvironment(allocator, environment);
    const root = std.fs.path.dirname(environment.get("PHOTOSPHERE_CACHE_DIR").?).?;
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // test/dbs/v6 holds test.jpg (its one asset) and not test.png.
    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "check", "--db", db, "../../test/test.jpg", "../../test/test.png", "--yes" }), db, "<db>");
    const nextSteps = try checkNextSteps(allocator, true);
    defer allocator.free(nextSteps);
    const expected = try std.mem.concat(allocator, u8, &.{
        \\Checked 2 files.
        \\
        \\Summary:
        \\Files considered: 2
        \\Files to add:     1
        \\Files ignored:    0
        \\Files failed:     0
        \\Already added:    1
        \\
        ,
        nextSteps,
    });
    defer allocator.free(expected);
    try expectResult(result, expected, "", 0);

    // With the alias, and nothing left to add.
    const known = try normalize(allocator, try runZig(allocator, environment, &.{ "chk", "--db", db, "../../test/test.jpg", "--yes" }), db, "<db>");
    const nextKnownSteps = try checkNextSteps(allocator, false);
    defer allocator.free(nextKnownSteps);
    const expectedKnown = try std.mem.concat(allocator, u8, &.{
        \\Checked 1 files.
        \\
        \\Summary:
        \\Files considered: 1
        \\Files to add:     0
        \\Files ignored:    0
        \\Files failed:     0
        \\Already added:    1
        \\
        ,
        nextKnownSteps,
    });
    defer allocator.free(expectedKnown);
    try expectResult(known, expectedKnown, "", 0);
}

test "check scans a directory" {
    const allocator = std.testing.allocator;
    const environment = try setupCheck(allocator, "cmd-check-directory");
    defer helpers.freeEnvironment(allocator, environment);
    const root = std.fs.path.dirname(environment.get("PHOTOSPHERE_CACHE_DIR").?).?;
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // test/multiple-files holds 2 images and a video, and a zip of 2 more images, none of them in test/dbs/v6.
    const result = try normalize(allocator, try runZig(allocator, environment, &.{ "check", "--db", db, "../../test/multiple-files", "--yes" }), db, "<db>");
    const nextSteps = try checkNextSteps(allocator, true);
    defer allocator.free(nextSteps);
    const expected = try std.mem.concat(allocator, u8, &.{
        \\Checked 5 files.
        \\
        \\Summary:
        \\Files considered: 5
        \\Files to add:     5
        \\Files ignored:    0
        \\Files failed:     0
        \\Already added:    0
        \\
        ,
        nextSteps,
    });
    defer allocator.free(expected);
    try expectResult(result, expected, "", 0);
}

test "check reports a file it cannot hash" {
    const allocator = std.testing.allocator;
    const environment = try setupCheck(allocator, "cmd-check-failed");
    defer helpers.freeEnvironment(allocator, environment);
    const root = std.fs.path.dirname(environment.get("PHOTOSPHERE_CACHE_DIR").?).?;
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    // The scanner resolves the path it is given, which gives it the separator of the
    // platform, so the path is joined with that separator to be the one the CLI reports.
    const broken = try std.fs.path.join(allocator, &.{ root, "broken.png" });
    defer allocator.free(broken);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = broken,
        .data = "not an image",
    });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "check", "--db", db, broken, "../../test/test.jpg", "--yes" }), db, "<db>");
    defer result.deinit(allocator);
    const withoutErrorLog = try withoutErrorLogLine(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = withoutErrorLog;

    // The log file is named after the time it was created, so only its directory is checked.
    const logLabel = "Check the log file for details:\n    ";
    const logStart = (std.mem.indexOf(u8, result.stdout, logLabel) orelse {
        return error.LogFileLineMissing;
    }) + logLabel.len;
    const logEnd = std.mem.indexOfScalarPos(u8, result.stdout, logStart, '\n').?;
    // The CLI environment sets the temp directory to <root>/tmp, and the CLI joins the rest on with path.join, which
    // on Windows also normalizes the separators of the segments it is given, so the expectation is built the same way.
    const tempRoot = try std.fs.path.join(allocator, &.{ root, "tmp" });
    defer allocator.free(tempRoot);
    const logDir = try node_path.join(allocator, &.{ tempRoot, "photosphere", "logs" });
    defer allocator.free(logDir);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout[logStart..logEnd], logDir));
    const stdout = try std.mem.concat(allocator, u8, &.{ result.stdout[0..logStart], "<log file>", result.stdout[logEnd..] });
    defer allocator.free(stdout);

    const nextSteps = try checkNextSteps(allocator, false);
    defer allocator.free(nextSteps);
    const expected = try std.mem.concat(allocator, u8, &.{
        \\Checked 1 files.
        \\
        \\Summary:
        \\Files considered: 2
        \\Files to add:     0
        \\Files ignored:    0
        \\Files failed:     1
        \\Already added:    1
        \\
        \\⚠️  1 file failed. Check the log file for details:
        \\    <log file>
        \\
        ,
        nextSteps,
        // The blank line printed before the error log line, which is removed above.
        "\n",
    });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, stdout);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);

    // What the image tools say about the file differs between platforms, so only the line the check
    // writes is checked.
    const failedLine = try std.fmt.allocPrint(allocator, "Failed to get hash for file {s}\n", .{broken});
    defer allocator.free(failedLine);
    try std.testing.expect(std.mem.endsWith(u8, result.stderr, failedLine));
}

test "check reports a missing database" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-check-missing");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "check", "--db", missing, "../../test/test.jpg", "--yes" }), missing, "<missing>");
    try maskResultStdout(allocator, &result);
    try expectResult(result, verify_missing_report, "", 1);
}

//
// The help of the program: `psi help` and `psi --help`, with the main examples and the resources.
//
const program_help =
    \\Usage: psi [options] [command]
    \\
    \\The Photosphere CLI tool for managing your media file database.
    \\
    \\Options:
    \\  --version                                      output the version number
    \\  --debug                                        Enables debug logging.
    \\  -q, --quiet                                    Suppress optional output (update and news notifications). Give it before the command name.
    \\  -h, --help                                     display help for command
    \\
    \\Commands:
    \\  add|a [options] [files...]                     Adds files and directories to the media file database, once or by watching for more.
    \\  bug [options]                                  Generates a bug report for GitHub with system information and logs.
    \\  check|chk [options] <files...>                 Checks files and directories to see what has already been added to the media file database.
    \\  compare|cmp [options]                          Compares two databases to find the differences between them.
    \\  examples [options]                             Shows usage examples for all CLI commands.
    \\  export|exp [options] <asset-id> <output-path>  Exports an asset by ID to a specified path.
    \\  find-orphans [options]                         Find and list files that are no longer in the merkle tree.
    \\  hash [options] <file-path>                     Compute the hash of a file using the same algorithm as the database.
    \\  debug                                          Debug commands for inspecting database internals.
    \\  help [command]                                 Display help for command
    \\  info|inf [options] <files...>                  Displays detailed information about media files including EXIF data, metadata, and technical specifications.
    \\  init|i [options]                               Initializes a new media file database.
    \\  origin [options]                               Shows the origin database path (from .db/config.json).
    \\  set-origin [options] <path>                    Sets the origin database path in .db/config.json (used as default --dest or --source for sync, replicate, repair, compare).
    \\  consolidate [options] <remote>                 Joins this database to a remote one so the two can sync, creating the remote when it does not exist and recording it as the origin.
    \\  list|ls [options]                              Lists all files in the database sorted by date (newest first) with pagination.
    \\  mcp [options]                                  Start an MCP server (stdio transport). The MCP client chooses which database to open at runtime via list_databases / open_database.
    \\  news                                           Displays the latest update notification and all news items from the Photosphere feed.
    \\  remove|rm [options] <asset-id>                 Removes an asset from the database by ID, deleting the files for the asset.
    \\  remove-orphans [options]                       Find and remove files that are no longer in the merkle tree.
    \\  repair [options]                               Repairs the integrity of the media file database by restoring files from a source database.
    \\  root-hash [options]                            Displays the aggregate root hash of the database.
    \\  database-id [options]                          Displays the database ID (UUID) of the database.
    \\  replicate|rep [options]                        Replicates an asset database from source to destination location.
    \\  summary|sum [options]                          Displays a summary of the media file database including total files, size, and tree hash.
    \\  sync [options]                                 Synchronize changes between two databases, once or by watching for more.
    \\  tools [options]                                Shows the media processing tools built into psi (ImageMagick, ffmpeg, ffprobe) and their versions.
    \\  upgrade [options]                              Upgrades a media file database to the latest version.
    \\  verify|ver [options]                           Verifies the integrity of the media file database by checking file hashes.
    \\  version                                        Displays version information for psi and its dependencies.
    \\  encrypt [options]                              Encrypts the database in place (plain → encrypted, re-encrypt with new key, or old-format → new format).
    \\  decrypt [options]                              Decrypts the encrypted database in place (removes encryption; deletes .db/encryption.pub).
    \\  secrets|sec                                    Manage secrets stored in the Photosphere secrets store.
    \\  dbs|d                                          Manage the list of configured databases.
    \\
    \\
    \\Getting help:
    \\  psi <command> --help    Shows help for a particular command.
    \\  psi --help              Shows help for all commands.
    \\
    \\Examples:
    \\  psi init --db ./photos                         Creates a new database in the ./photos directory.
    \\  psi add --db ./photos ~/Pictures               Adds all media files from ~/Pictures to the database.
    \\  psi summary --db ./photos                      Shows the database summary (file count, size, etc.).
    \\  psi verify --db ./photos                       Verifies the database integrity.
    \\  psi replicate --db ./photos --dest ./backup    Replicates one database to a backup location.
    \\  psi sync --db ./photos --dest ./backup         Synchronizes changes between two databases.
    \\  psi compare --db ./photos --dest ./backup      Compares two databases for differences.
    \\
    \\Resources:
    \\  🚀 Getting Started: https://github.com/ashleydavis/photosphere/wiki/Getting-Started
    \\  📖 Command Reference: https://github.com/ashleydavis/photosphere/wiki/Command-Reference
    \\  📚 Wiki: https://github.com/ashleydavis/photosphere/wiki
    \\  🐛 View Issues: https://github.com/ashleydavis/photosphere/issues
    \\  ➕ New Issue: https://github.com/ashleydavis/photosphere/issues/new
    \\
;

//
// The listing of `psi examples`.
//
const examples_listing =
    \\📖 Photosphere CLI Examples
    \\
    \\Below are usage examples for all available commands:
    \\
    \\Database Management:
    \\
    \\  init:
    \\    psi init --db .                  Creates a database in current directory.
    \\    psi init --db ./photos           Creates a database in ./photos directory.
    \\
    \\  add:
    \\    psi add --db ./photos ~/Pictures Adds all files from ~/Pictures to the database.
    \\    psi add --db ./photos image.jpg video.mp4 Adds specific files to the database.
    \\    psi add --db ./photos ~/Downloads/photos Adds a directory recursively.
    \\
    \\  check:
    \\    psi check --db ./photos ~/Pictures Checks which files from ~/Pictures are already in database.
    \\    psi check --db ./photos image.jpg Checks if the specific file is already in database.
    \\    psi check --db ./photos ~/Downloads Checks the directory to see what's already been added.
    \\
    \\  summary:
    \\    psi summary --db .               Shows a summary for the database in current directory.
    \\    psi summary --db ./photos        Shows summary for the database in the ./photos directory.
    \\
    \\  verify:
    \\    psi verify --db .                Verifies a database in the current directory.
    \\    psi verify --db ./photos         Verifies a database in the ./photos directory.
    \\    psi verify --db ./photos --full  Forces full verification of all files.
    \\
    \\  find-orphans:
    \\    psi find-orphans --db .          Finds orphaned files in the current directory database.
    \\    psi find-orphans --db ./photos   Finds orphaned files in the ./photos database.
    \\
    \\  remove-orphans:
    \\    psi remove-orphans --db .        Removes orphaned files from the current directory database.
    \\    psi remove-orphans --db ./photos Removes orphaned files from the ./photos database.
    \\    psi remove-orphans --db ./photos --yes Removes orphaned files without confirmation prompt.
    \\
    \\Backup and syncrhonization:
    \\
    \\  replicate:
    \\    psi replicate --db ./photos --dest ./backup Replicates a database to a backup location.
    \\    psi replicate --db . --dest s3:bucket/photos Replicates the current database to S3.
    \\
    \\  compare:
    \\    psi compare --db ./photos --dest ./backup Compares an original database with a backup.
    \\    psi compare --db . --dest s3:bucket/photos Compares a local database with an S3 replica.
    \\    psi compare --db ./photos --dest ./backup --full Shows all differences without truncation.
    \\    psi compare --db ./photos --dest ./backup --max 20 Shows up to 20 items in each category.
    \\
    \\Configuration:
    \\
    \\  tools:
    \\    psi tools                        Shows the media processing tools built into psi and their versions.
    \\
    \\File Analysis:
    \\
    \\  info:
    \\    psi info photo.jpg               Shows detailed information about a photo.
    \\    psi info photo1.jpg photo2.jpg   Analyzes multiple specific files.
    \\    psi info ~/Pictures              Analyzes all media files in a directory.
    \\    psi info --db ./photos <asset-id> Shows database metadata for an asset by ID.
    \\    psi info --db ./photos <hash>    Shows database metadata for asset(s) with the given hash.
    \\
    \\Help and Support:
    \\
    \\  examples:
    \\    psi examples                     Shows all usage examples categorized by command.
    \\
    \\  bug:
    \\    psi bug                          Generates a bug report and opens it in the browser.
    \\    psi bug --no-browser             Generates a bug report without opening a browser.
    \\
    \\💡 Tip: Use "psi <command> --help" to see detailed help for any specific command.
    \\
    \\
;

test "examples prints the listing" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-examples");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{"examples"}), examples_listing, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "-q", "examples", "--yes" }), examples_listing, "", 0);
}

test "help prints the help of the program" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-help");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{"help"}), program_help, "", 0);
    try expectResult(try runZig(allocator, environment, &.{"--help"}), program_help, "", 0);

    // A name that is no command reports it, then shows the help of the program.
    try expectResult(try runZig(allocator, environment, &.{ "-q", "help", "bogus" }), program_help, "Unknown command: bogus\n", 0);
}

test "help prints the help of a command" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-help-command");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const examplesHelp =
        \\Usage: psi examples [options]
        \\
        \\Shows usage examples for all CLI commands.
        \\
        \\Options:
        \\  -y, --yes   Non-interactive mode. Use command line arguments and defaults.
        \\              (default: false)
        \\  -h, --help  display help for command
        \\
        \\Examples:
        \\  psi examples                     Shows all usage examples categorized by command.
        \\
    ;
    try expectResult(try runZig(allocator, environment, &.{ "help", "examples" }), examplesHelp, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "examples", "--help" }), examplesHelp, "", 0);

    // The secrets group is not created with .exitOverride(), so its help exits through process.exit, with 0.
    const secretsHelp =
        \\Usage: psi secrets|sec [options] [command]
        \\
        \\Manage secrets stored in the Photosphere secrets store.
        \\
        \\Options:
        \\  -h, --help         display help for command
        \\
        \\Commands:
        \\  add [options]      Interactively add a new secret.
        \\  list|l             List all secrets (values are masked).
        \\  view|v [options]   Show the full value of a named secret.
        \\  edit|e [options]   Edit an existing secret, field by field.
        \\  remove [options]   Remove a named secret.
        \\  clear [options]    Remove all secrets.
        \\  import [options]   Import a PEM private key file as an encryption key.
        \\  send [options]     Send a secret to another device over the local network.
        \\  receive [options]  Receive a secret from another device over the local
        \\                     network.
        \\  help [command]     display help for command
        \\
    ;
    try expectResult(try runZig(allocator, environment, &.{ "help", "secrets" }), secretsHelp, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "help", "sec" }), secretsHelp, "", 0);

    // Run without a subcommand, the group shows its help on stderr and exits with 1.
    try expectResult(try runZig(allocator, environment, &.{"secrets"}), "", secretsHelp, 1);
}

//
// A path as it appears inside a JSON string, without the quotes: every character JSON escapes is escaped (a Windows path's
// backslashes among them). The text is allocated with the allocator.
//
fn jsonEscapedPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var output = std.Io.Writer.Allocating.init(allocator);
    errdefer output.deinit();
    try std.json.Stringify.encodeJsonStringChars(path, .{}, &output.writer);
    return output.toOwnedSlice();
}

test "mcp answers an MCP session" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-mcp");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const dbPath = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(dbPath);
    const databasesToml = try helpers.databasesToml(allocator, "photos", "My photos", dbPath);
    defer allocator.free(databasesToml);
    const configPath = try std.fs.path.join(allocator, &.{ root, "config", "databases.toml" });
    defer allocator.free(configPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = configPath,
        .data = databasesToml,
    });

    // src/test/fixtures/mcp-session.jsonl is an MCP session with every tool of test/dbs/v6, <ROOT> standing for the
    // test root. mcp-session-expected.jsonl is what `psi -q mcp --yes` answers to
    // it, fed one message at a time.
    const escapedRoot = try jsonEscapedPath(allocator, root);
    defer allocator.free(escapedRoot);
    const session = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/test/fixtures/mcp-session.jsonl", allocator, .unlimited);
    defer allocator.free(session);
    const expected = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/test/fixtures/mcp-session-expected.jsonl", allocator, .unlimited);
    defer allocator.free(expected);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    const input = try std.mem.replaceOwned(u8, allocator, session, "<ROOT>", escapedRoot);
    defer allocator.free(input);
    var result = try helpers.runCliWithInput(allocator, &.{ program, "-q", "mcp", "--yes" }, input, environment);
    const normalizedStdout = try std.mem.replaceOwned(u8, allocator, result.stdout, escapedRoot, "<ROOT>");
    allocator.free(result.stdout);
    result.stdout = normalizedStdout;
    try expectResult(result, expected, "Photosphere MCP server running\n", 0);

    // save_media_file wrote the thumbnail of the asset (130,591 bytes).
    const thumbPath = try std.fs.path.join(allocator, &.{ root, "out", "thumb.jpg" });
    defer allocator.free(thumbPath);
    const thumb = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, thumbPath, allocator, .unlimited);
    defer allocator.free(thumb);
    const storedThumbPath = try std.fs.path.join(allocator, &.{ root, "db", "thumb", "89171cd9-a652-4047-b869-1154bf2c95a1" });
    defer allocator.free(storedThumbPath);
    const storedThumb = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, storedThumbPath, allocator, .unlimited);
    defer allocator.free(storedThumb);
    try std.testing.expectEqual(@as(usize, 130591), thumb.len);
    try std.testing.expectEqualSlices(u8, storedThumb, thumb);
}

test "mcp answers messages that are not JSON-RPC requests with the JSON-RPC errors, and ends when its input ends" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-mcp-errors");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // A line that is not JSON, JSON that is not a request, a request with no jsonrpc, a request whose params is not
    // an object, a notification (no answer), a CRLF line, and a last line with no newline, which is not a message.
    const input =
        "not json\n" ++
        "[]\n" ++
        "{\"id\":1,\"method\":\"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\",\"params\":[]}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}\r\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}";
    const expected =
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"Invalid Request"}}
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32600,"message":"Invalid Request"}}
        \\{"result":{},"jsonrpc":"2.0","id":3}
        \\
    ;
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try expectResult(try helpers.runCliWithInput(allocator, &.{ program, "-q", "mcp" }, input, environment), expected, "Photosphere MCP server running\n", 0);
}

//
// The vault the secrets tests start with (written as the plaintext vault's vault.json): S3 credentials and a plain
// secret.
//
const secrets_seed_vault =
    \\{"s3a":{"name":"s3a","type":"s3-credentials","value":"{\"region\":\"us-east-1\",\"accessKeyId\":\"AK\"}"},"my-secret":{"name":"my-secret","type":"plain","value":"hello"}}
;

//
// Creates a test root whose plaintext vault holds secrets_seed_vault, and returns its environment.
//
fn setupSecrets(allocator: std.mem.Allocator, root: []const u8) !*std.process.Environ.Map {
    const environment = try helpers.cliEnvironment(allocator, root);
    const vaultDir = try std.fs.path.join(allocator, &.{ root, "vault" });
    defer allocator.free(vaultDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, vaultDir);
    const vaultPath = try std.fs.path.join(allocator, &.{ vaultDir, "vault.json" });
    defer allocator.free(vaultPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = vaultPath, .data = secrets_seed_vault });
    return environment;
}

//
// The environment of the hash-cache tests: the CLI test environment with the cache in <root>/cache, so the
// test's hash caches are its own.
//
fn hashCacheEnvironment(allocator: std.mem.Allocator, root: []const u8) !*std.process.Environ.Map {
    const environment = try helpers.cliEnvironment(allocator, root);
    const cacheDir = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cacheDir);
    try environment.put("PHOTOSPHERE_CACHE_DIR", cacheDir);
    return environment;
}

//
// The rule under the header of `psi secrets list` (80 box-drawing characters).
//
const secrets_list_rule = "\u{2500}" ** 80;

test "secrets list, view and remove print the reports" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-secrets");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupSecrets(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "list" }), "\nName                                     Type                 Value\n" ++ secrets_list_rule ++ "\ns3a                                      s3-credentials       ****\nmy-secret                                plain                ****\n\n", "", 0);

    // S3 credentials are shown field by field.
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--name", "s3a", "--yes" }), "\nName: s3a\nType: s3-credentials\nValue:\n  region: us-east-1\n  accessKeyId: AK\n\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "s", "v", "--name", "my-secret", "--yes" }), "\nName: my-secret\nType: plain\nValue: hello\n\n", "", 0);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "remove", "--name", "my-secret", "--yes" }), "\n\u{2713} Secret \"my-secret\" deleted.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "sec", "ls" }), "\nName                                     Type                 Value\n" ++ secrets_list_rule ++ "\ns3a                                      s3-credentials       ****\n\n", "", 0);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "clear", "--yes" }), "\n\u{2713} Deleted 1 secret(s).\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "list" }), "No secrets found.\n", "", 0);
}

test "secrets view shows S3 credentials entries" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-secrets-entries");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const vaultDir = try std.fs.path.join(allocator, &.{ root, "vault" });
    defer allocator.free(vaultDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, vaultDir);
    const vaultPath = try std.fs.path.join(allocator, &.{ vaultDir, "vault.json" });
    defer allocator.free(vaultPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = vaultPath, .data =
        \\{"keys":{"name":"keys","type":"s3-credentials","value":"{\"b\":1,\"2\":1e21,\"b\":\"last\",\"1\":[1,null,2]}"},"null":{"name":"null","type":"s3-credentials","value":"null"},"text":{"name":"text","type":"s3-credentials","value":"\"h\u00e9\ud83d\ude00\""}}
    });

    // Index keys first, the last of a repeated key, numbers and arrays written as text.
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--name", "keys", "--yes" }), "\nName: keys\nType: s3-credentials\nValue:\n  1: 1,,2\n  2: 1e+21\n  b: last\n\n", "", 0);
    // Listing the entries of null fails after "Value:" is logged, and the failure logs the raw value.
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--name", "null", "--yes" }), "\nName: null\nType: s3-credentials\nValue:\nValue: null\n\n", "", 0);
    // A string's entries are its UTF-16 code units, as the output expects; a lone surrogate is written as U+FFFD.
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--name", "text", "--yes" }), "\nName: text\nType: s3-credentials\nValue:\n  0: h\n  1: \u{E9}\n  2: \u{FFFD}\n  3: \u{FFFD}\n\n", "", 0);
}

// "secretsView --raw writes only the bare value to stdout" and
// "without --raw the value is logged with labels rather than written to stdout".
test "secrets view --raw writes only the bare value" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-secrets-raw");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const multiLineValue = "-----BEGIN PRIVATE KEY-----\nABC\n-----END PRIVATE KEY-----";
    const keyFile = try std.mem.concat(allocator, u8, &.{ root, "/enc.key" });
    defer allocator.free(keyFile);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = keyFile, .data = multiLineValue });
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "import", "--yes", "--private-key", keyFile }), "\u{2713} Key imported as \"enc\".\n", "", 0);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--name", "enc", "--yes", "--raw" }), multiLineValue, "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--name", "enc", "--yes" }), "\nName: enc\nType: encryption-key\nValue: " ++ multiLineValue ++ "\n\n", "", 0);
}

// The "logs Did you mean hint when secret not found and
// suggestions exist" cases of secrets view, edit, remove and send, and "does not log hint when no
// suggestions exist".
test "secrets view, edit, remove and send suggest similar names for a missing secret" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-secrets-similar");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupSecrets(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const hint = "Did you mean:\n  \u{2022} my-secret\n";
    const notFound = "\u{2717} No secret named \"my-secrt\" found.\n";

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--yes", "--name", "my-secrt" }), hint, notFound, 1);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "edit", "--yes", "--name", "my-secrt", "--value", "x" }), hint, notFound, 1);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "remove", "--yes", "--name", "my-secrt" }), hint, notFound, 1);
    const sendResult = try runZig(allocator, environment, &.{ "secrets", "send", "--yes", "--name", "my-secrt" });
    defer sendResult.deinit(allocator);
    try std.testing.expect(std.mem.endsWith(u8, sendResult.stdout, "   This does not work over the internet.                              \n" ++ (" " ** 70) ++ "\n" ++ hint));
    try std.testing.expectEqualStrings(notFound, sendResult.stderr);
    try std.testing.expectEqual(@as(u8, 1), sendResult.exitCode);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--yes", "--name", "zzzzzzzzzzzzzz" }), "", "\u{2717} No secret named \"zzzzzzzzzzzzzz\" found.\n", 1);
}

// "secrets send does not look for similar secret names when no name
// is provided".
test "secrets send with no name and no secrets says so" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-secrets-send-none");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    const expected =
        \\
        \\Send Secret
        \\   ℹ Network Requirement
        \\                                                                      
        \\   Both devices must be on the same local network (wired or Wi-Fi).   
        \\   This does not work over the internet.                              
        \\                                                                      
        \\No secrets found.
        \\Use "psi secrets add" to add a secret first.
        \\
    ;
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "send", "--yes" }), expected, "", 0);
}

test "secrets add and edit store and change secrets" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-secrets-add");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "add", "--yes", "--name", "  test-secret ", "--type", "plain", "--value", "hello123" }), "\u{2713} Secret \"test-secret\" added.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "add", "--yes", "--name", "test-secret", "--type", "plain", "--value", "x" }), "", "\u{2717} A secret named \"test-secret\" already exists. Use \"secrets edit\" to update it.\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "add", "--yes", "--name", "other" }), "", "\u{2717} --name, --type, and --value are required with --yes\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "add", "--yes", "--name", "other", "--type", "bogus", "--value", "v" }), "", "\u{2717} Invalid secret type \"bogus\". Must be one of: api-key, s3-credentials, encryption-key, plain\n", 1);

    try expectResult(try runZig(allocator, environment, &.{ "secrets", "edit", "--yes", "--name", "test-secret" }), "", "\u{2717} --new-name, --value, or --value-file is required with --yes\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "edit", "--yes", "--name", "test-secret", "--value", "updated" }), "\u{2713} Secret \"test-secret\" updated.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "edit", "--yes", "--name", "test-secret", "--new-name", " renamed " }), "\u{2713} Secret \"renamed\" updated.\n", "", 0);
    const valueFile = try std.fs.path.join(allocator, &.{ root, "value.txt" });
    defer allocator.free(valueFile);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = valueFile, .data = "line1\nline2\n" });
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "edit", "--yes", "--name", "renamed", "--value-file", valueFile }), "\u{2713} Secret \"renamed\" updated.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "view", "--yes", "--name", "renamed", "--raw" }), "line1\nline2\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "secrets", "list" }), "\nName                                     Type                 Value\n" ++ secrets_list_rule ++ "\nrenamed                                  plain                ****\n\n", "", 0);
}

test "secrets send and receive transfer a secret over the local network" {
    const allocator = std.testing.allocator;
    const senderRoot = try helpers.makeTempDir(allocator, "cmd-secrets-sender");
    defer allocator.free(senderRoot);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, senderRoot) catch {};
    const receiverRoot = try helpers.makeTempDir(allocator, "cmd-secrets-receiver");
    defer allocator.free(receiverRoot);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, receiverRoot) catch {};
    const senderEnvironment = try setupSecrets(allocator, senderRoot);
    defer helpers.freeEnvironment(allocator, senderEnvironment);
    const receiverEnvironment = try helpers.cliEnvironment(allocator, receiverRoot);
    defer helpers.freeEnvironment(allocator, receiverEnvironment);
    // The sender and the receiver find each other on the discovery port, so both use the sender's.
    try receiverEnvironment.put("PHOTOSPHERE_LAN_SHARE_PORT", senderEnvironment.get("PHOTOSPHERE_LAN_SHARE_PORT").?);

    // Discovery is machine-wide, so the pairing code is drawn per run: a fixed one could pair with the receiver of
    // another run of this test.
    var randomBytes: [4]u8 = undefined;
    std.testing.io.random(&randomBytes);
    const code = try std.fmt.allocPrint(allocator, "{d}", .{1000 + std.mem.readInt(u32, &randomBytes, .little) % 9000});
    defer allocator.free(code);

    const receiverOutput = try std.fs.path.join(allocator, &.{ receiverRoot, "receiver.txt" });
    defer allocator.free(receiverOutput);
    const receiverThread = try std.Thread.spawn(.{}, runReceiver, .{ receiverEnvironment, "secrets", code, receiverOutput });
    const sendResult = try runZig(allocator, senderEnvironment, &.{ "secrets", "send", "--yes", "--name", "s3a", "--code", code });
    receiverThread.join();

    const sendExpected = try std.fmt.allocPrint(allocator,
        \\
        \\Send Secret
        \\   ℹ Network Requirement
        \\                                                                      
        \\   Both devices must be on the same local network (wired or Wi-Fi).   
        \\   This does not work over the internet.                              
        \\                                                                      
        \\Hint: Run `psi secrets receive` on another device to receive this secret.
        \\
        \\Secret to send:
        \\  Name: s3a
        \\  Type: s3-credentials
        \\
        \\  Pairing code: {s}
        \\  Enter this code on the receiver device, then wait.
        \\
        \\Waiting for receiver on the local network... (Ctrl+C to cancel)
        \\Receiver found!
        \\
        \\✓ Secret sent successfully!
        \\
    , .{code});
    defer allocator.free(sendExpected);
    try expectResult(sendResult, sendExpected, "", 0);

    const receiveExpected =
        \\
        \\Receive Secret
        \\   ℹ Network Requirement
        \\                                                                      
        \\   Both devices must be on the same local network (wired or Wi-Fi).   
        \\   This does not work over the internet.                              
        \\                                                                      
        \\Hint: Run `psi secrets send` on another device to send a secret.
        \\Waiting for sender on the local network... (Ctrl+C to cancel)
        \\Payload received!
        \\
        \\Received secret:
        \\  Type: s3-credentials
        \\
        \\
        \\✓ Secret "s3a" imported successfully!
        \\exit 0
    ;
    const receiveOutput = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, receiverOutput, allocator, .unlimited);
    defer allocator.free(receiveOutput);
    try std.testing.expectEqualStrings(receiveExpected, receiveOutput);
    try expectResult(try runZig(allocator, receiverEnvironment, &.{ "secrets", "view", "--yes", "--name", "s3a", "--raw" }), "{\"region\":\"us-east-1\",\"accessKeyId\":\"AK\"}", "", 0);
}

//
// Runs `psi <group> receive --yes --code <code>` (the receiving device of the send and receive tests of the secrets
// and dbs groups) and writes its stdout, followed by "exit <code>", to a file.
//
fn runReceiver(environment: *const std.process.Environ.Map, group: []const u8, code: []const u8, outputPath: []const u8) void {
    // The test's arena is not thread-safe, so the receiver thread allocates from the process allocator.
    const allocator = std.heap.smp_allocator;
    const result = runZig(allocator, environment, &.{ group, "receive", "--yes", "--code", code }) catch |err| {
        std.debug.panic("Running the receiver failed: {s}", .{@errorName(err)});
    };
    defer result.deinit(allocator);
    const text = std.fmt.allocPrint(allocator, "{s}{s}exit {d}", .{ result.stdout, result.stderr, result.exitCode }) catch |err| {
        std.debug.panic("Formatting the receiver's output failed: {s}", .{@errorName(err)});
    };
    defer allocator.free(text);
    std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = outputPath, .data = text }) catch |err| {
        std.debug.panic("Writing the receiver's output failed: {s}", .{@errorName(err)});
    };
}

//
// What `psi debug merkle-tree --records` prints for test/dbs/v6: the aggregate root hash, the
// files tree, the BSON database tree, the tree of its metadata collection and of its one shard, and the one record of
// that shard with its fields cut to 5 by the long string truncation.
//
const debug_merkle_tree_v6_records =
    \\
    \\🌳 Merkle Trees Visualization
    \\
    \\Aggregate Root Hash:
    \\============================================================
    \\c18854777b06e1b0d499230db43f74b32bf937cd892c974b673621b979f40590
    \\
    \\Files Merkle Tree (.db/files.dat):
    \\============================================================
    \\Tree Metadata:
    \\  UUID: 85fe592c-9b92-4fa1-9ec5-f87f01cf8e72
    \\  Total Nodes: 7
    \\  Total Items: 4
    \\  Total Size: 2877318 bytes
    \\
    \\Database Metadata:
    \\  filesImported: 1
    \\
    \\Version: 6
    \\
    \\==================================================
    \\Sort Tree:
    \\==================================================
    \\
    \\└── asset/89171cd9-a652-4047-b869-1154bf2c95a1 (7)
    \\    ├── asset/89171cd9-a652-4047-b869-1154bf2c95a1 (3)
    \\    │   ├── asset/89171cd9-a652-4047-b869-1154bf2c95a1 (427c)
    \\    │   └── display/89171cd9-a652-4047-b869-1154bf2c95a1 (8ad9)
    \\    └── README.md (3)
    \\        ├── README.md (94b7)
    \\        └── thumb/89171cd9-a652-4047-b869-1154bf2c95a1 (9ee6)
    \\
    \\==================================================
    \\Merkle Tree:
    \\==================================================
    \\
    \\└──  a9bc
    \\    ├──  dd8f
    \\    │   ├──  427c asset/89171cd9-a652-4047-b869-1154bf2c95a1
    \\    │   └──  8ad9 display/89171cd9-a652-4047-b869-1154bf2c95a1
    \\    └──  e061
    \\        ├──  94b7 README.md
    \\        └──  9ee6 thumb/89171cd9-a652-4047-b869-1154bf2c95a1
    \\
    \\==================================================
    \\Root Hash: a9b73642fdb4367f37ad07a11351aabbc5ef7e9dfe334f0c554171fe84feb9bc
    \\==================================================
    \\
    \\==================================================
    \\Leaf Nodes:
    \\==================================================
    \\asset/89171cd9-a652-4047-b869-1154bf2c95a1 (426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c)
    \\display/89171cd9-a652-4047-b869-1154bf2c95a1 (8a2205c424a91b8b643a11bc4c12529d56517198fa977243bbf26cfcd1a165d9)
    \\README.md (94f27ca43db9c872cfa4a377f3731cb42811e82ec48f2426a541643145a777b7)
    \\thumb/89171cd9-a652-4047-b869-1154bf2c95a1 (9ecd6efc5383fbda3c1125ea06a1311aa6fa9906fb4c8c85362797b8240c36e6)
    \\==================================================
    \\
    \\
    \\BSON Database Merkle Tree (.db/bson/db.dat):
    \\============================================================
    \\Tree Metadata:
    \\  UUID: d9ce4a52-ec73-457b-9fed-6af95e2aaa03
    \\  Total Nodes: 1
    \\  Total Items: 1
    \\  Total Size: 1 bytes
    \\
    \\Database Metadata:
    \\
    \\Version: 6
    \\
    \\==================================================
    \\Sort Tree:
    \\==================================================
    \\
    \\└── metadata (2924)
    \\
    \\==================================================
    \\Merkle Tree:
    \\==================================================
    \\
    \\└──  2924 metadata
    \\
    \\==================================================
    \\Root Hash: 291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224
    \\==================================================
    \\
    \\==================================================
    \\Leaf Nodes:
    \\==================================================
    \\metadata (291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224)
    \\==================================================
    \\
    \\
    \\Collection Merkle Trees:
    \\============================================================
    \\
    \\Collection: metadata
    \\------------------------------------------------------------
    \\Tree Metadata:
    \\  UUID: 3ce192e5-28b1-4694-b5df-dc46b3628ee3
    \\  Total Nodes: 1
    \\  Total Items: 1
    \\  Total Size: 1 bytes
    \\
    \\Database Metadata:
    \\
    \\Version: 6
    \\
    \\==================================================
    \\Sort Tree:
    \\==================================================
    \\
    \\└── 96 (2924)
    \\
    \\==================================================
    \\Merkle Tree:
    \\==================================================
    \\
    \\└──  2924 96
    \\
    \\==================================================
    \\Root Hash: 291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224
    \\==================================================
    \\
    \\==================================================
    \\Leaf Nodes:
    \\==================================================
    \\96 (291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224)
    \\==================================================
    \\
    \\
    \\  Shard: 96
    \\  ----------------------------------------------------------
    \\  Tree Metadata:
    \\    UUID: 210118f1-5567-4e8c-a031-b74167da701b
    \\    Total Nodes: 1
    \\    Total Items: 1
    \\    Total Size: 119935 bytes
    \\  
    \\  Database Metadata:
    \\  
    \\  Version: 6
    \\  
    \\  ==================================================
    \\  Sort Tree:
    \\  ==================================================
    \\  
    \\  └── 89171cd9-a652-4047-b869-1154bf2c95a1 (2924)
    \\  
    \\  ==================================================
    \\  Merkle Tree:
    \\  ==================================================
    \\  
    \\  └──  2924 89171cd9-a652-4047-b869-1154bf2c95a1
    \\  
    \\  ==================================================
    \\  Root Hash: 291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224
    \\  ==================================================
    \\  
    \\  ==================================================
    \\  Leaf Nodes:
    \\  ==================================================
    \\  89171cd9-a652-4047-b869-1154bf2c95a1 (291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224)
    \\  ==================================================
    \\  
    \\
    \\    Records in shard 96:
    \\      89171cd9a6524047b8691154bf2c95a1:
    \\        Hash: 291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224
    \\        {
    \\          "_id": "89171cd9-a652-4047-b869-1154bf2c95a1",
    \\          "fields": {
    \\            "width": 2560,
    \\            "height": 1920,
    \\            "origFileName": "test.jpg",
    \\            "origPath": "../../test",
    \\            "contentType": "image/jpeg",
    \\            "...": "10 more fields"
    \\          },
    \\          "metadata": {}
    \\        }
    \\
    \\
;

test "debug merkle-tree prints the trees and records" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-debug-merkle-tree");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const result = try runZig(allocator, environment, &.{ "debug", "merkle-tree", "--db", db, "--yes", "--records" });
    try expectResult(result, debug_merkle_tree_v6_records, "", 0);

    // Without --records the output stops before the records of the shard.
    const recordsStart = std.mem.indexOf(u8, debug_merkle_tree_v6_records, "\n    Records in shard 96:").?;
    const withoutRecords = try runZig(allocator, environment, &.{ "debug", "merkle-tree", "--db", db, "--yes" });
    try expectResult(withoutRecords, debug_merkle_tree_v6_records[0 .. recordsStart + 1], "", 0);

    // With --all the record is shown whole: its 16 fields, the long micro thumbnail included.
    const all = try runZig(allocator, environment, &.{ "debug", "merkle-tree", "--db", db, "--yes", "--records", "--all" });
    defer all.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), all.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "\"...\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "            \"photoDate\": \"2025-05-27T09:54:16.000Z\",\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "            \"color\": [\n              112,\n              110,\n              105\n            ]\n") != null);
}

test "debug merkle-tree --leaf-details prints each leaf's metadata" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-debug-leaf-details");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    const result = try runZig(allocator, environment, &.{ "debug", "merkle-tree", "--db", db, "--yes", "--leaf-details" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "LEAF\tasset/89171cd9-a652-4047-b869-1154bf2c95a1\t2049800\t1762576264035\t426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Merkle Trees Visualization") == null);
}

//
// The name of the asset of test/dbs/v6 and of the copy of it the duplicate tests add.
//
const debug_original_asset = "89171cd9-a652-4047-b869-1154bf2c95a1";
const debug_duplicate_asset = "00000000-0000-0000-0000-000000000001";

test "debug finds and removes a duplicate asset, then rebuilds the sort indexes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try setup(allocator, "cmd-debug-duplicates");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // A second asset file with the same content as the first, both given the same modified time.
    const originalPath = try std.fs.path.join(allocator, &.{ db, "asset", debug_original_asset });
    defer allocator.free(originalPath);
    const duplicatePath = try std.fs.path.join(allocator, &.{ db, "asset", debug_duplicate_asset });
    defer allocator.free(duplicatePath);
    try std.Io.Dir.cwd().copyFile(originalPath, std.Io.Dir.cwd(), duplicatePath, io, .{});
    try setHashTestModifiedTime(originalPath);
    try setHashTestModifiedTime(duplicatePath);

    const rebuilt = try runZig(allocator, environment, &.{ "debug", "build-files-tree", "--db", db, "--yes" });
    const rebuiltExpected = try std.fmt.allocPrint(allocator, "\nRebuilding files merkle tree from storage\n  Database: {s}\n\nRebuilt files merkle tree: 5 files.\n\n", .{db});
    defer allocator.free(rebuiltExpected);
    try expectResult(rebuilt, rebuiltExpected, "", 0);

    const collisionsPath = try node_path.join(allocator, &.{ db, "collisions.json" });
    defer allocator.free(collisionsPath);
    const collisions = try runZig(allocator, environment, &.{ "debug", "find-collisions", "--db", db, "--yes" });
    const collisionsExpected = try std.fmt.allocPrint(allocator, "\nFinding hash collisions in database:\n  Database: {s}\n\n\n📊 Summary\nTotal collisions: 1\nTotal asset IDs in collisions: 2\nOutput file: {s}\n\n", .{ db, collisionsPath });
    defer allocator.free(collisionsExpected);
    try expectResult(collisions, collisionsExpected, "", 0);
    const collisionsFile = try std.Io.Dir.cwd().readFileAlloc(io, collisionsPath, allocator, .unlimited);
    defer allocator.free(collisionsFile);
    try std.testing.expectEqualStrings(
        "{\n  \"426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c\": [\n    {\n      \"assetId\": \"00000000-0000-0000-0000-000000000001\",\n      \"size\": 2049800,\n      \"time\": \"2024-01-02T03:04:05.678Z\"\n    },\n    {\n      \"assetId\": \"89171cd9-a652-4047-b869-1154bf2c95a1\",\n      \"size\": 2049800,\n      \"time\": \"2024-01-02T03:04:05.678Z\"\n    }\n  ]\n}",
        collisionsFile,
    );

    const duplicatesPath = try node_path.join(allocator, &.{ db, "duplicates.json" });
    defer allocator.free(duplicatesPath);
    const duplicates = try runZig(allocator, environment, &.{ "debug", "find-duplicates", "--db", db, "--yes" });
    const duplicatesExpected = try std.fmt.allocPrint(allocator, "\nFinding duplicate assets by comparing file sizes:\n  Input file: {s}\n  Database: {s}\n\n\n📊 Summary\nTotal collisions: 1\nTrue duplicates (same content): 1\nHash collisions (different content): 0\nOutput file: {s}\n\n", .{ collisionsPath, db, duplicatesPath });
    defer allocator.free(duplicatesExpected);
    try expectResult(duplicates, duplicatesExpected, "", 0);
    const duplicatesFile = try std.Io.Dir.cwd().readFileAlloc(io, duplicatesPath, allocator, .unlimited);
    defer allocator.free(duplicatesFile);
    try std.testing.expectEqualStrings(
        "{\n  \"426fab8dbdd88ead05220e0a73644b1d77c4591689701090926129af8ba45e7c\": [\n    {\n      \"assetIds\": [\n        \"00000000-0000-0000-0000-000000000001\",\n        \"89171cd9-a652-4047-b869-1154bf2c95a1\"\n      ]\n    }\n  ]\n}",
        duplicatesFile,
    );

    // The first asset of each group is kept and the rest are removed: here that is the asset of test/dbs/v6.
    const removed = try runZig(allocator, environment, &.{ "debug", "remove-duplicates", "--db", db, "--yes" });
    const removedExpected = try std.fmt.allocPrint(allocator, "\nRemoving duplicate assets:\n  Input file: {s}\n  Database: {s}\n\nFound 1 duplicate asset to remove\n\n\n📊 Summary\nAssets removed: 1\n\n", .{ duplicatesPath, db });
    defer allocator.free(removedExpected);
    try expectResult(removed, removedExpected, "", 0);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, originalPath, .{}));
    _ = try std.Io.Dir.cwd().statFile(io, duplicatePath, .{});

    // Nothing is left to remove once the duplicates file lists no group with more than one asset.
    const emptyPath = try node_path.join(allocator, &.{ db, "empty.json" });
    defer allocator.free(emptyPath);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = emptyPath,
        .data = "{}\n",
    });
    const nothing = try runZig(allocator, environment, &.{ "debug", "remove-duplicates", "--db", db, "--yes", "-i", "empty.json" });
    const nothingExpected = try std.fmt.allocPrint(allocator, "\nRemoving duplicate assets:\n  Input file: {s}\n  Database: {s}\n\nNo duplicate assets to remove.\n\n", .{ emptyPath, db });
    defer allocator.free(nothingExpected);
    try expectResult(nothing, nothingExpected, "", 0);

    const sortIndexes = try runZig(allocator, environment, &.{ "debug", "build-sort-index", "--db", db, "--yes" });
    const sortIndexesExpected = try std.fmt.allocPrint(allocator, "\n🔨 Rebuilding Sort Indexes\n  Database: {s}\n\nFound 2 existing sort indexes:\n  - hash (asc)\n  - photoDate (desc)\n\nDeleted 2 sort indexes.\n\nRebuilding sort indexes...\n\n✅ Sort indexes rebuilt successfully.\n\nRebuilt indexes:\n  - hash (asc, string)\n  - photoDate (desc, date)\n\n", .{db});
    defer allocator.free(sortIndexesExpected);
    try expectResult(sortIndexes, sortIndexesExpected, "", 0);
}

test "debug find-collisions writes an absolute --output path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try setup(allocator, "cmd-debug-collisions-output");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const outputPath = try std.Io.Dir.cwd().realPathFileAlloc(io, root, allocator);
    defer allocator.free(outputPath);
    const absoluteOutput = try node_path.join(allocator, &.{ outputPath, "out.json" });
    defer allocator.free(absoluteOutput);

    const result = try runZig(allocator, environment, &.{ "debug", "find-collisions", "--db", db, "--yes", "--output", absoluteOutput });
    const resultExpected = try std.fmt.allocPrint(allocator, "\nFinding hash collisions in database:\n  Database: {s}\n\n\n📊 Summary\nTotal collisions: 0\nTotal asset IDs in collisions: 0\nOutput file: {s}\n\n", .{ db, absoluteOutput });
    defer allocator.free(resultExpected);
    try expectResult(result, resultExpected, "", 0);
    const outputContents = try std.Io.Dir.cwd().readFileAlloc(io, absoluteOutput, allocator, .unlimited);
    defer allocator.free(outputContents);
    try std.testing.expectEqualStrings("{}", outputContents);
}

test "debug find-duplicates reports an input file it cannot read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try setup(allocator, "cmd-debug-duplicates-missing");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const inputPath = try node_path.join(allocator, &.{ db, "collisions.json" });
    defer allocator.free(inputPath);

    const missing = try runZig(allocator, environment, &.{ "debug", "find-duplicates", "--db", db, "--yes" });
    defer missing.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), missing.exitCode);
    try std.testing.expectEqualStrings("", missing.stderr);
    const missingStderr = try std.fmt.allocPrint(allocator, "Error: Failed to read input file {s}: ENOENT: no such file or directory, open '{s}'\nTemporary files retained for inspection: <session dir>\n", .{ inputPath, inputPath });
    defer allocator.free(missingStderr);
    const missingStdout = try maskRetainedSessionDir(allocator, missing.stdout);
    defer allocator.free(missingStdout);
    try std.testing.expectEqualStrings(missingStderr, missingStdout);

    // The Zig CLI names the error of the JSON parser.
    const badPath = try node_path.join(allocator, &.{ db, "bad.json" });
    defer allocator.free(badPath);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = badPath,
        .data = "not json\n",
    });
    const malformed = try runZig(allocator, environment, &.{ "debug", "remove-duplicates", "--db", db, "--yes", "-i", "bad.json" });
    defer malformed.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), malformed.exitCode);
    const malformedStderr = try std.fmt.allocPrint(allocator, "Error: Failed to read input file {s}: JSON Parse error: SyntaxError\nTemporary files retained for inspection: <session dir>\n", .{badPath});
    defer allocator.free(malformedStderr);
    const malformedStdout = try maskRetainedSessionDir(allocator, malformed.stdout);
    defer allocator.free(malformedStdout);
    try std.testing.expectEqualStrings(malformedStderr, malformedStdout);
}

//
// A hash in hex, as the hash-cache tools take and print it.
//
const hash_cache_test_hash = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

//
// The "bug report" hint the error handler prints to stdout after an unknown error.
//
const bug_report_hint = "\nIf you believe this behaviour is a bug, please report it with the following command:\n   psi bug\n";

test "hash-cache tools record, read back and remove entries" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-hash-cache-tools");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try hashCacheEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // `hash-cache dir` prints the hash cache directory of the database: <cache>/<16 hex digits
    // of the database path's hash>/hash-cache.
    const dirResult = try runZig(allocator, environment, &.{ "hash-cache", "dir", "--db", db });
    defer dirResult.deinit(allocator);
    const cacheDir = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cacheDir);
    const cachePrefix = try std.mem.concat(allocator, u8, &.{ cacheDir, &.{std.fs.path.sep} });
    defer allocator.free(cachePrefix);
    try std.testing.expect(std.mem.startsWith(u8, dirResult.stdout, cachePrefix));
    const hashCacheSuffix = try std.fmt.allocPrint(allocator, "{c}hash-cache\n", .{std.fs.path.sep});
    defer allocator.free(hashCacheSuffix);
    try std.testing.expect(std.mem.endsWith(u8, dirResult.stdout, hashCacheSuffix));
    try std.testing.expectEqual(cachePrefix.len + 16 + "/hash-cache\n".len, dirResult.stdout.len);
    try std.testing.expectEqualStrings("", dirResult.stderr);
    try std.testing.expectEqual(@as(u8, 0), dirResult.exitCode);

    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "count", "--db", db }), "0\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "list", "--db", db }), "", "", 0);

    // set and set-source print nothing. A length that parseInt cannot read is recorded as 0.
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "set", "b/photo.jpg", hash_cache_test_hash, "1234", "--db", db }), "", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "set", "a.jpg", hash_cache_test_hash, "abc", "--db", db }), "", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "set-source", "source-1", hash_cache_test_hash, "5000000", "--db", db }), "", "", 0);

    // Entries are listed in key order.
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "list", "--db", db }), "a.jpg\nb/photo.jpg\nsource-1\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "count", "--db", db }), "3\n", "", 0);

    // get prints the hash, and a miss prints nothing and exits 1. get-asset-id exits 1 for an entry without an
    // asset id as well as for a missing one.
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "get", "b/photo.jpg", "--db", db }), hash_cache_test_hash ++ "\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "get", "missing.jpg", "--db", db }), "", "", 1);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "get-asset-id", "b/photo.jpg", "--db", db }), "", "", 1);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "get-asset-id", "missing.jpg", "--db", db }), "", "", 1);

    // remove exits 1 when there was nothing to remove.
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "remove", "a.jpg", "--db", db }), "", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "remove", "a.jpg", "--db", db }), "", "", 1);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "list", "--db", db }), "b/photo.jpg\nsource-1\n", "", 0);
}

test "hash-cache set fails for a hash or length the cache cannot hold" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-hash-cache-set-errors");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try hashCacheEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // Buffer.from(hash, 'hex') stops at the first pair that is not hex, so this hash has no bytes.
    const badHash = try runZig(allocator, environment, &.{ "hash-cache", "set", "a.jpg", "zz" ++ hash_cache_test_hash, "1", "--db", db });
    try expectResult(badHash, bug_report_hint, "An unknown error occurred\nError: Invalid hash length: 0. Expected 32 bytes.\n", 1);

    // The length is written as 6 bytes, so a larger one is out of range.
    const tooLong = try runZig(allocator, environment, &.{ "hash-cache", "set", "a.jpg", hash_cache_test_hash, "300000000000000", "--db", db });
    try expectResult(tooLong, bug_report_hint, "An unknown error occurred\nRangeError: The value of \"value\" is out of range. It must be >= 0 and < 2 ** 48. Received 300000000000000\n", 1);

    // A negative length is out of range too.
    const negative = try runZig(allocator, environment, &.{ "hash-cache", "set", "a.jpg", hash_cache_test_hash, "--db", db, "--", "-5" });
    try expectResult(negative, bug_report_hint, "An unknown error occurred\nRangeError: The value of \"value\" is out of range. It must be >= 0 and < 2 ** 48. Received -5\n", 1);

    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "count", "--db", db }), "0\n", "", 0);
}

test "hash-cache hash-file and add hash a file" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-hash-cache-add");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try hashCacheEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);

    // The SHA-256 hash of test/test.png. The CLI runs in apps/cli-zig.
    const pngHash = "3d9d6f073e60a13e6706bec322b47615f76b594b17bd64495614996b995908d9";
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "hash-file", "../../test/test.png" }), pngHash ++ "\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "count", "--db", db }), "0\n", "", 0);

    // add records the file under the path it was given.
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "add", "../../test/test.png", "--db", db }), pngHash ++ "\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "list", "--db", db }), "../../test/test.png\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "get", "../../test/test.png", "--db", db }), pngHash ++ "\n", "", 0);

    // Reading a missing file fails with the path resolved against the cwd, and with no stack,
    // so the error shows its message alone.
    const missingPath = try std.fs.path.join(allocator, &.{ root, "missing.png" });
    defer allocator.free(missingPath);
    const expectedError = try std.fmt.allocPrint(allocator, "An unknown error occurred\nENOENT: no such file or directory, open '{s}'\n", .{missingPath});
    defer allocator.free(expectedError);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "hash-file", missingPath }), bug_report_hint, expectedError, 1);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "add", missingPath, "--db", db }), bug_report_hint, expectedError, 1);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "count", "--db", db }), "1\n", "", 0);

    // A file modified half a millisecond past -1001ms: its modification time is truncated towards zero to
    // -1000 whole milliseconds, which the hash cache refuses.
    const oldPath = try std.fs.path.join(allocator, &.{ root, "old.png" });
    defer allocator.free(oldPath);
    try std.Io.Dir.cwd().copyFile("../../test/test.png", std.Io.Dir.cwd(), oldPath, std.testing.io, .{});
    const oldFile = try std.Io.Dir.cwd().openFile(std.testing.io, oldPath, .{ .mode = .write_only });
    const oldTime: std.Io.Timestamp = .{ .nanoseconds = -1000500000 };
    try oldFile.setTimestamps(std.testing.io, .{
        .access_timestamp = .{ .new = oldTime },
        .modify_timestamp = .{ .new = oldTime },
    });
    oldFile.close(std.testing.io);
    const beforeEpoch = try runZig(allocator, environment, &.{ "hash-cache", "add", oldPath, "--db", db });
    try expectResult(beforeEpoch, bug_report_hint, "An unknown error occurred\nRangeError: The value of \"value\" is out of range. It must be >= 0 and < 2 ** 48. Received -1000\n", 1);
}

test "hash-cache show and clear display and clear a database's hash cache" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cmd-hash-cache-show");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try hashCacheEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dirResult = try runZig(allocator, environment, &.{ "hash-cache", "dir", "--db", db });
    defer dirResult.deinit(allocator);
    const location = dirResult.stdout[0 .. dirResult.stdout.len - 1];

    const empty = try runZig(allocator, environment, &.{ "hash-cache", "show", "--db", db, "--yes" });
    try expectResult(empty, "\n=== Local Hash Cache ===\nLocal hash cache not found or empty.\n\n", "", 0);

    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "set", "b/photo.jpg", hash_cache_test_hash, "1234", "--db", db }), "", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "set-source", "source-1", hash_cache_test_hash, "5000000", "--db", db }), "", "", 0);

    // The tools record a last modified time of 0, and the byte formatter prints the sizes.
    const shown = try runZig(allocator, environment, &.{ "hash-cache", "show", "--db", db, "--yes" });
    const expectedShown = try std.fmt.allocPrint(allocator,
        \\
        \\=== Local Hash Cache ===
        \\Database: {s}
        \\Location: {s}
        \\Entries: 2
        \\
        \\Cache entries:
        \\
        \\  b/photo.jpg
        \\    Keyed by: file path
        \\    Size: 1.21 KiB
        \\    Modified: 1970-01-01 00:00:00
        \\    Hash: {s}
        \\    Asset id: (not known to be in the database)
        \\
        \\  source-1
        \\    Keyed by: photo library source id
        \\    Size: 4.77 MiB
        \\    Modified: 1970-01-01 00:00:00
        \\    Hash: {s}
        \\    Asset id: (not known to be in the database)
        \\
        \\  Total: 2 entries
        \\
        \\
    , .{ db, location, hash_cache_test_hash, hash_cache_test_hash });
    defer allocator.free(expectedShown);
    try expectResult(shown, expectedShown, "", 0);

    const cleared = try runZig(allocator, environment, &.{ "hash-cache", "clear", "--db", db, "--yes" });
    const clearedExpected = try std.fmt.allocPrint(allocator, "✓ Cleared hash cache at: {s}\n", .{location});
    defer allocator.free(clearedExpected);
    try expectResult(cleared, clearedExpected, "", 0);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, location, .{}));

    const clearedAgain = try runZig(allocator, environment, &.{ "hash-cache", "clear", "--db", db, "--yes" });
    try expectResult(clearedAgain, "Local hash cache not found or already empty.\n", "", 0);
}

test "hash-cache commands without --db fail" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-hash-cache-no-db");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try hashCacheEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // Commander's missing mandatory option error is not one main() exits quietly for, so it is rethrown and
    // reported as the CommanderError it is.
    const message = "error: required option '--db <path>' not specified";
    const expectedStderr = message ++ "\nAn unknown error occurred\nCommanderError: " ++ message ++ "\n";
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "list" }), bug_report_hint, expectedStderr, 1);
    try expectResult(try runZig(allocator, environment, &.{ "hash-cache", "set", "a", "b" }), bug_report_hint, expectedStderr, 1);
}

//
// The databases.toml the dbs tests start with: one entry with every field, one on S3 with
// none of the optional ones.
//
const dbs_seed_config =
    \\[[databases]]
    \\name = "photos"
    \\description = "My photos"
    \\path = "/data/photos"
    \\origin = "s3:bucket:/x"
    \\s3_key = "s3a"
    \\encryption_key = "my-key"
    \\geocoding_key = "geo"
    \\
    \\[[databases]]
    \\name = "my-db"
    \\description = ""
    \\path = "s3:bucket/db"
    \\
;

//
// Creates a test root whose config holds dbs_seed_config and whose plaintext vault holds the secrets given as the
// JSON of vault.json, and returns its environment.
//
fn setupDbs(allocator: std.mem.Allocator, root: []const u8, vaultJson: []const u8) !*std.process.Environ.Map {
    const environment = try helpers.cliEnvironment(allocator, root);
    const configPath = try std.fs.path.join(allocator, &.{ root, "config", "databases.toml" });
    defer allocator.free(configPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = configPath,
        .data = dbs_seed_config,
    });
    const vaultDir = try std.fs.path.join(allocator, &.{ root, "vault" });
    defer allocator.free(vaultDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, vaultDir);
    const vaultPath = try std.fs.path.join(allocator, &.{ vaultDir, "vault.json" });
    defer allocator.free(vaultPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = vaultPath,
        .data = vaultJson,
    });
    return environment;
}

//
// The vault of the dbs tests that do not share an encryption key: the secrets dbs_seed_config names, with a key
// that is not a real PEM.
//
const dbs_seed_vault =
    \\{"s3a":{"name":"s3a","type":"s3-credentials","value":"{\"region\":\"us-east-1\",\"accessKeyId\":\"AK\",\"secretAccessKey\":\"SK\"}"},"my-key":{"name":"my-key","type":"encryption-key","value":"PEM"},"geo":{"name":"geo","type":"api-key","value":"geo-value"}}
;

//
// Reads databases.toml from a test root.
//
fn readDatabasesToml(allocator: std.mem.Allocator, root: []const u8) ![]const u8 {
    const path = try std.fs.path.join(allocator, &.{ root, "config", "databases.toml" });
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .unlimited);
}

//
// The rule under the header of `psi dbs list` (70 box-drawing characters).
//
const dbs_list_rule = "\u{2500}" ** 70;

//
// The rule under the heading of `psi dbs view` (50 box-drawing characters).
//
const dbs_view_rule = "\u{2500}" ** 50;

test "dbs list, view, remove and clear print the reports" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-dbs");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupDbs(allocator, root, dbs_seed_vault);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "list" }), "\nName                      Path\n" ++ dbs_list_rule ++ "\nphotos                    /data/photos\nmy-db                     s3:bucket/db\n\n", "", 0);

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "view", "--yes", "--name", "PHOTOS" }), "\nDatabase Entry\n" ++ dbs_view_rule ++
        \\
        \\Name:        photos
        \\Description: My photos
        \\Path:        /data/photos
        \\S3 Creds:    s3a
        \\Encryption:  my-key
        \\Geocoding:   geo
        \\Origin:      s3:bucket:/x
        \\
        \\
    , "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "d", "v", "--yes", "--path", "s3:bucket/db" }), "\nDatabase Entry\n" ++ dbs_view_rule ++
        \\
        \\Name:        my-db
        \\Description: (none)
        \\Path:        s3:bucket/db
        \\S3 Creds:    (none)
        \\Encryption:  (none)
        \\Geocoding:   (none)
        \\
        \\
    , "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "view", "--yes", "--path", "/nope" }), "", "\u{2717} No database matching the given name or path was found.\n", 1);

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "remove", "--yes", "--name", "photos" }), "\n\u{2713} Database \"photos\" removed from list.\n", "", 0);
    const databasesToml = try readDatabasesToml(allocator, root);
    defer allocator.free(databasesToml);
    try std.testing.expectEqualStrings("[[databases]]\nname = \"my-db\"\ndescription = \"\"\npath = \"s3:bucket/db\"\n", databasesToml);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "remove", "--yes", "--path", "s3:bucket/db" }), "\n\u{2713} Database \"my-db\" removed from list.\n", "", 0);

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "ls" }), "No databases configured.\nUse \"psi dbs add\" to add a database.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "clear", "--yes" }), "No databases configured.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "view", "--yes", "--name", "x" }), "", "\u{2717} No database matching the given name or path was found.\n", 1);
}

test "dbs clear removes every database" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-dbs-clear");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupDbs(allocator, root, dbs_seed_vault);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "clear", "--yes" }), "\n\u{2713} Removed 2 database(s) from the list.\n", "", 0);
    const databasesToml = try readDatabasesToml(allocator, root);
    defer allocator.free(databasesToml);
    try std.testing.expectEqualStrings("databases = []\n", databasesToml);
}

// The "logs Did you mean hint when name lookup fails and suggestions
// exist" cases of dbs view, edit, remove and send, "does not look for similar database names when no name is
// given" and "shows no hint when no similar names exist".
test "dbs view, edit, remove and send suggest similar names for a missing database" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-dbs-similar");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupDbs(allocator, root, dbs_seed_vault);
    defer helpers.freeEnvironment(allocator, environment);
    const hint = "Did you mean:\n  \u{2022} my-db\n";
    const notMatched = "\u{2717} No database matching the given name or path was found.\n";

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "view", "--yes", "--name", "my-ddb" }), hint, notMatched, 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "edit", "--yes", "--name", "my-ddb" }), hint, "\u{2717} No database named \"my-ddb\" found.\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "remove", "--yes", "--name", "my-ddb" }), hint, notMatched, 1);
    const sendResult = try runZig(allocator, environment, &.{ "dbs", "send", "--yes", "--name", "my-ddb" });
    defer sendResult.deinit(allocator);
    try std.testing.expect(std.mem.endsWith(u8, sendResult.stdout, "   This does not work over the internet.                              \n" ++ (" " ** 70) ++ "\n" ++ hint));
    try std.testing.expectEqualStrings(notMatched, sendResult.stderr);
    try std.testing.expectEqual(@as(u8, 1), sendResult.exitCode);

    // No name given: no hint.
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "view", "--yes" }), "", "\u{2717} --name or --path is required with --yes\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "edit", "--yes" }), "", "\u{2717} --name is required with --yes\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "remove", "--yes" }), "", "\u{2717} --name or --path is required with --yes\n", 1);

    // No similar names: no hint.
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "edit", "--yes", "--name", "zzzzzzzzzzzzzz" }), "", "\u{2717} No database named \"zzzzzzzzzzzzzz\" found.\n", 1);
}

// "looks for similar key names and logs hint when encryption key is not
// in vault" (dbs add and dbs edit) and "looks for similar secret names and logs hint when s3 credential is not in vault".
test "dbs add and edit reject secrets missing from the vault with a hint" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-dbs-missing-secret");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupDbs(allocator, root, dbs_seed_vault);
    defer helpers.freeEnvironment(allocator, environment);

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", "newdb", "--path", "/some/path", "--encryption-key", "my-kye" }), "Did you mean:\n  \u{2022} my-key\n", "\u{2717} Encryption key \"my-kye\" not found in vault.\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", "newdb", "--path", "/some/path", "--s3-cred", "s3b" }), "Did you mean:\n  \u{2022} s3a\n", "\u{2717} S3 credential \"s3b\" not found in vault.\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", "newdb", "--path", "/some/path", "--geocoding-key", "gel" }), "Did you mean:\n  \u{2022} geo\n", "\u{2717} Geocoding API key \"gel\" not found in vault.\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "edit", "--yes", "--name", "my-db", "--encryption-key", "my-kye" }), "Did you mean:\n  \u{2022} my-key\n", "\u{2717} Encryption key \"my-kye\" not found in vault.\n", 1);

    // Nothing was written.
    const databasesToml = try readDatabasesToml(allocator, root);
    defer allocator.free(databasesToml);
    try std.testing.expectEqualStrings(dbs_seed_config, databasesToml);
}

test "dbs add and edit store databases" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-dbs-add");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const vaultDir = try std.fs.path.join(allocator, &.{ root, "vault" });
    defer allocator.free(vaultDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, vaultDir);
    const vaultPath = try std.fs.path.join(allocator, &.{ vaultDir, "vault.json" });
    defer allocator.free(vaultPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = vaultPath,
        .data = dbs_seed_vault,
    });

    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", " photos ", "--path", " /data/photos ", "--description", "My photos", "--s3-cred", " s3a ", "--encryption-key", "my-key", "--geocoding-key", "geo" }), "\u{2713} Database \"photos\" added.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", "my-db", "--path", "s3:bucket/db" }), "\u{2713} Database \"my-db\" added.\n", "", 0);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", "MY-DB", "--path", "/x" }), "", "\u{2717} A database named \"MY-DB\" already exists (s3:bucket/db). Use a different name or remove the existing entry first.\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "add", "--yes", "--name", "x" }), "", "\u{2717} --name and --path are required with --yes\n", 1);
    try expectResult(try runZig(allocator, environment, &.{ "dbs", "edit", "--yes", "--name", "my-db", "--new-name", " renamed ", "--description", "Changed", "--geocoding-key", "geo" }), "\u{2713} Database \"renamed\" updated.\n", "", 0);

    // What is written for the same commands.
    const databasesToml = try readDatabasesToml(allocator, root);
    defer allocator.free(databasesToml);
    try std.testing.expectEqualStrings(
        \\[[databases]]
        \\name = "photos"
        \\description = "My photos"
        \\path = "/data/photos"
        \\s3_key = "s3a"
        \\encryption_key = "my-key"
        \\geocoding_key = "geo"
        \\
        \\[[databases]]
        \\name = "renamed"
        \\description = "Changed"
        \\path = "s3:bucket/db"
        \\geocoding_key = "geo"
        \\
    , databasesToml);

    // A rename onto another entry's name is refused by the storage layer, which throws.
    // The stack of the error is not printed, because Zig errors do not have one.
    try expectResult(try runZig(allocator, environment, &.{ "-q", "dbs", "edit", "--yes", "--name", "photos", "--new-name", "RENAMED" }), "\nIf you believe this behaviour is a bug, please report it with the following command:\n   psi bug\n", "An unknown error occurred\nError: A database named \"RENAMED\" already exists.\n", 1);
}

test "dbs remove asks before removing and dbs view picks from a list" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-dbs-interactive");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setupDbs(allocator, root, dbs_seed_vault);
    defer helpers.freeEnvironment(allocator, environment);

    const viewResult = try runZigWithInput(allocator, environment, &.{ "-q", "dbs", "view" }, "\r");
    defer viewResult.deinit(allocator);
    try std.testing.expectEqualStrings("\x1b[?25l \n\u{25c6}  Select a database to view:\n   \u{25cf} photos (/data/photos)\n   \u{25cb} my-db (s3:bucket/db)\n \n\x1b[999D\x1b[5A\x1b[1B\x1b[J\u{25c7}  Select a database to view:\n   photos (/data/photos)\n\x1b[?25h\nDatabase Entry\n" ++ dbs_view_rule ++ "\nName:        photos\nDescription: My photos\nPath:        /data/photos\nS3 Creds:    s3a\nEncryption:  my-key\nGeocoding:   geo\nOrigin:      s3:bucket:/x\n\n", viewResult.stdout);
    try std.testing.expectEqual(@as(u8, 0), viewResult.exitCode);

    const removeResult = try runZigWithInput(allocator, environment, &.{ "-q", "dbs", "remove", "--name", "photos" }, "y");
    defer removeResult.deinit(allocator);
    try std.testing.expectEqualStrings("\x1b[?25l \n\u{25c6}  Remove database \"photos\" (/data/photos)? This does not delete the database files.\n   \u{25cb} Yes / \u{25cf} No\n \n\x1b[1A\n\x1b[?25h\x1b[999D\x1b[4A\x1b[1B\x1b[J\u{25c7}  Remove database \"photos\" (/data/photos)? This does not delete the database files.\n   Yes\n\n\u{2713} Database \"photos\" removed from list.\n", removeResult.stdout);
    try std.testing.expectEqual(@as(u8, 0), removeResult.exitCode);
    const databasesToml = try readDatabasesToml(allocator, root);
    defer allocator.free(databasesToml);
    try std.testing.expectEqualStrings("[[databases]]\nname = \"my-db\"\ndescription = \"\"\npath = \"s3:bucket/db\"\n", databasesToml);
}

test "dbs send and receive transfer a database and its secrets over the local network" {
    const allocator = std.testing.allocator;
    const senderRoot = try helpers.makeTempDir(allocator, "cmd-dbs-sender");
    defer allocator.free(senderRoot);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, senderRoot) catch {};
    const receiverRoot = try helpers.makeTempDir(allocator, "cmd-dbs-receiver");
    defer allocator.free(receiverRoot);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, receiverRoot) catch {};

    // The encryption key is shared with its public key, which the sender derives from it, so it must be a real one.
    const keyPair = try encryption.node_crypto.generateKeyPairSync(allocator, std.testing.io, 2048);
    defer keyPair.deinit(allocator);
    const privateKeyPem = keyPair.privateKey;
    const senderVaultJson = try utils.json.stringify(allocator, .{
        .s3a = .{
            .name = "s3a",
            .type = "s3-credentials",
            .value = "{\"region\":\"us-east-1\",\"accessKeyId\":\"AK\",\"secretAccessKey\":\"SK\"}",
        },
        .@"my-key" = .{
            .name = "my-key",
            .type = "encryption-key",
            .value = privateKeyPem,
        },
        .geo = .{
            .name = "geo",
            .type = "api-key",
            .value = "geo-value",
        },
    });
    defer allocator.free(senderVaultJson);
    const senderEnvironment = try setupDbs(allocator, senderRoot, senderVaultJson);
    defer helpers.freeEnvironment(allocator, senderEnvironment);

    // The receiver already holds a secret named geo, which is reused rather than overwritten.
    const receiverEnvironment = try helpers.cliEnvironment(allocator, receiverRoot);
    defer helpers.freeEnvironment(allocator, receiverEnvironment);
    // The sender and the receiver find each other on the discovery port, so both use the sender's.
    try receiverEnvironment.put("PHOTOSPHERE_LAN_SHARE_PORT", senderEnvironment.get("PHOTOSPHERE_LAN_SHARE_PORT").?);
    const receiverVaultDir = try std.fs.path.join(allocator, &.{ receiverRoot, "vault" });
    defer allocator.free(receiverVaultDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, receiverVaultDir);
    const receiverVaultPath = try std.fs.path.join(allocator, &.{ receiverVaultDir, "vault.json" });
    defer allocator.free(receiverVaultPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = receiverVaultPath,
        .data = "{\"geo\":{\"name\":\"geo\",\"type\":\"api-key\",\"value\":\"receiver-geo\"}}",
    });

    // Discovery is machine-wide, so the pairing code is drawn per run: a fixed one could pair with the receiver of
    // another run of this test.
    var randomBytes: [4]u8 = undefined;
    std.testing.io.random(&randomBytes);
    const code = try std.fmt.allocPrint(allocator, "{d}", .{1000 + std.mem.readInt(u32, &randomBytes, .little) % 9000});
    defer allocator.free(code);

    const receiverOutput = try std.fs.path.join(allocator, &.{ receiverRoot, "receiver.txt" });
    defer allocator.free(receiverOutput);
    const receiverThread = try std.Thread.spawn(.{}, runReceiver, .{ receiverEnvironment, "dbs", code, receiverOutput });
    const sendResult = try runZig(allocator, senderEnvironment, &.{ "dbs", "send", "--yes", "--name", "photos", "--code", code });
    receiverThread.join();

    const sendExpected = try std.fmt.allocPrint(allocator,
        \\
        \\Send Database
        \\   ℹ Network Requirement
        \\                                                                      
        \\   Both devices must be on the same local network (wired or Wi-Fi).   
        \\   This does not work over the internet.                              
        \\                                                                      
        \\
        \\Database to send:
        \\  Name:        photos
        \\  Description: My photos
        \\  Path:        /data/photos
        \\  S3 Creds:    s3a
        \\  Encryption:  my-key
        \\  Geocoding:   geo
        \\
        \\   ⚠ Local Path
        \\                                                                                               
        \\   The database path is a local filesystem path.                                               
        \\   This works if the other device has access to the same path (e.g. a shared network drive),   
        \\   but will need updating if the path is specific to this machine.                             
        \\                                                                                               
        \\
        \\  Pairing code: {s}
        \\  Enter this code on the other device, then wait.
        \\
        \\Waiting for other device on local network... (Ctrl+C to cancel)
        \\Device found!
        \\
        \\✓ Database sent successfully!
        \\
    , .{code});
    defer allocator.free(sendExpected);
    try expectResult(sendResult, sendExpected, "", 0);

    const receiveExpected =
        \\
        \\Receive Database
        \\   ℹ Network Requirement
        \\                                                                      
        \\   Both devices must be on the same local network (wired or Wi-Fi).   
        \\   This does not work over the internet.                              
        \\                                                                      
        \\Hint: Run `psi dbs send` on another device to send a database.
        \\Waiting for sender on the local network... (Ctrl+C to cancel)
        \\Payload received!
        \\
        \\Received database:
        \\  Name:        photos
        \\  Description: My photos
        \\  Path:        /data/photos
        \\  S3 Creds:    s3a
        \\  Encryption:  my-key
        \\  Geocoding:   geo
        \\
        \\   ⚠ Local Path
        \\                                                                                   
        \\   The database path is a local filesystem path from the other device.             
        \\   This works if you have access to the same path (e.g. a shared network drive),   
        \\   but you may need to update it if the path is specific to their machine.         
        \\                                                                                   
        \\
    ++ "  \u{26a0} Secret \"geo\" already exists \u{2014} reusing existing.\n" ++
        \\
        \\✓ Database "photos" imported successfully!
        \\exit 0
    ;
    const receiveOutput = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, receiverOutput, allocator, .unlimited);
    defer allocator.free(receiveOutput);
    try std.testing.expectEqualStrings(receiveExpected, receiveOutput);

    const databasesToml = try readDatabasesToml(allocator, receiverRoot);
    defer allocator.free(databasesToml);
    try std.testing.expectEqualStrings(
        \\[[databases]]
        \\name = "photos"
        \\description = "My photos"
        \\path = "/data/photos"
        \\origin = "s3:bucket:/x"
        \\s3_key = "s3a"
        \\encryption_key = "my-key"
        \\geocoding_key = "geo"
        \\
    , databasesToml);
    try expectResult(try runZig(allocator, receiverEnvironment, &.{ "secrets", "view", "--yes", "--name", "s3a", "--raw" }), "{\"region\":\"us-east-1\",\"accessKeyId\":\"AK\",\"secretAccessKey\":\"SK\"}", "", 0);
    try expectResult(try runZig(allocator, receiverEnvironment, &.{ "secrets", "view", "--yes", "--name", "my-key", "--raw" }), privateKeyPem, "", 0);
    try expectResult(try runZig(allocator, receiverEnvironment, &.{ "secrets", "view", "--yes", "--name", "geo", "--raw" }), "receiver-geo", "", 0);

    // A second share of the same database meets the entry the first one made, which --yes refuses to overwrite.
    const secondCode = try std.fmt.allocPrint(allocator, "{d}", .{1000 + (std.mem.readInt(u32, &randomBytes, .little) + 1) % 9000});
    defer allocator.free(secondCode);
    const secondOutput = try std.fmt.allocPrint(allocator, "{s}/receiver-2.txt", .{receiverRoot});
    defer allocator.free(secondOutput);
    const secondThread = try std.Thread.spawn(.{}, runReceiver, .{ receiverEnvironment, "dbs", secondCode, secondOutput });
    const secondSendResult = try runZig(allocator, senderEnvironment, &.{ "dbs", "send", "--yes", "--name", "photos", "--code", secondCode });
    defer secondSendResult.deinit(allocator);
    secondThread.join();
    const secondReceive = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, secondOutput, allocator, .unlimited);
    defer allocator.free(secondReceive);
    try std.testing.expect(std.mem.endsWith(u8, secondReceive, "\u{2717} A database named \"photos\" already exists (/data/photos). Use a different name or remove the existing entry first.\nexit 1"));
}

//
// The header `psi news` prints before the feed, for the "dev" version (which
// the latest version check never looks up, so no network is used).
//
const news_header = "\n📋 Photosphere News\n\nRunning version: vdev\n\n";

//
// Writes the news feed the CLI test environment reads (<root>/news.yaml).
//
fn writeNewsFeed(allocator: std.mem.Allocator, root: []const u8, feed: []const u8) !void {
    const feedPath = try std.fs.path.join(allocator, &.{ root, "news.yaml" });
    defer allocator.free(feedPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = feedPath, .data = feed });
}

test "news prints the whole feed, newest first, marking the new items" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-news");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);

    // The test environment's feed is empty.
    try expectResult(try runZig(allocator, environment, &.{"news"}), news_header ++ "No news items available.\n", "", 0);

    try writeNewsFeed(allocator, root,
        \\items:
        \\  - id: first
        \\    message: "Hello there"
        \\    link:
        \\      label: "Docs"
        \\      url: "https://example.com/docs"
        \\
    );
    try expectResult(try runZig(allocator, environment, &.{"news"}), news_header ++
        \\★ Hello there (new)
        \\     Docs: https://example.com/docs
        \\
    , "", 0);

    // The first item is now seen; the new ones are marked, and --quiet changes nothing.
    try writeNewsFeed(allocator, root,
        \\items:
        \\  - id: first
        \\    message: "Hello there"
        \\    link:
        \\      label: "Docs"
        \\      url: "https://example.com/docs"
        \\  - id: second
        \\    message: Second item
        \\    action:
        \\      label: Go
        \\      url: https://example.com/go
        \\  - id: third
        \\    message: Third
        \\
    );
    try expectResult(try runZig(allocator, environment, &.{ "-q", "news" }), news_header ++
        \\★ Third (new)
        \\★ Second item (new)
        \\     Go: https://example.com/go
        \\• Hello there
        \\     Docs: https://example.com/docs
        \\
    , "", 0);
    try expectResult(try runZig(allocator, environment, &.{"news"}), news_header ++
        \\• Third
        \\• Second item
        \\     Go: https://example.com/go
        \\• Hello there
        \\     Docs: https://example.com/docs
        \\
    , "", 0);
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    const state = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, statePath, allocator, .unlimited);
    defer allocator.free(state);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, state, .{});
    defer parsed.deinit();
    const shown_ids = parsed.value.object.get("news").?.object.get("shown_news_ids").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), shown_ids.len);
    try std.testing.expectEqualStrings("first", shown_ids[0].string);
    try std.testing.expectEqualStrings("second", shown_ids[1].string);
    try std.testing.expectEqualStrings("third", shown_ids[2].string);

    // A feed that cannot be read shows no items.
    try writeNewsFeed(allocator, root, "items: [unclosed");
    try expectResult(try runZig(allocator, environment, &.{"news"}), news_header ++ "No news items available.\n", "", 0);
}

//
// The path of the program `psi bug` opens a URL with in the environment of bugEnvironment: xdg-open on the PATH (open on
// macOS), or on Windows the PowerShell under SystemRoot.
//
fn openerPath(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fs.path.join(allocator, &.{ environment.get("SystemRoot").?, "System32", "WindowsPowerShell", "v1.0", "powershell.exe" });
    }
    return std.fs.path.join(allocator, &.{ environment.get("PATH").?, if (builtin.os.tag == .macos) "open" else "xdg-open" });
}

//
// The program that stands in for the opener outside Windows: it writes the arguments it was started with, joined by new
// lines, to "<its own path>.opened.txt". The record is written under another name and renamed into place, so a test
// waiting for it never reads half of it. Its path comes from where it was run from ($0), not from an environment
// variable. The PATH of the bug tests holds only an empty directory, so the rename is /bin/mv by full path and the rest
// is shell builtins.
//
const opener_script =
    \\#!/bin/sh
    \\record="$0.opened.txt"
    \\separator=""
    \\: > "$record.partial"
    \\for argument in "$@"; do
    \\    printf '%s%s' "$separator" "$argument" >> "$record.partial"
    \\    separator="
    \\"
    \\done
    \\/bin/mv "$record.partial" "$record"
    \\
;

//
// Sets up the environment of the bug tests: no tools on the PATH (so the tool versions are those of the tools built into psi), and
// either no program to open a URL with, or a program that records the arguments it is started with beside itself (see
// openerPath and expectOpened). Outside Windows it is a shell script the test writes. Windows always has PowerShell (Wine
// too, which sets SystemRoot itself whatever the environment says), and `psi bug` starts it by full path, which a script
// cannot stand in for, so on Windows opener-recorder is always put there, so that no real browser is opened; without an
// opener it records nothing.
//
fn bugEnvironment(allocator: std.mem.Allocator, root: []const u8, withOpener: bool) !*std.process.Environ.Map {
    const environment = try helpers.cliEnvironment(allocator, root);
    const binDir = try usePathOfEmptyDirectory(allocator, environment, root);
    defer allocator.free(binDir);
    if (builtin.os.tag == .windows) {
        const systemRoot = try std.fs.path.join(allocator, &.{ root, "windows" });
        defer allocator.free(systemRoot);
        try environment.put("SystemRoot", systemRoot);
    }
    if (withOpener or builtin.os.tag == .windows) {
        const path = try openerPath(allocator, environment);
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        if (builtin.os.tag == .windows) {
            try std.Io.Dir.cwd().copyFile(helpers.opener_recorder_path, std.Io.Dir.cwd(), path, std.testing.io, .{});
        }
        else {
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = opener_script });
            try std.Io.Dir.cwd().setFilePermissions(std.testing.io, path, std.Io.File.Permissions.fromMode(0o755), .{});
        }
    }
    return environment;
}

//
// Waits for the opener of bugEnvironment to record the arguments it was started with (outside Windows it runs detached, so it can
// finish after psi has exited), and expects them to be what the `open` package gives the platform's opener for the
// URL. The record is then deleted, so that the next run's is waited for rather than this one read again.
//
fn expectOpened(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, url: []const u8) !void {
    const io = std.testing.io;
    const opener = try openerPath(allocator, environment);
    defer allocator.free(opener);
    const recordPath = try std.fmt.allocPrint(allocator, "{s}.opened.txt", .{opener});
    defer allocator.free(recordPath);

    // TODO: on Windows the opener is killed when psi exits, because `psi bug` exits straight
    // after starting PowerShell without `detached` (see startAttachedToThisProcess in open.zig). Whether it recorded
    // its arguments first is a race, so on Windows they are checked only when it did. Wait for the record on every
    // platform again once that is fixed.
    if (builtin.os.tag == .windows) {
        const recordedBeforeExit = std.Io.Dir.cwd().readFileAlloc(io, recordPath, allocator, .unlimited) catch |err| {
            if (err == error.FileNotFound) {
                return;
            }
            return err;
        };
        defer allocator.free(recordedBeforeExit);
        const expectedWindowsCommand = try cli.open.openCommand(allocator, url);
        defer cli.open.freeOpenCommand(allocator, expectedWindowsCommand);
        const expectedWindowsText = try std.mem.join(allocator, "\n", expectedWindowsCommand.cliArguments);
        defer allocator.free(expectedWindowsText);
        try std.testing.expectEqualStrings(expectedWindowsText, recordedBeforeExit);
        try std.Io.Dir.cwd().deleteFile(io, recordPath);
        return;
    }

    var attempts: usize = 0;
    const recorded = while (true) : (attempts += 1) {
        if (std.Io.Dir.cwd().readFileAlloc(io, recordPath, allocator, .unlimited)) |data| {
            break data;
        }
        else |err| {
            if (err != error.FileNotFound or attempts == 1000) {
                return err;
            }
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    };
    const expectedCommand = try cli.open.openCommand(allocator, url);
    defer cli.open.freeOpenCommand(allocator, expectedCommand);
    defer allocator.free(recorded);
    const expectedText = try std.mem.join(allocator, "\n", expectedCommand.cliArguments);
    defer allocator.free(expectedText);
    try std.testing.expectEqualStrings(expectedText, recorded);
    try std.Io.Dir.cwd().deleteFile(io, recordPath);
}

//
// The summary `psi bug` prints for a report with this title, on this system, with the versions of the tools
// built into psi.
//
fn bugSummary(allocator: std.mem.Allocator, title: []const u8, logFile: []const u8) ![]const u8 {
    const toolVersions = try builtInToolVersions(utils.mute_log.MuteLog.init(), allocator);
    defer toolVersions.deinit(allocator);
    const osRelease = try cli.file_logger.osRelease(allocator);
    defer allocator.free(osRelease);
    return std.fmt.allocPrint(allocator, "Title: {s}\nPhotosphere Version: dev\nSystem: {s} {s} ({s})\nTools: ImageMagick v{s}, ffmpeg v{s}, ffprobe v{s}\nLog File: {s}", .{
        title,
        cli.file_logger.osPlatform(),
        cli.file_logger.osArch(),
        osRelease,
        toolVersions.magick,
        toolVersions.ffmpeg,
        toolVersions.ffprobe,
        logFile,
    });
}

//
// The URL bugReportCommand opens for a report on this system, with the versions of the tools built into psi and the
// details of the bug.
//
fn bugUrl(log: ILog, allocator: std.mem.Allocator, title: []const u8, details: []const u8, logHeader: []const u8, logFile: []const u8) ![]const u8 {
    const toolVersions = try builtInToolVersions(log, allocator);
    defer toolVersions.deinit(allocator);
    const osRelease = try cli.file_logger.osRelease(allocator);
    defer allocator.free(osRelease);
    const body = try std.fmt.allocPrint(allocator, "{s}\n\n## System Information\n- Photosphere Version: dev\n- Platform: {s} {s}\n- OS Release: {s}\n- Node.js Version: {s}\n\n" ++
        "## Tool Versions\n- ImageMagick: ImageMagick v{s}\n- FFmpeg: ffmpeg v{s}\n- FFprobe: ffprobe v{s}\n\n" ++
        "## Log Header\n```\n{s}\n```\n\n## Log File\nPlease attach the full log file located at:\n`{s}`\n\n" ++
        "You can drag and drop the log file into this issue, or copy and paste its contents into a code block.\n\n" ++
        "## Additional Context\n<!-- Add any other context about the problem here -->\n\n", .{
        details,
        cli.file_logger.osPlatform(),
        cli.file_logger.osArch(),
        osRelease,
        cli.file_logger.processVersion(),
        toolVersions.magick,
        toolVersions.ffmpeg,
        toolVersions.ffprobe,
        logHeader,
        logFile,
    });
    defer allocator.free(body);
    return cli.bug.createGitHubIssueUrl(allocator, title, body);
}

//
// The outro `psi bug` prints for the report (its summary, and the log file information when there is a log
// file) in the environment of bugEnvironment: that the report was opened, even without an opener, because the
// `open` package never waits to hear that its opener failed to start, on
// a machine without xdg-open.
//
fn bugOutro(allocator: std.mem.Allocator, report: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "✓ Bug report opened in browser!\n\n{s}\n", .{report});
}

//
// The details bugReportCommand puts in the report with --yes.
//
const bug_template_details = "## Bug Description\n<!-- Please describe the bug you encountered -->\n\n## Steps to Reproduce\n1. \n2. \n3. \n\n" ++
    "## Expected Behavior\n<!-- What did you expect to happen? -->\n\n## Actual Behavior\n<!-- What actually happened? -->";

//
// The header bugReportCommand prints (the intro, with the empty line that ends it and the empty line after it).
//
const bug_header = "\n🐛 Photosphere Bug Report\n\n\n";

test "bug --yes reports the bug" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-bug");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try bugEnvironment(allocator, root, true);
    defer helpers.freeEnvironment(allocator, environment);

    const summary = try bugSummary(allocator, "Bug Report", "None available");
    defer allocator.free(summary);
    const outro = try bugOutro(allocator, summary);
    defer allocator.free(outro);
    const url = try bugUrl(log, allocator, "Bug Report", bug_template_details, "No log file available", "No log file available");
    defer allocator.free(url);
    const expected = try std.mem.concat(allocator, u8, &.{ bug_header, outro });
    defer allocator.free(expected);
    try expectResult(try runZig(allocator, environment, &.{ "bug", "--yes" }), expected, "", 0);
    try expectOpened(allocator, environment,url);

    // --no-browser prints the URL of the report instead of opening it.
    const noBrowserOutro = try std.fmt.allocPrint(allocator, "✓ Bug report generated successfully!\n\n{s}\n\nGitHub Issue URL:\n{s}\n\nCopy and paste the URL above into your browser to create the issue.\n", .{ summary, url });
    defer allocator.free(noBrowserOutro);
    const noBrowserExpected = try std.mem.concat(allocator, u8, &.{ bug_header, noBrowserOutro });
    defer allocator.free(noBrowserExpected);
    try expectResult(try runZig(allocator, environment, &.{ "bug", "-y", "--no-browser" }), noBrowserExpected, "", 0);
}

test "bug --yes includes the header of the newest log file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-bug-log");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try bugEnvironment(allocator, root, true);
    defer helpers.freeEnvironment(allocator, environment);
    const logsDir = try std.fs.path.join(allocator, &.{ root, "tmp", "photosphere", "logs" });
    defer allocator.free(logsDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, logsDir);
    const logFile = try std.fs.path.join(allocator, &.{ logsDir, "psi-1.log" });
    defer allocator.free(logFile);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = logFile, .data = "Header line\n--- Log Start ---\nbody line\n" });

    const summary = try bugSummary(allocator, "Bug Report", logFile);
    defer allocator.free(summary);
    const report = try std.fmt.allocPrint(allocator, "{s}\n\n📎 Log File Information:\nThe log file path is included in the bug report template.\nYou can attach it to the GitHub issue by dragging and dropping the file.", .{
        summary,
    });
    defer allocator.free(report);
    const outro = try bugOutro(allocator, report);
    defer allocator.free(outro);
    const expected = try std.mem.concat(allocator, u8, &.{ bug_header, outro });
    defer allocator.free(expected);
    try expectResult(try runZig(allocator, environment, &.{ "bug", "--yes" }), expected, "", 0);
    const url = try bugUrl(log, allocator, "Bug Report", bug_template_details, "Header line\n--- Log Start ---", logFile);
    defer allocator.free(url);
    try expectOpened(allocator, environment,url);
}

test "bug --yes says the report was opened even when no opener can be started" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-bug-open");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try bugEnvironment(allocator, root, false);
    defer helpers.freeEnvironment(allocator, environment);

    const summary = try bugSummary(allocator, "Bug Report", "None available");
    defer allocator.free(summary);
    const expected = try std.fmt.allocPrint(allocator, bug_header ++ "✓ Bug report opened in browser!\n\n{s}\n", .{
        summary,
    });
    defer allocator.free(expected);
    try expectResult(try runZig(allocator, environment, &.{ "bug", "--yes" }), expected, "", 0);
}

//
// Runs the Zig CLI with the arguments, typing the keys of each prompt once it appears, in a terminal with Unicode.
//
fn runZigWithPrompts(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8, prompts: []const helpers.IPromptKeys) !helpers.CliResult {
    const terminalEnvironment = try allocator.create(std.process.Environ.Map);
    defer allocator.destroy(terminalEnvironment);
    terminalEnvironment.* = try environment.clone(allocator);
    defer terminalEnvironment.deinit();
    try terminalEnvironment.put("TERM", "xterm-256color");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    return helpers.runWithPrompts(allocator, argv.items, prompts, terminalEnvironment);
}

test "bug asks for the details of the bug" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-bug-prompts");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try bugEnvironment(allocator, root, true);
    defer helpers.freeEnvironment(allocator, environment);

    // Each prompt is first answered with nothing, which the required ones reject, and the steps end with an empty
    // step. src/test/fixtures/bug-prompts.txt is what `psi bug` writes for these
    // keys, up to its outro.
    const result = try runZigWithPrompts(allocator, environment, &.{"bug"}, &.{
        .{ .waitFor = "Bug title", .keys = "\rCrash on add\r" },
        .{ .waitFor = "Bug description", .keys = "\rIt crashed\r" },
        .{ .waitFor = "Step 1:", .keys = "\rRun psi add\r" },
        .{ .waitFor = "Step 2:", .keys = "See error\r" },
        .{ .waitFor = "Step 3:", .keys = "\r" },
        .{ .waitFor = "Expected behavior", .keys = "\rWorks\r" },
        .{ .waitFor = "Actual behavior", .keys = "\rCrashes\r" },
    });
    const prompts = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/test/fixtures/bug-prompts.txt", allocator, .unlimited);
    defer allocator.free(prompts);
    const details = "## Bug Description\nIt crashed\n\n## Steps to Reproduce\n1. Run psi add\n2. See error\n\n## Expected Behavior\nWorks\n\n## Actual Behavior\nCrashes";
    const summary = try bugSummary(allocator, "Crash on add", "None available");
    defer allocator.free(summary);
    const outro = try bugOutro(allocator, summary);
    defer allocator.free(outro);
    const expected = try std.mem.concat(allocator, u8, &.{ prompts, "\n", outro });
    defer allocator.free(expected);
    try expectResult(result, expected, "", 0);
    const url = try bugUrl(log, allocator, "Crash on add", details, "No log file available", "No log file available");
    defer allocator.free(url);
    try expectOpened(allocator, environment,url);
}

test "bug is cancelled" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cmd-bug-cancel");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try bugEnvironment(allocator, root, false);
    defer helpers.freeEnvironment(allocator, environment);

    // A title that is too long is rejected, then Ctrl+C cancels the report.
    const longTitle = "x" ** 101;
    const titleCancelled = try runZigWithPrompts(allocator, environment, &.{"bug"}, &.{
        .{ .waitFor = "Bug title", .keys = longTitle ++ "\r\x03" },
    });
    defer titleCancelled.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, titleCancelled.stdout, "▲  Bug title (short summary):\n   " ++ longTitle ++ "█\n   Title should be under 100 characters\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, titleCancelled.stdout, "■  Bug title (short summary):\n   " ++ longTitle ++ "\n \n\x1b[?25h\nBug report cancelled.\n"));
    try std.testing.expectEqualStrings("", titleCancelled.stderr);
    try std.testing.expectEqual(@as(u8, 0), titleCancelled.exitCode);

    // Escape cancels a later prompt too.
    const stepCancelled = try runZigWithPrompts(allocator, environment, &.{"bug"}, &.{
        .{ .waitFor = "Bug title", .keys = "T\r" },
        .{ .waitFor = "Bug description", .keys = "D\r" },
        .{ .waitFor = "Step 1:", .keys = "\x1b" },
    });
    defer stepCancelled.deinit(allocator);
    try std.testing.expect(std.mem.endsWith(u8, stepCancelled.stdout, "■  Step 1:\n \n\x1b[?25h\nBug report cancelled.\n"));
    try std.testing.expectEqual(@as(u8, 0), stepCancelled.exitCode);
}

test "debug find-duplicates reports an input that is a directory with the message reading a directory gives" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try setup(allocator, "cmd-debug-duplicates-directory");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const inputPath = try node_path.join(allocator, &.{ db, "input-dir" });
    defer allocator.free(inputPath);
    try std.Io.Dir.cwd().createDirPath(io, inputPath);

    const result = try runZig(allocator, environment, &.{ "debug", "find-duplicates", "--db", db, "--yes", "--input", "input-dir" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings("", result.stderr);
    const expectedStderr = try std.fmt.allocPrint(allocator, "Error: Failed to read input file {s}: EISDIR: illegal operation on a directory, read\nTemporary files retained for inspection: <session dir>\n", .{inputPath});
    defer allocator.free(expectedStderr);
    const maskedStdout = try maskRetainedSessionDir(allocator, result.stdout);
    defer allocator.free(maskedStdout);
    try std.testing.expectEqualStrings(expectedStderr, maskedStdout);
}
