//
// A GET request that resolves to the status and the body text. Redirects are followed. Network failures
// return the Zig error.
//
// A Debug build uses libcurl, which resolves a host name itself and connects to the one address it chooses.
// Zig's HTTP client connects to every address a host name resolves to at once, and on macOS one of those
// concurrent connections returns ISCONN, which a Debug build treats as a programmer bug and panics on. A
// release build keeps Zig's HTTP client, as it was.
//

const std = @import("std");
const builtin = @import("builtin");
const curl = @import("curl");

//
// The response of a GET request.
//
pub const IFetchResponse = struct {
    // The HTTP status code (`response.status`).
    status: u16,

    // True for a 2xx status (`response.ok`).
    ok: bool,

    // The body text (`await response.text()`).
    body: []const u8,
};

//
// Sends a GET request and reads the whole response.
//
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !IFetchResponse {
    if (comptime builtin.mode == .Debug) {
        // Debug uses libcurl here because Zig's own web client tries every address a name resolves
        // to at the same time, and macOS reports one of them as already connected. A Debug build
        // treats that as a bug and stops the program. Release keeps Zig's web client as it was.
        const zero_terminated_url = try allocator.dupeZ(u8, url);
        defer allocator.free(zero_terminated_url);
        var ca_bundle = try curl.allocCABundle(allocator, io);
        defer ca_bundle.deinit(allocator);
        var easy = try curl.Easy.init(.{
            .ca_bundle = ca_bundle,
        });
        defer easy.deinit();
        // Redirects are followed with libcurl's own limit. zig-curl's setMaxRedirects does not compile for
        // Windows, where c_long is 32 bits, so the limit is left at its default.
        try easy.setFollowLocation(true);
        var body = std.Io.Writer.Allocating.init(allocator);
        errdefer body.deinit();
        const response = try easy.fetch(zero_terminated_url, .{
            .method = .GET,
            .writer = &body.writer,
        });
        const status = std.math.cast(u16, response.status_code) orelse 0;
        return .{
            .status = status,
            .ok = status >= 200 and status <= 299,
            .body = try body.toOwnedSlice(),
        };
    }
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var body = std.Io.Writer.Allocating.init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    });
    const status: u16 = @intFromEnum(result.status);
    return .{
        .status = status,
        .ok = status >= 200 and status <= 299,
        .body = try body.toOwnedSlice(),
    };
}
