const std = @import("std");
const utils = @import("utils-zig");
const core = @import("../core/index.zig");
const color = @import("../../picocolors.zig");
const common = @import("common.zig");
const prompt_module = @import("../core/prompts/prompt.zig");
const TextPrompt = core.TextPrompt;
const Prompt = core.Prompt;
const PromptResult = core.PromptResult;
const ValidateFn = prompt_module.ValidateFn;
const CommonOptions = common.CommonOptions;
const S_BAR = common.S_BAR;
const S_BAR_END = common.S_BAR_END;
const symbol = common.symbol;

//
// Options of the text prompt.
//
pub const TextOptions = struct {
    // The streams of the prompt.
    common: CommonOptions = .{},

    // The question.
    message: []const u8,

    // Text shown when the input is empty.
    placeholder: ?[]const u8 = null,

    // The value submitted when the input is empty.
    defaultValue: ?[]const u8 = null,

    // The initial text of the input.
    initialValue: ?[]const u8 = null,

    // Validates the value on submit (returns an error message, or null when valid).
    validate: ?ValidateFn = null,
};

//
// The placeholder with its first character inverted and the rest dimmed
// (`color.inverse(opts.placeholder[0]) + color.dim(opts.placeholder.slice(1))`). The first character is the first
// UTF-16 code unit, so a character outside the Basic Multilingual Plane is split into its two surrogates, and each
// lone surrogate is written as U+FFFD.
//
fn placeholderWithFirstInverted(allocator: std.mem.Allocator, placeholderText: []const u8) ![]const u8 {
    const firstLength = @min(std.unicode.utf8ByteSequenceLength(placeholderText[0]) catch 1, placeholderText.len);
    if (firstLength == 4) {
        const rest = try std.fmt.allocPrint(allocator, "\u{FFFD}{s}", .{placeholderText[4..]});
        defer allocator.free(rest);
        const inverted = try color.inverse(allocator, "\u{FFFD}");
        defer allocator.free(inverted);
        const dimmed = try color.dim(allocator, rest);
        defer allocator.free(dimmed);
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ inverted, dimmed });
    }
    const inverted = try color.inverse(allocator, placeholderText[0..firstLength]);
    defer allocator.free(inverted);
    const dimmed = try color.dim(allocator, placeholderText[firstLength..]);
    defer allocator.free(dimmed);
    return std.mem.concat(allocator, u8, &.{ inverted, dimmed });
}

//
// The state of the render function of a text prompt.
//
const TextRender = struct {
    // The options of the prompt.
    opts: TextOptions,

    //
    // Renders a frame of the text prompt.
    //
    fn render(context: *anyopaque, prompt: *Prompt) anyerror!?[]const u8 {
        const self: *TextRender = @ptrCast(@alignCast(context));
        const textPrompt = prompt.kind.text;
        const allocator = prompt.allocator;
        const symbolText = try symbol(allocator, prompt.state);
        defer allocator.free(symbolText);
        const title = try std.fmt.allocPrint(allocator, "{s}  {s}\n", .{ symbolText, self.opts.message });
        defer allocator.free(title);
        const hasPlaceholder = self.opts.placeholder != null and self.opts.placeholder.?.len > 0;
        const placeholder = if (hasPlaceholder)
            try placeholderWithFirstInverted(allocator, self.opts.placeholder.?)
        else blk: {
            const hiddenUnderscore = try color.hidden(allocator, "_");
            defer allocator.free(hiddenUnderscore);
            break :blk try color.inverse(allocator, hiddenUnderscore);
        };
        defer allocator.free(placeholder);
        const value = textPrompt.value orelse "";

        switch (prompt.state) {
            .@"error" => {
                const userInput = if (prompt.userInput.len == 0) placeholder else try textPrompt.userInputWithCursor(allocator);
                defer if (prompt.userInput.len != 0) allocator.free(userInput);
                var errorText: []const u8 = "";
                var errorTextOwned = false;
                if (prompt.@"error".len > 0) {
                    const yellowError = try color.yellow(allocator, prompt.@"error");
                    defer allocator.free(yellowError);
                    errorText = try std.fmt.allocPrint(allocator, "  {s}", .{yellowError});
                    errorTextOwned = true;
                }
                defer if (errorTextOwned) allocator.free(errorText);
                const bar = try color.yellow(allocator, S_BAR());
                defer allocator.free(bar);
                const barEnd = try color.yellow(allocator, S_BAR_END());
                defer allocator.free(barEnd);
                return try std.fmt.allocPrint(allocator, "{s}\n{s}  {s}\n{s}{s}\n", .{ utils.js_string.trim(title), bar, userInput, barEnd, errorText });
            },
            .submit => {
                var valueText: []const u8 = "";
                var valueTextOwned = false;
                if (value.len > 0) {
                    const dimmedValue = try color.dim(allocator, value);
                    defer allocator.free(dimmedValue);
                    valueText = try std.fmt.allocPrint(allocator, "  {s}", .{dimmedValue});
                    valueTextOwned = true;
                }
                defer if (valueTextOwned) allocator.free(valueText);
                const grayBar = try color.gray(allocator, S_BAR());
                defer allocator.free(grayBar);
                return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ title, grayBar, valueText });
            },
            .cancel => {
                var valueText: []const u8 = "";
                var valueTextOwned = false;
                if (value.len > 0) {
                    const dimmedValue = try color.dim(allocator, value);
                    defer allocator.free(dimmedValue);
                    const struckValue = try color.strikethrough(allocator, dimmedValue);
                    defer allocator.free(struckValue);
                    valueText = try std.fmt.allocPrint(allocator, "  {s}", .{struckValue});
                    valueTextOwned = true;
                }
                defer if (valueTextOwned) allocator.free(valueText);
                var trailer: []const u8 = "";
                var trailerOwned = false;
                if (utils.js_string.trim(value).len > 0) {
                    const grayBar = try color.gray(allocator, S_BAR());
                    defer allocator.free(grayBar);
                    trailer = try std.fmt.allocPrint(allocator, "\n{s}", .{grayBar});
                    trailerOwned = true;
                }
                defer if (trailerOwned) allocator.free(trailer);
                const grayBar = try color.gray(allocator, S_BAR());
                defer allocator.free(grayBar);
                return try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ title, grayBar, valueText, trailer });
            },
            else => {
                const userInput = if (prompt.userInput.len == 0) placeholder else try textPrompt.userInputWithCursor(allocator);
                defer if (prompt.userInput.len != 0) allocator.free(userInput);
                const cyanBar = try color.cyan(allocator, S_BAR());
                defer allocator.free(cyanBar);
                const cyanBarEnd = try color.cyan(allocator, S_BAR_END());
                defer allocator.free(cyanBarEnd);
                return try std.fmt.allocPrint(allocator, "{s}{s}  {s}\n{s}\n", .{ title, cyanBar, userInput, cyanBarEnd });
            },
        }
    }
};

//
// Asks for a line of text. Returns the text, or cancel.
//
pub fn text(allocator: std.mem.Allocator, io: std.Io, opts: TextOptions) !PromptResult([]const u8) {
    const renderState = try allocator.create(TextRender);
    renderState.* = .{ .opts = opts };
    defer allocator.destroy(renderState);
    const input = common.resolveInput(io, opts.common);
    input.allocator = allocator;
    const textPrompt = try allocator.create(TextPrompt);
    defer {
        textPrompt.prompt.deinit();
        allocator.destroy(textPrompt);
    }
    textPrompt.init(allocator, .{
        .base = .{
            .render = .{ .context = renderState, .function = TextRender.render },
            .validate = opts.validate,
            .input = input,
            .output = common.resolveOutput(io, opts.common),
        },
        .placeholder = opts.placeholder,
        .defaultValue = opts.defaultValue,
        .initialValue = opts.initialValue,
    });
    const outcome = try textPrompt.run();
    return switch (outcome) {
        .submit => .{ .value = try allocator.dupe(u8, textPrompt.value orelse "") },
        .cancel => .cancel,
    };
}
