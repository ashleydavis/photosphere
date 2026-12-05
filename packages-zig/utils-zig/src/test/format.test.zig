const std = @import("std");
const utils = @import("utils-zig");

test "formatFileSize formats zero bytes" {
    const allocator = std.testing.allocator;
    const text = try utils.format.formatFileSize(allocator, 0);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("0 B", text);
}

test "formatFileSize formats bytes, kilobytes and megabytes" {
    const allocator = std.testing.allocator;
    try expectFileSize(allocator, 1, "1 B");
    try expectFileSize(allocator, 1023, "1023 B");
    try expectFileSize(allocator, 1024, "1 KB");
    try expectFileSize(allocator, 1536, "1.5 KB");
    try expectFileSize(allocator, 1234, "1.21 KB");
    try expectFileSize(allocator, 1024 * 1024, "1 MB");
    try expectFileSize(allocator, 1024 * 1024 * 1024 * 5 / 2, "2.5 GB");
}

//
// Formats a size and checks the text it gives.
//
fn expectFileSize(allocator: std.mem.Allocator, bytes: u64, expected: []const u8) !void {
    const text = try utils.format.formatFileSize(allocator, bytes);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

//
// The sizes list stops at TB, so a petabyte or more reads `sizes[5]`, which is undefined.
//
test "formatFileSize names the unit undefined from a petabyte up" {
    const allocator = std.testing.allocator;
    try expectFileSize(allocator, 1024 * 1024 * 1024 * 1024 * 1024, "1 undefined");
    try expectFileSize(allocator, 3 * 1024 * 1024 * 1024 * 1024 * 1024, "3 undefined");
}

test "formatFileSize keeps the unit of the size it divided, when rounding reaches the next one" {
    const allocator = std.testing.allocator;

    // A byte short of a terabyte divides to 1023.999..., which rounds to 1024, so the answer reads
    // "1024 GB" rather than the "1 TB" it is one byte short of.
    try expectFileSize(allocator, 1024 * 1024 * 1024 * 1024 - 1, "1024 GB");
}

test "numberToString writes integers as decimal text" {
    const allocator = std.testing.allocator;
    const zero = try utils.format.numberToString(allocator, @as(u32, 0));
    defer allocator.free(zero);
    try std.testing.expectEqualStrings("0", zero);
    const negative = try utils.format.numberToString(allocator, @as(i64, -1234567890123));
    defer allocator.free(negative);
    try std.testing.expectEqualStrings("-1234567890123", negative);
    const largest = try utils.format.numberToString(allocator, std.math.maxInt(u64));
    defer allocator.free(largest);
    try std.testing.expectEqualStrings("18446744073709551615", largest);
}

test "paddedNumberToString pads with zeros and never truncates" {
    const allocator = std.testing.allocator;
    const padded = try utils.format.paddedNumberToString(allocator, @as(u32, 7), 3);
    defer allocator.free(padded);
    try std.testing.expectEqualStrings("007", padded);
    const wide = try utils.format.paddedNumberToString(allocator, @as(u32, 12345), 3);
    defer allocator.free(wide);
    try std.testing.expectEqualStrings("12345", wide);
}

test "padStart pads on the left and leaves text that is already wide enough" {
    const allocator = std.testing.allocator;
    const padded = try utils.format.padStart(allocator, "42", 4, ' ');
    defer allocator.free(padded);
    try std.testing.expectEqualStrings("  42", padded);
    const wide = try utils.format.padStart(allocator, "12345", 4, ' ');
    defer allocator.free(wide);
    try std.testing.expectEqualStrings("12345", wide);
}

test "toFixed2 writes two decimals like JavaScript's toFixed(2)" {
    const allocator = std.testing.allocator;
    const onePointFive = try utils.format.toFixed2(allocator, 1.5);
    defer allocator.free(onePointFive);
    try std.testing.expectEqualStrings("1.50", onePointFive);
    const zero = try utils.format.toFixed2(allocator, 0);
    defer allocator.free(zero);
    try std.testing.expectEqualStrings("0.00", zero);
    const negative = try utils.format.toFixed2(allocator, -2.345);
    defer allocator.free(negative);
    try std.testing.expectEqualStrings("-2.35", negative);
    const twelve = try utils.format.toFixed2(allocator, 11.999);
    defer allocator.free(twelve);
    try std.testing.expectEqualStrings("12.00", twelve);
}
