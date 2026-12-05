const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const serialization_zig = @import("serialization-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const media_file_database = node_api.media_file_database;
const errors = utils.errors;
const bson = serialization_zig.bson;

//
// The generators given to the databases the tests create.
//
const Generators = struct {
    // Deterministic uuids.
    uuidGenerator: node_utils.test_uuid_generator.TestUuidGenerator,

    // The real clock.
    timestampProvider: utils.timestamp_provider.TimestampProvider,

    //
    // Frees the generator's paths and then the struct.
    //
    fn deinit(self: *Generators, allocator: std.mem.Allocator) void {
        self.uuidGenerator.deinit(allocator);
        allocator.destroy(self);
    }
};

//
// Creates the generators (in the test environment, which sets TEST_TMP_DIR).
//
fn makeGenerators(allocator: std.mem.Allocator) !*Generators {
    const generators = try allocator.create(Generators);
    generators.* = .{
        .uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator),
        .timestampProvider = .{},
    };
    return generators;
}

test "DATABASE_README_CONTENT is the README of the test databases" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const readme = try test_files.readFile(std.testing.allocator, std.testing.io, fixture_dirs.TEST_DBS_DIR ++ "/v6/README.md");
    defer std.testing.allocator.free(readme);
    try std.testing.expectEqualStrings(readme, media_file_database.DATABASE_README_CONTENT);
}

test "createMediaFileDatabase creates the BSON database under .db/bson with the metadata collection" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    var created = try test_files.directoryStorage(allocator, io, fixture_dirs.TEST_DBS_DIR ++ "/v6");
    defer created.deinit(allocator);
    const storage = created.storage;
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();
    try std.testing.expectEqualStrings(".db/bson", database.bsonDatabase.bsonDbPath);
    try std.testing.expectEqualStrings("metadata", database.metadataCollection.name);
    var records = database.metadataCollection.iterateRecords();
    const record = (try records.next(io, log)).?;
    try std.testing.expectEqualStrings("89171cd9-a652-4047-b869-1154bf2c95a1", record._id);
    try std.testing.expect(try records.next(io, log) == null);
}

test "createDatabase creates README.md, the files tree, the sort indexes and config.json" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const dir = try temp_dirs.makeTempDir(allocator, io, "create-database");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const created = try node_api.open_storage.openStorage(allocator, io, log, "", dir, null, null, null);
    defer created.deinit(allocator);
    var database = try media_file_database.createMediaFileDatabase(allocator, created.storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();

    try media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, generators.uuidGenerator.uuidGenerator(), database.metadataCollection, "12345678-1234-4678-8abc-123456789abc");

    const readmePath = try std.fs.path.join(allocator, &.{ dir, "README.md" });
    defer allocator.free(readmePath);
    const readme = try test_files.readFile(allocator, io, readmePath);
    defer allocator.free(readme);
    try std.testing.expectEqualStrings(media_file_database.DATABASE_README_CONTENT, readme);
    const configPath = try std.fs.path.join(allocator, &.{ dir, ".db", "config.json" });
    defer allocator.free(configPath);
    const configJson = try test_files.readFile(allocator, io, configPath);
    defer allocator.free(configJson);
    try std.testing.expectEqualStrings("{}", configJson);
    const hashIndexPath = try std.fs.path.join(allocator, &.{ dir, ".db", "bson", "indexes", "metadata", "hash_asc", "tree.dat" });
    defer allocator.free(hashIndexPath);
    try std.testing.expect(test_files.fileExists(io, hashIndexPath));
    const photoDateIndexPath = try std.fs.path.join(allocator, &.{ dir, ".db", "bson", "indexes", "metadata", "photoDate_desc", "tree.dat" });
    defer allocator.free(photoDateIndexPath);
    try std.testing.expect(test_files.fileExists(io, photoDateIndexPath));

    var loaded = (try node_api.tree.loadMerkleTree(allocator, io, log, created.storage)).?;
    defer loaded.deinit(allocator);
    try std.testing.expectEqualStrings("12345678-1234-4678-8abc-123456789abc", loaded.id);
    try std.testing.expectEqual(@as(u32, 1), loaded.sort.?.leafCount);
    try std.testing.expectEqualStrings("README.md", loaded.sort.?.name.?);
    try std.testing.expectEqual(@as(u64, media_file_database.DATABASE_README_CONTENT.len), loaded.sort.?.size);
    try std.testing.expectEqual(@as(u64, 0), media_file_database.getFilesImported(loaded.databaseMetadata));
    try std.testing.expect(loaded.databaseMetadata.?.get("filesImported") != null);
}

test "createDatabase generates a database id when none is given" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const dir = try temp_dirs.makeTempDir(allocator, io, "create-database-id");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const created = try node_api.open_storage.openStorage(allocator, io, log, "", dir, null, null, null);
    defer created.deinit(allocator);
    var database = try media_file_database.createMediaFileDatabase(allocator, created.storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();
    try media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, generators.uuidGenerator.uuidGenerator(), database.metadataCollection, null);
    var loaded = (try node_api.tree.loadMerkleTree(allocator, io, log, created.storage)).?;
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 36), loaded.id.len);
}

test "createDatabase throws when the directory already contains files" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const dir = try temp_dirs.makeTempDir(allocator, io, "create-database-full");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const somethingPath = try std.fs.path.join(allocator, &.{ dir, "something.txt" });
    defer allocator.free(somethingPath);
    try test_files.writeFile(io, somethingPath, "x");
    const created = try node_api.open_storage.openStorage(allocator, io, log, "", dir, null, null, null);
    defer created.deinit(allocator);
    var database = try media_file_database.createMediaFileDatabase(allocator, created.storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();
    try std.testing.expectError(error.Thrown, media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, generators.uuidGenerator.uuidGenerator(), database.metadataCollection, null));

    // The location is `pathJoin("fs:", path)` with forward slashes, so on Windows it reads "fs:/C:/...".
    const forwardSlashDir = try allocator.dupe(u8, dir);
    defer allocator.free(forwardSlashDir);
    std.mem.replaceScalar(u8, forwardSlashDir, '\\', '/');
    const location = try storage_zig.storage_factory.pathJoin(allocator, &.{ "fs:", forwardSlashDir });
    defer allocator.free(location);
    const expected = try std.fmt.allocPrint(allocator, "Cannot create new media file database in {s}. This storage location already contains files! Please create your database in a new empty directory.", .{location});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, errors.lastErrorMessage());
}

test "createReadme writes README.md and adds it to the tree" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const dir = try temp_dirs.makeTempDir(allocator, io, "create-readme");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    var created = try test_files.directoryStorage(allocator, io, dir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var merkleTree = try media_file_database.createReadme(allocator, io, log, storage, merkle_tree_zig.merkle_tree.createTree("id"));
    defer merkleTree.deinit(allocator);
    try std.testing.expect(merkleTree.dirty);
    try std.testing.expectEqualStrings("README.md", merkleTree.sort.?.name.?);
    var expectedHash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(media_file_database.DATABASE_README_CONTENT, &expectedHash, .{});
    try std.testing.expectEqualSlices(u8, &expectedHash, merkleTree.sort.?.contentHash.?);
}

test "ensureSortIndex builds the hash and photoDate sort indexes" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }
    const indexesDir = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "indexes" });
    defer allocator.free(indexesDir);
    try std.Io.Dir.cwd().deleteTree(io, indexesDir);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();
    try media_file_database.ensureSortIndex(allocator, io, log, database.metadataCollection);
    const hashIndexPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "indexes", "metadata", "hash_asc", "tree.dat" });
    defer allocator.free(hashIndexPath);
    try std.testing.expect(test_files.fileExists(io, hashIndexPath));
    const photoDateIndexPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "indexes", "metadata", "photoDate_desc", "tree.dat" });
    defer allocator.free(photoDateIndexPath);
    try std.testing.expect(test_files.fileExists(io, photoDateIndexPath));
}

test "loadSortIndexes succeeds for an existing database" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    var created = try test_files.directoryStorage(allocator, io, fixture_dirs.TEST_DBS_DIR ++ "/v6");
    defer created.deinit(allocator);
    const storage = created.storage;
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();
    try media_file_database.loadSortIndexes(allocator, log, database.assetStorage, database.metadataCollection);
}

test "getFilesImported, isPartialDatabase, emptyDatabaseMetadata and copyDatabaseMetadata read and write the metadata document" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(u64, 0), media_file_database.getFilesImported(null));
    try std.testing.expect(!media_file_database.isPartialDatabase(null));
    var metadata = try media_file_database.emptyDatabaseMetadata(allocator);
    defer metadata.deinitFields(allocator);
    try std.testing.expectEqual(@as(u64, 0), media_file_database.getFilesImported(metadata));
    try metadata.put(allocator, "filesImported", .{ .number = 7 });
    try metadata.put(allocator, "isPartial", .{ .boolean = true });
    try std.testing.expectEqual(@as(u64, 7), media_file_database.getFilesImported(metadata));
    try std.testing.expect(media_file_database.isPartialDatabase(metadata));
    var copy = try media_file_database.copyDatabaseMetadata(allocator, metadata);
    // The copy owns its keys and every value in it, so it is freed whole.
    defer copy.deinit(allocator);
    try std.testing.expect(copy.eql(metadata));
    try metadata.put(allocator, "isPartial", .{ .string = "true" });
    try std.testing.expect(!media_file_database.isPartialDatabase(metadata));
    const bytes = try bson.serialize(allocator, copy);
    defer allocator.free(bytes);
    try std.testing.expect(bytes.len > 0);
}

//
// Builds a one-file database in a storage, with the database metadata under test written into its files merkle
// tree, and returns the storage ready for getDatabaseSummary to read.
//
fn buildSummaryDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, directory: []const u8, databaseMetadata: ?bson.BsonDocument) !storage_zig.storage_factory.ICreateStorageResult {
    var created = try test_files.directoryStorage(allocator, io, directory);
    errdefer created.deinit(allocator);
    const storage = created.storage;
    var tree = merkle_tree_zig.merkle_tree.createTree("12345678-1234-5678-9abc-123456789abc");
    defer tree.deinit(allocator);
    const hash = [_]u8{1} ** 32;
    tree = try merkle_tree_zig.merkle_tree.addItem(allocator, &tree, .{
        .name = "thumb/photo.jpg",
        .hash = &hash,
        .length = 100,
        .lastModified = 0,
    });
    tree.merkle = try merkle_tree_zig.merkle_tree.buildMerkleTree(allocator, tree.sort);
    tree.dirty = false;
    tree.databaseMetadata = databaseMetadata;
    try node_api.tree.saveMerkleTree(allocator, io, log, &tree, storage);
    return created;
}

//
// Returns database metadata with filesImported 1 and the given isPartial.
//
fn summaryMetadata(allocator: std.mem.Allocator, isPartial: bool) !bson.BsonDocument {
    var metadata = try media_file_database.emptyDatabaseMetadata(allocator);
    try metadata.put(allocator, "filesImported", .{ .number = 1 });
    try metadata.put(allocator, "isPartial", .{ .boolean = isPartial });
    return metadata;
}

test "getDatabaseSummary reports partial mode when the tree says the database is partial" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const dir = try temp_dirs.makeTempDir(allocator, io, "summary-partial");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    var created = try buildSummaryDatabase(allocator, io, log, dir, try summaryMetadata(allocator, true));
    defer created.deinit(allocator);
    const storage = created.storage;

    const summary = try media_file_database.getDatabaseSummary(allocator, io, log, storage);
    defer media_file_database.deinitDatabaseSummary(allocator, &summary);

    try std.testing.expectEqual(media_file_database.DatabaseMode.partial, summary.mode);
}

test "getDatabaseSummary reports full mode when the tree says the database is not partial" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const dir = try temp_dirs.makeTempDir(allocator, io, "summary-full");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    var created = try buildSummaryDatabase(allocator, io, log, dir, try summaryMetadata(allocator, false));
    defer created.deinit(allocator);
    const storage = created.storage;

    const summary = try media_file_database.getDatabaseSummary(allocator, io, log, storage);
    defer media_file_database.deinitDatabaseSummary(allocator, &summary);

    try std.testing.expectEqual(media_file_database.DatabaseMode.full, summary.mode);
}

test "getDatabaseSummary reports full mode when the tree has no database metadata" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const dir = try temp_dirs.makeTempDir(allocator, io, "summary-no-metadata");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    var created = try buildSummaryDatabase(allocator, io, log, dir, null);
    defer created.deinit(allocator);
    const storage = created.storage;

    const summary = try media_file_database.getDatabaseSummary(allocator, io, log, storage);
    defer media_file_database.deinitDatabaseSummary(allocator, &summary);

    try std.testing.expectEqual(media_file_database.DatabaseMode.full, summary.mode);
}

test "getDatabaseSummary reads the counts and hashes of test/dbs/v6" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var created = try test_files.directoryStorage(allocator, io, "../test/dbs/v6");
    defer created.deinit(allocator);
    const storage = created.storage;

    const summary = try media_file_database.getDatabaseSummary(allocator, io, log, storage);
    defer media_file_database.deinitDatabaseSummary(allocator, &summary);

    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer filesTree.deinit(allocator);
    try std.testing.expectEqual(media_file_database.DatabaseMode.full, summary.mode);
    // README.md and the asset, display and thumb files of its one asset: 913 + 2,049,800 + 696,014 + 130,591
    // bytes in a tree of 7 nodes (the numbers psi verify reports for it).
    try std.testing.expectEqual(@as(u64, 1), summary.totalImports);
    try std.testing.expectEqual(@as(u64, 7), summary.totalNodes);
    try std.testing.expectEqual(@as(u64, 4), summary.totalFiles);
    try std.testing.expectEqual(@as(u64, 2_877_318), summary.totalSize);
    try std.testing.expectEqual(@as(u32, 6), summary.databaseVersion);
    const filesHash = try std.fmt.allocPrint(allocator, "{x}", .{filesTree.merkle.?.hash});
    defer allocator.free(filesHash);
    try std.testing.expectEqualStrings(filesHash, summary.filesHash.?);
    const databaseHash = (try @import("bdb-zig").merkle_tree.getDatabaseRootHash(allocator, io, log, storage, ".db/bson")).?;
    defer allocator.free(databaseHash);
    const combined = merkle_tree_zig.merkle_tree.combineHashes(filesTree.merkle.?.hash, databaseHash);
    const combinedText = try std.fmt.allocPrint(allocator, "{x}", .{&combined});
    defer allocator.free(combinedText);
    try std.testing.expectEqualStrings(combinedText, summary.fullHash);
}

//
// The id of the one asset in test/dbs/v6.
//
const V6_ASSET_ID = "89171cd9-a652-4047-b869-1154bf2c95a1";

test "removeAsset removes the files, the tree entries and the record of an asset and records its id as deleted" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();

    try media_file_database.removeAsset(allocator, io, log, storage, storage, "session", database.bsonDatabase, database.metadataCollection, V6_ASSET_ID, true);

    for ([_][]const u8{ "asset", "display", "thumb" }) |directory| {
        const filePath = try std.fs.path.join(allocator, &.{ databaseDir, directory, V6_ASSET_ID });
        defer allocator.free(filePath);
        try std.testing.expect(!test_files.fileExists(io, filePath));
    }
    const lockPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "write.lock" });
    defer allocator.free(lockPath);
    try std.testing.expect(!test_files.fileExists(io, lockPath));

    // The tree holds only the README, and its metadata counts no imports and names the asset as deleted.
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer filesTree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), filesTree.sort.?.leafCount);
    try std.testing.expectEqual(@as(u64, 0), media_file_database.getFilesImported(filesTree.databaseMetadata));
    const deletedAssetIds = filesTree.databaseMetadata.?.get("deletedAssetIds").?.array;
    try std.testing.expectEqual(@as(usize, 1), deletedAssetIds.len);
    try std.testing.expectEqualStrings(V6_ASSET_ID, deletedAssetIds[0].string);

    // The record is gone from a fresh read of the collection.
    var reloaded = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer reloaded.deinit();
    const removedRecord = try reloaded.metadataCollection.getOne(io, log, V6_ASSET_ID);
    if (removedRecord) |record| {
        var ownedRecord = record;
        ownedRecord.deinit(allocator);
    }
    try std.testing.expect(removedRecord == null);

    // Removing it again finds no record, so the metadata is left as it is.
    try media_file_database.removeAsset(allocator, io, log, storage, storage, "session", reloaded.bsonDatabase, reloaded.metadataCollection, V6_ASSET_ID, true);
    var again = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer again.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), again.databaseMetadata.?.get("deletedAssetIds").?.array.len);
}

test "removeAsset leaves deletedAssetIds alone when the removal is not to be recorded" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();

    try media_file_database.removeAsset(allocator, io, log, storage, storage, "session", database.bsonDatabase, database.metadataCollection, V6_ASSET_ID, false);

    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer filesTree.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 0), media_file_database.getFilesImported(filesTree.databaseMetadata));
    try std.testing.expect(filesTree.databaseMetadata.?.get("deletedAssetIds") == null);
}

test "removeAsset throws when another session holds the write lock" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const generators = try makeGenerators(allocator);
    defer generators.deinit(allocator);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    defer database.deinit();
    try std.testing.expect(try storage.acquireWriteLock(allocator, io, log, ".db/write.lock", "another-session"));
    // Waiting for the lock logs the failure; a passing test must write nothing to stderr, so the log is muted.

    try std.testing.expectError(error.Thrown, media_file_database.removeAsset(allocator, io, log, storage, storage, "session", database.bsonDatabase, database.metadataCollection, V6_ASSET_ID, true));
    try std.testing.expectEqualStrings("Failed to acquire write lock.", errors.lastErrorMessage());
    const assetPath = try std.fs.path.join(allocator, &.{ databaseDir, "asset", V6_ASSET_ID });
    defer allocator.free(assetPath);
    try std.testing.expect(test_files.fileExists(io, assetPath));
}

//
// Points the config dir at a new directory holding a databases.toml that registers the path with an
// encryption key the vault does not have, so opening storage for the path fails. Returns the config dir it
// replaced, which restoreConfigDir puts back so later tests see the config dir they expect.
//
fn registerPathWithMissingKey(allocator: std.mem.Allocator, io: std.Io, databasePath: []const u8) !ConfigDirs {
    // Copied, because setEnv frees the value the environment held.
    const previous = try allocator.dupe(u8, test_environment.getEnvironment().get("PHOTOSPHERE_CONFIG_DIR").?);
    const configDir = try temp_dirs.makeTempDir(allocator, io, "check-database-exists-config");
    // Written by the TOML writer the app uses, so the path is quoted however TOML needs it: a Windows path holds
    // backslashes, which a basic string reads as escapes. The Windows job failed in "checkDatabaseExists does not catch
    // a storage error" with "Invalid TOML document: unrecognized escape sequence" instead of the missing key message
    // when the text was formatted by hand.
    var entry: std.json.ObjectMap = .empty;
    try entry.put(allocator, "name", .{ .string = "db" });
    try entry.put(allocator, "description", .{ .string = "" });
    try entry.put(allocator, "path", .{ .string = databasePath });
    try entry.put(allocator, "encryption_key", .{ .string = "missing-enc" });
    var entries = std.json.Array.init(allocator);
    try entries.append(.{ .object = entry });
    var document: std.json.ObjectMap = .empty;
    try document.put(allocator, "databases", .{ .array = entries });
    var documentValue: std.json.Value = .{ .object = document };
    defer test_environment.freeBuiltContainers(allocator, &documentValue);
    const configPath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(configPath);
    const tomlText = try node_utils.toml.stringify(allocator, documentValue);
    defer allocator.free(tomlText);
    try test_files.writeFile(io, configPath, tomlText);
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    return .{
        .previous = previous,
        .current = configDir,
    };
}

//
// The config dir a test replaced and the one it made.
//
const ConfigDirs = struct {
    // The config dir to put back.
    previous: []const u8,

    // The config dir the test made.
    current: []const u8,
};

//
// Puts the config dir back and removes the one the test made.
//
fn restoreConfigDir(io: std.Io, dirs: ConfigDirs) void {
    test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", dirs.previous) catch {};
    std.testing.allocator.free(dirs.previous);
    temp_dirs.removeTempDir(io, dirs.current);
    std.testing.allocator.free(dirs.current);
}

test "checkDatabaseExists is true when the database has a merkle tree" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }

    try std.testing.expect(try media_file_database.checkDatabaseExists(allocator, io, log, "", databaseDir, null));
}

test "checkDatabaseExists finds a database by its short name in the base directory" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    const baseDir = std.fs.path.dirname(databaseDir).?;
    defer {
        temp_dirs.removeTempDir(io, baseDir);
        allocator.free(databaseDir);
    }

    try std.testing.expect(try media_file_database.checkDatabaseExists(allocator, io, log, baseDir, std.fs.path.basename(databaseDir), null));
}

test "checkDatabaseExists is false when the directory exists but holds no database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const emptyDir = try temp_dirs.makeTempDir(allocator, io, "check-database-exists-empty");
    defer allocator.free(emptyDir);
    defer temp_dirs.removeTempDir(io, emptyDir);

    try std.testing.expect(!try media_file_database.checkDatabaseExists(allocator, io, log, "", emptyDir, null));
}

test "checkDatabaseExists is false when the path does not exist at all" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "check-database-exists-missing");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    const missingPath = try std.fs.path.join(allocator, &.{ tempDir, "does-not-exist" });
    defer allocator.free(missingPath);

    try std.testing.expect(!try media_file_database.checkDatabaseExists(allocator, io, log, "", missingPath, null));
}

test "checkDatabaseExists does not catch a storage error: it is not reported as no database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }
    const dirs = try registerPathWithMissingKey(allocator, io, databaseDir);
    defer restoreConfigDir(io, dirs);

    try std.testing.expectError(error.Thrown, media_file_database.checkDatabaseExists(allocator, io, log, "", databaseDir, null));
    try std.testing.expectEqualStrings("Encryption key \"missing-enc\" not found in vault", errors.lastErrorMessage());
}

test "getFilesImported reads a count held as a 32 bit integer" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var metadata = try media_file_database.emptyDatabaseMetadata(allocator);
    defer metadata.deinitFields(allocator);
    try metadata.put(allocator, "filesImported", .{ .int32 = 12 });

    try std.testing.expectEqual(@as(u64, 12), media_file_database.getFilesImported(metadata));
}

test "openLazyOriginStorage hands back the local storage of a database with no origin" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer {
        temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
        allocator.free(databaseDir);
    }
    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", databaseDir, null, null);
    defer created.deinit(allocator);

    const opened = try media_file_database.openLazyOriginStorage(allocator, io, log, "", created.storage, created.rawStorage, null);

    try std.testing.expectEqual(created.storage.ptr, opened.ptr);
    try std.testing.expectEqual(created.storage.vtable, opened.vtable);
}
