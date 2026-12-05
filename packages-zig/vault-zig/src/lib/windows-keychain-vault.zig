const std = @import("std");
const utils = @import("utils-zig");
const vault = @import("vault.zig");
const keychain_types = @import("keychain-types.zig");
const ISecret = vault.ISecret;
const IVault = vault.IVault;
const IPrereqCheckResult = vault.IPrereqCheckResult;
const IKeychainPayload = keychain_types.IKeychainPayload;
const toKeychainName = keychain_types.toKeychainName;
const fromKeychainName = keychain_types.fromKeychainName;
const runCommand = keychain_types.runCommand;
const spawn = keychain_types.spawn;
const errors = utils.errors;

//
// The keychain resource name used for all photosphere secrets.
//
const KEYCHAIN_SERVICE = "photosphere";

//
// Set to true once the tool availability check has been performed on this thread.
//
threadlocal var toolChecked: bool = false;

//
// Checks that PowerShell is available and executable.
// Returns ok=true on success, or ok=false with an error message on failure.
//
fn checkPrereqsOnce(allocator: std.mem.Allocator, io: std.Io) IPrereqCheckResult {
    const result = spawn(allocator, io, &.{ "powershell", "-NoProfile", "-Command", "$PSVersionTable.PSVersion.ToString()" }, null) catch {
        return .{
            .ok = false,
            .message = "PowerShell is not available. PowerShell is required to use the Windows Credential Vault. Install PowerShell from https://aka.ms/powershell",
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
        .message = "PowerShell is not available. PowerShell is required to use the Windows Credential Vault. Install PowerShell from https://aka.ms/powershell",
    };
}

//
// Checks that PowerShell is available, logging its version.
// Throws a helpful error if PowerShell is not found.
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
    const versionOutput = try runCommand(allocator, io, &.{ "powershell", "-NoProfile", "-Command", "$PSVersionTable.PSVersion.ToString()" });
    allocator.free(versionOutput);
}

//
// Preamble that forces Windows PowerShell to load the WinRT projections for
// the Windows.Security.Credentials namespace. Without this, New-Object fails
// with "Cannot find type [Windows.Security.Credentials.PasswordVault]".
//
const WINRT_PREAMBLE = "[void][Windows.Security.Credentials.PasswordVault,Windows.Security.Credentials,ContentType=WindowsRuntime];[void][Windows.Security.Credentials.PasswordCredential,Windows.Security.Credentials,ContentType=WindowsRuntime];";

//
// Runs a PowerShell script and returns its trimmed stdout.
//
fn runPowerShell(allocator: std.mem.Allocator, io: std.Io, script: []const u8) ![]const u8 {
    const command = try std.mem.concat(allocator, u8, &.{ WINRT_PREAMBLE, script });
    defer allocator.free(command);
    return runCommand(allocator, io, &.{ "powershell", "-NoProfile", "-Command", command });
}

//
// Escapes single quotes for a PowerShell single-quoted string (each single quote is doubled).
//
fn escapeSingleQuotes(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, allocator, text, "'", "''");
}

//
// A vault implementation that persists secrets in the Windows Credential Vault
// using PowerShell and the Windows.Security.Credentials.PasswordVault API.
//
// Every secret name stored is prefixed with "psi-" to make photosphere entries
// clearly identifiable.  Native listing means no index file is needed.
//
pub const WindowsKeychainVault = struct {
    // Unused. Present because an IVault must point at a value with an address.
    unused: u8,

    //
    // Creates the vault.
    //
    pub fn init() WindowsKeychainVault {
        return .{ .unused = 0 };
    }

    //
    // Gets the IVault interface for this vault.
    //
    pub fn vault(self: *WindowsKeychainVault) IVault {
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
    // Retrieves a secret by name from the Windows Credential Vault.
    // Returns null if no secret with that name exists.
    // The returned secret's strings are allocated with the allocator and owned by the caller.
    //
    pub fn get(self: *WindowsKeychainVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?ISecret {
        _ = self;
        try checkTool(allocator, io);
        const keychainName = try toKeychainName(allocator, name);
        defer allocator.free(keychainName);
        const escapedService = try escapeSingleQuotes(allocator, KEYCHAIN_SERVICE);
        defer allocator.free(escapedService);
        const escapedAccount = try escapeSingleQuotes(allocator, keychainName);
        defer allocator.free(escapedAccount);
        const script = try std.fmt.allocPrint(allocator,
            \\$vault = New-Object Windows.Security.Credentials.PasswordVault;
            \\try {{
            \\    $cred = $vault.Retrieve('{s}', '{s}');
            \\    $cred.RetrievePassword();
            \\    Write-Output $cred.Password
            \\}} catch {{
            \\    exit 1
            \\}}
        , .{ escapedService, escapedAccount });
        defer allocator.free(script);
        const raw = runPowerShell(allocator, io, script) catch {
            return null;
        };
        defer allocator.free(raw);
        if (raw.len == 0) {
            return null;
        }
        var parsed = std.json.parseFromSlice(IKeychainPayload, allocator, raw, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,

            // The last value of a repeated key is kept.
            .duplicate_field_behavior = .use_last,
        }) catch |err| {
            return errors.throwError("JSON Parse error: {s}", .{@errorName(err)});
        };
        defer parsed.deinit();
        const ownedName = try allocator.dupe(u8, name);
        errdefer allocator.free(ownedName);
        const ownedType = try allocator.dupe(u8, parsed.value.type);
        errdefer allocator.free(ownedType);
        const ownedValue = try allocator.dupe(u8, parsed.value.value);
        return .{ .name = ownedName, .type = ownedType, .value = ownedValue };
    }

    //
    // Creates or overwrites a secret in the Windows Credential Vault.
    //
    pub fn set(self: *WindowsKeychainVault, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) !void {
        _ = self;
        try checkTool(allocator, io);
        const keychainName = try toKeychainName(allocator, secret.name);
        defer allocator.free(keychainName);
        const payload: IKeychainPayload = .{ .type = secret.type, .value = secret.value };
        const plainJson = try std.json.Stringify.valueAlloc(allocator, payload, .{});
        defer allocator.free(plainJson);
        const json = try escapeSingleQuotes(allocator, plainJson);
        defer allocator.free(json);
        const escapedService = try escapeSingleQuotes(allocator, KEYCHAIN_SERVICE);
        defer allocator.free(escapedService);
        const escapedAccount = try escapeSingleQuotes(allocator, keychainName);
        defer allocator.free(escapedAccount);
        const script = try std.fmt.allocPrint(allocator,
            \\$vault = New-Object Windows.Security.Credentials.PasswordVault;
            \\try {{
            \\    $existing = $vault.Retrieve('{s}', '{s}');
            \\    $vault.Remove($existing);
            \\}} catch {{}}
            \\$cred = New-Object Windows.Security.Credentials.PasswordCredential('{s}', '{s}', '{s}');
            \\$vault.Add($cred);
        , .{ escapedService, escapedAccount, escapedService, escapedAccount, json });
        defer allocator.free(script);
        const output = try runPowerShell(allocator, io, script);
        allocator.free(output);
    }

    //
    // Returns all photosphere secrets from the Windows Credential Vault by
    // searching for entries under the photosphere resource.
    // The returned slice and the strings of every secret in it are allocated with the allocator and owned by the caller.
    //
    pub fn list(self: *WindowsKeychainVault, allocator: std.mem.Allocator, io: std.Io) ![]ISecret {
        try checkTool(allocator, io);
        const escapedService = try escapeSingleQuotes(allocator, KEYCHAIN_SERVICE);
        defer allocator.free(escapedService);
        const script = try std.fmt.allocPrint(allocator,
            \\$vault = New-Object Windows.Security.Credentials.PasswordVault;
            \\try {{
            \\    $creds = $vault.FindAllByResource('{s}');
            \\    foreach ($cred in $creds) {{
            \\        Write-Output $cred.UserName
            \\    }}
            \\}} catch {{}}
        , .{escapedService});
        defer allocator.free(script);
        const output = runPowerShell(allocator, io, script) catch {
            return &.{};
        };
        defer allocator.free(output);

        var secrets: std.ArrayList(ISecret) = .empty;
        errdefer {
            for (secrets.items) |secret| {
                allocator.free(secret.name);
                allocator.free(secret.type);
                allocator.free(secret.value);
            }
            secrets.deinit(allocator);
        }
        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |line| {
            const keychainName = utils.js_string.trim(line);
            if (std.mem.startsWith(u8, keychainName, "psi-")) {
                const name = fromKeychainName(keychainName);
                const secret = try self.get(allocator, io, name);
                if (secret) |found_secret| {
                    secrets.append(allocator, found_secret) catch |err| {
                        allocator.free(found_secret.name);
                        allocator.free(found_secret.type);
                        allocator.free(found_secret.value);
                        return err;
                    };
                }
            }
        }
        return secrets.toOwnedSlice(allocator);
    }

    //
    // Deletes a secret from the Windows Credential Vault.
    // Does nothing if the secret does not exist.
    //
    pub fn delete(self: *WindowsKeychainVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
        _ = self;
        try checkTool(allocator, io);
        const keychainName = try toKeychainName(allocator, name);
        defer allocator.free(keychainName);
        const escapedService = try escapeSingleQuotes(allocator, KEYCHAIN_SERVICE);
        defer allocator.free(escapedService);
        const escapedAccount = try escapeSingleQuotes(allocator, keychainName);
        defer allocator.free(escapedAccount);
        const script = try std.fmt.allocPrint(allocator,
            \\$vault = New-Object Windows.Security.Credentials.PasswordVault;
            \\try {{
            \\    $cred = $vault.Retrieve('{s}', '{s}');
            \\    $vault.Remove($cred);
            \\}} catch {{}}
        , .{ escapedService, escapedAccount });
        defer allocator.free(script);
        const output = try runPowerShell(allocator, io, script);
        allocator.free(output);
    }

    //
    // Checks that PowerShell is available and executable.
    // Returns ok=true on success, or ok=false with an error message on failure.
    //
    pub fn checkPrereqs(self: *WindowsKeychainVault, allocator: std.mem.Allocator, io: std.Io) IPrereqCheckResult {
        _ = self;
        return checkPrereqsOnce(allocator, io);
    }

    //
    // IVault.delete for this implementation.
    //
    fn deleteErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!void {
        const self: *WindowsKeychainVault = @ptrCast(@alignCast(ptr));
        return self.delete(allocator, io, name);
    }

    //
    // IVault.checkPrereqs for this implementation.
    //
    fn checkPrereqsErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IPrereqCheckResult {
        const self: *WindowsKeychainVault = @ptrCast(@alignCast(ptr));
        return self.checkPrereqs(allocator, io);
    }

    //
    // IVault.get for this implementation.
    //
    fn getErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!?ISecret {
        const self: *WindowsKeychainVault = @ptrCast(@alignCast(ptr));
        return self.get(allocator, io, name);
    }

    //
    // IVault.set for this implementation.
    //
    fn setErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) anyerror!void {
        const self: *WindowsKeychainVault = @ptrCast(@alignCast(ptr));
        return self.set(allocator, io, secret);
    }

    //
    // IVault.list for this implementation.
    //
    fn listErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror![]ISecret {
        const self: *WindowsKeychainVault = @ptrCast(@alignCast(ptr));
        return self.list(allocator, io);
    }
};
