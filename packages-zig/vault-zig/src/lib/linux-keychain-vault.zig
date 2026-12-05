const std = @import("std");
const utils = @import("utils-zig");
const vault = @import("vault.zig");
const keychain_types = @import("keychain-types.zig");
const ISecret = vault.ISecret;
const IVault = vault.IVault;
const IPrereqCheckResult = vault.IPrereqCheckResult;
const toKeychainName = keychain_types.toKeychainName;
const fromKeychainName = keychain_types.fromKeychainName;
const runCommand = keychain_types.runCommand;
const spawn = keychain_types.spawn;
const errors = utils.errors;

//
// The secret-tool CLI name on Linux.
//
const SECRET_TOOL = "secret-tool";

//
// The keychain service name used for all photosphere secrets.
//
const KEYCHAIN_SERVICE = "photosphere";

//
// Set to true once the tool availability check has been performed on this thread.
//
threadlocal var toolChecked: bool = false;

//
// Checks that secret-tool is installed and available on PATH.
// Returns ok=true on success, or ok=false with an error message on failure.
//
fn checkPrereqsOnce(allocator: std.mem.Allocator, io: std.Io) IPrereqCheckResult {
    const result = spawn(allocator, io, &.{ "which", SECRET_TOOL }, null) catch {
        return .{
            .ok = false,
            .message = "secret-tool is not installed. Install it with: sudo apt install libsecret-tools",
        };
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.code) |code| {
        if (code == 0) {
            return .{ .ok = true, .message = null };
        }
    }
    return .{
        .ok = false,
        .message = "secret-tool is not installed. Install it with: sudo apt install libsecret-tools",
    };
}

//
// Checks that secret-tool is available, logging its version.
// Throws a clear error if the tool is not found, suggesting how to install it.
//
fn checkTool(allocator: std.mem.Allocator, io: std.Io) !void {
    if (toolChecked) {
        return;
    }
    toolChecked = true;
    const result = checkPrereqsOnce(allocator, io);
    if (!result.ok) {
        return errors.throwError("{s}", .{result.message.?});
    }
    const versionOutput = try runCommand(allocator, io, &.{ "which", SECRET_TOOL });
    allocator.free(versionOutput);
}

//
// A parsed entry from `secret-tool search` stderr output.
//
pub const ISearchEntry = struct {
    //
    // The keychain account name (includes psi- prefix).
    //
    account: []const u8,

    //
    // The photosphere secret type stored as the secrettype attribute.
    //
    secretType: []const u8,
};

//
// The state of parseSearchOutput between attribute lines.
//
const SearchParseState = struct {
    // The entries found so far.
    entries: std.ArrayList(ISearchEntry),

    // The account of the entry being parsed.
    currentAccount: ?[]const u8,

    // The secret type of the entry being parsed.
    currentSecretType: ?[]const u8,

    //
    // Adds the entry being parsed (when it is a photosphere entry) and starts a new one.
    //
    fn flushEntry(self: *SearchParseState, allocator: std.mem.Allocator) !void {
        if (self.currentAccount) |account| {
            if (std.mem.startsWith(u8, account, "psi-")) {
                try self.entries.append(allocator, .{ .account = account, .secretType = self.currentSecretType orelse "plain" });
            }
        }
        self.currentAccount = null;
        self.currentSecretType = null;
    }
};

//
// Parses `secret-tool search` stderr output into account/secrettype pairs.
// Each entry block contains attribute lines; blank lines separate entries.
//
pub fn parseSearchOutput(allocator: std.mem.Allocator, output: []const u8) ![]ISearchEntry {
    var state: SearchParseState = .{ .entries = .empty, .currentAccount = null, .currentSecretType = null };
    errdefer state.entries.deinit(allocator);

    const account_prefix = "attribute.account = ";
    const secret_type_prefix = "attribute.secrettype = ";
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = utils.js_string.trim(line);
        if (std.mem.startsWith(u8, trimmed, account_prefix)) {
            try state.flushEntry(allocator);
            state.currentAccount = utils.js_string.trim(trimmed[account_prefix.len..]);
        }
        else if (std.mem.startsWith(u8, trimmed, secret_type_prefix)) {
            state.currentSecretType = utils.js_string.trim(trimmed[secret_type_prefix.len..]);
        }
        else if (trimmed.len == 0) {
            try state.flushEntry(allocator);
        }
    }
    try state.flushEntry(allocator);

    return state.entries.toOwnedSlice(allocator);
}

//
// Runs `secret-tool search` filtered to our service and returns the stderr output.
// secret-tool search writes attribute lines to stderr, so capturing stderr
// is required to parse which secrets exist and their types.
//
fn runSecretToolSearchAll(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    const result = try keychain_types.spawn(allocator, io, &.{
        SECRET_TOOL, "search", "--all",
        "service",   KEYCHAIN_SERVICE,
    }, null);
    if (result.code) |code| {
        if (code == 0 or code == 1) {
            allocator.free(result.stdout);
            return result.stderr;
        }
    }
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const code_text = if (result.code) |code| try std.fmt.allocPrint(allocator, "{d}", .{code}) else "null";
    defer {
        if (result.code != null) allocator.free(code_text);
    }
    return errors.throwError("secret-tool search exited with code {s}", .{code_text});
}

//
// Runs `secret-tool search` for a single account and returns the stderr output.
// Used by get() to retrieve the secrettype attribute for a specific entry.
//
fn runSecretToolSearchOne(allocator: std.mem.Allocator, io: std.Io, keychainName: []const u8) ![]const u8 {
    const result = try keychain_types.spawn(allocator, io, &.{
        SECRET_TOOL, "search",         "--all",
        "service",   KEYCHAIN_SERVICE, "account",
        keychainName,
    }, null);
    if (result.code) |code| {
        if (code == 0 or code == 1) {
            allocator.free(result.stdout);
            return result.stderr;
        }
    }
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const code_text = if (result.code) |code| try std.fmt.allocPrint(allocator, "{d}", .{code}) else "null";
    defer {
        if (result.code != null) allocator.free(code_text);
    }
    return errors.throwError("secret-tool search exited with code {s}", .{code_text});
}

//
// Runs `secret-tool store` with the secret value piped to stdin.
// The secret type is stored as a `secrettype` attribute so the raw value
// is visible in keychain GUI tools instead of a JSON wrapper.
//
fn runSecretToolStore(allocator: std.mem.Allocator, io: std.Io, keychainName: []const u8, secretType: []const u8, value: []const u8) !void {
    const label_arg = try std.mem.concat(allocator, u8, &.{ "--label=", keychainName });
    defer allocator.free(label_arg);
    const result = try keychain_types.spawn(allocator, io, &.{
        SECRET_TOOL,  "store",
        label_arg,    "service",
        KEYCHAIN_SERVICE, "account",
        keychainName, "secrettype",
        secretType,
    }, value);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.code) |code| {
        if (code == 0) {
            return;
        }
    }
    const stderr = utils.js_string.trim(result.stderr);
    const code_text = if (result.code) |code| try std.fmt.allocPrint(allocator, "{d}", .{code}) else "null";
    defer {
        if (result.code != null) allocator.free(code_text);
    }
    return errors.throwError("secret-tool store exited with code {s}. stderr: {s}", .{ code_text, stderr });
}

//
// A vault implementation that persists secrets via the secret-tool CLI,
// which talks to any Secret Service API daemon (GNOME Keyring, KWallet, etc.).
//
// Every secret name stored is prefixed with "psi-" to make photosphere entries
// clearly identifiable.  Native listing via `secret-tool search` means no
// index file is needed on Linux.
//
// The secret type is stored as a `secrettype` attribute so the raw secret value
// is visible in keychain GUI tools instead of being wrapped in JSON.
//
pub const LinuxKeychainVault = struct {
    // Unused. Present because an IVault must point at a value with an address.
    unused: u8,

    //
    // Creates the vault.
    //
    pub fn init() LinuxKeychainVault {
        return .{ .unused = 0 };
    }

    //
    // Gets the IVault interface for this vault.
    //
    pub fn vault(self: *LinuxKeychainVault) IVault {
        return .{ .ptr = self, .vtable = &vtable };
    }

    //
    // The IVault functions of this vault (public so callers can check which implementation an IVault has).
    //
    pub const vtable: IVault.VTable = .{
        .get = getErased,
        .set = setErased,
        .list = listErased,
        .delete = deleteErased,
        .checkPrereqs = checkPrereqsErased,
    };

    //
    // Retrieves a secret by name from the Secret Service.
    // Returns null if no secret with that name exists.
    // The returned secret's strings are allocated with the allocator and owned by the caller.
    //
    pub fn get(self: *LinuxKeychainVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?ISecret {
        _ = self;
        try checkTool(allocator, io);
        const keychainName = try toKeychainName(allocator, name);
        defer allocator.free(keychainName);
        const value = runCommand(allocator, io, &.{ SECRET_TOOL, "lookup", "service", KEYCHAIN_SERVICE, "account", keychainName }) catch {
            return null;
        };
        if (value.len == 0) {
            allocator.free(value);
            return null;
        }
        errdefer allocator.free(value);
        const searchOutput = try runSecretToolSearchOne(allocator, io, keychainName);
        defer allocator.free(searchOutput);
        const entries = try parseSearchOutput(allocator, searchOutput);
        defer allocator.free(entries);
        var secretType: []const u8 = "plain";
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.account, keychainName)) {
                secretType = entry.secretType;
                break;
            }
        }
        const ownedType = try allocator.dupe(u8, secretType);
        errdefer allocator.free(ownedType);
        const ownedName = try allocator.dupe(u8, name);
        return .{ .name = ownedName, .type = ownedType, .value = value };
    }

    //
    // Creates or overwrites a secret in the Secret Service.
    // The type is stored as a keychain attribute; the value is stored as-is.
    //
    pub fn set(self: *LinuxKeychainVault, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) !void {
        _ = self;
        try checkTool(allocator, io);
        const keychainName = try toKeychainName(allocator, secret.name);
        defer allocator.free(keychainName);
        try runSecretToolStore(allocator, io, keychainName, secret.type, secret.value);
    }

    //
    // Returns all photosphere secrets from the Secret Service.
    // Reads type from the secrettype attribute and value from a per-entry lookup.
    // The returned slice and the strings of every secret in it are allocated with the allocator and owned by the caller.
    //
    pub fn list(self: *LinuxKeychainVault, allocator: std.mem.Allocator, io: std.Io) ![]ISecret {
        _ = self;
        try checkTool(allocator, io);
        const output = runSecretToolSearchAll(allocator, io) catch {
            return &.{};
        };
        defer allocator.free(output);

        const entries = try parseSearchOutput(allocator, output);
        defer allocator.free(entries);
        var secrets: std.ArrayList(ISecret) = .empty;
        errdefer {
            for (secrets.items) |secret| {
                allocator.free(secret.name);
                allocator.free(secret.type);
                allocator.free(secret.value);
            }
            secrets.deinit(allocator);
        }

        for (entries) |entry| {
            const value = runCommand(allocator, io, &.{ SECRET_TOOL, "lookup", "service", KEYCHAIN_SERVICE, "account", entry.account }) catch {
                continue;
            };
            if (value.len == 0) {
                allocator.free(value);
                continue;
            }
            const ownedName = allocator.dupe(u8, fromKeychainName(entry.account)) catch |err| {
                allocator.free(value);
                return err;
            };
            const ownedType = allocator.dupe(u8, entry.secretType) catch |err| {
                allocator.free(ownedName);
                allocator.free(value);
                return err;
            };
            secrets.append(allocator, .{ .name = ownedName, .type = ownedType, .value = value }) catch |err| {
                allocator.free(ownedName);
                allocator.free(ownedType);
                allocator.free(value);
                return err;
            };
        }

        return secrets.toOwnedSlice(allocator);
    }

    //
    // Deletes a secret from the Secret Service.
    // Does nothing if the secret does not exist.
    //
    pub fn delete(self: *LinuxKeychainVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
        _ = self;
        try checkTool(allocator, io);
        const keychainName = try toKeychainName(allocator, name);
        defer allocator.free(keychainName);
        const output = runCommand(allocator, io, &.{ SECRET_TOOL, "clear", "service", KEYCHAIN_SERVICE, "account", keychainName }) catch {
            // Secret did not exist; ignore.
            return;
        };
        allocator.free(output);
    }

    //
    // Checks that secret-tool is installed and available on PATH.
    // Returns ok=true on success, or ok=false with an error message on failure.
    //
    pub fn checkPrereqs(self: *LinuxKeychainVault, allocator: std.mem.Allocator, io: std.Io) IPrereqCheckResult {
        _ = self;
        return checkPrereqsOnce(allocator, io);
    }

    //
    // IVault.delete for this implementation.
    //
    fn deleteErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!void {
        const self: *LinuxKeychainVault = @ptrCast(@alignCast(ptr));
        return self.delete(allocator, io, name);
    }

    //
    // IVault.checkPrereqs for this implementation.
    //
    fn checkPrereqsErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IPrereqCheckResult {
        const self: *LinuxKeychainVault = @ptrCast(@alignCast(ptr));
        return self.checkPrereqs(allocator, io);
    }

    //
    // IVault.get for this implementation.
    //
    fn getErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!?ISecret {
        const self: *LinuxKeychainVault = @ptrCast(@alignCast(ptr));
        return self.get(allocator, io, name);
    }

    //
    // IVault.set for this implementation.
    //
    fn setErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) anyerror!void {
        const self: *LinuxKeychainVault = @ptrCast(@alignCast(ptr));
        return self.set(allocator, io, secret);
    }

    //
    // IVault.list for this implementation.
    //
    fn listErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror![]ISecret {
        const self: *LinuxKeychainVault = @ptrCast(@alignCast(ptr));
        return self.list(allocator, io);
    }
};
