//
// An environment whose plaintext vault is a directory that belongs to this test program.
//
// getVault keeps the first plaintext vault it makes for the rest of the program, so a test that asks for one while the environment names
// no directory would make the vault of the user's own configuration folder the vault of every test that follows, and a test program running
// beside another would share it. A test that asks for the cached vault runs with this environment.
//

const std = @import("std");

//
// The environment a test installed. Call deinit with the allocator that made it when the test is done with it, after
// putting back the environment it replaced.
//
pub const IsolatedEnvironment = struct {
    // The environment map.
    map: *std.process.Environ.Map,

    //
    // Frees the map and its entries.
    //
    pub fn deinit(self: *IsolatedEnvironment, allocator: std.mem.Allocator) void {
        self.map.deinit();
        allocator.destroy(self.map);
    }
};

//
// Makes the environment: PHOTOSPHERE_VAULT_DIR names a directory under the program's cache folder, with a name nothing else has. The
// directory is made when something is written to it. The map is allocated with the allocator.
//
pub fn environmentWithIsolatedVault(allocator: std.mem.Allocator, io: std.Io) !IsolatedEnvironment {
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const current_path = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(current_path);
    const directory_name = try std.fmt.allocPrint(allocator, "vault-zig-{s}", .{&std.fmt.bytesToHex(random_bytes, .lower)});
    defer allocator.free(directory_name);
    const directory = try std.fs.path.join(allocator, &.{
        current_path,
        ".zig-cache",
        "tmp-tests",
        directory_name,
    });
    defer allocator.free(directory);
    const map = try allocator.create(std.process.Environ.Map);
    errdefer allocator.destroy(map);
    map.* = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    try map.put("PHOTOSPHERE_VAULT_DIR", directory);
    return .{ .map = map };
}
