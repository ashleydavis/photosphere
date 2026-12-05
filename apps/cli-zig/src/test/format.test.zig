const std = @import("std");
const cli = @import("cli-zig");
const helpers = @import("test-helpers.zig");
const formatBytes = cli.format.formatBytes;

//
// Runs formatBytes with the default options (binary units, 2 decimals), frees the formatted text and compares it
// with the expected text.
//
fn expectFormatted(allocator: std.mem.Allocator, expected: []const u8, bytes: f64) !void {
    const text = try formatBytes(allocator, bytes, cli.format.defaultFormatBytesOptions);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

//
// Runs formatBytes with decimal units, frees the formatted text and compares it with the expected text.
//
fn expectFormattedDecimal(allocator: std.mem.Allocator, expected: []const u8, bytes: f64) !void {
    const text = try formatBytes(allocator, bytes, .{ .binary = false, .decimals = 2 });
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

//
// Runs toLocaleString, frees the formatted text and compares it with the expected text.
//
fn expectLocaleString(allocator: std.mem.Allocator, expected: []const u8, value: f64, maximumFractionDigits: u32) !void {
    const text = try cli.format.toLocaleString(allocator, value, maximumFractionDigits);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "should format 0 bytes" {
    try expectFormatted(std.testing.allocator, "0 Bytes", 0);
}

test "should format bytes under 1 KiB" {
    try expectFormatted(std.testing.allocator, "100 Bytes", 100);
    try expectFormatted(std.testing.allocator, "1,023 Bytes", 1023);
}

test "should format exactly 1 KiB" {
    try expectFormatted(std.testing.allocator, "1 KiB", 1024);
}

test "should format KiB values" {
    const allocator = std.testing.allocator;
    try expectFormatted(allocator, "1.5 KiB", 1536);
    try expectFormatted(allocator, "2 KiB", 2048);
    try expectFormatted(allocator, "10 KiB", 10240);
    try expectFormatted(allocator, "100 KiB", 102400);
}

test "should format MiB values" {
    const allocator = std.testing.allocator;
    try expectFormatted(allocator, "1 MiB", 1048576);
    try expectFormatted(allocator, "1.5 MiB", 1572864);
    try expectFormatted(allocator, "10 MiB", 10485760);
    try expectFormatted(allocator, "100 MiB", 104857600);
}

test "should format GiB values" {
    const allocator = std.testing.allocator;
    try expectFormatted(allocator, "1 GiB", 1073741824);
    try expectFormatted(allocator, "1.5 GiB", 1610612736);
    try expectFormatted(allocator, "10 GiB", 10737418240);
    try expectFormatted(allocator, "100 GiB", 107374182400);
}

test "should format TiB values" {
    const allocator = std.testing.allocator;
    try expectFormatted(allocator, "1 TiB", 1099511627776);
    try expectFormatted(allocator, "1.5 TiB", 1649267441664);
}

test "should handle intelligent decimal places" {
    const allocator = std.testing.allocator;
    try expectFormatted(allocator, "100 MiB", 104857600);
    try expectFormatted(allocator, "100 GiB", 107374182400);
    try expectFormatted(allocator, "12 MiB", 12582912);
    try expectFormatted(allocator, "12.5 MiB", 13107200);
    try expectFormatted(allocator, "5 MiB", 5242880);
    try expectFormatted(allocator, "5.5 MiB", 5767168);
    try expectFormatted(allocator, "2.25 MiB", 2359296);
}

test "should format exactly 1 KB" {
    try expectFormattedDecimal(std.testing.allocator, "1 KB", 1000);
}

test "should format KB values" {
    const allocator = std.testing.allocator;
    try expectFormattedDecimal(allocator, "1.5 KB", 1500);
    try expectFormattedDecimal(allocator, "10 KB", 10000);
    try expectFormattedDecimal(allocator, "100 KB", 100000);
}

test "should format MB values" {
    const allocator = std.testing.allocator;
    try expectFormattedDecimal(allocator, "1 MB", 1000000);
    try expectFormattedDecimal(allocator, "1.5 MB", 1500000);
    try expectFormattedDecimal(allocator, "10 MB", 10000000);
}

test "should format GB values" {
    const allocator = std.testing.allocator;
    try expectFormattedDecimal(allocator, "1 GB", 1000000000);
    try expectFormattedDecimal(allocator, "1.5 GB", 1500000000);
}

test "should respect custom decimal places for small values" {
    const allocator = std.testing.allocator;
    const first = try formatBytes(allocator, 2359296, .{ .binary = true, .decimals = 3 });
    defer allocator.free(first);
    try std.testing.expectEqualStrings("2.25 MiB", first);
    const second = try formatBytes(allocator, 2411724, .{ .binary = true, .decimals = 3 });
    defer allocator.free(second);
    try std.testing.expectEqualStrings("2.3 MiB", second);
    const third = try formatBytes(allocator, 2306867, .{ .binary = true, .decimals = 3 });
    defer allocator.free(third);
    try std.testing.expectEqualStrings("2.2 MiB", third);
}

test "formatBytes matches the fixture output for every fixture value" {
    const allocator = std.testing.allocator;
    const fixture = try helpers.loadFixture(allocator, "format.json");
    defer fixture.deinit();
    for (fixture.value.array.items) |formatCase| {
        const bytes: f64 = @floatFromInt(helpers.intField(formatCase, "bytes"));
        const options: cli.format.IFormatBytesOptions = .{
            .binary = helpers.boolField(formatCase, "binary"),
            .decimals = @intCast(helpers.intField(formatCase, "decimals")),
        };
        const output = try formatBytes(allocator, bytes, options);
        defer allocator.free(output);
        std.testing.expectEqualStrings(helpers.stringField(formatCase, "output"), output) catch |err| {
            std.debug.print("bytes={d}\n", .{bytes});
            return err;
        };
    }
}

test "toLocaleString rounds half away from zero and groups thousands" {
    const allocator = std.testing.allocator;
    try expectLocaleString(allocator, "10.3", 10.25, 1);
    try expectLocaleString(allocator, "1.01", 1.005, 2);
    try expectLocaleString(allocator, "1.13", 1.125, 2);
    try expectLocaleString(allocator, "1,234,567", 1234567, 0);
    try expectLocaleString(allocator, "10", 9.999, 2);
    try expectLocaleString(allocator, "0", 0, 2);
}

test "formatBytes of a size that is negative, NaN, infinite or under a byte gives the expected text" {
    const allocator = std.testing.allocator;

    // Math.log of a negative number or NaN is NaN, and `sizes[NaN]` is undefined.
    try expectFormatted(allocator, "NaN undefined", -5);
    try expectFormatted(allocator, "NaN undefined", std.math.nan(f64));
    try expectFormatted(allocator, "NaN undefined", std.math.inf(f64));

    // Under a byte the unit index is -1: the value is scaled up by 1024 and `sizes[-1]` is undefined.
    try expectFormatted(allocator, "512 undefined", 0.5);
}