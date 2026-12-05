//
// In-place decrypt: transform the database at --db so that all files are plain
// (encrypted → plain). Removes .db/encryption.pub at the end.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const encryption = @import("encryption-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const prompts = @import("../lib/clack/prompts.zig");
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const exit = node_utils.termination.exit;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const resolveKeyPems = init_cmd.resolveKeyPems;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const createStorageForPath = storage_helper.createStorageForPath;
const writeProgress = terminal_utils.writeProgress;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const confirm = prompts.confirm;
const isCancel = prompts.isCancel;
const apiDecrypt = node_api.decrypt.decrypt;
const IDecryptProgress = node_api.decrypt.IDecryptProgress;

//
// Options of the decrypt command.
// The base options, which include `key` (the encryption key file(s) used to read the source database,
// comma-separated), are in `base`.
//
pub const IDecryptCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Writes a progress message to the log.
//
fn onDecryptProgress(_: ?*anyopaque, log: ILog, message: []const u8) void {
    writeProgress(log, message);
}

//
// Decrypts the database at --db in place (encrypted → plain). Removes .db/encryption.pub.
//
pub fn decryptCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, options: *IDecryptCommandOptions) !void {
    const yes = options.base.yes;
    const cwd = options.base.cwd;
    const nonInteractive = yes orelse false;


    var dbDir: ?[]const u8 = options.base.db;
    if (dbDir == null) {
        dbDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd orelse try std.process.currentPathAlloc(io, allocator));
    }
    if (dbDir == null or dbDir.?.len == 0) {
        const message_63_1 = try pc.red(allocator, "\u{2717} Database directory is required (--db).");
        defer allocator.free(message_63_1);
        log.err(message_63_1);
        exit(io, allocator, log, 1);
    }
    const databaseDir = dbDir.?;

    if (std.mem.startsWith(u8, databaseDir, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
    }

    const keyPems = try resolveKeyPems(allocator, io, options.base.key);
    if (keyPems.len == 0) {
        const message_74_1 = try pc.red(allocator, "\u{2717} Decryption requires --key.");
        defer allocator.free(message_74_1);
        log.err(message_74_1);
        exit(io, allocator, log, 1);
    }

    const readStorageOptions = (try loadEncryptionKeysFromPem(allocator, keyPems)).options;

    var rawStorageCreated = try createStorageForPath(allocator, io, databaseDir, null);
    defer rawStorageCreated.deinit(allocator);
    const rawStorage = rawStorageCreated.storage;
    const hasEncryptionPub = try rawStorage.fileExists(allocator, io, ".db/encryption.pub");
    if (!hasEncryptionPub) {
        const message_83_1 = try pc.cyan(allocator, databaseDir);
        defer allocator.free(message_83_1);
        const message_83_2 = try std.fmt.allocPrint(allocator, "\u{2717} Database at {s} does not appear to be encrypted (no .db/encryption.pub).", .{message_83_1});
        defer allocator.free(message_83_2);
        const message_83_3 = try pc.red(allocator, message_83_2);
        defer allocator.free(message_83_3);
        log.err(message_83_3);
        exit(io, allocator, log, 1);
    }

    var readStorageCreated = try createStorageForPath(allocator, io, databaseDir, readStorageOptions);
    defer readStorageCreated.deinit(allocator);
    const readStorage = readStorageCreated.storage;

    if (nonInteractive) {
        if (!(yes orelse false)) {
            const message_91_1 = try pc.red(allocator, "\u{2717} Non interactive decryption requires --yes to proceed.");
            defer allocator.free(message_91_1);
            log.err(message_91_1);
            exit(io, allocator, log, 1);
        }
    }
    else {
        const message_96_1 = try pc.cyan(allocator, databaseDir);
        defer allocator.free(message_96_1);
        const message_96_2 = try pc.cyan(allocator, options.base.key orelse "");
        defer allocator.free(message_96_2);
        const message_96_3 = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  This will decrypt the database in place at {s} using key: {s}.", .{
            message_96_1,
            message_96_2,
        });
        defer allocator.free(message_96_3);
        const message_96_4 = try pc.yellow(allocator, message_96_3);
        defer allocator.free(message_96_4);
        log.warn(message_96_4);
        const message_100_1 = try pc.yellow(allocator, "   All files will be rewritten in plain form. The database will no longer be encrypted.");
        defer allocator.free(message_100_1);
        log.warn(message_100_1);
        const confirmed = try confirm(allocator, io, .{
            .message = "Proceed with decryption?",
            .initialValue = false,
        });
        if (isCancel(confirmed) or !confirmed.value) {
            log.info("Decryption cancelled.");
            exit(io, allocator, log, 0);
        }
    }

    writeProgress(log, "Decrypting files...");

    const progressCallback: IDecryptProgress = .{
        .context = null,
        .function = onDecryptProgress,
    };
    const result = try apiDecrypt(allocator, io, log, readStorage, rawStorage, progressCallback, rawStorage);

    clearProgressMessage(log);

    try rawStorage.deleteFile(allocator, io, ".db/encryption.pub");

    log.info("");
    const message_124_1 = try std.fmt.allocPrint(allocator, "\u{2705} Decrypted {d} files, {d} were already plain.", .{ result.decrypted, result.skipped });
    defer allocator.free(message_124_1);
    const message_124_2 = try pc.green(allocator, message_124_1);
    defer allocator.free(message_124_2);
    log.info(message_124_2);
    exit(io, allocator, log, 0);
}
