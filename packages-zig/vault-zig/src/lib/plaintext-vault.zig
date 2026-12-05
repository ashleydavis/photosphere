const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const vault = @import("vault.zig");
const ISecret = vault.ISecret;
const IVault = vault.IVault;
const IPrereqCheckResult = vault.IPrereqCheckResult;
const errors = utils.errors;
const updateFileOptimistic = node_utils.fs.updateFileOptimistic;

//
// Default directory under which the plain-text vault stores its vault file.
// It is the "vault" directory under ".config/photosphere" in the home directory.
// Zig has no process-wide environment until `main` sets it (see Ziggy's utils process-env.zig), so it is computed on demand.
//
pub fn DEFAULT_VAULT_DIR(allocator: std.mem.Allocator) ![]const u8 {
    return node_utils.path.join(allocator, &.{ node_utils.fs.osHomedir(), ".config", "photosphere", "vault" });
}

//
// The name of the single file that holds every secret in the vault.
//
pub const VAULT_FILE_NAME = "vault.json";

//
// Unix permission mode: owner read + write only (rw-------)
//
pub const FILE_MODE = 0o600;

//
// Unix permission mode: owner read + write + execute only (rwx------)
// Execute is required on directories to allow listing and traversal.
//
pub const DIR_MODE = 0o700;

//
// How many times an update reloads and re-applies its change when another writer
// published to the vault file first, before giving up and throwing.
//
pub const UPDATE_RETRIES = 3;

//
// Converts a Unix permission mode to Zig file permissions (the default permissions on
// platforms without POSIX modes, such as Windows).
//
fn modeToPermissions(mode: u32) std.Io.File.Permissions {
    if (comptime @hasDecl(std.Io.File.Permissions, "fromMode")) {
        return std.Io.File.Permissions.fromMode(@intCast(mode));
    }
    return .default_file;
}

//
// Ensures that a directory exists, creating it (and any missing ancestors)
// if it does not.  On platforms that support POSIX permissions the directory
// is created with mode 0o700 (owner-only access).
//
pub fn ensureDir(io: std.Io, dirPath: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, dirPath, modeToPermissions(DIR_MODE));

    // Apply the mode explicitly because the recursive flag may create
    // intermediate directories with the process umask rather than DIR_MODE.
    // chmod is not supported on all platforms (e.g. Windows); ignore errors.
    // (On Windows chmod only toggles the read-only attribute, which an owner-writable mode
    // leaves off, and Zig's setFilePermissions panics there, so it is skipped.)
    if (builtin.os.tag != .windows) {
        cwd.setFilePermissions(io, dirPath, modeToPermissions(DIR_MODE), .{}) catch {};
    }
}

//
// The path of the single file that holds every secret in a vault directory.
//
pub fn getVaultFilePath(allocator: std.mem.Allocator, vaultDir: []const u8) ![]const u8 {
    return node_utils.path.join(allocator, &.{ vaultDir, VAULT_FILE_NAME });
}

//
// Restricts a file to owner read + write.
//
pub fn applyFileMode(io: std.Io, filePath: []const u8) void {
    // chmod is not supported on all platforms (e.g. Windows); ignore errors.
    // (Skipped on Windows, see ensureDir.)
    if (builtin.os.tag != .windows) {
        std.Io.Dir.cwd().setFilePermissions(io, filePath, modeToPermissions(FILE_MODE), .{}) catch {};
    }
}

//
// The on-disk shape of the vault file: a JSON object whose keys are secret
// names and whose values are the secrets stored under those names.  A secret
// name lives in a JSON key, so a colon, slash or unicode character in a name
// needs no encoding of any kind.
// (The parsed JSON object, keys in the order a JavaScript object keeps them; see orderLikeJavaScript.)
//
pub const IVaultFile = std.json.ObjectMap;

//
// Frees the parsed contents of a vault file.
//
pub fn deinitVaultFile(allocator: std.mem.Allocator, contents: *IVaultFile) void {
    var value = std.json.Value{ .object = contents.* };
    node_utils.fs.deinitJsonValue(allocator, &value);
}

//
// Returns true when a property name is an array index ("0" to "4294967294" written without leading
// zeros), which a JavaScript object orders before every other property name.
//
fn isArrayIndex(name: []const u8) bool {
    if (name.len == 0 or name.len > 10) {
        return false;
    }
    if (name.len > 1 and name[0] == '0') {
        return false;
    }
    for (name) |character| {
        if (!std.ascii.isDigit(character)) {
            return false;
        }
    }
    const index = std.fmt.parseInt(u64, name, 10) catch {
        return false;
    };
    return index < 4294967295;
}

//
// Orders the keys of an object the way a JavaScript object does (and therefore the way JSON.stringify
// and Object.values visit them): array index names first in ascending numeric order, then every other
// name in insertion order.
//
fn orderLikeJavaScript(contents: *IVaultFile) void {
    //
    // Sorts array index names first, by value; the sort is stable so other names keep their order.
    //
    const SortContext = struct {
        // The keys of the object being sorted.
        keys: [][]const u8,

        //
        // Returns true when the key at leftIndex belongs before the key at rightIndex.
        //
        pub fn lessThan(self: @This(), leftIndex: usize, rightIndex: usize) bool {
            const left = self.keys[leftIndex];
            const right = self.keys[rightIndex];
            const leftIsIndex = isArrayIndex(left);
            const rightIsIndex = isArrayIndex(right);
            if (leftIsIndex and rightIsIndex) {
                return std.fmt.parseInt(u64, left, 10) catch unreachable < std.fmt.parseInt(u64, right, 10) catch unreachable;
            }
            return leftIsIndex and !rightIsIndex;
        }
    };
    contents.sort(SortContext{ .keys = contents.keys() });
}

//
// Parses the text of the vault file. A file that is not JSON throws, as it must. The message is not the parser's own wording, which
// Zig's parser does not produce (it gives only an error name), so it is a sentence naming the vault file followed by that name.
//
fn parseVaultFile(allocator: std.mem.Allocator, raw: []const u8) !IVaultFile {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        // The sentence is what reaches the user, so it says which file is damaged instead of giving the parser's bare error name.
        return errors.throwError("The vault file could not be read ({s})", .{@errorName(err)});
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        // (A vault file holding JSON that is not an object cannot be represented.)
        return errors.throwError("The vault file does not hold a JSON object", .{});
    }
    var contents = try cloneVaultFile(allocator, parsed.value.object);
    orderLikeJavaScript(&contents);
    return contents;
}

//
// Reads every secret out of a vault directory's vault file.
// Returns an empty set when the file does not exist yet.  A file that exists but does not parse
// throws, because silently treating a corrupt vault as an empty one would hide the damage and
// then overwrite it.
//
pub fn readVaultFile(allocator: std.mem.Allocator, io: std.Io, vaultDir: []const u8) !IVaultFile {
    const filePath = try getVaultFilePath(allocator, vaultDir);
    defer allocator.free(filePath);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited) catch |err| {
        if (err == error.FileNotFound) {
            return .empty;
        }
        return err;
    };
    defer allocator.free(raw);
    return parseVaultFile(allocator, raw);
}

//
// The parse passed to updateFileOptimistic.
//
const VaultFileParse = struct {
    // Unused. Present so the parser is a value with methods.
    unused: u8 = 0,

    //
    // Parses the vault file's text.
    //
    pub fn run(self: VaultFileParse, allocator: std.mem.Allocator, raw: []const u8) !IVaultFile {
        _ = self;
        return parseVaultFile(allocator, raw);
    }

    //
    // Frees the vault contents run parsed.
    //
    pub fn freeValue(self: *const VaultFileParse, allocator: std.mem.Allocator, contents: *IVaultFile) void {
        _ = self;
        deinitVaultFile(allocator, contents);
    }
};

//
// The serialize passed to updateFileOptimistic (`contents => JSON.stringify(contents, null, 2)`).
//
const VaultFileSerialize = struct {
    // Unused. Present so the serializer is a value with methods.
    unused: u8 = 0,

    //
    // Serializes the vault file's contents.
    //
    pub fn run(self: VaultFileSerialize, allocator: std.mem.Allocator, contents: IVaultFile) ![]const u8 {
        _ = self;
        // The mutator returns a copy of the contents it was given, so this copy owns its memory and is freed here.
        var value = std.json.Value{ .object = contents };
        defer node_utils.fs.deinitJsonValue(allocator, &value);
        return std.json.Stringify.valueAlloc(allocator, value, .{ .whitespace = .indent_2 });
    }
};

//
// Copies a JSON value, allocating every string and container it holds.
//
fn cloneJsonValue(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    switch (value) {
        .string => |text| {
            return .{ .string = try allocator.dupe(u8, text) };
        },
        .number_string => |text| {
            return .{ .number_string = try allocator.dupe(u8, text) };
        },
        .array => |array| {
            var copied: std.json.Array = .init(allocator);
            errdefer copied.deinit();
            for (array.items) |item| {
                try copied.append(try cloneJsonValue(allocator, item));
            }
            return .{ .array = copied };
        },
        .object => |object| {
            var copied: IVaultFile = .empty;
            errdefer deinitVaultFile(allocator, &copied);
            for (object.keys(), object.values()) |key, item| {
                const keyCopy = try allocator.dupe(u8, key);
                errdefer allocator.free(keyCopy);
                var itemCopy = try cloneJsonValue(allocator, item);
                errdefer node_utils.fs.deinitJsonValue(allocator, &itemCopy);
                try copied.put(allocator, keyCopy, itemCopy);
            }
            return .{ .object = copied };
        },
        else => return value,
    }
}

//
// Deep-copies the contents of a vault file.
//
pub fn cloneVaultFile(allocator: std.mem.Allocator, contents: IVaultFile) !IVaultFile {
    var copied: IVaultFile = .empty;
    errdefer deinitVaultFile(allocator, &copied);
    for (contents.keys(), contents.values()) |key, item| {
        const keyCopy = try allocator.dupe(u8, key);
        errdefer allocator.free(keyCopy);
        var itemCopy = try cloneJsonValue(allocator, item);
        errdefer node_utils.fs.deinitJsonValue(allocator, &itemCopy);
        try copied.put(allocator, keyCopy, itemCopy);
    }
    return copied;
}

//
// The mutator passed to updateFileOptimistic (`contents => { mutator(contents); return contents; }`).
// It changes a copy of the contents, so that the fallback is not changed between attempts.
//
fn VaultFileMutator(comptime MutatorT: type) type {
    return struct {
        // The caller's change, a value with a method `run(self, allocator, contents: *IVaultFile) !void`.
        mutator: MutatorT,

        //
        // Applies the caller's change and returns the changed contents.
        //
        pub fn run(self: *const @This(), allocator: std.mem.Allocator, current: IVaultFile) !IVaultFile {
            var contents = try cloneVaultFile(allocator, current);
            errdefer deinitVaultFile(allocator, &contents);
            try self.mutator.run(allocator, &contents);
            orderLikeJavaScript(&contents);
            return contents;
        }
    };
}

//
// Applies a change to a vault directory's vault file. Every write goes through here.
//
// The mutator is handed the file's CURRENT contents and changes them in place. updateFileOptimistic
// takes an exclusive lock beside the file, re-checks the file has not moved before renaming the new
// contents into place, and re-runs the mutator against the fresh contents if it has. It also makes
// publishing atomic, so an interrupted write leaves the previous vault rather than a truncated one.
//
// The whole vault lives in one file, so the read-all/write-all pair this replaces lost secrets: two
// processes each adding a secret both read the same contents, and whichever wrote second dropped
// the other's secret. Two CLI invocations storing credentials at once is enough to hit that.
//
// The mutator is a value with a method
// `run(self, allocator, contents: *IVaultFile) !void`.
//
pub fn updateVaultFile(allocator: std.mem.Allocator, io: std.Io, vaultDir: []const u8, mutator: anytype) !void {
    // The update takes its lock beside the file, so the directory has to exist first, and has to be
    // created here to get owner-only permissions rather than the default ones the update would use.
    try ensureDir(io, vaultDir);

    const filePath = try getVaultFilePath(allocator, vaultDir);
    defer allocator.free(filePath);
    const vault_file_mutator: VaultFileMutator(@TypeOf(mutator)) = .{
        .mutator = mutator,
    };
    try updateFileOptimistic(IVaultFile, allocator, io, filePath, .empty, &vault_file_mutator, VaultFileParse{}, VaultFileSerialize{}, UPDATE_RETRIES);

    // The update publishes by renaming a temp file into place, and that temp file is created with
    // the default permissions, so the mode has to be reapplied to the file it becomes. Nothing is
    // exposed in between: the owner-only directory above is what stops another user reading it.
    applyFileMode(io, filePath);
}

//
// Converts a secret held in the vault file to an ISecret.
//
// A vault file holding something that is not a secret (a number, an object without the fields) throws, because Zig
// cannot return a JSON value as an ISecret.
//
fn toSecret(allocator: std.mem.Allocator, value: std.json.Value) !ISecret {
    const parsed = std.json.parseFromValue(ISecret, allocator, value, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        return errors.throwError("The vault file holds an entry that is not a secret: {s}", .{@errorName(err)});
    };
    defer parsed.deinit();
    const name = try allocator.dupe(u8, parsed.value.name);
    errdefer allocator.free(name);
    const secret_type = try allocator.dupe(u8, parsed.value.type);
    errdefer allocator.free(secret_type);
    const secret_value = try allocator.dupe(u8, parsed.value.value);
    return .{ .name = name, .type = secret_type, .value = secret_value };
}

//
// Adds a key and a string value to a vault file object, copying both so the object owns them.
//
fn putString(allocator: std.mem.Allocator, object: *IVaultFile, key: []const u8, value: []const u8) !void {
    const keyCopy = try allocator.dupe(u8, key);
    errdefer allocator.free(keyCopy);
    const valueCopy = try allocator.dupe(u8, value);
    errdefer allocator.free(valueCopy);
    try object.put(allocator, keyCopy, .{ .string = valueCopy });
}

//
// Converts an ISecret to the JSON object stored in the vault file (keys in the order name, type, value,
// the order of the object literals the callers pass).
//
fn fromSecret(allocator: std.mem.Allocator, secret: ISecret) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    errdefer deinitVaultFile(allocator, &object);
    try putString(allocator, &object, "name", secret.name);
    try putString(allocator, &object, "type", secret.type);
    try putString(allocator, &object, "value", secret.value);
    return .{ .object = object };
}

//
// The change PlaintextVault.set makes to the vault file (`contents[secret.name] = secret`).
//
const SetSecretMutator = struct {
    // The secret to store.
    secret: ISecret,

    //
    // Stores the secret under its name.
    //
    pub fn run(self: SetSecretMutator, allocator: std.mem.Allocator, contents: *IVaultFile) !void {
        var secretValue = try fromSecret(allocator, self.secret);
        errdefer node_utils.fs.deinitJsonValue(allocator, &secretValue);
        if (contents.getPtr(self.secret.name)) |existing| {
            // Overwriting a name keeps its key and replaces the value, so the previous value is freed here.
            node_utils.fs.deinitJsonValue(allocator, existing);
            existing.* = secretValue;
            return;
        }
        const nameCopy = try allocator.dupe(u8, self.secret.name);
        errdefer allocator.free(nameCopy);
        try contents.put(allocator, nameCopy, secretValue);
    }
};

//
// The change PlaintextVault.delete makes to the vault file (`delete current[name]`).
//
const DeleteSecretMutator = struct {
    // The name of the secret to remove.
    name: []const u8,

    //
    // Removes the secret with the name, keeping the order of the others.
    //
    pub fn run(self: DeleteSecretMutator, allocator: std.mem.Allocator, contents: *IVaultFile) !void {
        const removed = contents.fetchOrderedRemove(self.name) orelse {
            return;
        };
        allocator.free(removed.key);
        var value = removed.value;
        node_utils.fs.deinitJsonValue(allocator, &value);
    }
};

//
// A vault implementation that persists secrets as a single plain-text JSON
// file under a directory on the local filesystem.
//
// Every secret is held in one "vault.json" file, keyed by secret name.  By
// default the vault directory is ~/.config/vault, but a custom directory can
// be supplied to the constructor which makes the implementation
// straightforward to test in isolation.
//
// This vault type is intentionally unencrypted and is intended for
// development / low-security use cases, or as a reference implementation
// for building encrypted or remote-backed vault types.
//
pub const PlaintextVault = struct {
    //
    // Absolute path to the directory that holds the vault file.
    //
    vaultDir: []const u8,

    //
    // Creates the vault (callers pass DEFAULT_VAULT_DIR(allocator) for the default directory).
    //
    pub fn init(vaultDir: []const u8) PlaintextVault {
        return .{ .vaultDir = vaultDir };
    }

    //
    // Gets the IVault interface for this vault.
    //
    pub fn vault(self: *PlaintextVault) IVault {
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
    // Retrieves a secret by name.
    // Returns null if no secret with that name exists.
    // The returned secret's strings are allocated with the allocator and owned by the caller.
    //
    pub fn get(self: *PlaintextVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?ISecret {
        var contents = try readVaultFile(allocator, io, self.vaultDir);
        defer deinitVaultFile(allocator, &contents);
        const secret = contents.get(name) orelse {
            return null;
        };
        return try toSecret(allocator, secret);
    }

    //
    // Creates or overwrites a secret.
    //
    pub fn set(self: *PlaintextVault, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) !void {
        try updateVaultFile(allocator, io, self.vaultDir, SetSecretMutator{ .secret = secret });
    }

    //
    // Returns all secrets stored in the vault file.
    // Returns an empty array if the vault file does not yet exist.
    // The returned slice and the strings of every secret in it are allocated with the allocator and owned by the caller.
    //
    pub fn list(self: *PlaintextVault, allocator: std.mem.Allocator, io: std.Io) ![]ISecret {
        var contents = try readVaultFile(allocator, io, self.vaultDir);
        defer deinitVaultFile(allocator, &contents);
        var secrets: std.ArrayList(ISecret) = .empty;
        errdefer {
            for (secrets.items) |secret| {
                allocator.free(secret.name);
                allocator.free(secret.type);
                allocator.free(secret.value);
            }
            secrets.deinit(allocator);
        }
        for (contents.values()) |secret| {
            const converted = try toSecret(allocator, secret);
            errdefer {
                allocator.free(converted.name);
                allocator.free(converted.type);
                allocator.free(converted.value);
            }
            try secrets.append(allocator, converted);
        }
        return secrets.toOwnedSlice(allocator);
    }

    //
    // Deletes a secret by name.
    // Does nothing if the secret does not exist.
    //
    pub fn delete(self: *PlaintextVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
        var contents = try readVaultFile(allocator, io, self.vaultDir);
        defer deinitVaultFile(allocator, &contents);
        if (contents.get(name) == null) {
            return;
        }

        try updateVaultFile(allocator, io, self.vaultDir, DeleteSecretMutator{ .name = name });
    }

    //
    // The plaintext vault has no external tool dependencies.
    //
    pub fn checkPrereqs(self: *PlaintextVault, allocator: std.mem.Allocator, io: std.Io) IPrereqCheckResult {
        _ = self;
        _ = allocator;
        _ = io;
        return .{ .ok = true, .message = null };
    }

    //
    // IVault.delete for this implementation.
    //
    fn deleteErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!void {
        const self: *PlaintextVault = @ptrCast(@alignCast(ptr));
        return self.delete(allocator, io, name);
    }

    //
    // IVault.checkPrereqs for this implementation.
    //
    fn checkPrereqsErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IPrereqCheckResult {
        const self: *PlaintextVault = @ptrCast(@alignCast(ptr));
        return self.checkPrereqs(allocator, io);
    }

    //
    // IVault.get for this implementation.
    //
    fn getErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!?ISecret {
        const self: *PlaintextVault = @ptrCast(@alignCast(ptr));
        return self.get(allocator, io, name);
    }

    //
    // IVault.set for this implementation.
    //
    fn setErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) anyerror!void {
        const self: *PlaintextVault = @ptrCast(@alignCast(ptr));
        return self.set(allocator, io, secret);
    }

    //
    // IVault.list for this implementation.
    //
    fn listErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror![]ISecret {
        const self: *PlaintextVault = @ptrCast(@alignCast(ptr));
        return self.list(allocator, io);
    }
};
