const std = @import("std");
const builtin = @import("builtin");
const vault_zig = @import("vault-zig");
const utils = @import("utils-zig");
const linux_keychain_vault = vault_zig.linux_keychain_vault;
const LinuxKeychainVault = linux_keychain_vault.LinuxKeychainVault;
const IStandIns = @import("stand-ins.zig").IStandIns;
const ISecret = vault_zig.vault.ISecret;
const errors = utils.errors;

//
// Orders secrets by name.
//
fn secretNameLessThan(context: void, left: ISecret, right: ISecret) bool {
    _ = context;
    return std.mem.order(u8, left.name, right.name) == .lt;
}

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
// Asserts that two secrets are equal.
//
fn expectSecretEqual(expected: ISecret, actual: ?ISecret) !void {
    try std.testing.expect(actual != null);
    try std.testing.expectEqualStrings(expected.name, actual.?.name);
    try std.testing.expectEqualStrings(expected.type, actual.?.type);
    try std.testing.expectEqualStrings(expected.value, actual.?.value);
}

test "returns undefined for a missing secret" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const result = try vault.get(std.testing.allocator, std.testing.io, "missing");
    try std.testing.expect(result == null);
}

test "returns the secret after set" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const secret: ISecret = .{ .name = "my-key", .type = "api-key", .value = "abc123" };
    try vault.set(allocator, io, secret);
    const result = try vault.get(allocator, io, "my-key");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(secret, result);
}

test "stores name, type, and value correctly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "s3key", .type = "s3-credentials", .value = "creds" });
    const result = (try vault.get(allocator, io, "s3key")).?;
    defer freeSecret(allocator, result);
    try std.testing.expectEqualStrings("s3key", result.name);
    try std.testing.expectEqualStrings("s3-credentials", result.type);
    try std.testing.expectEqualStrings("creds", result.value);
}

test "stores multiline values without truncation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const multilineValue = "-----BEGIN PRIVATE KEY-----\nMIIEvgIBADANBg==\n-----END PRIVATE KEY-----";
    try vault.set(allocator, io, .{ .name = "pem-key", .type = "encryption-key", .value = multilineValue });
    const result = (try vault.get(allocator, io, "pem-key")).?;
    defer freeSecret(allocator, result);
    try std.testing.expectEqualStrings(multilineValue, result.value);
}

test "returns empty array when no secrets exist" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const result = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, result);
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "returns all stored secrets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "a", .type = "plain", .value = "1" });
    try vault.set(allocator, io, .{ .name = "b", .type = "plain", .value = "2" });
    const result = try vault.list(allocator, io);
    defer freeSecrets(allocator, result);
    std.mem.sort(ISecret, result, {}, secretNameLessThan);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("a", result[0].name);
    try std.testing.expectEqualStrings("b", result[1].name);
}

test "returns correct types for each secret" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "key1", .type = "api-key", .value = "v1" });
    try vault.set(allocator, io, .{ .name = "key2", .type = "encryption-key", .value = "v2" });
    const result = try vault.list(allocator, io);
    defer freeSecrets(allocator, result);
    std.mem.sort(ISecret, result, {}, secretNameLessThan);
    try std.testing.expectEqualStrings("api-key", result[0].type);
    try std.testing.expectEqualStrings("encryption-key", result[1].type);
}

test "removes the secret (subsequent get returns undefined)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "temp", .type = "plain", .value = "val" });
    try vault.delete(allocator, io, "temp");
    const result = try vault.get(allocator, io, "temp");
    try std.testing.expect(result == null);
}

test "does nothing when the secret does not exist" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.delete(std.testing.allocator, std.testing.io, "nonexistent");
}

test "adds psi- prefix on write and strips it on read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "mykey", .type = "plain", .value = "v" });
    var store = try standIns.readStore();
    defer IStandIns.freeStore(allocator, &store);
    try std.testing.expect(store.contains("psi-mykey"));
    const result = (try vault.get(allocator, io, "mykey")).?;
    defer freeSecret(allocator, result);
    try std.testing.expectEqualStrings("mykey", result.name);
}

test "handles names with colons" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const secret: ISecret = .{ .name = "my:s3test01", .type = "s3-credentials", .value = "data" };
    try vault.set(allocator, io, secret);
    const result = try vault.get(allocator, io, "my:s3test01");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(secret, result);
}

test "parseSearchOutput keeps only psi- entries and defaults the type to plain" {
    const output =
        \\[/org/freedesktop/secrets/collection/login/1]
        \\label = psi-one
        \\attribute.service = photosphere
        \\attribute.account = psi-one
        \\attribute.secrettype = api-key
        \\
        \\attribute.account = other
        \\attribute.secrettype = plain
        \\
        \\   attribute.account = psi-two
        \\attribute.service = photosphere
    ;
    const entries = try linux_keychain_vault.parseSearchOutput(std.testing.allocator, output);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("psi-one", entries[0].account);
    try std.testing.expectEqualStrings("api-key", entries[0].secretType);
    try std.testing.expectEqualStrings("psi-two", entries[1].account);
    try std.testing.expectEqualStrings("plain", entries[1].secretType);
}

test "set passes the secret-tool arguments" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(std.testing.allocator, std.testing.io, .{ .name = "k", .type = "t", .value = "the value" });
    const expected = [_][]const u8{ "secret-tool", "store", "--label=psi-k", "service", "photosphere", "account", "psi-k", "secrettype", "t" };
    const recordedArgs = (try standIns.readRecordedArgs("last-store-args")).?;
    defer IStandIns.freeRecordedArgs(std.testing.allocator, recordedArgs);
    try std.testing.expectEqual(expected.len, recordedArgs.len);
    for (expected, recordedArgs) |expected_arg, actual_arg| {
        try std.testing.expectEqualStrings(expected_arg, actual_arg);
    }
    const storedStdin = (try standIns.readStateFile("last-store-stdin")).?;
    defer std.testing.allocator.free(storedStdin);
    try std.testing.expectEqualStrings("the value", storedStdin);
}

test "set reports a failing secret-tool store with its exit code and stderr" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    try standIns.setMode("failing-store");
    var vault = LinuxKeychainVault.init();

    try std.testing.expectError(error.Thrown, vault.set(std.testing.allocator, std.testing.io, .{ .name = "k", .type = "t", .value = "v" }));
    try std.testing.expectEqualStrings("secret-tool store exited with code 2. stderr: no daemon", errors.lastErrorMessage());
}

test "the IVault interface reaches every operation" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var linuxVault = LinuxKeychainVault.init();
    const vault = linuxVault.vault();

    try vault.set(allocator, std.testing.io, .{ .name = "k", .type = "api-key", .value = "v" });
    const getResult = try vault.get(allocator, std.testing.io, "k");
    defer if (getResult) |found| freeSecret(allocator, found);
    try expectSecretEqual(.{ .name = "k", .type = "api-key", .value = "v" }, getResult);
    const listed = try vault.list(allocator, std.testing.io);
    defer freeSecrets(allocator, listed);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try vault.delete(allocator, std.testing.io, "k");
    try std.testing.expect((try vault.get(allocator, std.testing.io, "k")) == null);
}

test "get throws when secret-tool search fails, with its exit code" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();
    try vault.set(allocator, std.testing.io, .{ .name = "k", .type = "t", .value = "v" });

    try standIns.setMode("failing-search:3");
    try std.testing.expectError(error.Thrown, vault.get(allocator, std.testing.io, "k"));
    try std.testing.expectEqualStrings("secret-tool search exited with code 3", errors.lastErrorMessage());

    // A search killed by a signal has no exit code. A Windows process always has one, so this part runs on the
    // other platforms only.
    if (builtin.os.tag != .windows) {
        try standIns.setMode("failing-search:signal");
        try std.testing.expectError(error.Thrown, vault.get(allocator, std.testing.io, "k"));
        try std.testing.expectEqualStrings("secret-tool search exited with code null", errors.lastErrorMessage());
    }
}

test "returns nothing when secret-tool search fails" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();
    try vault.set(allocator, std.testing.io, .{ .name = "k", .type = "t", .value = "v" });
    try standIns.setMode("failing-search:3");
    const noSecrets = try vault.list(allocator, std.testing.io);
    defer freeSecrets(allocator, noSecrets);
    try std.testing.expectEqual(@as(usize, 0), noSecrets.len);

    // A search killed by a signal has no exit code. A Windows process always has one, so this part runs on the
    // other platforms only.
    if (builtin.os.tag != .windows) {
        try standIns.setMode("failing-search:signal");
        const noSecretsAfterSignal = try vault.list(allocator, std.testing.io);
        defer freeSecrets(allocator, noSecretsAfterSignal);
        try std.testing.expectEqual(@as(usize, 0), noSecretsAfterSignal.len);
    }
}

test "get and list skip secrets whose value is empty or cannot be read" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();
    try vault.set(allocator, std.testing.io, .{ .name = "empty", .type = "t", .value = "x" });
    try vault.set(allocator, std.testing.io, .{ .name = "broken", .type = "t", .value = "x" });
    try vault.set(allocator, std.testing.io, .{ .name = "good", .type = "t", .value = "x" });
    try standIns.setMode("unreadable-lookup");

    try std.testing.expect((try vault.get(allocator, std.testing.io, "empty")) == null);
    try std.testing.expect((try vault.get(allocator, std.testing.io, "broken")) == null);
    const secrets = try vault.list(allocator, std.testing.io);
    defer freeSecrets(allocator, secrets);
    try std.testing.expectEqual(@as(usize, 1), secrets.len);
    try std.testing.expectEqualStrings("good", secrets[0].name);
}

test "parseSearchOutput trims lines and values as String.prototype.trim does, Unicode spaces included" {
    const output = "\u{00A0}attribute.account = psi-one\u{3000}\n\u{FEFF}attribute.secrettype = api-key\u{00A0}\n";
    const entries = try linux_keychain_vault.parseSearchOutput(std.testing.allocator, output);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("psi-one", entries[0].account);
    try std.testing.expectEqualStrings("api-key", entries[0].secretType);
}

//
// The search output the stand-in does not produce, run through the parser directly: an entry whose account
// carries no psi- prefix is dropped, and an entry whose account is set with no secrettype line after it gets
// the default type.
//
test "parseSearchOutput drops an account of another program and defaults the type of one with none" {
    const output =
        \\attribute.account = theirs
        \\attribute.secrettype = api-key
        \\attribute.account = psi-untyped
        \\attribute.account = psi-typed
        \\attribute.secrettype = password
    ;
    const entries = try linux_keychain_vault.parseSearchOutput(std.testing.allocator, output);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("psi-untyped", entries[0].account);
    try std.testing.expectEqualStrings("plain", entries[0].secretType);
    try std.testing.expectEqualStrings("psi-typed", entries[1].account);
    try std.testing.expectEqualStrings("password", entries[1].secretType);
}

//
// A search that writes nothing at all parses to no entries, so a list built from it is empty rather than an
// error.
//
test "parseSearchOutput of empty output is no entries" {
    const entries = try linux_keychain_vault.parseSearchOutput(std.testing.allocator, "");
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

//
// get reports the type the keychain holds rather than the one the caller wrote, which is what the search
// entry carries.
//
test "reads back the type stored as the secrettype attribute" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "typed", .type = "s3-credentials", .value = "v" });
    const result = try vault.get(allocator, io, "typed");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(.{ .name = "typed", .type = "s3-credentials", .value = "v" }, result);
}

//
// The stored stdin is the secret value the vault passed, and nothing else: the type travels as an argument.
//
test "pipes the value to secret-tool on stdin and passes the type as an argument" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "k", .type = "api-key", .value = "line one\nline two" });

    const storedStdin = (try standIns.readStateFile("last-store-stdin")).?;
    defer std.testing.allocator.free(storedStdin);
    try std.testing.expectEqualStrings("line one\nline two", storedStdin);
    const args = (try standIns.readRecordedArgs("last-store-args")).?;
    defer IStandIns.freeRecordedArgs(std.testing.allocator, args);
    try std.testing.expectEqualStrings("secret-tool", args[0]);
    try std.testing.expectEqualStrings("store", args[1]);
    try std.testing.expectEqualStrings("--label=psi-k", args[2]);
    try std.testing.expectEqualStrings("service", args[3]);
    try std.testing.expectEqualStrings("photosphere", args[4]);
    try std.testing.expectEqualStrings("account", args[5]);
    try std.testing.expectEqualStrings("psi-k", args[6]);
    try std.testing.expectEqualStrings("secrettype", args[7]);
    try std.testing.expectEqualStrings("api-key", args[8]);
}

//
// list is empty for a keychain with nothing in it, and says so rather than failing.
//
test "is empty when the search finds no entry" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const secrets = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, secrets);
    try std.testing.expectEqual(@as(usize, 0), secrets.len);
}

//
// checkPrereqs runs `which secret-tool` and reports ok when it finds one.
//
test "checkPrereqs is true when secret-tool is on PATH" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    const result = vault.checkPrereqs(std.testing.allocator, std.testing.io);
    try std.testing.expect(result.ok);
    try std.testing.expect(result.message == null);
}

//
// delete says nothing when there is no such secret, because a secret that is not there is what delete wanted.
//
test "says nothing when the secret is not there" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();

    try vault.delete(std.testing.allocator, std.testing.io, "never-existed");
}

//
// A `secret-tool search` that exits 1 has found nothing, which is not a failure, so list is empty and get still
// reads the value it looked up. Exit codes 0 and 1 are both accepted here for that reason.
//
test "a search that exits 1 has found nothing, which is not a failure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, io);
    defer standIns.tearDown();
    var vault = LinuxKeychainVault.init();
    try vault.set(allocator, io, .{ .name = "k", .type = "t", .value = "v" });

    try standIns.setMode("failing-search:1");
    const result = try vault.get(allocator, io, "k");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(.{ .name = "k", .type = "plain", .value = "v" }, result);
    const listed = try vault.list(allocator, io);
    defer freeSecrets(allocator, listed);
    try std.testing.expectEqual(@as(usize, 0), listed.len);
}
