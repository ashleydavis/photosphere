const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const TimerList = @import("ziggy").timers.TimerList;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const vault_zig = @import("vault-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const prompts = @import("../lib/clack/prompts.zig");
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const pathJoin = storage_zig.storage_factory.pathJoin;
const generateKeyPair = encryption.key_utils.generateKeyPair;
const exportPrivateKey = encryption.node_crypto.exportPrivateKey;
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const resolveKeyPemsWithPrompt = init_cmd.resolveKeyPemsWithPrompt;
const promptForEncryption = init_cmd.promptForEncryption;
const selectEncryptionKey = init_cmd.selectEncryptionKey;
const ICommandContext = init_cmd.ICommandContext;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const findSimilarKeyNames = init_cmd.findSimilarKeyNames;
const createStorageForPath = storage_helper.createStorageForPath;
const getVault = vault_zig.get_vault.getVault;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const replicateDatabase = node_api.replicate_database.replicateDatabase;
const ReplicateProgressCallback = node_api.replicate_database.ReplicateProgressCallback;
const merkleTreeExists = node_api.tree.merkleTreeExists;
const confirm = prompts.confirm;
const select = prompts.select;
const isCancel = prompts.isCancel;

//
// Options of the replicate command.
// The base options are in `base`.
//
pub const IReplicateCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Destination directory for replicated database.
    //
    dest: ?[]const u8 = null,

    //
    // Path to destination encryption key file.
    //
    destKey: ?[]const u8 = null,

    //
    // Generate encryption keys if they don't exist.
    //
    generateKey: ?bool = null,

    //
    // Path to a specific file or directory to replicate (instead of entire database).
    //
    path: ?[]const u8 = null,

    //
    // If true, allows replication even if destination has modifications not in source.
    //
    force: ?bool = null,

    //
    // If true, only copy thumb directory assets. Asset and display files will be lazily copied when needed.
    //
    partial: ?bool = null,

    //
    // If true, perform a full replication (copies all asset, display, and thumb files).
    //
    full: ?bool = null,
};

//
// Whether an optional string is present and not empty.
//
fn isSet(value: ?[]const u8) bool {
    return value != null and value.?.len > 0;
}

//
// Formats the "Did you mean" list of similar key names, one bulleted cyan name per line.
//
fn similarNamesList(allocator: std.mem.Allocator, similarKeyNames: []const []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |line| {
            allocator.free(line);
        }
        lines.deinit(allocator);
    }
    for (similarKeyNames) |similarName| {
        const colored = try pc.cyan(allocator, similarName);
        defer allocator.free(colored);
        const line = try std.fmt.allocPrint(allocator, "  \u{2022} {s}", .{colored});
        errdefer allocator.free(line);
        try lines.append(allocator, line);
    }
    return std.mem.join(allocator, "\n", lines.items);
}

//
// Writes each replication progress message to the log.
//
fn onProgress(_: ?*anyopaque, io: std.Io, log: ILog, progress: []const u8) void {
    _ = io;
    // The callback is given no allocator, so the arena holds the progress line and frees it at return.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const message = std.fmt.allocPrint(arena.allocator(), "\u{1F504} {s}", .{progress}) catch @panic("out of memory writing the progress line");
    writeProgress(log, message);
}

//
// Command that replicates an asset database from source to destination.
//
pub fn replicateCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IReplicateCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const nonInteractive = options.base.yes orelse false;

    if ((options.partial orelse false) and (options.full orelse false)) {
        const message_129_1 = try pc.red(allocator, "\u{2717} --partial and --full cannot be used together. Please specify only one.");
        defer allocator.free(message_129_1);
        log.err(message_129_1);
        exit(io, allocator, log, 1);
    }

    // Load the source database for pre-flight validation (path resolution, encryption key check).
    // The worker re-resolves credentials internally; we only need srcDir and sourceRawAssetStorage here.
    var loadOptions: IBaseCommandOptions = .{
        .db = options.base.db,
        .key = options.base.key,
        .verbose = options.base.verbose,
        .yes = options.base.yes,
    };
    var loaded = try loadDatabase(allocator, io, log, options.base.db, &loadOptions, uuidGenerator, timestampProvider, sessionId, false);
    defer loaded.deinit(allocator);
    const sourceRawAssetStorage = loaded.rawAssetStorage;
    const srcDir = loaded.databaseDir;

    var config: ?std.json.Parsed(std.json.Value) = null;
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    var destDirOption = options.dest;
    if (destDirOption == null) {
        config = try loadDatabaseConfig(allocator, io, log, sourceRawAssetStorage);
        if (config) |parsed| {
            const configValue = parsed.value;
            if (configValue == .object) {
                if (configValue.object.get("origin")) |origin| {
                    if (origin == .string) {
                        destDirOption = origin.string;
                    }
                }
            }
        }
        if (destDirOption == null) {
            const cwd = if (isSet(options.base.cwd)) options.base.cwd.? else try std.process.currentPathAlloc(io, allocator);
            destDirOption = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
        }
    }
    const destDir = destDirOption.?;

    //
    // If neither --partial nor --full was specified, prompt the user to choose.
    // In non-interactive (--yes) mode, default to full replication.
    //
    if (!(options.partial orelse false) and !(options.full orelse false)) {
        if (nonInteractive) {
            options.full = true;
        }
        else {
            const mode = try select(allocator, io, .{
                .message = "How would you like to replicate the database?",
                .options = &.{
                    .{
                        .value = "full",
                        .label = "Full",
                        .hint = "Copy everything \u{2014} all original, display, and thumbnail files",
                    },
                    .{
                        .value = "partial",
                        .label = "Partial",
                        .hint = "Copy only metadata and structure; asset files are fetched on demand from origin",
                    },
                },
            });

            if (isCancel(mode)) {
                log.info("Replication cancelled.");
                exit(io, allocator, log, 0);
            }

            options.partial = std.mem.eql(u8, mode.value, "partial");
            options.full = std.mem.eql(u8, mode.value, "full");
        }
    }

    const destMetaPath = try pathJoin(allocator, &.{ destDir, ".db" });

    if (std.mem.startsWith(u8, destDir, "s3:") or std.mem.startsWith(u8, destMetaPath, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
    }

    // Check if destination database already exists (using plain metadata probe storage)
    var destMetadataProbeCreated = try createStorageForPath(allocator, io, destDir, null);
    defer destMetadataProbeCreated.deinit(allocator);
    const destMetadataProbeStorage = destMetadataProbeCreated.storage;

    // Check if destination database already has a files tree
    const destDbExists = try merkleTreeExists(allocator, io, destMetadataProbeStorage);
    if (destDbExists) {
        // Database already exists - check if it's encrypted
        const destDbIsEncrypted = try destMetadataProbeStorage.fileExists(allocator, io, ".db/encryption.pub");
        if (destDbIsEncrypted) {
            // Database is encrypted - user must provide a key
            if (!isSet(options.destKey)) {
                if (nonInteractive) {
                    const message_217_1 = try pc.red(allocator, "\u{2717} The destination database is encrypted and requires a private key to access.");
                    defer allocator.free(message_217_1);
                    log.err(message_217_1);
                    const message_218_1 = try pc.red(allocator, "  Please provide the private key using the --dest-key option.");
                    defer allocator.free(message_218_1);
                    log.err(message_218_1);
                    log.err("");
                    log.err("Example:");
                    const message_221_1 = try std.fmt.allocPrint(allocator, "psi replicate --dest-key my-photos.key --dest {s}", .{destDir});
                    defer allocator.free(message_221_1);
                    const message_221_2 = try pc.cyan(allocator, message_221_1);
                    defer allocator.free(message_221_2);
                    const message_221_3 = try std.fmt.allocPrint(allocator, "    {s}", .{message_221_2});
                    defer allocator.free(message_221_3);
                    log.err(message_221_3);
                    const message_222_1 = try std.fmt.allocPrint(allocator, "psi replicate --dest-key <full or relative path to key> --dest {s}", .{destDir});
                    defer allocator.free(message_222_1);
                    const message_222_2 = try pc.cyan(allocator, message_222_1);
                    defer allocator.free(message_222_2);
                    const message_222_3 = try std.fmt.allocPrint(allocator, "    {s}", .{message_222_2});
                    defer allocator.free(message_222_3);
                    log.err(message_222_3);
                    exit(io, allocator, log, 1);
                }
                else {
                    // Interactive mode - show key selection menu
                    const message_227_1 = try pc.yellow(allocator, "The destination database is encrypted and requires a private key to access.");
                    defer allocator.free(message_227_1);
                    log.info(message_227_1);

                    // Show menu of available keys
                    const selectedKey = try selectEncryptionKey(allocator, io, log, "Select the encryption key for the destination database:");
                    options.destKey = selectedKey;
                }
            }

            // Verify the key works by trying to load encryption keys
            const verifyKeyPems = try resolveKeyPemsWithPrompt(allocator, io, options.destKey, nonInteractive, false);
            if (verifyKeyPems.len == 0) {
                const message_238_1 = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found. Use \"psi secrets list\" to see available keys.", .{options.destKey orelse "undefined"});
                defer allocator.free(message_238_1);
                const message_238_2 = try pc.red(allocator, message_238_1);
                defer allocator.free(message_238_2);
                log.err(message_238_2);
                const similarKeyNames = try findSimilarKeyNames(allocator, io, options.destKey.?);
                defer {
                    for (similarKeyNames) |similarKeyName| {
                        allocator.free(similarKeyName);
                    }
                    allocator.free(similarKeyNames);
                }
                if (similarKeyNames.len > 0) {
                    const message_241_1 = try similarNamesList(allocator, similarKeyNames);
                    defer allocator.free(message_241_1);
                    const message_241_2 = try std.fmt.allocPrint(allocator, "Did you mean:\n{s}", .{message_241_1});
                    defer allocator.free(message_241_2);
                    log.info(message_241_2);
                }
                exit(io, allocator, log, 1);
            }
            _ = loadEncryptionKeysFromPem(allocator, verifyKeyPems) catch |err| {
                const message_246_1 = try std.fmt.allocPrint(allocator, "\u{2717} Failed to load encryption key: {s}", .{utils.errors.errorMessage(err)});
                defer allocator.free(message_246_1);
                const message_246_2 = try pc.red(allocator, message_246_1);
                defer allocator.free(message_246_2);
                log.err(message_246_2);
                const message_247_1 = try pc.red(allocator, "  Please check that the key exists. Use \"psi secrets list\" to see available keys.");
                defer allocator.free(message_247_1);
                log.err(message_247_1);
                exit(io, allocator, log, 1);
            };
        }
        else {
            // Database is not encrypted
            if (isSet(options.destKey)) {
                const message_254_1 = try pc.red(allocator, "\u{2717} You specified an encryption key, but the destination database is not encrypted.");
                defer allocator.free(message_254_1);
                log.err(message_254_1);
                const message_255_1 = try pc.red(allocator, "  Either remove the --dest-key option, or replicate to a different location to create a new encrypted database.");
                defer allocator.free(message_255_1);
                log.err(message_255_1);
                exit(io, allocator, log, 1);
            }
        }
    }
    else {
        // Database doesn't exist - ask about encryption if not already specified
        if (!isSet(options.destKey) and !(options.generateKey orelse false) and !nonInteractive) {
            const encryptionResult = try promptForEncryption(allocator, io, log, "Would you like to encrypt the destination database?");

            if (isSet(encryptionResult.keyName)) {
                options.destKey = encryptionResult.keyName;
                options.generateKey = encryptionResult.generateKey orelse false;
            }
        }
    }

    // If --generate-key is set, generate the dest key in the vault if it doesn't exist yet.
    if ((options.generateKey orelse false) and isSet(options.destKey)) {
        const vault = try getVault(getDefaultVaultType());
        const existing = try vault.get(allocator, io, options.destKey.?);
        if (existing == null) {
            const keyPair = try generateKeyPair(allocator, io);
            const privateKeyPem = try exportPrivateKey(allocator, keyPair.privateKey, .pem);
            try vault.set(allocator, io, .{
                .name = options.destKey.?,
                .type = "encryption-key",
                .value = privateKeyPem,
            });
        }
    }

    // Pre-flight: verify the dest key resolves to a real PEM (file path or vault entry) so we fail
    // early before queueing the task. The worker re-resolves the key internally via the same helper.
    if (isSet(options.destKey)) {
        const destKeyPems = try resolveKeyPemsWithPrompt(allocator, io, options.destKey, nonInteractive, true);
        if (destKeyPems.len == 0) {
            const message_292_1 = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found. Use \"psi secrets list\" to see available keys.", .{options.destKey.?});
            defer allocator.free(message_292_1);
            const message_292_2 = try pc.red(allocator, message_292_1);
            defer allocator.free(message_292_2);
            log.err(message_292_2);
            const similarKeyNames = try findSimilarKeyNames(allocator, io, options.destKey.?);
            defer {
                for (similarKeyNames) |similarKeyName| {
                    allocator.free(similarKeyName);
                }
                allocator.free(similarKeyNames);
            }
            if (similarKeyNames.len > 0) {
                const message_295_1 = try similarNamesList(allocator, similarKeyNames);
                defer allocator.free(message_295_1);
                const message_295_2 = try std.fmt.allocPrint(allocator, "Did you mean:\n{s}", .{message_295_1});
                defer allocator.free(message_295_2);
                log.info(message_295_2);
            }
            exit(io, allocator, log, 1);
        }
        _ = try loadEncryptionKeysFromPem(allocator, destKeyPems);
    }

    // If destination database exists, warn user and ask for confirmation (unless --ues is used)
    if (destDbExists and !(options.base.yes orelse false)) {
        if (nonInteractive) {
            const message_305_1 = try std.fmt.allocPrint(allocator, "\u{2717} The destination database already exists at {s}.", .{destDir});
            defer allocator.free(message_305_1);
            const message_305_2 = try pc.red(allocator, message_305_1);
            defer allocator.free(message_305_2);
            log.err(message_305_2);
            const message_306_1 = try pc.red(allocator, "  Replication will overwrite any changes made to the destination database.");
            defer allocator.free(message_306_1);
            log.err(message_306_1);
            const message_307_1 = try pc.red(allocator, "  Use the --force flag to proceed without confirmation.");
            defer allocator.free(message_307_1);
            log.err(message_307_1);
            exit(io, allocator, log, 1);
        }
        else {
            const message_311_1 = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  The destination database already exists at {s}.", .{destDir});
            defer allocator.free(message_311_1);
            const message_311_2 = try pc.yellow(allocator, message_311_1);
            defer allocator.free(message_311_2);
            log.warn(message_311_2);
            const message_312_1 = try pc.yellow(allocator, "    Replication will overwrite any changes made to the destination database.");
            defer allocator.free(message_312_1);
            log.warn(message_312_1);
            log.info("");

            const confirmed = try confirm(allocator, io, .{
                .message = "Do you want to proceed with replication?\n" ++
                    "   This will cause the destination database to be updated to match the source database.\n" ++
                    "   Any changes you have made separately to the destination database will be overwritten.\n" ++
                    "   If you have made changes to the source and destination databases separately you should use the sync command instead.",
                .initialValue = false,
            });

            if (isCancel(confirmed) or !confirmed.value) {
                log.info("Replication cancelled.");
                exit(io, allocator, log, 0);
            }
        }
    }

    log.info("");
    log.info("Replicating database:");
    const message_332_1 = try pc.cyan(allocator, srcDir);
    defer allocator.free(message_332_1);
    const message_332_2 = try std.fmt.allocPrint(allocator, "  Source:         {s}", .{message_332_1});
    defer allocator.free(message_332_2);
    log.info(message_332_2);
    const message_333_1 = try pc.cyan(allocator, destDir);
    defer allocator.free(message_333_1);
    const message_333_2 = try std.fmt.allocPrint(allocator, "  Destination:    {s}", .{message_333_1});
    defer allocator.free(message_333_2);
    log.info(message_333_2);
    log.info("");

    writeProgress(log, if (isSet(options.path))
        try std.fmt.allocPrint(allocator, "Copying files matching: {s}...", .{options.path.?})
    else
        "Copying files...");

    // Delegate the actual replication to the shared queueing wrapper. The worker handler resolves
    // credentials, runs replicate(), writes the destination public key (when encrypted) and updates
    // the destination's database config - the CLI no longer does any of those itself.
    const progressCallback: ReplicateProgressCallback = .{ .context = null, .function = onProgress };
    var timer_list = TimerList.init();
    const result = try replicateDatabase(allocator, io, log, timer_list.interface(), uuidGenerator, .{
        .sourcePath = srcDir,
        .destPath = destDir,
        .sourceEncryptionKey = options.base.key,
        .destEncryptionKey = options.destKey,
        .destS3Key = null,
        .partial = options.partial orelse false,
        .force = options.force orelse false,
        .pathFilter = options.path,
    }, &progressCallback);

    clearProgressMessage(log); // Flush the progress message.

    const resultsHeading = if (isSet(options.path))
        try std.fmt.allocPrint(allocator, "\u{1F4CA} Replication Results (filtered: {s})", .{options.path.?})
    else
        try allocator.dupe(u8, "\u{1F4CA} Replication Results");
    defer allocator.free(resultsHeading);
    const message_359_2 = try pc.blue(allocator, resultsHeading);
    defer allocator.free(message_359_2);
    const message_359_3 = try pc.bold(allocator, message_359_2);
    defer allocator.free(message_359_3);
    log.info(message_359_3);
    log.info("");

    const message_365_1 = try std.fmt.allocPrint(allocator, "{d}", .{result.filesImported});
    defer allocator.free(message_365_1);
    const message_365_2 = try pc.cyan(allocator, message_365_1);
    defer allocator.free(message_365_2);
    const message_365_3 = try std.fmt.allocPrint(allocator, "Total files imported:      {s}", .{message_365_2});
    defer allocator.free(message_365_3);
    log.info(message_365_3);
    const message_366_1 = try std.fmt.allocPrint(allocator, "{d}", .{result.copiedFiles});
    defer allocator.free(message_366_1);
    const message_366_2 = try pc.green(allocator, message_366_1);
    defer allocator.free(message_366_2);
    const message_366_3 = try std.fmt.allocPrint(allocator, "Total files copied:        {s}", .{if (result.copiedFiles > 0) message_366_2 else "0"});
    defer allocator.free(message_366_3);
    log.info(message_366_3);
    log.info("");
    const message_368_1 = try std.fmt.allocPrint(allocator, "{d}", .{result.copiedRecords});
    defer allocator.free(message_368_1);
    const message_368_2 = try pc.green(allocator, message_368_1);
    defer allocator.free(message_368_2);
    const message_368_3 = try std.fmt.allocPrint(allocator, "Total records copied:      {s}", .{if (result.copiedRecords > 0) message_368_2 else "0"});
    defer allocator.free(message_368_3);
    log.info(message_368_3);

    // Print pruned files if any
    if (result.prunedFiles.len > 0) {
        log.info("");
        const message_373_1 = try std.fmt.allocPrint(allocator, "{d}", .{result.prunedFiles.len});
        defer allocator.free(message_373_1);
        const message_373_2 = try pc.red(allocator, message_373_1);
        defer allocator.free(message_373_2);
        const message_373_3 = try std.fmt.allocPrint(allocator, "Files pruned from destination: {s}", .{message_373_2});
        defer allocator.free(message_373_3);
        log.info(message_373_3);
        for (result.prunedFiles) |fileName| {
            const message_375_1 = try pc.red(allocator, "\u{2717}");
            defer allocator.free(message_375_1);
            const message_375_2 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ message_375_1, fileName });
            defer allocator.free(message_375_2);
            log.info(message_375_2);
        }
    }

    log.info("");
    const message_380_1 = try pc.green(allocator, "\u{2705} Replication completed successfully");
    defer allocator.free(message_380_1);
    log.info(message_380_1);

    log.info("");
    const message_383_1 = try pc.blue(allocator, "\u{1F4A1} Tip: You can run this command again anytime to update your replica when the source database changes.");
    defer allocator.free(message_383_1);
    log.info(message_383_1);

    // Show follow-up commands
    log.info("");
    const message_387_1 = try pc.bold(allocator, "Next steps:");
    defer allocator.free(message_387_1);
    log.info(message_387_1);
    log.info("    # Verify the integrity of the replicated database");
    const message_389_1 = try std.fmt.allocPrint(allocator, "    psi verify --db {s}", .{destDir});
    defer allocator.free(message_389_1);
    log.info(message_389_1);
    log.info("");
    log.info("    # Compare source and destination databases");
    const message_392_1 = try std.fmt.allocPrint(allocator, "    psi compare --db {s} --dest {s}", .{ srcDir, destDir });
    defer allocator.free(message_392_1);
    log.info(message_392_1);
    log.info("");
    log.info("    # Synchronize changes between two databases that have been independently changed");
    const message_395_1 = try std.fmt.allocPrint(allocator, "    psi sync --db {s} --dest {s}", .{ srcDir, destDir });
    defer allocator.free(message_395_1);
    log.info(message_395_1);
    log.info("");
    log.info("    # View summary of the replicated database");
    const message_398_1 = try std.fmt.allocPrint(allocator, "    psi summary --db {s}", .{destDir});
    defer allocator.free(message_398_1);
    log.info(message_398_1);

    exit(io, allocator, log, 0);
}
