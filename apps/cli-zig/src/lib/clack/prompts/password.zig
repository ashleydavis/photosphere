const std = @import("std");
const utils = @import("utils-zig");
const core = @import("../core/index.zig");
const color = @import("../../picocolors.zig");
const common = @import("common.zig");
const prompt_module = @import("../core/prompts/prompt.zig");
const PasswordPrompt = core.PasswordPrompt;
const Prompt = core.Prompt;
const PromptResult = core.PromptResult;
const ValidateFn = prompt_module.ValidateFn;
const CommonOptions = common.CommonOptions;
const S_BAR = common.S_BAR;
const S_BAR_END = common.S_BAR_END;
const S_PASSWORD_MASK = common.S_PASSWORD_MASK;
const symbol = common.symbol;

//
// Options of the password prompt.
//
pub const PasswordOptions = struct {
    // The streams of the prompt.
    common: CommonOptions = .{},

    // The question.
    message: []const u8,

    // The character shown for each typed character (default S_PASSWORD_MASK).
    mask: ?[]const u8 = null,

    // Validates the value on submit (returns an error message, or null when valid).
    validate: ?ValidateFn = null,
};

//
// The state of the render function of a password prompt.
//
const PasswordRender = struct {
    // The options of the prompt.
    opts: PasswordOptions,

    //
    // Renders a frame of the password prompt.
    //
    fn render(context: *anyopaque, prompt: *Prompt) anyerror!?[]const u8 {
        const self: *PasswordRender = @ptrCast(@alignCast(context));
        const passwordPrompt = prompt.kind.password;
        const allocator = prompt.allocator;
        const symbolText = try symbol(allocator, prompt.state);
        defer allocator.free(symbolText);
        const titleBar = try color.gray(allocator, S_BAR());
        defer allocator.free(titleBar);
        const title = try std.fmt.allocPrint(allocator, "{s}\n{s}  {s}\n", .{ titleBar, symbolText, self.opts.message });
        defer allocator.free(title);
        const userInput = try passwordPrompt.userInputWithCursor(allocator);
        defer allocator.free(userInput);
        const masked = try passwordPrompt.masked(allocator);
        defer allocator.free(masked);

        switch (prompt.state) {
            .@"error" => {
                var maskedText: []const u8 = "";
                var maskedTextOwned = false;
                if (masked.len > 0) {
                    maskedText = try std.fmt.allocPrint(allocator, "  {s}", .{masked});
                    maskedTextOwned = true;
                }
                defer if (maskedTextOwned) allocator.free(maskedText);
                const bar = try color.yellow(allocator, S_BAR());
                defer allocator.free(bar);
                const barEnd = try color.yellow(allocator, S_BAR_END());
                defer allocator.free(barEnd);
                const errorText = try color.yellow(allocator, prompt.@"error");
                defer allocator.free(errorText);
                return try std.fmt.allocPrint(allocator, "{s}\n{s}{s}\n{s}  {s}\n", .{ utils.js_string.trim(title), bar, maskedText, barEnd, errorText });
            },
            .submit => {
                var maskedText: []const u8 = "";
                var maskedTextOwned = false;
                if (masked.len > 0) {
                    const dimmed = try color.dim(allocator, masked);
                    defer allocator.free(dimmed);
                    maskedText = try std.fmt.allocPrint(allocator, "  {s}", .{dimmed});
                    maskedTextOwned = true;
                }
                defer if (maskedTextOwned) allocator.free(maskedText);
                const bar = try color.gray(allocator, S_BAR());
                defer allocator.free(bar);
                return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ title, bar, maskedText });
            },
            .cancel => {
                var maskedText: []const u8 = "";
                var maskedTextOwned = false;
                if (masked.len > 0) {
                    const dimmed = try color.dim(allocator, masked);
                    defer allocator.free(dimmed);
                    const struck = try color.strikethrough(allocator, dimmed);
                    defer allocator.free(struck);
                    maskedText = try std.fmt.allocPrint(allocator, "  {s}", .{struck});
                    maskedTextOwned = true;
                }
                defer if (maskedTextOwned) allocator.free(maskedText);
                var trailer: []const u8 = "";
                var trailerOwned = false;
                if (masked.len > 0) {
                    const grayBar = try color.gray(allocator, S_BAR());
                    defer allocator.free(grayBar);
                    trailer = try std.fmt.allocPrint(allocator, "\n{s}", .{grayBar});
                    trailerOwned = true;
                }
                defer if (trailerOwned) allocator.free(trailer);
                const bar = try color.gray(allocator, S_BAR());
                defer allocator.free(bar);
                return try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ title, bar, maskedText, trailer });
            },
            else => {
                const bar = try color.cyan(allocator, S_BAR());
                defer allocator.free(bar);
                const barEnd = try color.cyan(allocator, S_BAR_END());
                defer allocator.free(barEnd);
                return try std.fmt.allocPrint(allocator, "{s}{s}  {s}\n{s}\n", .{ title, bar, userInput, barEnd });
            },
        }
    }
};

//
// Asks for a secret. Returns the text (null for undefined), or cancel.
//
pub fn password(allocator: std.mem.Allocator, io: std.Io, opts: PasswordOptions) !PromptResult(?[]const u8) {
    const renderState = try allocator.create(PasswordRender);
    renderState.* = .{ .opts = opts };
    defer allocator.destroy(renderState);
    const input = common.resolveInput(io, opts.common);
    input.allocator = allocator;
    const passwordPrompt = try allocator.create(PasswordPrompt);
    defer {
        passwordPrompt.prompt.deinit();
        allocator.destroy(passwordPrompt);
    }
    passwordPrompt.init(allocator, .{
        .base = .{
            .render = .{ .context = renderState, .function = PasswordRender.render },
            .validate = opts.validate,
            .input = input,
            .output = common.resolveOutput(io, opts.common),
        },
        .mask = opts.mask orelse S_PASSWORD_MASK(),
    });
    const outcome = try passwordPrompt.run();
    return switch (outcome) {
        // The value is undefined (null) when nothing was typed.
        .submit => .{ .value = if (passwordPrompt.value) |value| try allocator.dupe(u8, value) else null },
        .cancel => .cancel,
    };
}
