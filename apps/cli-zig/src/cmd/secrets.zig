const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const vault_zig = @import("vault-zig");
const api = @import("api-zig");
const lan_share = @import("lan-share-network-zig");
const pc = @import("../lib/picocolors.zig");
const prompts = @import("../lib/clack/prompts.zig");
const spinner_module = @import("../lib/spinner.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const commander = @import("../lib/commander.zig");
const jsonParse = @import("serialization-zig").json_parse.jsonParse;
const js_value = @import("bdb-zig").js_value;
const process_signals = @import("../lib/process-signals.zig");

//
// Names used from other files.
//
const getVault = vault_zig.get_vault.getVault;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const ISecret = vault_zig.vault.ISecret;
const confirm = prompts.confirm;
const intro = prompts.intro;
const outro = prompts.outro;
const text = prompts.text;
const password = prompts.password;
const select = prompts.select;
const isCancel = prompts.isCancel;
const note = prompts.note;
const multiline = prompts.multiline;
const spinner = spinner_module.spinner;
const exit = node_utils.termination.exit;
const pathExists = node_utils.fs.pathExists;
const LanShareSender = lan_share.lan_share_sender.LanShareSender;
const LanShareReceiver = lan_share.lan_share_receiver.LanShareReceiver;
const resolveSecretSharePayload = api.lan_share_resolve.resolveSecretSharePayload;
const importSecretPayload = api.lan_share_receive.importSecretPayload;
const ISecretSharePayload = api.lan_share.ISecretSharePayload;
const findSimilarSecretNames = init_cmd.findSimilarSecretNames;

//
// Secret types supported by the secrets CLI.
//
const SECRET_TYPES = [_][]const u8{ "api-key", "s3-credentials", "encryption-key", "plain" };

//
// `text.trim()`.
//
fn trim(value: []const u8) []const u8 {
    return utils.js_string.trim(value);
}

//
// Formats a message into the allocator.
//
fn format(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(allocator, fmt, args);
}

//
// Pads a text on the right with spaces to a length counted in UTF-16 code units.
//
fn padEnd(allocator: std.mem.Allocator, value: []const u8, length: usize) ![]const u8 {
    const current = commander.jsLength(value);
    if (current >= length) {
        return allocator.dupe(u8, value);
    }
    const padding = try allocator.alloc(u8, length - current);
    defer allocator.free(padding);
    @memset(padding, ' ');
    return std.mem.concat(allocator, u8, &.{ value, padding });
}

//
// True when the text is one of the supported secret types (`SECRET_TYPES.includes(type)`).
//
fn isSecretType(secretType: []const u8) bool {
    for (SECRET_TYPES) |supported| {
        if (std.mem.eql(u8, supported, secretType)) {
            return true;
        }
    }
    return false;
}

//
// Checks that the vault's required tools are present.
// Prints an actionable error and exits with code 1 if any prerequisite is missing.
//
fn checkVaultPrereqs(allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
    const vault = try getVault(getDefaultVaultType());
    const result = try vault.checkPrereqs(allocator, io);
    if (!result.ok) {
        const message_94_1 = try format(allocator, "\u{2717} {s}", .{result.message orelse "undefined"});
        defer allocator.free(message_94_1);
        const message_94_2 = try pc.red(allocator, message_94_1);
        defer allocator.free(message_94_2);
        log.err(message_94_2);
        exit(io, allocator, log, 1);
    }
}

//
// Options for the `secrets add` command.
//
pub const ISecretsAddOptions = struct {
    // Skip interactive prompts.
    yes: ?bool = null,

    // Secret name.
    name: ?[]const u8 = null,

    // Secret type.
    type: ?[]const u8 = null,

    // Secret value.
    value: ?[]const u8 = null,
};

//
// Options for the `secrets view` command.
//
pub const ISecretsViewOptions = struct {
    // Skip confirmation prompt.
    yes: ?bool = null,

    // Secret name to view.
    name: ?[]const u8 = null,

    // Print only the secret's raw value, with no name/type labels or colouring, so the output can be
    // captured and fed to another program. Requires --name and --yes.
    raw: ?bool = null,
};

//
// Options for the `secrets edit` command.
//
pub const ISecretsEditOptions = struct {
    // Skip interactive prompts.
    yes: ?bool = null,

    // Secret name to edit (identifier).
    name: ?[]const u8 = null,

    // New secret name (rename).
    newName: ?[]const u8 = null,

    // New secret value.
    value: ?[]const u8 = null,

    // Path to a file whose content is used as the new secret value (for multiline values such as PEM keys).
    valueFile: ?[]const u8 = null,
};

//
// Options for the `secrets remove` command.
//
pub const ISecretsRemoveOptions = struct {
    // Skip confirmation prompt.
    yes: ?bool = null,

    // Secret name to remove.
    name: ?[]const u8 = null,
};

//
// Options for the `secrets send` command.
//
pub const ISecretsSendOptions = struct {
    // Skip confirmation prompts.
    yes: ?bool = null,

    // Secret name to send.
    name: ?[]const u8 = null,

    // Pairing code to use instead of generating one.
    code: ?[]const u8 = null,

    // How long to wait for the other device, in seconds, as typed (default 60).
    timeout: ?[]const u8 = null,
};

//
// Options for the `secrets import` command.
//
pub const ISecretsImportOptions = struct {
    // Skip interactive prompts.
    yes: ?bool = null,

    // Path to the private key file.
    privateKey: ?[]const u8 = null,
};

//
// Options for the `secrets clear` command.
//
pub const ISecretsClearOptions = struct {
    // Skip confirmation prompt.
    yes: ?bool = null,
};

//
// Options for the `secrets receive` command.
//
pub const ISecretsReceiveOptions = struct {
    // Skip confirmation prompts and field editing.
    yes: ?bool = null,

    // Pairing code shown on the sender (required with --yes).
    code: ?[]const u8 = null,

    // How long to wait for the other device, in seconds, as typed (default 60).
    timeout: ?[]const u8 = null,
};

//
// Validates a name the user typed (`if (!value || value.trim().length === 0) return 'Name is required'`).
//
fn validateName(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value == null or trim(value.?).len == 0) {
        return "Name is required";
    }
    return null;
}

//
// Validates a value the user typed (`'Value is required'`).
//
fn validateValue(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value == null or trim(value.?).len == 0) {
        return "Value is required";
    }
    return null;
}

//
// Validates a multiline value the user typed (`'Value is required'`).
//
fn validateMultilineValue(context: ?*anyopaque, value: []const u8) ?[]const u8 {
    _ = context;
    if (trim(value).len == 0) {
        return "Value is required";
    }
    return null;
}

//
// Validates the private key path of `secrets import`: it is required and must exist. The context is the Io.
//
fn validatePrivateKeyPath(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    const io: *const std.Io = @ptrCast(@alignCast(context.?));
    if (value == null or trim(value.?).len == 0) {
        return "Path is required";
    }
    if (!pathExists(io.*, trim(value.?))) {
        return std.fmt.allocPrint(std.heap.smp_allocator, "File not found: {s}", .{trim(value.?)}) catch "File not found";
    }
    return null;
}

//
// Validates the pairing code the user typed (`/^\d{4}$/.test(val.trim())`).
//
fn validatePairingCode(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    const trimmed = if (value) |typed| trim(typed) else "";
    if (value == null or trimmed.len != 4) {
        return "Please enter a 4-digit code";
    }
    for (trimmed) |character| {
        if (!std.ascii.isDigit(character)) {
            return "Please enter a 4-digit code";
        }
    }
    return null;
}

//
// Logs the "Did you mean" hint for a secret name that was not found, when there are similar names.
//
fn logSimilarSecretNames(allocator: std.mem.Allocator, io: std.Io, log: ILog, secretName: []const u8) !void {
    const similarSecretNames = try findSimilarSecretNames(allocator, io, secretName, null);
    defer {
        for (similarSecretNames) |similarSecretName| {
            allocator.free(similarSecretName);
        }
        allocator.free(similarSecretNames);
    }
    if (similarSecretNames.len > 0) {
        var lines: std.ArrayList([]const u8) = .empty;
        defer {
            for (lines.items) |line| {
                allocator.free(line);
            }
            lines.deinit(allocator);
        }
        for (similarSecretNames) |similarName| {
            const colored = try pc.cyan(allocator, similarName);
            defer allocator.free(colored);
            const line = try format(allocator, "  \u{2022} {s}", .{colored});
            errdefer allocator.free(line);
            try lines.append(allocator, line);
        }
        const message_286_1 = try std.mem.join(allocator, "\n", lines.items);
        defer allocator.free(message_286_1);
        const message_286_2 = try format(allocator, "Did you mean:\n{s}", .{message_286_1});
        defer allocator.free(message_286_2);
        log.info(message_286_2);
    }
}

//
// Builds the select options for a list of secrets (`{ value: secret.name, label: `${secret.name} (${secret.type})` }`).
//
fn secretOptions(allocator: std.mem.Allocator, secrets: []const ISecret) ![]const prompts.Option {
    const options = try allocator.alloc(prompts.Option, secrets.len);
    for (secrets, 0..) |secret, index| {
        options[index] = .{
            .value = secret.name,
            .label = try format(allocator, "{s} ({s})", .{ secret.name, secret.type }),
        };
    }
    return options;
}

//
// psi secrets add: prompt for name, type, value, then store.
//
pub fn secretsAdd(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsAddOptions) !void {
    try checkVaultPrereqs(allocator, io, log);
    const vault = try getVault(getDefaultVaultType());

    if (cmdOptions.yes orelse false) {
        if (cmdOptions.name == null or cmdOptions.name.?.len == 0 or cmdOptions.type == null or cmdOptions.type.?.len == 0 or cmdOptions.value == null or cmdOptions.value.?.len == 0) {
            const message_313_1 = try pc.red(allocator, "\u{2717} --name, --type, and --value are required with --yes");
            defer allocator.free(message_313_1);
            log.err(message_313_1);
            exit(io, allocator, log, 1);
        }

        cmdOptions.name = trim(cmdOptions.name.?);

        if (!isSecretType(cmdOptions.type.?)) {
            const message_320_1 = try std.mem.join(allocator, ", ", &SECRET_TYPES);
            defer allocator.free(message_320_1);
            const message_320_2 = try format(allocator, "\u{2717} Invalid secret type \"{s}\". Must be one of: {s}", .{ cmdOptions.type.?, message_320_1 });
            defer allocator.free(message_320_2);
            const message_320_3 = try pc.red(allocator, message_320_2);
            defer allocator.free(message_320_3);
            log.err(message_320_3);
            exit(io, allocator, log, 1);
        }

        const existing = try vault.get(allocator, io, cmdOptions.name.?);
        if (existing != null) {
            const message_326_1 = try format(allocator, "\u{2717} A secret named \"{s}\" already exists. Use \"secrets edit\" to update it.", .{cmdOptions.name.?});
            defer allocator.free(message_326_1);
            const message_326_2 = try pc.red(allocator, message_326_1);
            defer allocator.free(message_326_2);
            log.err(message_326_2);
            exit(io, allocator, log, 1);
        }

        try vault.set(allocator, io, .{
            .name = cmdOptions.name.?,
            .type = cmdOptions.type.?,
            .value = cmdOptions.value.?,
        });
        const message_335_1 = try format(allocator, "\u{2713} Secret \"{s}\" added.", .{cmdOptions.name.?});
        defer allocator.free(message_335_1);
        const message_335_2 = try pc.green(allocator, message_335_1);
        defer allocator.free(message_335_2);
        log.info(message_335_2);
        return;
    }

    try intro(io, try pc.cyan(allocator, "Add Secret"), .{});

    const name = try text(allocator, io, .{
        .message = "Secret name (e.g. cli:geocoding or db:abc123:s3):",
        .validate = .{
            .context = null,
            .function = validateName,
        },
    });

    if (isCancel(name)) {
        try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
        return;
    }

    const trimmedName = trim(name.value);
    const existing = try vault.get(allocator, io, trimmedName);
    if (existing != null) {
        try outro(io, try pc.red(allocator, try format(allocator, "\u{2717} A secret named \"{s}\" already exists. Use \"secrets edit\" to update it.", .{trimmedName})), .{});
        exit(io, allocator, log, 1);
    }

    var typeOptions: [SECRET_TYPES.len]prompts.Option = undefined;
    for (SECRET_TYPES, 0..) |secretType, index| {
        typeOptions[index] = .{
            .value = secretType,
            .label = secretType,
        };
    }
    const secretType = try select(allocator, io, .{
        .message = "Secret type:",
        .options = &typeOptions,
    });

    if (isCancel(secretType)) {
        try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
        return;
    }

    const message_378_1 = try pc.cyan(allocator, "Your secret will be stored securely in your OS keychain.");
    defer allocator.free(message_378_1);
    log.info(message_378_1);

    var value: []const u8 = undefined;

    if (std.mem.eql(u8, secretType.value, "encryption-key")) {
        const multilineResult = try multiline(allocator, io, .{
            .message = "Secret value (paste your key, then press Ctrl+D to submit):",
            .validate = .{
                .context = null,
                .function = validateMultilineValue,
            },
        });

        if (isCancel(multilineResult)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }

        value = multilineResult.value;
    }
    else {
        const passwordResult = try password(allocator, io, .{
            .message = "Secret value:",
            .validate = .{
                .context = null,
                .function = validateValue,
            },
        });

        if (isCancel(passwordResult)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }

        value = passwordResult.value orelse "";
    }

    try vault.set(allocator, io, .{
        .name = trimmedName,
        .type = secretType.value,
        .value = value,
    });

    try outro(io, try pc.green(allocator, try format(allocator, "\u{2713} Secret \"{s}\" added.", .{trimmedName})), .{});
}

//
// psi secrets list: print all secrets with masked values.
//
pub fn secretsList(allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
    try checkVaultPrereqs(allocator, io, log);
    const vault = try getVault(getDefaultVaultType());
    const secrets = try vault.list(allocator, io);
    defer {
        for (secrets) |secret| {
            allocator.free(secret.name);
            allocator.free(secret.type);
            allocator.free(secret.value);
        }
        allocator.free(secrets);
    }

    if (secrets.len == 0) {
        const message_433_1 = try pc.yellow(allocator, "No secrets found.");
        defer allocator.free(message_433_1);
        log.info(message_433_1);
        return;
    }

    const nameHeading = try padEnd(allocator, "Name", 40);
    defer allocator.free(nameHeading);
    const typeHeading = try padEnd(allocator, "Type", 20);
    defer allocator.free(typeHeading);
    const message_437_1 = try format(allocator, "\n{s} {s} Value", .{ nameHeading, typeHeading });
    defer allocator.free(message_437_1);
    const message_437_2 = try pc.cyan(allocator, message_437_1);
    defer allocator.free(message_437_2);
    log.info(message_437_2);
    var rule: std.ArrayList(u8) = .empty;
    defer rule.deinit(allocator);
    for (0..80) |_| {
        try rule.appendSlice(allocator, "\u{2500}");
    }
    log.info(rule.items);

    for (secrets) |secret| {
        const masked = "****";
        const namePadded = try padEnd(allocator, secret.name, 40);
        defer allocator.free(namePadded);
        const typePadded = try padEnd(allocator, secret.type, 20);
        defer allocator.free(typePadded);
        const message_446_1 = try format(allocator, "{s} {s} {s}", .{ namePadded, typePadded, masked });
        defer allocator.free(message_446_1);
        log.info(message_446_1);
    }

    log.info("");
}

//
// Picks a secret from the vault with a select prompt (the shared body of view, edit and remove when no --name is
// given). Returns null when there are no secrets (after saying so) or when the prompt was cancelled.
//
fn selectSecret(allocator: std.mem.Allocator, io: std.Io, log: ILog, message: []const u8) !?[]const u8 {
    const vault = try getVault(getDefaultVaultType());
    const secrets = try vault.list(allocator, io);
    if (secrets.len == 0) {
        const message_460_1 = try pc.yellow(allocator, "No secrets found.");
        defer allocator.free(message_460_1);
        log.info(message_460_1);
        return null;
    }

    const selected = try select(allocator, io, .{
        .message = message,
        .options = try secretOptions(allocator, secrets),
    });

    if (isCancel(selected)) {
        try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
        return null;
    }

    return selected.value;
}

//
// Logs the entries of `Object.entries(string)`: each UTF-16 code unit under its index. A character outside the
// BMP is two code units, each a lone surrogate, which is written as U+FFFD.
//
fn logStringEntries(log: ILog, allocator: std.mem.Allocator, string: []const u8) !void {
    var byteIndex: usize = 0;
    var unitIndex: usize = 0;
    while (byteIndex < string.len) {
        const width = std.unicode.utf8ByteSequenceLength(string[byteIndex]) catch 1;
        const end = @min(byteIndex + width, string.len);
        if (width == 4) {
            const message_488_1 = try format(allocator, "  {d}: \u{FFFD}", .{unitIndex});
            defer allocator.free(message_488_1);
            log.info(message_488_1);
            unitIndex += 1;
            const message_490_1 = try format(allocator, "  {d}: \u{FFFD}", .{unitIndex});
            defer allocator.free(message_490_1);
            log.info(message_490_1);
        }
        else {
            const message_493_1 = try format(allocator, "  {d}: {s}", .{ unitIndex, string[byteIndex..end] });
            defer allocator.free(message_493_1);
            log.info(message_493_1);
        }
        unitIndex += 1;
        byteIndex = end;
    }
}

//
// psi secrets view [name]: show the full value after confirmation.
//
pub fn secretsView(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsViewOptions) !void {
    try checkVaultPrereqs(allocator, io, log);
    const vault = try getVault(getDefaultVaultType());
    var secretName: ?[]const u8 = if (cmdOptions.name != null and cmdOptions.name.?.len > 0) cmdOptions.name else null;

    if (secretName == null) {
        if (cmdOptions.yes orelse false) {
            const message_510_1 = try pc.red(allocator, "\u{2717} --name is required with --yes");
            defer allocator.free(message_510_1);
            log.err(message_510_1);
            exit(io, allocator, log, 1);
        }

        secretName = try selectSecret(allocator, io, log, "Select a secret to view:") orelse {
            return;
        };
    }

    const secret = try vault.get(allocator, io, secretName.?) orelse {
        const message_520_1 = try format(allocator, "\u{2717} No secret named \"{s}\" found.", .{secretName.?});
        defer allocator.free(message_520_1);
        const message_520_2 = try pc.red(allocator, message_520_1);
        defer allocator.free(message_520_2);
        log.err(message_520_2);
        try logSimilarSecretNames(allocator, io, log, secretName.?);
        exit(io, allocator, log, 1);
    };

    if (!(cmdOptions.yes orelse false)) {
        const confirmed = try confirm(allocator, io, .{
            .message = try format(allocator, "Reveal the value of \"{s}\"? (This will display sensitive data.)", .{secretName.?}),
            .initialValue = false,
        });

        if (isCancel(confirmed) or !confirmed.value) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }
    }

    if (cmdOptions.raw orelse false) {
        // Bare value only, so a caller can capture it. Written straight to stdout rather than through
        // the logger so no labels, colour codes or trailing blank line contaminate the output.
        const stdout = prompts.common.resolveOutput(io, .{});
        try stdout.writeAll(secret.value);
        try stdout.flush();
        return;
    }

    const message_546_1 = try pc.cyan(allocator, "\nName: ");
    defer allocator.free(message_546_1);
    const message_546_2 = try std.mem.concat(allocator, u8, &.{ message_546_1, secret.name });
    defer allocator.free(message_546_2);
    log.info(message_546_2);
    const message_547_1 = try pc.cyan(allocator, "Type: ");
    defer allocator.free(message_547_1);
    const message_547_2 = try std.mem.concat(allocator, u8, &.{ message_547_1, secret.type });
    defer allocator.free(message_547_2);
    log.info(message_547_2);

    if (std.mem.eql(u8, secret.type, "s3-credentials")) {
        if (jsonParse(allocator, secret.value)) |parsed| {
            const message_551_1 = try pc.cyan(allocator, "Value:");
            defer allocator.free(message_551_1);
            log.info(message_551_1);
            // Object.entries: the keys of an object, the indexes of an array, the UTF-16 code units of a string.
            switch (parsed) {
                .document => |document| {
                    for (document.fields.items) |field| {
                        const message_556_1 = try js_value.toString(allocator, field.value);
                        defer allocator.free(message_556_1);
                        const message_556_2 = try format(allocator, "  {s}: {s}", .{ field.key, message_556_1 });
                        defer allocator.free(message_556_2);
                        log.info(message_556_2);
                    }
                },
                .array => |array| {
                    for (array, 0..) |item, index| {
                        const message_561_1 = try js_value.toString(allocator, item);
                        defer allocator.free(message_561_1);
                        const message_561_2 = try format(allocator, "  {d}: {s}", .{ index, message_561_1 });
                        defer allocator.free(message_561_2);
                        log.info(message_561_2);
                    }
                },
                .string => |string| {
                    try logStringEntries(log, allocator, string);
                },
                // `Object.entries(null)` throws, and the catch logs the value.
                .null => {
                    const message_569_1 = try pc.cyan(allocator, "Value: ");
                    defer allocator.free(message_569_1);
                    const message_569_2 = try std.mem.concat(allocator, u8, &.{ message_569_1, secret.value });
                    defer allocator.free(message_569_2);
                    log.info(message_569_2);
                },
                else => {},
            }
        }
        else |_| {
            const message_575_1 = try pc.cyan(allocator, "Value: ");
            defer allocator.free(message_575_1);
            const message_575_2 = try std.mem.concat(allocator, u8, &.{ message_575_1, secret.value });
            defer allocator.free(message_575_2);
            log.info(message_575_2);
        }
    }
    else {
        const message_579_1 = try pc.cyan(allocator, "Value: ");
        defer allocator.free(message_579_1);
        const message_579_2 = try std.mem.concat(allocator, u8, &.{ message_579_1, secret.value });
        defer allocator.free(message_579_2);
        log.info(message_579_2);
    }

    log.info("");
}

//
// psi secrets edit [name]: reload existing fields and re-prompt with current values pre-populated.
//
pub fn secretsEdit(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsEditOptions) !void {
    try checkVaultPrereqs(allocator, io, log);
    const vault = try getVault(getDefaultVaultType());
    var secretName: ?[]const u8 = if (cmdOptions.name != null and cmdOptions.name.?.len > 0) cmdOptions.name else null;

    if (secretName == null) {
        if (cmdOptions.yes orelse false) {
            const message_595_1 = try pc.red(allocator, "\u{2717} --name is required with --yes");
            defer allocator.free(message_595_1);
            log.err(message_595_1);
            exit(io, allocator, log, 1);
        }

        secretName = try selectSecret(allocator, io, log, "Select a secret to edit:") orelse {
            return;
        };
    }

    const secret = try vault.get(allocator, io, secretName.?) orelse {
        const message_605_1 = try format(allocator, "\u{2717} No secret named \"{s}\" found.", .{secretName.?});
        defer allocator.free(message_605_1);
        const message_605_2 = try pc.red(allocator, message_605_1);
        defer allocator.free(message_605_2);
        log.err(message_605_2);
        try logSimilarSecretNames(allocator, io, log, secretName.?);
        exit(io, allocator, log, 1);
    };

    if (cmdOptions.yes orelse false) {
        if (cmdOptions.newName) |newName| {
            if (newName.len > 0) {
                cmdOptions.newName = trim(newName);
            }
        }
        if (cmdOptions.valueFile) |valueFile| {
            if (valueFile.len > 0) {
                cmdOptions.valueFile = trim(valueFile);
            }
        }

        const hasNewName = cmdOptions.newName != null and cmdOptions.newName.?.len > 0;
        const hasValue = cmdOptions.value != null and cmdOptions.value.?.len > 0;
        const hasValueFile = cmdOptions.valueFile != null and cmdOptions.valueFile.?.len > 0;
        if (!hasNewName and !hasValue and !hasValueFile) {
            const message_626_1 = try pc.red(allocator, "\u{2717} --new-name, --value, or --value-file is required with --yes");
            defer allocator.free(message_626_1);
            log.err(message_626_1);
            exit(io, allocator, log, 1);
        }

        var updatedValue = secret.value;

        if (hasValueFile) {
            if (!pathExists(io, cmdOptions.valueFile.?)) {
                const message_634_1 = try format(allocator, "\u{2717} File not found: {s}", .{cmdOptions.valueFile.?});
                defer allocator.free(message_634_1);
                const message_634_2 = try pc.red(allocator, message_634_1);
                defer allocator.free(message_634_2);
                log.err(message_634_2);
                exit(io, allocator, log, 1);
            }

            updatedValue = try node_utils.node_fs.readFile(allocator, io, cmdOptions.valueFile.?);
        }
        else if (hasValue) {
            updatedValue = cmdOptions.value.?;
        }

        const updatedName = if (hasNewName) cmdOptions.newName.? else secret.name;

        if (!std.mem.eql(u8, updatedName, secret.name)) {
            try vault.delete(allocator, io, secret.name);
        }

        try vault.set(allocator, io, .{
            .name = updatedName,
            .type = secret.type,
            .value = updatedValue,
        });
        const message_655_1 = try format(allocator, "\u{2713} Secret \"{s}\" updated.", .{updatedName});
        defer allocator.free(message_655_1);
        const message_655_2 = try pc.green(allocator, message_655_1);
        defer allocator.free(message_655_2);
        log.info(message_655_2);
        return;
    }

    try intro(io, try pc.cyan(allocator, try format(allocator, "Edit Secret: {s}", .{secretName.?})), .{});

    const newName = try text(allocator, io, .{
        .message = "Secret name:",
        .initialValue = secret.name,
        .validate = .{
            .context = null,
            .function = validateName,
        },
    });

    if (isCancel(newName)) {
        try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
        return;
    }

    const message_675_1 = try pc.cyan(allocator, "Your secret will be stored securely in your OS keychain.");
    defer allocator.free(message_675_1);
    log.info(message_675_1);

    var newValue: ?[]const u8 = null;

    if (std.mem.eql(u8, secret.type, "encryption-key")) {
        const multilineResult = try multiline(allocator, io, .{
            .message = "New value (paste your key, then press Ctrl+D to submit; leave empty and Ctrl+D to keep current):",
        });
        if (isCancel(multilineResult)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }
        newValue = multilineResult.value;
    }
    else {
        const passwordResult = try password(allocator, io, .{
            .message = "New value (leave blank to keep current):",
        });
        if (isCancel(passwordResult)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }
        newValue = passwordResult.value;
    }

    const updatedName = trim(newName.value);
    const updatedValue = if (newValue != null and newValue.?.len > 0) trim(newValue.?) else secret.value;

    if (std.mem.eql(u8, updatedName, secret.name) and std.mem.eql(u8, updatedValue, secret.value)) {
        try outro(io, try pc.yellow(allocator, "No changes made."), .{});
        return;
    }

    if (!std.mem.eql(u8, updatedName, secret.name)) {
        try vault.delete(allocator, io, secret.name);
    }

    try vault.set(allocator, io, .{
        .name = updatedName,
        .type = secret.type,
        .value = updatedValue,
    });
    try outro(io, try pc.green(allocator, try format(allocator, "\u{2713} Secret \"{s}\" updated.", .{updatedName})), .{});
}

//
// psi secrets remove [name]: remove a secret after confirmation.
//
pub fn secretsRemove(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsRemoveOptions) !void {
    try checkVaultPrereqs(allocator, io, log);
    const vault = try getVault(getDefaultVaultType());
    var secretName: ?[]const u8 = if (cmdOptions.name != null and cmdOptions.name.?.len > 0) cmdOptions.name else null;

    if (secretName == null) {
        if (cmdOptions.yes orelse false) {
            const message_730_1 = try pc.red(allocator, "\u{2717} --name is required with --yes");
            defer allocator.free(message_730_1);
            log.err(message_730_1);
            exit(io, allocator, log, 1);
        }

        secretName = try selectSecret(allocator, io, log, "Select a secret to delete:") orelse {
            return;
        };
    }

    const secret = try vault.get(allocator, io, secretName.?);

    if (secret == null) {
        const message_742_1 = try format(allocator, "\u{2717} No secret named \"{s}\" found.", .{secretName.?});
        defer allocator.free(message_742_1);
        const message_742_2 = try pc.red(allocator, message_742_1);
        defer allocator.free(message_742_2);
        log.err(message_742_2);
        try logSimilarSecretNames(allocator, io, log, secretName.?);
        exit(io, allocator, log, 1);
    }

    if (!(cmdOptions.yes orelse false)) {
        const confirmed = try confirm(allocator, io, .{
            .message = try format(allocator, "Delete secret \"{s}\"? This cannot be undone.", .{secretName.?}),
            .initialValue = false,
        });

        if (isCancel(confirmed) or !confirmed.value) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }
    }

    try vault.delete(allocator, io, secretName.?);
    try outro(io, try pc.green(allocator, try format(allocator, "\u{2713} Secret \"{s}\" deleted.", .{secretName.?})), .{});
}

//
// psi secrets clear: remove all secrets after confirmation.
//
pub fn secretsClear(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsClearOptions) !void {
    try checkVaultPrereqs(allocator, io, log);
    const vault = try getVault(getDefaultVaultType());
    const secrets = try vault.list(allocator, io);
    defer {
        for (secrets) |secret| {
            allocator.free(secret.name);
            allocator.free(secret.type);
            allocator.free(secret.value);
        }
        allocator.free(secrets);
    }

    if (secrets.len == 0) {
        const message_772_1 = try pc.yellow(allocator, "No secrets found.");
        defer allocator.free(message_772_1);
        log.info(message_772_1);
        return;
    }

    if (!(cmdOptions.yes orelse false)) {
        const message_777_1 = try pc.cyan(allocator, "\nSecrets to be deleted:");
        defer allocator.free(message_777_1);
        log.info(message_777_1);
        for (secrets) |secret| {
            const message_779_1 = try format(allocator, "  {s} ({s})", .{ secret.name, secret.type });
            defer allocator.free(message_779_1);
            log.info(message_779_1);
        }
        log.info("");

        const firstConfirm = try confirm(allocator, io, .{
            .message = try format(allocator, "Delete all {d} secret(s)? This cannot be undone.", .{secrets.len}),
            .initialValue = false,
        });

        if (isCancel(firstConfirm) or !firstConfirm.value) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }

        const secondConfirm = try confirm(allocator, io, .{
            .message = "Are you sure? All secrets will be permanently deleted.",
            .initialValue = false,
        });

        if (isCancel(secondConfirm) or !secondConfirm.value) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }
    }

    for (secrets) |secret| {
        try vault.delete(allocator, io, secret.name);
    }

    try outro(io, try pc.green(allocator, try format(allocator, "\u{2713} Deleted {d} secret(s).", .{secrets.len})), .{});
}

//
// The name a key file is imported as: its last `/`-separated part without the `.key` extension
// (`privatePath.split('/').pop()?.replace(/\.key$/, '')`).
//
fn keyNameFromPath(privatePath: []const u8) []const u8 {
    const fileName = if (std.mem.lastIndexOfScalar(u8, privatePath, '/')) |index| privatePath[index + 1 ..] else privatePath;
    if (std.mem.endsWith(u8, fileName, ".key")) {
        return fileName[0 .. fileName.len - ".key".len];
    }
    return fileName;
}

//
// psi secrets import: import a .key / .key.pub PEM file pair into the secrets store.
//
pub fn secretsImport(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsImportOptions) !void {
    try checkVaultPrereqs(allocator, io, log);
    if (cmdOptions.yes orelse false) {
        if (cmdOptions.privateKey == null or cmdOptions.privateKey.?.len == 0) {
            const message_830_1 = try pc.red(allocator, "\u{2717} --private-key is required with --yes");
            defer allocator.free(message_830_1);
            log.err(message_830_1);
            exit(io, allocator, log, 1);
        }

        const privatePath = trim(cmdOptions.privateKey.?);
        if (!pathExists(io, privatePath)) {
            const message_836_1 = try format(allocator, "\u{2717} File not found: {s}", .{privatePath});
            defer allocator.free(message_836_1);
            const message_836_2 = try pc.red(allocator, message_836_1);
            defer allocator.free(message_836_2);
            log.err(message_836_2);
            exit(io, allocator, log, 1);
        }

        const importedName = keyNameFromPath(privatePath);
        const keyName = if (importedName.len > 0) importedName else "imported-key";
        const privateKeyPem = try node_utils.node_fs.readFile(allocator, io, privatePath);
        const vault = try getVault(getDefaultVaultType());
        try vault.set(allocator, io, .{
            .name = keyName,
            .type = "encryption-key",
            .value = privateKeyPem,
        });
        const message_849_1 = try format(allocator, "\u{2713} Key imported as \"{s}\".", .{keyName});
        defer allocator.free(message_849_1);
        const message_849_2 = try pc.green(allocator, message_849_1);
        defer allocator.free(message_849_2);
        log.info(message_849_2);
        return;
    }

    try intro(io, try pc.cyan(allocator, "Import Encryption Key"), .{});

    const privateKeyPath = try text(allocator, io, .{
        .message = "Path to the private key file (.key):",
        .validate = .{
            .context = @constCast(@ptrCast(&io)),
            .function = validatePrivateKeyPath,
        },
    });

    if (isCancel(privateKeyPath)) {
        try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
        return;
    }

    const privatePath = trim(privateKeyPath.value);
    const keyName = keyNameFromPath(privatePath);
    const privateKeyPem = try node_utils.node_fs.readFile(allocator, io, privatePath);
    const vault = try getVault(getDefaultVaultType());
    try vault.set(allocator, io, .{
        .name = keyName,
        .type = "encryption-key",
        .value = privateKeyPem,
    });
    try outro(io, try pc.green(allocator, try format(allocator, "\u{2713} Key imported as \"{s}\".", .{keyName})), .{});
}

//
// Converts a secret share payload to the JSON object the sender sends (the object literal of
// resolveSecretSharePayload, keys in its order).
//
fn payloadToJson(allocator: std.mem.Allocator, payload: ISecretSharePayload) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "type", .{
        .string = payload.type,
    });
    try object.put(allocator, "name", .{
        .string = payload.name,
    });
    try object.put(allocator, "secretType", .{
        .string = payload.secretType,
    });
    try object.put(allocator, "value", .{
        .string = payload.value,
    });
    return .{
        .object = object,
    };
}

//
// The SIGINT listener of `secrets send` (`() => { sender.cancel(); }`).
//
fn cancelSender(context: *anyopaque) void {
    const sender: *LanShareSender = @ptrCast(@alignCast(context));
    sender.cancel();
}

//
// The SIGINT listener of `secrets receive` (`() => { receiver.cancel(); }`).
//
fn cancelReceiver(context: *anyopaque) void {
    const receiver: *LanShareReceiver = @ptrCast(@alignCast(context));
    receiver.cancel();
}

//
// Writes the note that both devices must be on the same local network.
//
fn networkRequirementNote(allocator: std.mem.Allocator, io: std.Io) !void {
    try note(
        allocator,
        io,
        "Both devices must be on the same local network (wired or Wi-Fi).\nThis does not work over the internet.",
        try pc.cyan(allocator, "\u{2139} Network Requirement"),
        .{},
    );
}

//
// psi secrets send [name]: share a secret with another device over the LAN.
//
pub fn secretsSend(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsSendOptions) !void {
    const timeoutSeconds = init_cmd.parseShareTimeoutSeconds(cmdOptions.timeout) catch |err| {
        const message_937_1 = try std.fmt.allocPrint(allocator, "\u{2717} {s}", .{utils.errors.errorMessage(err)});
        defer allocator.free(message_937_1);
        const message_937_2 = try pc.red(allocator, message_937_1);
        defer allocator.free(message_937_2);
        log.err(message_937_2);
        exit(io, allocator, log, 1);
    };

    try checkVaultPrereqs(allocator, io, log);
    try intro(io, try pc.cyan(allocator, "Send Secret"), .{});

    const vault = try getVault(getDefaultVaultType());
    var secretName: []const u8 = undefined;

    try networkRequirementNote(allocator, io);

    if (cmdOptions.name != null and cmdOptions.name.?.len > 0) {
        const secret = try vault.get(allocator, io, cmdOptions.name.?);
        if (secret == null) {
            const message_952_1 = try format(allocator, "\u{2717} No secret named \"{s}\" found.", .{cmdOptions.name.?});
            defer allocator.free(message_952_1);
            const message_952_2 = try pc.red(allocator, message_952_1);
            defer allocator.free(message_952_2);
            log.err(message_952_2);
            try logSimilarSecretNames(allocator, io, log, cmdOptions.name.?);
            exit(io, allocator, log, 1);
        }
        secretName = cmdOptions.name.?;
    }
    else {
        // Pick from all vault secrets
        const secrets = try vault.list(allocator, io);
        if (secrets.len == 0) {
            const message_962_1 = try pc.yellow(allocator, "No secrets found.");
            defer allocator.free(message_962_1);
            log.info(message_962_1);
            const message_963_1 = try pc.dim(allocator, "Use \"psi secrets add\" to add a secret first.");
            defer allocator.free(message_963_1);
            log.info(message_963_1);
            return;
        }

        const selected = try select(allocator, io, .{
            .message = "Select a secret to send:",
            .options = try secretOptions(allocator, secrets),
        });

        if (isCancel(selected)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }

        secretName = selected.value;
    }

    const message_980_1 = try pc.dim(allocator, "Hint: Run `psi secrets receive` on another device to receive this secret.");
    defer allocator.free(message_980_1);
    log.info(message_980_1);

    // Build the payload
    const payload = try resolveSecretSharePayload(allocator, io, secretName, null);

    const message_985_1 = try pc.cyan(allocator, "\nSecret to send:");
    defer allocator.free(message_985_1);
    log.info(message_985_1);
    const message_986_1 = try pc.cyan(allocator, "  Name: ");
    defer allocator.free(message_986_1);
    const message_986_2 = try std.mem.concat(allocator, u8, &.{ message_986_1, secretName });
    defer allocator.free(message_986_2);
    log.info(message_986_2);
    const message_987_1 = try pc.cyan(allocator, "  Type: ");
    defer allocator.free(message_987_1);
    const message_987_2 = try std.mem.concat(allocator, u8, &.{ message_987_1, payload.secretType });
    defer allocator.free(message_987_2);
    log.info(message_987_2);
    log.info("");

    // Create sender (generates or uses supplied pairing code)
    var sender = try LanShareSender.init(try lan_share.lan_share_types.discoveryPort(), allocator, io, try payloadToJson(allocator, payload), cmdOptions.code);

    // Display the pairing code: the user must enter this on the receiver device
    const message_994_1 = try pc.bold(allocator, sender.pairingCode);
    defer allocator.free(message_994_1);
    const message_994_2 = try format(allocator, "  Pairing code: {s}", .{message_994_1});
    defer allocator.free(message_994_2);
    const message_994_3 = try pc.cyan(allocator, message_994_2);
    defer allocator.free(message_994_3);
    log.info(message_994_3);
    const message_995_1 = try pc.dim(allocator, "  Enter this code on the receiver device, then wait.");
    defer allocator.free(message_995_1);
    log.info(message_995_1);
    log.info("");

    const spin = try spinner(allocator, io, !(cmdOptions.yes orelse false));
    try spin.start(log, "Waiting for receiver on the local network... (Ctrl+C to cancel)");

    // TODO: the share-cancel hang
    // explained at the TODO in dbs.zig dbsSend. Ctrl+C is taken over only after the pairing code is shown, so a
    // SIGINT between the two is lost when SIGINT was inherited as ignored and the sender waits out 60 seconds.
    const sigintHandler: process_signals.ISignalListener = .{
        .context = &sender,
        .function = cancelSender,
    };
    try process_signals.on(.SIGINT, sigintHandler);

    const endpoint = try sender.waitForReceiver(io, timeoutSeconds * 1000);
    try process_signals.removeListener(.SIGINT, sigintHandler);

    if (endpoint == null) {
        // Discovery now ignores receivers whose pairing code does not match, which stops two shares
        // hijacking each other but also means a mistyped code ends as a plain timeout. This tells
        // the two apart.
        //
        // A receiver that announced a different pairing code is a mistyped code, not an absent
        // device, and saying so saves the user hunting the wrong problem.
        if (sender.sawMismatchedReceiver) {
            try spin.stop(log, try pc.yellow(allocator, "Pairing code rejected: a device was found but it is using a different code."));
        }
        else {
            try spin.stop(log, try pc.yellow(allocator, try std.fmt.allocPrint(allocator, "No receiver found within {d} seconds.", .{timeoutSeconds})));
        }
        return;
    }

    try spin.stop(log, try pc.green(allocator, "Receiver found!"));

    const success = try sender.send(endpoint.?);

    if (success) {
        try outro(io, try pc.green(allocator, "\u{2713} Secret sent successfully!"), .{});
    }
    else {
        const message_1037_1 = try pc.red(allocator, "\u{2717} Pairing code rejected by receiver.");
        defer allocator.free(message_1037_1);
        log.err(message_1037_1);
        exit(io, allocator, log, 1);
    }
}

//
// Reads a string field of a received payload.
//
fn payloadString(payload: std.json.Value, field: []const u8) ![]const u8 {
    if (payload == .object) {
        if (payload.object.get(field)) |value| {
            if (value == .string) {
                return value.string;
            }
        }
    }
    return utils.errors.throwError("The received secret has no \"{s}\" text field.", .{field});
}

//
// psi secrets receive: receive a secret from another device over the LAN.
//
pub fn secretsReceive(allocator: std.mem.Allocator, io: std.Io, log: ILog, cmdOptions: *ISecretsReceiveOptions) !void {
    const timeoutSeconds = init_cmd.parseShareTimeoutSeconds(cmdOptions.timeout) catch |err| {
        const message_1061_1 = try std.fmt.allocPrint(allocator, "\u{2717} {s}", .{utils.errors.errorMessage(err)});
        defer allocator.free(message_1061_1);
        const message_1061_2 = try pc.red(allocator, message_1061_1);
        defer allocator.free(message_1061_2);
        log.err(message_1061_2);
        exit(io, allocator, log, 1);
    };

    try checkVaultPrereqs(allocator, io, log);
    try intro(io, try pc.cyan(allocator, "Receive Secret"), .{});

    const skipPrompts = cmdOptions.yes orelse false;

    try networkRequirementNote(allocator, io);

    const message_1072_1 = try pc.dim(allocator, "Hint: Run `psi secrets send` on another device to send a secret.");
    defer allocator.free(message_1072_1);
    log.info(message_1072_1);

    var code: []const u8 = undefined;

    if (skipPrompts) {
        if (cmdOptions.code == null or cmdOptions.code.?.len == 0) {
            const message_1078_1 = try pc.red(allocator, "\u{2717} --code is required with --yes");
            defer allocator.free(message_1078_1);
            log.err(message_1078_1);
            exit(io, allocator, log, 1);
        }
        code = cmdOptions.code.?;
    }
    else {
        const codeInput = try text(allocator, io, .{
            .message = "Enter the 4-digit pairing code shown on the sender:",
            .validate = .{
                .context = null,
                .function = validatePairingCode,
            },
        });

        if (isCancel(codeInput)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }

        code = trim(codeInput.value);
    }

    var receiver = LanShareReceiver.init(try lan_share.lan_share_types.discoveryPort(), io, timeoutSeconds * 1000);
    defer receiver.deinit(allocator);
    try receiver.start(allocator, code);

    const spin = try spinner(allocator, io, !skipPrompts);
    try spin.start(log, "Waiting for sender on the local network... (Ctrl+C to cancel)");

    // TODO: the share-cancel hang
    // explained at the TODO in dbs.zig dbsSend. Ctrl+C is taken over only after the waiting message is shown,
    // so a SIGINT between the two is lost when SIGINT was inherited as ignored.
    const sigintHandler: process_signals.ISignalListener = .{
        .context = &receiver,
        .function = cancelReceiver,
    };
    try process_signals.on(.SIGINT, sigintHandler);

    const rawPayload = try receiver.receive(allocator, log);
    try process_signals.removeListener(.SIGINT, sigintHandler);

    if (rawPayload == null) {
        try spin.stop(log, try pc.yellow(allocator, try std.fmt.allocPrint(allocator, "No sender connected within {d} seconds.", .{timeoutSeconds})));
        return;
    }

    try spin.stop(log, try pc.green(allocator, "Payload received!"));

    const payload: ISecretSharePayload = .{
        .type = try payloadString(rawPayload.?, "type"),
        .name = try payloadString(rawPayload.?, "name"),
        .secretType = try payloadString(rawPayload.?, "secretType"),
        .value = try payloadString(rawPayload.?, "value"),
    };

    const message_1133_1 = try pc.cyan(allocator, "\nReceived secret:");
    defer allocator.free(message_1133_1);
    log.info(message_1133_1);
    const message_1134_1 = try pc.cyan(allocator, "  Type: ");
    defer allocator.free(message_1134_1);
    const message_1134_2 = try std.mem.concat(allocator, u8, &.{ message_1134_1, payload.secretType });
    defer allocator.free(message_1134_2);
    log.info(message_1134_2);
    log.info("");

    var saveName: []const u8 = undefined;

    if (skipPrompts) {
        saveName = payload.name;
    }
    else {
        // Ask what name to save it as, pre-populated with the sender's name.
        const nameInput = try text(allocator, io, .{
            .message = "Save secret as (name):",
            .initialValue = payload.name,
            .validate = .{
                .context = null,
                .function = validateName,
            },
        });

        if (isCancel(nameInput)) {
            try outro(io, try pc.yellow(allocator, "Cancelled."), .{});
            return;
        }

        saveName = trim(nameInput.value);
    }

    try importSecretPayload(allocator, io, payload, saveName, null);

    try outro(io, try pc.green(allocator, try format(allocator, "\u{2713} Secret \"{s}\" imported successfully!", .{saveName})), .{});
}
