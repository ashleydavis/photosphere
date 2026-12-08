const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const prompts = @import("../lib/clack/prompts.zig");
const retry = utils.retry.retry;
const throwError = utils.errors.throwError;
const errorMessage = utils.errors.errorMessage;
const exit = node_utils.termination.exit;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const resolveKeyPems = init_cmd.resolveKeyPems;
const resolveKeyPemsWithPrompt = init_cmd.resolveKeyPemsWithPrompt;
const selectEncryptionKey = init_cmd.selectEncryptionKey;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const createStorageForPath = storage_helper.createStorageForPath;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const intro = prompts.intro;
const confirm = prompts.confirm;
const outro = prompts.outro;
const isCancel = prompts.isCancel;
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const IEncryptionKeyPem = encryption.key_utils.IEncryptionKeyPem;
const merkle_tree = merkle_tree_zig.merkle_tree;
const addItem = merkle_tree.addItem;
const CURRENT_DATABASE_VERSION = merkle_tree.CURRENT_DATABASE_VERSION;
const loadTree = merkle_tree.loadTree;
const rebuildTree = merkle_tree.rebuildTree;
const saveTree = merkle_tree.saveTree;
const IMerkleTree = merkle_tree.IMerkleTree;
const SortNode = merkle_tree.SortNode;
const traverseTreeAsync = merkle_tree_zig.traverse.traverseTreeAsync;
const acquireWriteLock = api.write_lock.acquireWriteLock;
const releaseWriteLock = api.write_lock.releaseWriteLock;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const saveDatabaseConfig = api.database_config.saveDatabaseConfig;
const createReadme = node_api.media_file_database.createReadme;
const ensureSortIndex = node_api.media_file_database.ensureSortIndex;
const computeHash = node_api.hash.computeHash;
const BsonDatabase = bdb.database.BsonDatabase;
const buildDatabaseMerkleTree = bdb.merkle_tree.buildDatabaseMerkleTree;
const deleteDatabaseMerkleTree = bdb.merkle_tree.deleteDatabaseMerkleTree;
const saveDatabaseMerkleTree = bdb.merkle_tree.saveDatabaseMerkleTree;
const IStorage = storage_zig.storage.IStorage;
const IFileInfo = storage_zig.storage.IFileInfo;
const IListResult = storage_zig.storage.IListResult;
const pathJoin = storage_zig.storage_factory.pathJoin;
const walkDirectory = storage_zig.walk_directory.walkDirectory;

//
// Options of the upgrade command.
// The base options, which include `yes`, are in `base`.
//
pub const IUpgradeCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// First DB version that stores .db/ files encrypted when the database is encrypted.
// Re-encrypt .db/ only when upgrading from before this version.
//
const FIRST_VERSION_WITH_ENCRYPTED_DOT_DB = 6;

//
// `() => loadTree(filePath, assetStorage)`.
//
fn LoadTreeOperation(comptime sourceText: []const u8) type {
    return struct {
        // The text describing the operation (read by retryOnce for its timeout message).
        pub const source = sourceText;

        // The path of the tree file.
        filePath: []const u8,

        // The database storage.
        storage: IStorage,

        //
        // Loads the tree.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) !?IMerkleTree {
            return loadTree(allocator, io, log, self.filePath, self.storage, "FTRE");
        }
    };
}

//
// `() => saveTree(".db/files.dat", merkleTree!, assetStorage)`.
//
const SaveTreeOperation = struct {
    // The text describing the operation (read by retryOnce for its timeout message).
    pub const source = "() => saveTree(\".db/files.dat\", merkleTree, assetStorage)";

    // The tree to save.
    merkleTree: *const IMerkleTree,

    // The database storage.
    storage: IStorage,

    //
    // Saves the tree.
    //
    pub fn run(self: *SaveTreeOperation, allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
        return saveTree(allocator, io, log, ".db/files.dat", self.merkleTree, self.storage, "FTRE");
    }
};

//
// What the traversal that fills in missing lastModified values needs.
//
const IFillLastModifiedContext = struct {
    // Allocates the file information.
    allocator: std.mem.Allocator,

    // Used for the storage calls.
    io: std.Io,

    // The database storage.
    assetStorage: IStorage,
};

//
// Fills in the missing lastModified of a leaf from its file information.
//
fn fillLastModified(context: *const IFillLastModifiedContext, _: ILog, node: *SortNode) anyerror!bool {
    if (node.name) |name| {
        if (node.lastModified == null or node.lastModified.? == 0) {
            const fileInfo = try context.assetStorage.info(context.allocator, context.io, name);
            // The store allocated the content type for the caller, which this function frees on return.
            defer if (fileInfo) |storedFileInfo| {
                storedFileInfo.deinit(context.allocator);
            };
            if (fileInfo) |info| {
                // Fill in missing lastModified from file info
                node.lastModified = info.lastModified;
            }
        }
    }
    return true; // Continue traversal
}

//
// Computes the hash of a file in storage.
//
fn computeStorageHash(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, fileName: []const u8) ![32]u8 {
    const stream = try storage.readStream(allocator, io, log, fileName);
    defer stream.destroy(allocator, io);
    return computeHash(stream.reader());
}

//
// Command that upgrades a Photosphere media file database to the latest format.
//
pub fn upgradeCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IUpgradeCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    try intro(io, try pc.blue(allocator, "Upgrading media file database..."), .{});

    const nonInteractive = options.base.yes orelse false;

    var databaseDir: []const u8 = undefined;
    if (options.base.db) |db| {
        databaseDir = db;
    }
    else {
        const cwd = if (options.base.cwd != null and options.base.cwd.?.len > 0) options.base.cwd.? else try std.process.currentPathAlloc(io, allocator);
        databaseDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
    }

    const metaPath = try pathJoin(allocator, &.{ databaseDir, ".db" });
    if (std.mem.startsWith(u8, databaseDir, "s3:") or std.mem.startsWith(u8, metaPath, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
    }

    var keyPems: []const IEncryptionKeyPem = try resolveKeyPemsWithPrompt(allocator, io, options.base.key, nonInteractive, false);
    if (options.base.key != null and options.base.key.?.len > 0 and keyPems.len == 0) {
        try outro(io, try pc.red(allocator, try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found.\n  Use \"psi secrets list\" to see available keys.", .{options.base.key.?})), .{});
        exit(io, allocator, log, 1);
    }
    var storageOptions = (try loadEncryptionKeysFromPem(allocator, keyPems)).options;
    var created = try createStorageForPath(allocator, io, databaseDir, storageOptions);
    defer created.deinit(allocator);
    var assetStorage = created.storage;
    var rawStorage = created.rawStorage;

    const hasFilesDat = try assetStorage.fileExists(allocator, io, ".db/files.dat");
    const hasTreeDat = try assetStorage.fileExists(allocator, io, ".db/tree.dat");
    if (!hasFilesDat and !hasTreeDat) {
        try outro(io, try pc.red(allocator, try std.fmt.allocPrint(allocator, "\u{2717} No database found at: {s}\n  The database directory must contain a \".db\" folder with files.dat or tree.dat.\n\nTo create a new database at this directory, use:\n  {s}", .{
            try pc.cyan(allocator, databaseDir),
            try pc.cyan(allocator, try std.fmt.allocPrint(allocator, "psi init --db {s}", .{databaseDir})),
        })), .{});
        exit(io, allocator, log, 1);
    }

    if (try assetStorage.fileExists(allocator, io, ".db/encryption.pub")) {
        if (keyPems.len == 0) {
            if (nonInteractive) {
                try outro(io, try pc.red(allocator, "\u{2717} This database is encrypted and requires a private key to access.\n  Please provide the private key using the --key option."), .{});
                exit(io, allocator, log, 1);
            }
            const message_216_1 = try pc.yellow(allocator, "This database is encrypted and requires a private key to access.");
            defer allocator.free(message_216_1);
            log.info(message_216_1);
            const selectedKey = try selectEncryptionKey(allocator, io, log, "Select the encryption key for this database:");
            options.base.key = selectedKey;
            keyPems = try resolveKeyPems(allocator, io, options.base.key);
            storageOptions = (try loadEncryptionKeysFromPem(allocator, keyPems)).options;
            const replacement = try createStorageForPath(allocator, io, databaseDir, storageOptions);
            created.deinit(allocator);
            created = replacement;
            assetStorage = created.storage;
            rawStorage = created.rawStorage;
        }
    }

    // Load from .db/files.dat (v6) or .db/tree.dat (legacy). Upgrade will write .db/files.dat and remove .db/tree.dat.
    var loadFilesOperation: LoadTreeOperation("() => loadTree(\".db/files.dat\", assetStorage)") = .{
        .filePath = ".db/files.dat",
        .storage = assetStorage,
    };
    var loadedTree = try retry(allocator, io, log, &loadFilesOperation, 3, 1_000, 2, 30_000, null);
    if (loadedTree == null) {
        var loadLegacyOperation: LoadTreeOperation("() => loadTree(\".db/tree.dat\", assetStorage)") = .{
            .filePath = ".db/tree.dat",
            .storage = assetStorage,
        };
        loadedTree = try retry(allocator, io, log, &loadLegacyOperation, 3, 1_000, 2, 30_000, null);
    }
    var merkleTree = loadedTree orelse {
        return throwError("Failed to load merkle tree (no .db/files.dat or .db/tree.dat found)", .{});
    };

    const currentVersion = merkleTree.version;

    const message_246_1 = try std.fmt.allocPrint(allocator, "\u{2713} Found database version {d}", .{currentVersion});
    defer allocator.free(message_246_1);
    log.info(message_246_1);

    if (currentVersion == CURRENT_DATABASE_VERSION) {
        const message_249_1 = try std.fmt.allocPrint(allocator, "\u{2713} Database is already at the latest version ({d})", .{CURRENT_DATABASE_VERSION});
        defer allocator.free(message_249_1);
        const message_249_2 = try pc.green(allocator, message_249_1);
        defer allocator.free(message_249_2);
        log.info(message_249_2);
        exit(io, allocator, log, 0);
    }
    else if (currentVersion >= CURRENT_DATABASE_VERSION) {
        try outro(io, try pc.red(allocator, try std.fmt.allocPrint(allocator, "\u{2717} Database version {d} is newer than the current supported version {d}.\n  Please update your Photosphere CLI tool.", .{ currentVersion, CURRENT_DATABASE_VERSION })), .{});
        exit(io, allocator, log, 1);
    }

    const message_257_1 = try pc.yellow(allocator, "\u{26A0}\u{FE0F}  IMPORTANT: Database upgrade will modify your database files.");
    defer allocator.free(message_257_1);
    log.warn(message_257_1);
    const message_258_1 = try pc.yellow(allocator, "    It is strongly recommended to backup your database before proceeding.");
    defer allocator.free(message_258_1);
    log.warn(message_258_1);
    const message_259_1 = try pc.yellow(allocator, "    You can backup your database by copying the entire directory:");
    defer allocator.free(message_259_1);
    log.warn(message_259_1);

    // Provide platform-specific backup commands
    if (builtin.os.tag == .windows) {
        const message_263_1 = try std.fmt.allocPrint(allocator, "    xcopy \"{s}\" \"{s}-backup\" /E /I", .{ databaseDir, databaseDir });
        defer allocator.free(message_263_1);
        const message_263_2 = try pc.yellow(allocator, message_263_1);
        defer allocator.free(message_263_2);
        log.warn(message_263_2);
    }
    else {
        const message_266_1 = try std.fmt.allocPrint(allocator, "    cp -r \"{s}\" \"{s}-backup\"", .{ databaseDir, databaseDir });
        defer allocator.free(message_266_1);
        const message_266_2 = try pc.yellow(allocator, message_266_1);
        defer allocator.free(message_266_2);
        log.warn(message_266_2);
    }
    log.info("");

    var shouldProceed: bool = undefined;

    if (options.base.yes orelse false) {
        // Non-interactive mode: proceed automatically
        const message_274_1 = try pc.blue(allocator, "\u{2713} Non-interactive mode: proceeding with database upgrade");
        defer allocator.free(message_274_1);
        log.info(message_274_1);
        shouldProceed = true;
    }
    else {
        // Interactive mode: ask for confirmation
        const confirmResult = try confirm(allocator, io, .{
            .message = try std.fmt.allocPrint(allocator, "Do you want to proceed with upgrading from version {d} to version {d}?", .{ currentVersion, CURRENT_DATABASE_VERSION }),
            .initialValue = false,
        });
        shouldProceed = !isCancel(confirmResult) and confirmResult.value;
    }

    if (!shouldProceed) {
        try outro(io, "Database upgrade cancelled.", .{});
        exit(io, allocator, log, 0);
    }

    const message_291_1 = try std.fmt.allocPrint(allocator, "Upgrading database from version {d} to version {d}...", .{ currentVersion, CURRENT_DATABASE_VERSION });
    defer allocator.free(message_291_1);
    log.info(message_291_1);

    // Acquire write lock before making changes
    if (!try acquireWriteLock(allocator, io, log, assetStorage, sessionId, 3)) {
        return throwError("Failed to acquire write lock for database upgrade.", .{});
    }

    upgradeLocked(allocator, io, log, uuidGenerator, timestampProvider, assetStorage, rawStorage, keyPems, currentVersion, &merkleTree, databaseDir) catch |err| {
        try releaseWriteLock(allocator, io, log, assetStorage);
        return err;
    };
    try releaseWriteLock(allocator, io, log, assetStorage);

    exit(io, allocator, log, 0);
}

//
// The part of upgradeCommand that runs while the write lock is held.
//
fn upgradeLocked(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    uuidGenerator: utils.uuid_generator.IUuidGenerator,
    timestampProvider: utils.timestamp_provider.ITimestampProvider,
    assetStorage: IStorage,
    rawStorage: IStorage,
    keyPems: []const IEncryptionKeyPem,
    currentVersion: u32,
    merkleTreeInOut: *IMerkleTree,
    databaseDir: []const u8,
) !void {
    var merkleTree = merkleTreeInOut.*;

    // Fill in missing lastModified from file info using async binary tree traversal.
    const fillContext: IFillLastModifiedContext = .{
        .allocator = allocator,
        .io = io,
        .assetStorage = assetStorage,
    };
    try traverseTreeAsync(SortNode, merkleTree.sort, log, &fillContext, fillLastModified);

    if (try assetStorage.dirExists(allocator, io, "assets")) {

        log.info("Moving files from 'assets' directory to 'asset' directory...");

        //
        // Move files and add them to the merkle tree.
        //
        var next: ?[]const u8 = null;
        var filesMoved: usize = 0;
        var listResults: std.ArrayList(IListResult) = .empty;
        defer {
            for (listResults.items) |listResult| {
                listResult.deinit(allocator);
            }
            listResults.deinit(allocator);
        }

        while (true) {
            const assetsFiles = try assetStorage.listFiles(allocator, io, "assets", 1000, next);
            try listResults.append(allocator, assetsFiles);

            for (assetsFiles.names) |fileName| {
                const sourceFile = try pathJoin(allocator, &.{ "assets", fileName });
                const destFile = try pathJoin(allocator, &.{ "asset", fileName });

                // Get file info and compute hash of source file
                const fileInfo = try assetStorage.info(allocator, io, sourceFile);
                // The store allocated the content type for the caller, which this function frees on return.
                defer if (fileInfo) |storedFileInfo| {
                    storedFileInfo.deinit(allocator);
                };
                if (fileInfo) |info| {
                    const sourceHash = try computeStorageHash(allocator, io, log, assetStorage, sourceFile);

                    // Copy file from assets/ to asset/
                    const readStream = try assetStorage.readStream(allocator, io, log, sourceFile);
                    defer readStream.destroy(allocator, io);
                    try assetStorage.writeStream(allocator, io, destFile, info.contentType, readStream.reader(), null);

                    // Verify the copied file has the same hash
                    const destHash = try computeStorageHash(allocator, io, log, assetStorage, destFile);

                    if (!std.mem.eql(u8, &sourceHash, &destHash)) {
                        return throwError("Hash mismatch during file move from {s} to {s}: source={s}, dest={s}", .{ sourceFile, destFile, &std.fmt.bytesToHex(sourceHash, .lower), &std.fmt.bytesToHex(destHash, .lower) });
                    }

                    const destFileInfo = try assetStorage.info(allocator, io, destFile) orelse {
                        return throwError("Failed to get info for file {s}", .{destFile});
                    };
                    // The store allocated the content type for the caller, which this function frees on return.
                    defer destFileInfo.deinit(allocator);

                    // Only delete the source file after successful verification
                    try assetStorage.deleteFile(allocator, io, sourceFile);

                    merkleTree = try addItem(allocator, &merkleTree, .{
                        .name = destFile,
                        .hash = try allocator.dupe(u8, &destHash),
                        .length = destFileInfo.length,
                        .lastModified = destFileInfo.lastModified,
                    });
                    filesMoved += 1;
                }
            }

            next = assetsFiles.next;
            // `while (next)`: an empty token ends the loop too.
            if (next == null or next.?.len == 0) {
                break;
            }
        }

        const message_391_1 = try std.fmt.allocPrint(allocator, "\u{2713} Moved {d} files from 'assets' to 'asset' directory", .{filesMoved});
        defer allocator.free(message_391_1);
        log.info(message_391_1);
    }

    // Create README.md if it doesn't exist
    var readmeInfoOperation: node_api.retry_operations.InfoOperation("() => assetStorage.info('README.md')") = .{
        .storage = assetStorage,
        .fileName = "README.md",
    };
    const existingReadme = try retry(allocator, io, log, &readmeInfoOperation, 3, 1_000, 2, 30_000, null);
    if (existingReadme == null) {
        merkleTree = try createReadme(allocator, io, log, rawStorage, merkleTree);
    }

    // Check if database is encrypted and ensure public key is in .db directory
    if (keyPems.len > 0) {
        // Database is encrypted - check if public key marker exists in .db directory
        if (!try assetStorage.fileExists(allocator, io, ".db/encryption.pub")) {
            // Write public key PEM from key pair
            if (rawStorage.write(allocator, io, ".db/encryption.pub", "text/plain", keyPems[0].publicKeyPem)) {
                const message_411_1 = try pc.green(allocator, "\u{2713} Wrote public key to database directory");
                defer allocator.free(message_411_1);
                log.info(message_411_1);
            }
            else |err| {
                const message_414_1 = try std.fmt.allocPrint(allocator, "Warning: Could not write public key to database directory: {s}", .{errorMessage(err)});
                defer allocator.free(message_414_1);
                const message_414_2 = try pc.red(allocator, message_414_1);
                defer allocator.free(message_414_2);
                log.err(message_414_2);
            }
        }

        //
        // When upgrading from a version before 6 to 6+, encrypt existing .db/ files that were
        // previously stored unencrypted. From v6 onward these files are already written encrypted.
        //
        if (currentVersion < FIRST_VERSION_WITH_ENCRYPTED_DOT_DB) {
            var walker = try walkDirectory(allocator, io, assetStorage, ".db", &.{});
            while (try walker.next(log)) |file| {
                const filePath = file.fileName;
                const data = try assetStorage.read(allocator, io, log, filePath);
                if (data) |bytes| {
                    const info = try assetStorage.info(allocator, io, filePath);
                    // The store allocated the content type for the caller, which this function frees on return.
                    defer if (info) |storedFileInfo| {
                        storedFileInfo.deinit(allocator);
                    };
                    try assetStorage.write(allocator, io, filePath, if (info) |fileInfo| fileInfo.contentType else null, bytes);
                }
            }
        }
    }

    // Rebuild the merkle tree in sorted order with no metadata/
    var previousTree = merkleTree;
    merkleTree = try rebuildTree(allocator, &previousTree, &.{ "metadata/", "assets/" });
    // The rebuilt tree borrows the old tree's id and shares its metadata, and owns copies of every
    // name and hash, so hand it the id and clear the shared metadata before freeing the old tree.
    merkleTree.ownsId = true;
    previousTree.ownsId = false;
    previousTree.databaseMetadata = null;
    previousTree.deinit(allocator);

    // Count files in the asset directory to get the actual number of imported files
    var filesImported: usize = 0;
    var next: ?[]const u8 = null;
    var listResults: std.ArrayList(IListResult) = .empty;
    defer {
        for (listResults.items) |listResult| {
            listResult.deinit(allocator);
        }
        listResults.deinit(allocator);
    }

    while (true) {
        const assetFiles = try assetStorage.listFiles(allocator, io, "asset", 1000, next);
        try listResults.append(allocator, assetFiles);
        filesImported += assetFiles.names.len;
        next = assetFiles.next;
        // `while (next)`: an empty token ends the loop too.
        if (next == null or next.?.len == 0) {
            break;
        }
    }

    if (merkleTree.databaseMetadata == null) {
        merkleTree.databaseMetadata = .empty;
    }
    try merkleTree.databaseMetadata.?.put(allocator, "filesImported", .{ .number = @floatFromInt(filesImported) });

    // Save the rebuilt tree to .db/files.dat (v6 path; encrypted when DB is encrypted).
    var saveOperation: SaveTreeOperation = .{
        .merkleTree = &merkleTree,
        .storage = assetStorage,
    };
    try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);
    if (try assetStorage.fileExists(allocator, io, ".db/tree.dat")) {
        try assetStorage.deleteFile(allocator, io, ".db/tree.dat");
    }
    merkleTreeInOut.* = merkleTree;

    // Migrate BSON from metadata/ to .db/bson/ when metadata/ exists (copy only; rest of upgrade still uses metadata/)
    if (try assetStorage.dirExists(allocator, io, "metadata")) {
        const message_471_1 = try pc.blue(allocator, "Migrating BSON from metadata/ to .db/bson/.");
        defer allocator.free(message_471_1);
        log.info(message_471_1);
        try migrateBsonV5ToV6(allocator, io, log, assetStorage, "metadata", ".db/bson");
        const message_473_1 = try pc.green(allocator, "\u{2713} BSON migrated to .db/bson/");
        defer allocator.free(message_473_1);
        log.info(message_473_1);
    }

    const message_476_1 = try pc.blue(allocator, "Rebuilding BSON database merkle tree.");
    defer allocator.free(message_476_1);
    log.info(message_476_1);

    var bsonDatabaseTree = try buildDatabaseMerkleTree(
        allocator,
        io,
        log,
        assetStorage,
        ".db/bson",
        uuidGenerator,
        null,
        null,
        true,
    );
    if (bsonDatabaseTree.sort == null) {
        try deleteDatabaseMerkleTree(allocator, io, assetStorage, ".db/bson");
    }
    else {
        try saveDatabaseMerkleTree(allocator, io, log, assetStorage, ".db/bson", &bsonDatabaseTree);
    }
    const message_495_1 = try pc.green(allocator, "\u{2713} BSON database merkle tree built successfully");
    defer allocator.free(message_495_1);
    log.info(message_495_1);

    // Delete and rebuild sort indexes under .db/bson so they use v6 format (type code + checksum).
    const message_498_1 = try pc.blue(allocator, "Rebuilding sort indexes.");
    defer allocator.free(message_498_1);
    log.info(message_498_1);
    var bsonDb = try BsonDatabase.init(allocator, assetStorage, ".db/bson", uuidGenerator, timestampProvider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer bsonDb.deinit();
    const v6MetadataCollection = try bsonDb.collection("metadata");
    const existingIndexes = try v6MetadataCollection.sortIndexes(io);
    defer {
        for (existingIndexes) |index| {
            if (index.ownsFieldName) {
                allocator.free(index.fieldName);
            }
        }
        allocator.free(existingIndexes);
    }
    for (existingIndexes) |index| {
        _ = try (try v6MetadataCollection.sortIndex(index.fieldName, index.direction)).drop(io);
    }
    try ensureSortIndex(allocator, io, log, v6MetadataCollection);
    const message_508_1 = try pc.green(allocator, "\u{2713} Sort indexes rebuilt successfully");
    defer allocator.free(message_508_1);
    log.info(message_508_1);

    // Remove the old metadata/ directory now that everything is in .db/bson/
    if (try assetStorage.dirExists(allocator, io, "metadata")) {
        try assetStorage.deleteDir(allocator, io, "metadata");
        const message_513_1 = try pc.green(allocator, "\u{2713} Removed metadata/ directory");
        defer allocator.free(message_513_1);
        log.info(message_513_1);
    }

    // Ensure .db/config.json exists (create empty if not present)
    const existingConfig = try loadDatabaseConfig(allocator, io, log, rawStorage);
    defer {
        if (existingConfig) |parsed| {
            parsed.deinit();
        }
    }
    if (existingConfig == null) {
        try saveDatabaseConfig(allocator, io, log, rawStorage, .{});
        const message_520_1 = try pc.green(allocator, "\u{2713} Created .db/config.json");
        defer allocator.free(message_520_1);
        log.info(message_520_1);
    }

    const message_523_1 = try std.fmt.allocPrint(allocator, "\u{2713} Database upgraded successfully to version {d}", .{CURRENT_DATABASE_VERSION});
    defer allocator.free(message_523_1);
    const message_523_2 = try pc.green(allocator, message_523_1);
    defer allocator.free(message_523_2);
    log.info(message_523_2);
    log.info("");
    const message_525_1 = try pc.bold(allocator, "Next steps:");
    defer allocator.free(message_525_1);
    log.info(message_525_1);
    log.info("    # View database summary and tree hash");
    const message_527_1 = try std.fmt.allocPrint(allocator, "    psi summary --db {s}", .{databaseDir});
    defer allocator.free(message_527_1);
    log.info(message_527_1);
    log.info("");
    log.info("    # Verify the integrity of the upgraded database");
    const message_530_1 = try std.fmt.allocPrint(allocator, "    psi verify --db {s}", .{databaseDir});
    defer allocator.free(message_530_1);
    log.info(message_530_1);
}

//
// Copies a file within the same storage.
//
fn copyStorageFile(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, src: []const u8, dest: []const u8) !void {
    const data = try storage.read(allocator, io, log, src);
    if (data) |bytes| {
        try storage.write(allocator, io, dest, null, bytes);
    }
}

//
// Copies BSON from srcPrefix (v5 layout: <name>/ collection dirs, sort_indexes/) to destPrefix
// with v6 layout (collections/, shards/, indexes/). Does not copy sort_indexes (rebuilt later).
// Does not delete srcPrefix so callers that still use the source root keep working.
//
fn migrateBsonV5ToV6(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, srcPrefix: []const u8, destPrefix: []const u8) !void {
    if (try storage.fileExists(allocator, io, try pathJoin(allocator, &.{ srcPrefix, "db.dat" }))) {
        try copyStorageFile(
            allocator,
            io,
            log,
            storage,
            try pathJoin(allocator, &.{ srcPrefix, "db.dat" }),
            try pathJoin(allocator, &.{ destPrefix, "db.dat" }),
        );
    }

    var next: ?[]const u8 = null;
    var v5CollectionDirs: std.ArrayList([]const u8) = .empty;
    defer v5CollectionDirs.deinit(allocator);
    var dirListResults: std.ArrayList(IListResult) = .empty;
    defer {
        for (dirListResults.items) |listResult| {
            listResult.deinit(allocator);
        }
        dirListResults.deinit(allocator);
    }
    while (true) {
        const result = try storage.listDirs(allocator, io, srcPrefix, 1000, next);
        try dirListResults.append(allocator, result);
        for (result.names) |name| {
            if (!std.mem.eql(u8, name, "sort_indexes") and !std.mem.eql(u8, name, "collections") and !std.mem.eql(u8, name, "indexes")) {
                try v5CollectionDirs.append(allocator, name);
            }
        }
        next = result.next;
        // `while (next)`: an empty token ends the loop too.
        if (next == null or next.?.len == 0) {
            break;
        }
    }

    for (v5CollectionDirs.items) |collectionName| {
        const srcDir = try pathJoin(allocator, &.{ srcPrefix, collectionName });
        var fileNext: ?[]const u8 = null;
        var fileListResults: std.ArrayList(IListResult) = .empty;
        defer {
            for (fileListResults.items) |listResult| {
                listResult.deinit(allocator);
            }
            fileListResults.deinit(allocator);
        }
        while (true) {
            const fileResult = try storage.listFiles(allocator, io, srcDir, 1000, fileNext);
            try fileListResults.append(allocator, fileResult);
            for (fileResult.names) |fileName| {
                const srcPath = try pathJoin(allocator, &.{ srcDir, fileName });
                if (std.mem.eql(u8, fileName, "collection.dat")) {
                    try copyStorageFile(
                        allocator,
                        io,
                        log,
                        storage,
                        srcPath,
                        try pathJoin(allocator, &.{ destPrefix, "collections", collectionName, "collection.dat" }),
                    );
                }
                else {
                    try copyStorageFile(
                        allocator,
                        io,
                        log,
                        storage,
                        srcPath,
                        try pathJoin(allocator, &.{ destPrefix, "collections", collectionName, "shards", fileName }),
                    );
                }
            }
            fileNext = fileResult.next;
            // `while (next)`: an empty token ends the loop too.
            if (fileNext == null or fileNext.?.len == 0) {
                break;
            }
        }
    }
}
