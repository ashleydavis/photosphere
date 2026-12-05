const std = @import("std");
const utils = @import("utils-zig");
const vault = @import("vault.zig");
const ISecret = vault.ISecret;
const IVault = vault.IVault;
const IPrereqCheckResult = vault.IPrereqCheckResult;
const INativeCaller = utils.native_caller.INativeCaller;
const errors = utils.errors;

//
// The device keychain key holding a secret's value, one item per secret. Followed by the secret's name.
//
pub const SECRET_VALUE_KEY_PREFIX = "photosphere.secret.";

//
// The device keychain key holding a secret's type, one item per secret, kept apart from the value so listing the secrets starts from
// the types alone. Followed by the secret's name.
//
pub const SECRET_TYPE_KEY_PREFIX = "photosphere.secret-type.";

//
// A vault that keeps its secrets in the mobile's keychain, which only the mobile's shell can reach. It asks the shell through the
// requester it was made with: secureStoreGet, secureStoreSet, secureStoreDelete and secureStoreKeys, each carrying and returning
// JSON text. Each secret is two keychain items, its value and its type.
//
pub const MobileVault = struct {
    // Asks the mobile's shell for the keychain.
    host: INativeCaller,

    //
    // Makes a vault that asks the given requester.
    //
    pub fn init(host: INativeCaller) MobileVault {
        return .{
            .host = host,
        };
    }

    //
    // The IVault interface for this vault (the vault must not move while it is used).
    //
    pub fn vault(self: *MobileVault) IVault {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The IVault functions of this vault.
    //
    pub const vtable: IVault.VTable = .{
        .get = getErased,
        .set = setErased,
        .list = listErased,
        .delete = deleteErased,
        .checkPrereqs = checkPrereqsErased,
    };

    //
    // Asks the shell for the keychain, turning the "ShuttingDown" answer a native call gets while the app stops into a cancellation.
    // Ziggy answers every native call still waiting with that reason when the core stops, and the app logged it as an error:
    // "Error listing vault secrets: secureStoreKeys failed: ShuttingDown". The Android smoke test 17-news-notifications stops the
    // app with that list in flight and fails a scenario on any error line.
    //
    fn callHost(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, method: []const u8, request_json: []const u8) ![]const u8 {
        return self.host.call(io, allocator, method, request_json) catch |err| {
            // Only a thrown error has the message read below; a stale message from an earlier call must not turn another error,
            // such as running out of memory, into a cancellation.
            if (err == error.Thrown and std.mem.endsWith(u8, errors.lastErrorMessage(), ": ShuttingDown")) {
                return error.Cancelled;
            }
            return err;
        };
    }

    //
    // Reads one keychain item, or null when there is none.
    //
    fn readItem(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, key: []const u8) !?[]const u8 {
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .key = key,
        }, .{});
        defer allocator.free(request);
        const answer = try self.callHost(allocator, io, "secureStoreGet", request);
        defer allocator.free(answer);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, answer, .{}) catch {
            return errors.throwError("The mobile's answer to secureStoreGet could not be read.", .{});
        };
        defer parsed.deinit();
        const value = if (parsed.value == .object) parsed.value.object.get("value") else null;
        if (value == null) {
            return errors.throwError("The mobile's answer to secureStoreGet has no value.", .{});
        }
        return switch (value.?) {
            .null => null,
            .string => |text| try allocator.dupe(u8, text),
            else => errors.throwError("The mobile's answer to secureStoreGet has a value that is not text.", .{}),
        };
    }

    //
    // Writes one keychain item.
    //
    fn writeItem(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, key: []const u8, value: []const u8) !void {
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .key = key,
            .value = value,
        }, .{});
        defer allocator.free(request);
        const answer = try self.callHost(allocator, io, "secureStoreSet", request);
        allocator.free(answer);
    }

    //
    // Deletes one keychain item. A missing item is not an error.
    //
    fn deleteItem(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, key: []const u8) !void {
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .key = key,
        }, .{});
        defer allocator.free(request);
        const answer = try self.callHost(allocator, io, "secureStoreDelete", request);
        allocator.free(answer);
    }

    //
    // The name of every keychain item.
    //
    fn readKeys(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io) ![]const []const u8 {
        const answer = try self.callHost(allocator, io, "secureStoreKeys", "null");
        defer allocator.free(answer);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, answer, .{}) catch {
            return errors.throwError("The mobile's answer to secureStoreKeys could not be read.", .{});
        };
        defer parsed.deinit();
        const keys = if (parsed.value == .object) parsed.value.object.get("keys") else null;
        if (keys == null or keys.? != .array) {
            return errors.throwError("The mobile's answer to secureStoreKeys has no list of keys.", .{});
        }
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| {
                allocator.free(name);
            }
            names.deinit(allocator);
        }
        for (keys.?.array.items) |item| {
            if (item != .string) {
                return errors.throwError("The mobile's answer to secureStoreKeys has a key that is not text.", .{});
            }
            try names.append(allocator, try allocator.dupe(u8, item.string));
        }
        return names.toOwnedSlice(allocator);
    }

    //
    // Retrieves a secret by name. Returns null if there is none of that name.
    // The worker's keychain vault reads the value alone, but IVault returns a whole secret, so the type is read too, and a value
    // with no type throws rather than return a secret with a made-up type.
    // The returned secret's strings are allocated with the allocator and owned by the caller.
    //
    pub fn get(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?ISecret {
        const valueKey = try std.mem.concat(allocator, u8, &.{ SECRET_VALUE_KEY_PREFIX, name });
        defer allocator.free(valueKey);
        const value = try self.readItem(allocator, io, valueKey) orelse {
            return null;
        };
        errdefer allocator.free(value);
        const typeKey = try std.mem.concat(allocator, u8, &.{ SECRET_TYPE_KEY_PREFIX, name });
        defer allocator.free(typeKey);
        const secret_type = try self.readItem(allocator, io, typeKey) orelse {
            return errors.throwError("The mobile's keychain holds a value for the secret \"{s}\" but no type.", .{name});
        };
        errdefer allocator.free(secret_type);
        const ownedName = try allocator.dupe(u8, name);
        return .{
            .name = ownedName,
            .type = secret_type,
            .value = value,
        };
    }

    //
    // Creates or overwrites a secret. The value is written before the type, so an interrupted write leaves a value that is not listed
    // rather than a listed secret with no value.
    //
    pub fn set(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) !void {
        const valueKey = try std.mem.concat(allocator, u8, &.{ SECRET_VALUE_KEY_PREFIX, secret.name });
        defer allocator.free(valueKey);
        try self.writeItem(allocator, io, valueKey, secret.value);
        const typeKey = try std.mem.concat(allocator, u8, &.{ SECRET_TYPE_KEY_PREFIX, secret.name });
        defer allocator.free(typeKey);
        try self.writeItem(allocator, io, typeKey, secret.type);
    }

    //
    // Returns every secret, starting from the type items. The type is read before the value, and a secret whose type or value is gone
    // since the keys were read (a delete running beside the list, which removes the type first) is skipped rather than reported.
    // Unlike listSecrets of the mobile's secret store, which lists names and types only, each secret comes with its value, because
    // IVault.list returns whole secrets.
    // The returned slice and the strings of every secret in it are allocated with the allocator and owned by the caller.
    //
    pub fn list(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io) ![]ISecret {
        const keys = try self.readKeys(allocator, io);
        defer {
            for (keys) |key| {
                allocator.free(key);
            }
            allocator.free(keys);
        }
        var secrets: std.ArrayList(ISecret) = .empty;
        errdefer {
            for (secrets.items) |secret| {
                allocator.free(secret.name);
                allocator.free(secret.type);
                allocator.free(secret.value);
            }
            secrets.deinit(allocator);
        }
        for (keys) |key| {
            if (!std.mem.startsWith(u8, key, SECRET_TYPE_KEY_PREFIX)) {
                continue;
            }
            const name = key[SECRET_TYPE_KEY_PREFIX.len..];
            const secret_type = try self.readItem(allocator, io, key) orelse {
                continue;
            };
            const valueKey = std.mem.concat(allocator, u8, &.{ SECRET_VALUE_KEY_PREFIX, name }) catch |err| {
                allocator.free(secret_type);
                return err;
            };
            const value = self.readItem(allocator, io, valueKey) catch |err| {
                allocator.free(valueKey);
                allocator.free(secret_type);
                return err;
            } orelse {
                allocator.free(valueKey);
                allocator.free(secret_type);
                continue;
            };
            allocator.free(valueKey);
            const ownedName = allocator.dupe(u8, name) catch |err| {
                allocator.free(secret_type);
                allocator.free(value);
                return err;
            };
            secrets.append(allocator, .{
                .name = ownedName,
                .type = secret_type,
                .value = value,
            }) catch |err| {
                allocator.free(ownedName);
                allocator.free(secret_type);
                allocator.free(value);
                return err;
            };
        }
        return secrets.toOwnedSlice(allocator);
    }

    //
    // Deletes a secret by name. The type goes first, so the secret leaves the list before its value goes.
    //
    pub fn delete(self: *MobileVault, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
        const typeKey = try std.mem.concat(allocator, u8, &.{ SECRET_TYPE_KEY_PREFIX, name });
        defer allocator.free(typeKey);
        try self.deleteItem(allocator, io, typeKey);
        const valueKey = try std.mem.concat(allocator, u8, &.{ SECRET_VALUE_KEY_PREFIX, name });
        defer allocator.free(valueKey);
        try self.deleteItem(allocator, io, valueKey);
    }

    //
    // The mobile's keychain needs no tools installed.
    //
    pub fn checkPrereqs(self: *MobileVault) IPrereqCheckResult {
        _ = self;
        return .{
            .ok = true,
            .message = null,
        };
    }

    fn getErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!?ISecret {
        const self: *MobileVault = @ptrCast(@alignCast(ptr));
        return self.get(allocator, io, name);
    }

    fn setErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, secret: ISecret) anyerror!void {
        const self: *MobileVault = @ptrCast(@alignCast(ptr));
        return self.set(allocator, io, secret);
    }

    fn listErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror![]ISecret {
        const self: *MobileVault = @ptrCast(@alignCast(ptr));
        return self.list(allocator, io);
    }

    fn deleteErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8) anyerror!void {
        const self: *MobileVault = @ptrCast(@alignCast(ptr));
        return self.delete(allocator, io, name);
    }

    fn checkPrereqsErased(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IPrereqCheckResult {
        _ = allocator;
        _ = io;
        const self: *MobileVault = @ptrCast(@alignCast(ptr));
        return self.checkPrereqs();
    }
};
