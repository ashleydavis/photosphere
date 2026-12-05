const std = @import("std");
const vault_zig = @import("vault-zig");
const utils = @import("utils-zig");
const windows_keychain_vault = vault_zig.windows_keychain_vault;
const WindowsKeychainVault = windows_keychain_vault.WindowsKeychainVault;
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
    var vault = WindowsKeychainVault.init();

    try std.testing.expect((try vault.get(std.testing.allocator, std.testing.io, "missing")) == null);
}

test "returns the secret after set" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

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
    var vault = WindowsKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "s3key", .type = "s3-credentials", .value = "creds" });
    const result = (try vault.get(allocator, io, "s3key")).?;
    defer freeSecret(allocator, result);
    try std.testing.expectEqualStrings("s3key", result.name);
    try std.testing.expectEqualStrings("s3-credentials", result.type);
    try std.testing.expectEqualStrings("creds", result.value);
}

test "escapes single quotes in the payload" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    const secret: ISecret = .{ .name = "it's", .type = "plain", .value = "don't" };
    try vault.set(allocator, io, secret);
    var store = try standIns.readStore();
    defer IStandIns.freeStore(allocator, &store);
    try std.testing.expectEqualStrings("{\"type\":\"plain\",\"value\":\"don't\"}", store.get("psi-it's").?.string);
    const result = try vault.get(allocator, io, "it's");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(secret, result);
}

test "returns empty array when no secrets exist" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    const secrets = try vault.list(std.testing.allocator, std.testing.io);
    defer freeSecrets(std.testing.allocator, secrets);
    try std.testing.expectEqual(@as(usize, 0), secrets.len);
}

test "returns all stored secrets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "a", .type = "plain", .value = "1" });
    try vault.set(allocator, io, .{ .name = "b", .type = "plain", .value = "2" });
    const result = try vault.list(allocator, io);
    defer freeSecrets(allocator, result);
    std.mem.sort(ISecret, result, {}, secretNameLessThan);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("a", result[0].name);
    try std.testing.expectEqualStrings("b", result[1].name);
}

test "removes the secret (subsequent get returns undefined)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    try vault.set(allocator, io, .{ .name = "temp", .type = "plain", .value = "val" });
    try vault.delete(allocator, io, "temp");
    const result = try vault.get(allocator, io, "temp");
    try std.testing.expect(result == null);
}

test "does nothing when the secret does not exist" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    try vault.delete(std.testing.allocator, std.testing.io, "nonexistent");
}

test "adds psi- prefix on write and strips it on read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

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
    var vault = WindowsKeychainVault.init();

    const secret: ISecret = .{ .name = "my:s3test01", .type = "s3-credentials", .value = "data" };
    try vault.set(allocator, io, secret);
    const result = try vault.get(allocator, io, "my:s3test01");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(secret, result);
}

test "get runs the PowerShell script" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    const missing = try vault.get(std.testing.allocator, std.testing.io, "k");
    defer if (missing) |found| freeSecret(std.testing.allocator, found);
    const expected = "[void][Windows.Security.Credentials.PasswordVault,Windows.Security.Credentials,ContentType=WindowsRuntime];" ++
        "[void][Windows.Security.Credentials.PasswordCredential,Windows.Security.Credentials,ContentType=WindowsRuntime];" ++
        "$vault = New-Object Windows.Security.Credentials.PasswordVault;\n" ++
        "try {\n" ++
        "    $cred = $vault.Retrieve('photosphere', 'psi-k');\n" ++
        "    $cred.RetrievePassword();\n" ++
        "    Write-Output $cred.Password\n" ++
        "} catch {\n" ++
        "    exit 1\n" ++
        "}";
    const recordedArgs = (try standIns.readRecordedArgs("last-get-args")).?;
    defer IStandIns.freeRecordedArgs(std.testing.allocator, recordedArgs);
    try std.testing.expectEqual(@as(usize, 4), recordedArgs.len);
    try std.testing.expectEqualStrings("powershell", recordedArgs[0]);
    try std.testing.expectEqualStrings("-NoProfile", recordedArgs[1]);
    try std.testing.expectEqualStrings("-Command", recordedArgs[2]);
    try std.testing.expectEqualStrings(expected, recordedArgs[3]);
}

test "the IVault interface reaches every operation" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var windowsVault = WindowsKeychainVault.init();
    const vault = windowsVault.vault();

    try std.testing.expect((try vault.checkPrereqs(allocator, std.testing.io)).ok);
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

test "a payload with a repeated key is read with its last value" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var store: std.json.ObjectMap = .empty;
    defer IStandIns.freeStore(allocator, &store);
    try IStandIns.putStoreString(allocator, &store, "psi-repeated", "{\"type\":\"plain\",\"value\":\"first\",\"value\":\"second\"}");
    try standIns.writeStore(store);
    var vault = WindowsKeychainVault.init();

    const secret = try vault.get(allocator, std.testing.io, "repeated");
    defer if (secret) |found| freeSecret(allocator, found);
    try std.testing.expectEqualStrings("second", secret.?.value);
}

//
// The stand-in answers a get with exit code 0 and no output when the mode is "empty-password", which is what
// a credential stored with an empty password looks like: get treats an empty stdout as a missing
// secret and returns undefined.
//
test "returns undefined when the tool succeeds but writes nothing" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var emptyStore = try emptyPasswordStore(allocator, "psi-empty");
    defer IStandIns.freeStore(allocator, &emptyStore);
    try standIns.writeStore(emptyStore);
    try standIns.setMode("empty-password");
    var vault = WindowsKeychainVault.init();

    try std.testing.expect((try vault.get(allocator, std.testing.io, "empty")) == null);
}

//
// A store holding one account whose password is the empty string.
//
fn emptyPasswordStore(allocator: std.mem.Allocator, keychainName: []const u8) !std.json.ObjectMap {
    var store: std.json.ObjectMap = .empty;
    try IStandIns.putStoreString(allocator, &store, keychainName, "");
    return store;
}

//
// A get whose payload is not JSON at all. The parse error is not caught, so get
// rejects rather than returning a secret with nothing in it.
//
test "a payload that is not JSON fails with the decoder error" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var store: std.json.ObjectMap = .empty;
    defer IStandIns.freeStore(allocator, &store);
    try IStandIns.putStoreString(allocator, &store, "psi-broken", "this is not json");
    try standIns.writeStore(store);
    var vault = WindowsKeychainVault.init();

    try std.testing.expectError(error.Thrown, vault.get(allocator, std.testing.io, "broken"));
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "JSON Parse error"));
}

//
// set stores the payload as compact JSON with the single quotes doubled, so a value holding one comes back
// out of the keychain the way it went in.
//
test "a value holding a single quote round-trips, escaped as PowerShell needs it" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    const secret: ISecret = .{ .name = "quoted", .type = "api-key", .value = "it's a ''secret''" };
    try vault.set(allocator, std.testing.io, secret);
    const result = try vault.get(allocator, std.testing.io, "quoted");
    defer if (result) |found| freeSecret(allocator, found);
    try expectSecretEqual(secret, result);
}

//
// list takes each line that names a photosphere entry, so an account belonging to another program in the same
// vault is left out even when stripping its first four characters would name a secret this vault holds. That is
// the whole of what the check is for: "wxyzours" is not a photosphere account, and reading it as one would find
// "psi-ours" and put that secret in the list a second time.
//
test "leaves out an account that is not a photosphere entry" {
    const allocator = std.testing.allocator;
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var store: std.json.ObjectMap = .empty;
    defer IStandIns.freeStore(allocator, &store);
    try IStandIns.putStoreString(allocator, &store, "psi-ours", "{\"type\":\"api-key\",\"value\":\"ours\"}");
    try IStandIns.putStoreString(allocator, &store, "psi-theirs", "{\"type\":\"api-key\",\"value\":\"theirs\"}");
    try IStandIns.putStoreString(allocator, &store, "wxyzours", "{\"type\":\"api-key\",\"value\":\"not ours\"}");
    try standIns.writeStore(store);
    var vault = WindowsKeychainVault.init();

    const secrets = try vault.list(allocator, std.testing.io);
    defer freeSecrets(allocator, secrets);
    std.mem.sort(ISecret, secrets, {}, secretNameLessThan);
    try std.testing.expectEqual(@as(usize, 2), secrets.len);
    try std.testing.expectEqualStrings("ours", secrets[0].name);
    try std.testing.expectEqualStrings("theirs", secrets[1].name);
}

//
// checkPrereqs asks PowerShell for its version and reports ok when the answer comes back.
//
test "checkPrereqs is true when PowerShell answers with its version" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    const result = vault.checkPrereqs(std.testing.allocator, std.testing.io);
    try std.testing.expect(result.ok);
    try std.testing.expect(result.message == null);
}

//
// delete asks PowerShell to remove the entry, and says nothing when it fails, because a secret that is not
// there is the outcome delete wanted.
//
test "says nothing when the entry is not there" {
    var standIns = try IStandIns.setUp(std.testing.allocator, std.testing.io);
    defer standIns.tearDown();
    var vault = WindowsKeychainVault.init();

    try vault.delete(std.testing.allocator, std.testing.io, "never-existed");
}
