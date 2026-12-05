const std = @import("std");
const color = @import("../../picocolors.zig");
const common = @import("common.zig");
const string_width = @import("../third-party/string-width.zig");
const commander = @import("../../commander.zig");
const CommonOptions = common.CommonOptions;
const S_BAR = common.S_BAR;

//
// Options of a note.
//
pub const NoteOptions = struct {
    // The streams of the note.
    common: CommonOptions = .{},

    // Formats each line of the message (color.dim when null).
    format: ?*const fn (allocator: std.mem.Allocator, line: []const u8) std.mem.Allocator.Error![]const u8 = null,
};

//
// The default line formatter (`(line) => color.dim(line)`).
//
fn defaultNoteFormatter(allocator: std.mem.Allocator, line: []const u8) std.mem.Allocator.Error![]const u8 {
    return color.dim(allocator, line);
}

//
// The JavaScript length of a text once its control sequences are stripped (`strip(text).length`).
//
fn strippedLength(allocator: std.mem.Allocator, text: []const u8) !usize {
    const stripped = try string_width.stripAnsi(allocator, text);
    defer allocator.free(stripped);
    return commander.jsLength(stripped);
}

//
// Writes a message in a box of bars, under a title.
//
pub fn note(allocator: std.mem.Allocator, io: std.Io, message: []const u8, title: []const u8, opts: NoteOptions) !void {
    const format = opts.format orelse defaultNoteFormatter;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    defer for (lines.items) |line| {
        allocator.free(line);
    };
    try lines.append(allocator, "");
    var messageLines = std.mem.splitScalar(u8, message, '\n');
    while (messageLines.next()) |line| {
        const formatted = try format(allocator, line);
        errdefer allocator.free(formatted);
        try lines.append(allocator, formatted);
    }
    try lines.append(allocator, "");
    const titleLen = try strippedLength(allocator, title);
    const output = common.resolveOutput(io, opts.common);
    var longest: usize = 0;
    for (lines.items) |line| {
        const lineLength = try strippedLength(allocator, line);
        if (lineLength > longest) {
            longest = lineLength;
        }
    }
    const len = @max(longest, titleLen) + 2;
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(allocator);
    for (lines.items, 0..) |line, index| {
        if (index > 0) {
            try msg.append(allocator, '\n');
        }
        const padding = try allocator.alloc(u8, len - try strippedLength(allocator, line));
        defer allocator.free(padding);
        @memset(padding, ' ');
        const leftBar = try color.gray(allocator, S_BAR());
        defer allocator.free(leftBar);
        const rightBar = try color.gray(allocator, S_BAR());
        defer allocator.free(rightBar);
        try msg.print(allocator, "{s}  {s}{s}{s}", .{ leftBar, line, padding, rightBar });
    }
    if (title.len > 0) {
        const resetTitle = try color.reset(allocator, title);
        defer allocator.free(resetTitle);
        try output.print("   {s}\n{s}\n", .{ resetTitle, msg.items });
    }
    else {
        try output.print("   {s}\n", .{msg.items});
    }
    try output.flush();
}
