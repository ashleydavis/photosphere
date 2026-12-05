const std = @import("std");
const vault_zig = @import("vault-zig");
const lan_share_core = @import("lan-share-core-zig");
const index = @import("index.zig");

//
// Names used from other files.
//
const getVaultWithHost = vault_zig.get_vault.getVaultWithHost;
const INativeCaller = @import("utils-zig").native_caller.INativeCaller;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const importShareSecrets = lan_share_core.importShareSecrets;
const IShareSecretStore = lan_share_core.IShareSecretStore;
const ISecretSharePayload = index.ISecretSharePayload;
const IDatabaseSharePayload = index.IDatabaseSharePayload;
const IShareDatabaseConfig = index.IShareDatabaseConfig;
const ConflictResolver = index.ConflictResolver;

//
// The state of the store vaultSecretStore returns: the Io the vault is used with.
//
const IVaultSecretStoreContext = struct {
    // The Io the vault calls are made with.
    io: std.Io,

    // Reaches the mobile's keychain when the mobile vault is the default, or null where there is no mobile shell.
    host: ?INativeCaller,
};

//
// The `has` of vaultSecretStore: whether the vault holds a secret with the name.
//
fn vaultHas(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!bool {
    const storeContext: *IVaultSecretStoreContext = @ptrCast(@alignCast(context.?));
    const vault = try getVaultWithHost(allocator, getDefaultVaultType(), storeContext.host);
    const secret = try vault.get(allocator, storeContext.io, name);
    if (secret) |found| {
        allocator.free(found.name);
        allocator.free(found.type);
        allocator.free(found.value);
        return true;
    }
    return false;
}

//
// The `write` of vaultSecretStore: creates or overwrites a secret in the vault.
//
fn vaultWrite(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8, secretType: []const u8, value: []const u8) anyerror!void {
    const storeContext: *IVaultSecretStoreContext = @ptrCast(@alignCast(context.?));
    const vault = try getVaultWithHost(allocator, getDefaultVaultType(), storeContext.host);
    try vault.set(allocator, storeContext.io, .{
        .name = name,
        .type = secretType,
        .value = value,
    });
}

//
// Adapts the OS vault to the IShareSecretStore the shared importer writes through. `has` reports
// whether a secret exists (to detect a conflict); `write` creates or overwrites one.
//
fn vaultSecretStore(allocator: std.mem.Allocator, io: std.Io, host: ?INativeCaller) !IShareSecretStore {
    const storeContext = try allocator.create(IVaultSecretStoreContext);
    storeContext.* = .{
        .io = io,
        .host = host,
    };
    return .{
        .context = storeContext,
        .has = vaultHas,
        .write = vaultWrite,
    };
}

//
// Imports a database share payload by creating vault entries for each
// included secret and returning a database config ready to be saved.
// The caller is responsible for calling addDatabaseEntry with the result.
// onConflict is called whenever an incoming secret name already exists in
// the vault, allowing the caller to choose how to resolve it. The per-secret
// resolve-and-write loop is shared with mobile via lan-share-core.
//
pub fn importDatabasePayload(allocator: std.mem.Allocator, io: std.Io, payload: IDatabaseSharePayload, onConflict: ConflictResolver, host: ?INativeCaller) !IShareDatabaseConfig {
    const store = try vaultSecretStore(allocator, io, host);
    const storeContext: *IVaultSecretStoreContext = @ptrCast(@alignCast(store.context.?));
    defer allocator.destroy(storeContext);
    const resolvedKeys = try importShareSecrets(allocator, payload, store, onConflict);
    return .{
        .name = payload.name,
        .description = payload.description,
        .path = payload.path,
        .origin = payload.origin,
        .s3Key = resolvedKeys.s3Key,
        .encryptionKey = resolvedKeys.encryptionKey,
        .geocodingKey = resolvedKeys.geocodingKey,
    };
}

//
// Imports a secret share payload by creating a vault entry with the given name.
//
pub fn importSecretPayload(allocator: std.mem.Allocator, io: std.Io, payload: ISecretSharePayload, secretName: []const u8, host: ?INativeCaller) !void {
    const vault = try getVaultWithHost(allocator, getDefaultVaultType(), host);
    try vault.set(allocator, io, .{
        .name = secretName,
        .type = payload.secretType,
        .value = payload.value,
    });
}
