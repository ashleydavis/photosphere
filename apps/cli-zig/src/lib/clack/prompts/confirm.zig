const std = @import("std");
const core = @import("../core/index.zig");
const color = @import("../../picocolors.zig");
const common = @import("common.zig");
const ConfirmPrompt = core.ConfirmPrompt;
const Prompt = core.Prompt;
const PromptResult = core.PromptResult;
const CommonOptions = common.CommonOptions;
const S_BAR = common.S_BAR;
const S_BAR_END = common.S_BAR_END;
const S_RADIO_ACTIVE = common.S_RADIO_ACTIVE;
const S_RADIO_INACTIVE = common.S_RADIO_INACTIVE;
const symbol = common.symbol;

//
// Options of the confirm prompt.
//
pub const ConfirmOptions = struct {
    // The streams of the prompt.
    common: CommonOptions = .{},

    // The question.
    message: []const u8,

    // The label of the "yes" choice (default "Yes").
    active: ?[]const u8 = null,

    // The label of the "no" choice (default "No").
    inactive: ?[]const u8 = null,

    // The initially selected choice (default true).
    initialValue: ?bool = null,
};

//
// The state of the render function of a confirm prompt.
//
const ConfirmRender = struct {
    // The options of the prompt.
    opts: ConfirmOptions,

    // The label of the "yes" choice.
    active: []const u8,

    // The label of the "no" choice.
    inactive: []const u8,

    //
    // Renders a frame of the confirm prompt.
    //
    fn render(context: *anyopaque, prompt: *Prompt) anyerror!?[]const u8 {
        const self: *ConfirmRender = @ptrCast(@alignCast(context));
        const confirmPrompt = prompt.kind.confirm;
        const allocator = prompt.allocator;
        const symbolText = try symbol(allocator, prompt.state);
        defer allocator.free(symbolText);
        const titleBar = try color.gray(allocator, S_BAR());
        defer allocator.free(titleBar);
        const title = try std.fmt.allocPrint(allocator, "{s}\n{s}  {s}\n", .{ titleBar, symbolText, self.opts.message });
        defer allocator.free(title);
        const value = if (confirmPrompt.value) self.active else self.inactive;

        switch (prompt.state) {
            .submit => {
                const bar = try color.gray(allocator, S_BAR());
                defer allocator.free(bar);
                const dimmedValue = try color.dim(allocator, value);
                defer allocator.free(dimmedValue);
                return try std.fmt.allocPrint(allocator, "{s}{s}  {s}", .{ title, bar, dimmedValue });
            },
            .cancel => {
                const bar = try color.gray(allocator, S_BAR());
                defer allocator.free(bar);
                const dimmedValue = try color.dim(allocator, value);
                defer allocator.free(dimmedValue);
                const struckValue = try color.strikethrough(allocator, dimmedValue);
                defer allocator.free(struckValue);
                const barEnd = try color.gray(allocator, S_BAR());
                defer allocator.free(barEnd);
                return try std.fmt.allocPrint(allocator, "{s}{s}  {s}\n{s}", .{ title, bar, struckValue, barEnd });
            },
            else => {
                const activeText = if (confirmPrompt.value) blk: {
                    const radio = try color.green(allocator, S_RADIO_ACTIVE());
                    defer allocator.free(radio);
                    break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ radio, self.active });
                } else blk: {
                    const radio = try color.dim(allocator, S_RADIO_INACTIVE());
                    defer allocator.free(radio);
                    const dimmedActive = try color.dim(allocator, self.active);
                    defer allocator.free(dimmedActive);
                    break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ radio, dimmedActive });
                };
                defer allocator.free(activeText);
                const inactiveText = if (!confirmPrompt.value) blk: {
                    const radio = try color.green(allocator, S_RADIO_ACTIVE());
                    defer allocator.free(radio);
                    break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ radio, self.inactive });
                } else blk: {
                    const radio = try color.dim(allocator, S_RADIO_INACTIVE());
                    defer allocator.free(radio);
                    const dimmedInactive = try color.dim(allocator, self.inactive);
                    defer allocator.free(dimmedInactive);
                    break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ radio, dimmedInactive });
                };
                defer allocator.free(inactiveText);
                const bar = try color.cyan(allocator, S_BAR());
                defer allocator.free(bar);
                const slash = try color.dim(allocator, "/");
                defer allocator.free(slash);
                const barEnd = try color.cyan(allocator, S_BAR_END());
                defer allocator.free(barEnd);
                return try std.fmt.allocPrint(allocator, "{s}{s}  {s} {s} {s}\n{s}\n", .{ title, bar, activeText, slash, inactiveText, barEnd });
            },
        }
    }
};

//
// Asks a yes/no question. Returns the answer, or cancel.
//
pub fn confirm(allocator: std.mem.Allocator, io: std.Io, opts: ConfirmOptions) !PromptResult(bool) {
    const renderState = try allocator.create(ConfirmRender);
    renderState.* = .{
        .opts = opts,
        .active = opts.active orelse "Yes",
        .inactive = opts.inactive orelse "No",
    };
    defer allocator.destroy(renderState);
    const input = common.resolveInput(io, opts.common);
    input.allocator = allocator;
    const confirmPrompt = try allocator.create(ConfirmPrompt);
    defer {
        confirmPrompt.prompt.deinit();
        allocator.destroy(confirmPrompt);
    }
    confirmPrompt.init(allocator, .{
        .base = .{
            .render = .{ .context = renderState, .function = ConfirmRender.render },
            .input = input,
            .output = common.resolveOutput(io, opts.common),
        },
        .active = renderState.active,
        .inactive = renderState.inactive,
        .initialValue = opts.initialValue orelse true,
    });
    const outcome = try confirmPrompt.run();
    return switch (outcome) {
        .submit => .{ .value = confirmPrompt.value },
        .cancel => .cancel,
    };
}
