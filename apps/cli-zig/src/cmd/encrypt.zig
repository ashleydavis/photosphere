//
// In-place encrypt: transform the database at --db so that all files are encrypted
// (plain → encrypted, re-encrypt with new key, or old-format → new format).
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const encryption = @import("encryption-zig");
const vault_zig = @import("vault-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const prompts = @import("../lib/clack/prompts.zig");
const exportPublicKeyToPem = encryption.key_utils.exportPublicKeyToPem;
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const generateKeyPair = encryption.key_utils.generateKeyPair;
const exportPrivateKey = encryption.node_crypto.exportPrivateKey;
const exit = node_utils.termination.exit;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const resolveKeyPemsWithPrompt = init_cmd.resolveKeyPemsWithPrompt;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const promptForEncryption = init_cmd.promptForEncryption;
const selectEncryptionKey = init_cmd.selectEncryptionKey;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const createStorageForPath = storage_helper.createStorageForPath;
const getVault = vault_zig.get_vault.getVault;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const writeProgress = terminal_utils.writeProgress;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const confirm = prompts.confirm;
const isCancel = prompts.isCancel;
const merkleTreeExists = node_api.tree.merkleTreeExists;
const apiEncrypt = node_api.encrypt.encrypt;
const IEncryptProgress = node_api.encrypt.IEncryptProgress;

//
// Options of the encrypt command.
// The base options, which include `key` (the encryption key file(s), comma-separated, the first being the default
// key used for writing and for reading legacy-format files), are in `base`.
//
pub const IEncryptCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Generate encryption key(s) if they do not exist.
    //
    generateKey: ?bool = null,
};

//
// Writes a progress message to the log.
//
fn onEncryptProgress(_: ?*anyopaque, log: ILog, message: []const u8) void {
    writeProgress(log, message);
}

//
// Encrypts the database at --db in place (plain → encrypted, re-encrypt, or old → new format).
//
pub fn encryptCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, options: *IEncryptCommandOptions) !void {
    const yes = options.base.yes;
    const cwd = options.base.cwd;
    const nonInteractive = yes orelse false;


    var dbDir: ?[]const u8 = options.base.db;
    if (dbDir == null) {
        dbDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd orelse try std.process.currentPathAlloc(io, allocator));
    }
    if (dbDir == null or dbDir.?.len == 0) {
        const message_77_1 = try pc.red(allocator, "\u{2717} Database directory is required (--db).");
        defer allocator.free(message_77_1);
        log.err(message_77_1);
        exit(io, allocator, log, 1);
    }
    const databaseDir = dbDir.?;

    if (std.mem.startsWith(u8, databaseDir, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
    }

    //
    // Key handling:
    // - In non-interactive mode we still require --key explicitly.
    // - In interactive mode, if --generate-key is set but no --key was provided,
    //   prompt the user for a key path (mirroring init behavior).
    //
    if (!nonInteractive and (options.base.key == null or options.base.key.?.len == 0)) {
        const result = try promptForEncryption(allocator, io, log, "Select the encryption key to use:");
        if (result.keyName != null and result.keyName.?.len > 0) {
            options.base.key = result.keyName;
        }
        else {
            const selectedKey = try selectEncryptionKey(allocator, io, log, "Select an encryption key:");
            options.base.key = selectedKey;
        }
    }

    // If --generate-key is set, generate the first key in the list if it doesn't exist in the vault.
    if ((options.generateKey orelse false) and options.base.key != null and options.base.key.?.len > 0) {
        var keyNames = std.mem.splitScalar(u8, options.base.key.?, ',');
        const firstKeyName = utils.js_string.trim(keyNames.first());
        const vault = try getVault(getDefaultVaultType());
        const existing = try vault.get(allocator, io, firstKeyName);
        if (existing == null) {
            const keyPair = try generateKeyPair(allocator, io);
            const privateKeyPem = try exportPrivateKey(allocator, keyPair.privateKey, .pem);
            try vault.set(allocator, io, .{
                .name = firstKeyName,
                .type = "encryption-key",
                .value = privateKeyPem,
            });
        }
    }

    const keyPems = try resolveKeyPemsWithPrompt(allocator, io, options.base.key, nonInteractive, true);
    if (keyPems.len == 0) {
        const message_122_1 = try pc.red(allocator, "\u{2717} Encryption requires --key.");
        defer allocator.free(message_122_1);
        log.err(message_122_1);
        exit(io, allocator, log, 1);
    }

    const loaded = try loadEncryptionKeysFromPem(allocator, keyPems);
    const writeStorageOptions = loaded.options;
    if (!loaded.isEncrypted) {
        const message_129_1 = try pc.red(allocator, "\u{2717} Failed to load encryption key.");
        defer allocator.free(message_129_1);
        log.err(message_129_1);
        exit(io, allocator, log, 1);
    }

    var rawStorageCreated = try createStorageForPath(allocator, io, databaseDir, null);
    defer rawStorageCreated.deinit(allocator);
    const rawStorage = rawStorageCreated.storage;
    const hasTree = try merkleTreeExists(allocator, io, rawStorage);
    if (!hasTree) {
        const message_136_1 = try pc.cyan(allocator, databaseDir);
        defer allocator.free(message_136_1);
        const message_136_2 = try std.fmt.allocPrint(allocator, "\u{2717} No database found at: {s}", .{message_136_1});
        defer allocator.free(message_136_2);
        const message_136_3 = try pc.red(allocator, message_136_2);
        defer allocator.free(message_136_3);
        log.err(message_136_3);
        exit(io, allocator, log, 1);
    }

    var readStorageCreated = try createStorageForPath(allocator, io, databaseDir, writeStorageOptions);
    defer readStorageCreated.deinit(allocator);
    const readStorage = readStorageCreated.storage;
    var writeStorageCreated = try createStorageForPath(allocator, io, databaseDir, writeStorageOptions);
    defer writeStorageCreated.deinit(allocator);
    const writeStorage = writeStorageCreated.storage;

    if (nonInteractive) {
        if (!(yes orelse false)) {
            const message_145_1 = try pc.red(allocator, "\u{2717} Non interactive encryption requires --yes to proceed.");
            defer allocator.free(message_145_1);
            log.err(message_145_1);
            exit(io, allocator, log, 1);
        }
    }
    else {
        const message_150_1 = try pc.cyan(allocator, databaseDir);
        defer allocator.free(message_150_1);
        const message_150_2 = try pc.cyan(allocator, options.base.key orelse "");
        defer allocator.free(message_150_2);
        const message_150_3 = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  This will encrypt the database in place at {s} using key: {s}.", .{
            message_150_1,
            message_150_2,
        });
        defer allocator.free(message_150_3);
        const message_150_4 = try pc.yellow(allocator, message_150_3);
        defer allocator.free(message_150_4);
        log.warn(message_150_4);
        const message_154_1 = try pc.yellow(allocator, "   All files will be rewritten in encrypted form. This cannot be undone without the key.");
        defer allocator.free(message_154_1);
        log.warn(message_154_1);
        const confirmed = try confirm(allocator, io, .{
            .message = "Proceed with encryption?",
            .initialValue = false,
        });
        if (isCancel(confirmed) or !confirmed.value) {
            log.info("Encryption cancelled.");
            exit(io, allocator, log, 0);
        }
    }

    writeProgress(log, "Encrypting files...");

    const progressCallback: IEncryptProgress = .{
        .context = null,
        .function = onEncryptProgress,
    };
    const result = try apiEncrypt(allocator, io, log, readStorage, writeStorage, progressCallback, writeStorageOptions.encryptionPublicKey.?, rawStorage);

    clearProgressMessage(log);

    // Only after the entire database has been re-encrypted: write the public key to .db/encryption.pub.
    const publicKeyPem = try exportPublicKeyToPem(allocator, writeStorageOptions.encryptionPublicKey.?);
    try rawStorage.write(allocator, io, ".db/encryption.pub", null, publicKeyPem);

    log.info("");
    const message_180_1 = try std.fmt.allocPrint(allocator, "\u{2705} Encrypted {d} files, {d} were already encrypted.", .{ result.encrypted, result.skipped });
    defer allocator.free(message_180_1);
    const message_180_2 = try pc.green(allocator, message_180_1);
    defer allocator.free(message_180_2);
    log.info(message_180_2);
    exit(io, allocator, log, 0);
}
