const std = @import("std");
const utils = @import("utils-zig");
const core = @import("../core/index.zig");
const color = @import("../../picocolors.zig");
const common = @import("common.zig");
const multiline_core = @import("../core/prompts/multiline.zig");
const MultilinePrompt = core.MultilinePrompt;
const MultilineValidateFn = multiline_core.MultilineValidateFn;
const PromptResult = core.PromptResult;
const CommonOptions = common.CommonOptions;
const S_BAR = common.S_BAR;
const S_BAR_END = common.S_BAR_END;
const symbol = common.symbol;

//
// Options for the multiline() prompt.
//
pub const MultilineOptions = struct {
    // The streams of the prompt.
    common: CommonOptions = .{},

    //
    // Label shown above the input area.
    //
    message: []const u8,

    //
    // Optional validation run when the user presses Ctrl+D.
    // Return a string or Error to block submission and show an error.
    //
    validate: ?MultilineValidateFn = null,
};

//
// The state of the render function of a multiline prompt.
//
const MultilineRender = struct {
    // The options of the prompt.
    opts: MultilineOptions,

    //
    // Renders a frame of the multiline prompt.
    //
    fn render(context: *anyopaque, prompt: *MultilinePrompt) anyerror!?[]const u8 {
        const self: *MultilineRender = @ptrCast(@alignCast(context));
        const allocator = prompt.allocator;
        const symbolText = try symbol(allocator, prompt.state);
        defer allocator.free(symbolText);
        const title = try std.fmt.allocPrint(allocator, "{s}  {s}\n", .{ symbolText, self.opts.message });
        defer allocator.free(title);
        var allLines: std.ArrayList([]const u8) = .empty;
        defer allLines.deinit(allocator);
        try allLines.appendSlice(allocator, prompt.completedLines.items);
        try allLines.append(allocator, prompt.currentLine);

        switch (prompt.state) {
            .@"error" => {
                var linesText: std.ArrayList([]const u8) = .empty;
                defer linesText.deinit(allocator);
                defer for (linesText.items) |line| {
                    allocator.free(line);
                };
                for (allLines.items) |line| {
                    const bar = try color.yellow(allocator, S_BAR());
                    defer allocator.free(bar);
                    try linesText.append(allocator, try std.fmt.allocPrint(allocator, "{s}  {s}", .{ bar, line }));
                }
                const joined = try std.mem.join(allocator, "\n", linesText.items);
                defer allocator.free(joined);
                const barEnd = try color.yellow(allocator, S_BAR_END());
                defer allocator.free(barEnd);
                const errorText = try color.yellow(allocator, prompt.@"error");
                defer allocator.free(errorText);
                return try std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}  {s}\n", .{ utils.js_string.trim(title), joined, barEnd, errorText });
            },
            .submit => {
                var lineCount: usize = 0;
                for (allLines.items) |line| {
                    if (line.len > 0) {
                        lineCount += 1;
                    }
                }
                const summary = try std.fmt.allocPrint(allocator, "{d} line{s}", .{ lineCount, if (lineCount == 1) "" else "s" });
                defer allocator.free(summary);
                const bar = try color.gray(allocator, S_BAR());
                defer allocator.free(bar);
                const dimmedSummary = try color.dim(allocator, summary);
                defer allocator.free(dimmedSummary);
                return try std.fmt.allocPrint(allocator, "{s}{s}  {s}", .{ title, bar, dimmedSummary });
            },
            .cancel => {
                const bar = try color.gray(allocator, S_BAR());
                defer allocator.free(bar);
                return try std.mem.concat(allocator, u8, &.{ title, bar });
            },
            else => {
                var linesText: std.ArrayList([]const u8) = .empty;
                defer linesText.deinit(allocator);
                defer for (linesText.items) |line| {
                    allocator.free(line);
                };
                for (allLines.items, 0..) |line, lineIndex| {
                    const isCurrentLine = lineIndex == allLines.items.len - 1;
                    if (isCurrentLine) {
                        const before = line[0..prompt.cursorPos];
                        const at_length = if (prompt.cursorPos < line.len) std.unicode.utf8ByteSequenceLength(line[prompt.cursorPos]) catch 1 else 0;
                        const atCursor = line[prompt.cursorPos .. prompt.cursorPos + at_length];
                        const after = line[prompt.cursorPos + at_length ..];
                        const cursorChar = if (atCursor.len > 0)
                            try color.inverse(allocator, atCursor)
                        else blk: {
                            const hidden = try color.hidden(allocator, "_");
                            defer allocator.free(hidden);
                            break :blk try color.inverse(allocator, hidden);
                        };
                        defer allocator.free(cursorChar);
                        const bar = try color.cyan(allocator, S_BAR());
                        defer allocator.free(bar);
                        try linesText.append(allocator, try std.fmt.allocPrint(allocator, "{s}  {s}{s}{s}", .{ bar, before, cursorChar, after }));
                    }
                    else {
                        const bar = try color.cyan(allocator, S_BAR());
                        defer allocator.free(bar);
                        try linesText.append(allocator, try std.fmt.allocPrint(allocator, "{s}  {s}", .{ bar, line }));
                    }
                }
                const joined = try std.mem.join(allocator, "\n", linesText.items);
                defer allocator.free(joined);
                const barEnd = try color.cyan(allocator, S_BAR_END());
                defer allocator.free(barEnd);
                const submitHint = try color.dim(allocator, "Ctrl+D to submit");
                defer allocator.free(submitHint);
                return try std.fmt.allocPrint(allocator, "{s}{s}\n{s}  {s}\n", .{ title, joined, barEnd, submitHint });
            },
        }
    }
};

//
// Renders a multiline text input prompt.
// Enter adds a new line; Ctrl+D submits; Ctrl+C cancels.
//
pub fn multiline(allocator: std.mem.Allocator, io: std.Io, opts: MultilineOptions) !PromptResult([]const u8) {
    const renderState = try allocator.create(MultilineRender);
    renderState.* = .{ .opts = opts };
    defer allocator.destroy(renderState);
    const input = common.resolveInput(io, opts.common);
    input.allocator = allocator;
    const multilinePrompt = try allocator.create(MultilinePrompt);
    defer {
        multilinePrompt.deinit();
        allocator.destroy(multilinePrompt);
    }
    multilinePrompt.* = MultilinePrompt.init(allocator, .{
        .render = .{ .context = renderState, .function = MultilineRender.render },
        .validate = opts.validate,
        .input = input,
        .output = common.resolveOutput(io, opts.common),
    });
    const outcome = try multilinePrompt.prompt();
    return switch (outcome) {
        .submit => .{ .value = try multilinePrompt.getValue() },
        .cancel => .cancel,
    };
}
