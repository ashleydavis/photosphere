const std = @import("std");
const vault_zig = @import("vault-zig");
const utils = @import("utils-zig");
const MobileVault = vault_zig.mobile_vault.MobileVault;
const ISecret = vault_zig.vault.ISecret;
const INativeCaller = utils.native_caller.INativeCaller;
const errors = utils.errors;
const node_utils = @import("node-utils-zig");
const isolated_vault = @import("isolated-vault.zig");

//
// Frees the strings of a secret the vault returned.
//
fn freeSecret(allocator: std.mem.Allocator, secret: ISecret) void {
    allocator.free(secret.name);
    allocator.free(secret.type);
    allocator.free(secret.value);
}

//
// Frees a secret list and the strings of every secret in it.
//
fn freeSecrets(allocator: std.mem.Allocator, secrets: []ISecret) void {
    for (secrets) |secret| {
        freeSecret(allocator, secret);
    }
    allocator.free(secrets);
}

//
// A host that keeps keychain items in memory and answers the secureStore requests the way the mobile's shell does. It records the
// methods it was asked for.
//
const MemoryHost = struct {
    // The items by key.
    items: std.StringHashMapUnmanaged([]const u8),

    // Where the items are kept.
    allocator: std.mem.Allocator,

    // The methods asked for, in order.
    methods: std.ArrayList([]const u8),

    // Set to make every request fail with this reason.
    failure: ?[]const u8,

    // Set to make a secureStoreSet of this key fail.
    failing_set_key: ?[]const u8,

    // Keys secureStoreKeys answers with as well as the items', as if they were deleted after being listed.
    deleted_after_listing: []const []const u8,

    fn init(allocator: std.mem.Allocator) MemoryHost {
        return .{
            .items = .empty,
            .allocator = allocator,
            .methods = .empty,
            .failure = null,
            .failing_set_key = null,
            .deleted_after_listing = &.{},
        };
    }

    //
    // Frees the items the host holds and the methods it recorded.
    //
    fn deinit(self: *MemoryHost) void {
        var item_iterator = self.items.iterator();
        while (item_iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.items.deinit(self.allocator);
        for (self.methods.items) |method| {
            self.allocator.free(method);
        }
        self.methods.deinit(self.allocator);
    }

    //
    // Stores an item, replacing the value of a key that is already there.
    //
    fn setItem(self: *MemoryHost, key: []const u8, value: []const u8) !void {
        const keyCopy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(keyCopy);
        const valueCopy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(valueCopy);
        const entry = try self.items.getOrPut(self.allocator, keyCopy);
        if (entry.found_existing) {
            self.allocator.free(keyCopy);
            self.allocator.free(entry.value_ptr.*);
        }
        else {
            entry.key_ptr.* = keyCopy;
        }
        entry.value_ptr.* = valueCopy;
    }

    fn requester(self: *MemoryHost) INativeCaller {
        return .{
            .ptr = self,
            .request = request,
        };
    }

    fn request(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, method: []const u8, request_json: []const u8) anyerror![]const u8 {
        _ = io;
        const self: *MemoryHost = @ptrCast(@alignCast(ptr));
        try self.methods.append(self.allocator, try self.allocator.dupe(u8, method));
        if (self.failure) |reason| {
            return errors.throwError("{s}", .{reason});
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, request_json, .{});
        defer parsed.deinit();
        if (std.mem.eql(u8, method, "secureStoreGet")) {
            const value = self.items.get(parsed.value.object.get("key").?.string);
            return try std.json.Stringify.valueAlloc(allocator, .{
                .value = value,
            }, .{});
        }
        if (std.mem.eql(u8, method, "secureStoreSet")) {
            if (self.failing_set_key) |failing_key| {
                if (std.mem.eql(u8, failing_key, parsed.value.object.get("key").?.string)) {
                    return errors.throwError("The write of {s} failed", .{failing_key});
                }
            }
            try self.setItem(parsed.value.object.get("key").?.string, parsed.value.object.get("value").?.string);
            return try allocator.dupe(u8, "null");
        }
        if (std.mem.eql(u8, method, "secureStoreDelete")) {
            if (self.items.fetchRemove(parsed.value.object.get("key").?.string)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value);
            }
            return try allocator.dupe(u8, "null");
        }
        if (std.mem.eql(u8, method, "secureStoreKeys")) {
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(allocator);
            var iterator = self.items.keyIterator();
            while (iterator.next()) |key| {
                try keys.append(allocator, key.*);
            }
            try keys.appendSlice(allocator, self.deleted_after_listing);
            return try std.json.Stringify.valueAlloc(allocator, .{
                .keys = keys.items,
            }, .{});
        }
        return errors.throwError("unexpected method {s}", .{method});
    }
};

test "MobileVault: get returns null for a secret that is not there" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();
    try std.testing.expect(try vault.get(std.testing.allocator, std.testing.io, "missing") == null);
}

test "MobileVault: a native call the shutdown failed is a cancellation, not an error" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    // Ziggy answers a native call still waiting as the core stops with this reason, after the method's name. It reached the app as
    // "Error listing vault secrets: secureStoreKeys failed: ShuttingDown" and failed the Android smoke scenario 17-news-notifications.
    host.failure = "secureStoreKeys failed: ShuttingDown";
    var mobile = MobileVault.init(host.requester());
    try std.testing.expectError(error.Cancelled, mobile.vault().list(std.testing.allocator, std.testing.io));
}

test "MobileVault: set then get returns the name, type and value" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "my-s3",
        .type = "s3-credentials",
        .value = "{\"accessKeyId\":\"a\"}",
    });
    const secret = (try vault.get(std.testing.allocator, std.testing.io, "my-s3")).?;
    defer freeSecret(std.testing.allocator, secret);
    try std.testing.expectEqualStrings("my-s3", secret.name);
    try std.testing.expectEqualStrings("s3-credentials", secret.type);
    try std.testing.expectEqualStrings("{\"accessKeyId\":\"a\"}", secret.value);
}

test "MobileVault: set stores the value under the value key and the type under the type key" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    try mobile.vault().set(std.testing.allocator, std.testing.io, .{
        .name = "key1",
        .type = "plain",
        .value = "secret-value",
    });
    try std.testing.expectEqualStrings("secret-value", host.items.get("photosphere.secret.key1").?);
    try std.testing.expectEqualStrings("plain", host.items.get("photosphere.secret-type.key1").?);
    try std.testing.expectEqual(@as(u32, 2), host.items.count());
}

test "MobileVault: set overwrites a secret of the same name" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "a",
        .type = "plain",
        .value = "one",
    });
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "a",
        .type = "api-key",
        .value = "two",
    });
    const secret = (try vault.get(std.testing.allocator, std.testing.io, "a")).?;
    defer freeSecret(std.testing.allocator, secret);
    try std.testing.expectEqualStrings("api-key", secret.type);
    try std.testing.expectEqualStrings("two", secret.value);
}

test "MobileVault: delete removes both items and does nothing for a missing secret" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "a",
        .type = "plain",
        .value = "one",
    });
    try vault.delete(std.testing.allocator, std.testing.io, "a");
    try std.testing.expectEqual(@as(u32, 0), host.items.count());
    try vault.delete(std.testing.allocator, std.testing.io, "never-there");
}

test "MobileVault: list returns every secret and ignores other keychain items" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "a",
        .type = "plain",
        .value = "one",
    });
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "b",
        .type = "api-key",
        .value = "two",
    });
    try host.setItem("something.else", "x");
    const secrets = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, secrets);
    try std.testing.expectEqual(@as(usize, 2), secrets.len);
    var found_a = false;
    var found_b = false;
    for (secrets) |secret| {
        if (std.mem.eql(u8, secret.name, "a")) {
            found_a = true;
            try std.testing.expectEqualStrings("one", secret.value);
        }
        if (std.mem.eql(u8, secret.name, "b")) {
            found_b = true;
            try std.testing.expectEqualStrings("api-key", secret.type);
        }
    }
    try std.testing.expect(found_a and found_b);
}

//
// A delete removes the type before the value, so a list that runs beside one can find a listed type gone while its value is still
// there. That secret is being deleted and is skipped, as MobileSecretStore.listSecrets skips a type that is gone.
//
test "MobileVault: list skips a secret whose type was deleted after the keys were read, even while its value is still there" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "kept",
        .type = "plain",
        .value = "one",
    });
    try host.setItem("photosphere.secret.going", "two");
    host.deleted_after_listing = &.{"photosphere.secret-type.going"};

    const secrets = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, secrets);
    try std.testing.expectEqual(@as(usize, 1), secrets.len);
    try std.testing.expectEqualStrings("kept", secrets[0].name);
}

//
// A host that answers every request with the same text.
//
const FixedAnswerHost = struct {
    // The answer to every request.
    answer: []const u8,

    fn requester(self: *FixedAnswerHost) INativeCaller {
        return .{
            .ptr = self,
            .request = request,
        };
    }

    fn request(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, method: []const u8, request_json: []const u8) anyerror![]const u8 {
        _ = io;
        _ = method;
        _ = request_json;
        const self: *FixedAnswerHost = @ptrCast(@alignCast(ptr));
        return allocator.dupe(u8, self.answer);
    }
};

test "MobileVault: an answer to secureStoreGet that cannot be read, has no value, or has a value that is not text is an error" {
    const cases = [_][2][]const u8{
        .{ "not json", "The mobile's answer to secureStoreGet could not be read." },
        .{ "{}", "The mobile's answer to secureStoreGet has no value." },
        .{ "{\"value\":5}", "The mobile's answer to secureStoreGet has a value that is not text." },
    };
    for (cases) |case| {
        var host: FixedAnswerHost = .{
            .answer = case[0],
        };
        var mobile = MobileVault.init(host.requester());
        try std.testing.expectError(error.Thrown, mobile.vault().get(std.testing.allocator, std.testing.io, "a"));
        try std.testing.expectEqualStrings(case[1], errors.lastErrorMessage());
    }
}

test "MobileVault: an answer to secureStoreKeys that cannot be read, has no list, or lists a key that is not text is an error" {
    const cases = [_][2][]const u8{
        .{ "not json", "The mobile's answer to secureStoreKeys could not be read." },
        .{ "{\"keys\":1}", "The mobile's answer to secureStoreKeys has no list of keys." },
        .{ "{\"keys\":[1]}", "The mobile's answer to secureStoreKeys has a key that is not text." },
    };
    for (cases) |case| {
        var host: FixedAnswerHost = .{
            .answer = case[0],
        };
        var mobile = MobileVault.init(host.requester());
        try std.testing.expectError(error.Thrown, mobile.vault().list(std.testing.allocator, std.testing.io));
        try std.testing.expectEqualStrings(case[1], errors.lastErrorMessage());
    }
}

test "MobileVault: a value with no type is an error" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    try host.setItem("photosphere.secret.orphan", "v");
    var mobile = MobileVault.init(host.requester());
    try std.testing.expectError(error.Thrown, mobile.vault().get(std.testing.allocator, std.testing.io, "orphan"));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "no type") != null);
}

test "MobileVault: a failing host fails the call with its reason" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    host.failure = "The device keychain could not be opened";
    var mobile = MobileVault.init(host.requester());
    try std.testing.expectError(error.Thrown, mobile.vault().get(std.testing.allocator, std.testing.io, "a"));
    try std.testing.expectEqualStrings("The device keychain could not be opened", errors.lastErrorMessage());
}

test "MobileVault: checkPrereqs is ok" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const result = try mobile.vault().checkPrereqs(std.testing.allocator, std.testing.io);
    try std.testing.expect(result.ok);
}

test "getVaultWithHost: the mobile type returns a MobileVault that asks the given host" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    const vault = try vault_zig.get_vault.getVaultWithHost(std.testing.allocator, "mobile", host.requester());
    defer std.testing.allocator.destroy(@as(*MobileVault, @ptrCast(@alignCast(vault.ptr))));
    try std.testing.expect(vault.vtable == &MobileVault.vtable);
    const missing = try vault.get(std.testing.allocator, std.testing.io, "x");
    defer if (missing) |found| freeSecret(std.testing.allocator, found);
    try std.testing.expectEqual(@as(usize, 1), host.methods.items.len);
    try std.testing.expectEqualStrings("secureStoreGet", host.methods.items[0]);
}

test "getVaultWithHost: the mobile type without a host is an error" {
    try std.testing.expectError(error.Thrown, vault_zig.get_vault.getVaultWithHost(std.testing.allocator, "mobile", null));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "mobile vault needs") != null);
}

test "getVaultWithHost: another type is the vault getVault returns" {
    const previous = node_utils.process_env.getEnvironMap();
    var isolated = try isolated_vault.environmentWithIsolatedVault(std.testing.allocator, std.testing.io);
    defer isolated.deinit(std.testing.allocator);
    node_utils.process_env.setEnvironMap(isolated.map);
    defer node_utils.process_env.setEnvironMap(previous);
    const vault = try vault_zig.get_vault.getVaultWithHost(std.testing.allocator, "plaintext", null);
    try std.testing.expect(vault.vtable == &vault_zig.plaintext_vault.PlaintextVault.vtable);
}

test "MobileVault: a failed value write leaves the secret unlisted rather than listed with no value" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    host.failing_set_key = "photosphere.secret.api";
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();

    try std.testing.expectError(error.Thrown, vault.set(std.testing.allocator, std.testing.io, .{
        .name = "api",
        .type = "api-key",
        .value = "v1",
    }));

    const secrets = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, secrets);
    try std.testing.expectEqual(@as(usize, 0), secrets.len);
}

test "MobileVault: a secret name containing the type prefix does not confuse the enumeration" {
    var host = MemoryHost.init(std.testing.allocator);
    defer host.deinit();
    var mobile = MobileVault.init(host.requester());
    const vault = mobile.vault();

    // A name that embeds the other prefix would break any scheme that split keys on a separator.
    try vault.set(std.testing.allocator, std.testing.io, .{
        .name = "photosphere.secret-type.tricky",
        .type = "api-key",
        .value = "v1",
    });

    const secrets = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, secrets);
    try std.testing.expectEqual(@as(usize, 1), secrets.len);
    try std.testing.expectEqualStrings("photosphere.secret-type.tricky", secrets[0].name);
    try std.testing.expectEqualStrings("api-key", secrets[0].type);
    const secret = (try vault.get(std.testing.allocator, std.testing.io, "photosphere.secret-type.tricky")).?;
    defer freeSecret(std.testing.allocator, secret);
    try std.testing.expectEqualStrings("v1", secret.value);
}
