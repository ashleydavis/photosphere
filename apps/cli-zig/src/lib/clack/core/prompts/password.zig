const std = @import("std");
const prompt_module = @import("prompt.zig");
const picocolors = @import("../../../picocolors.zig");
const string_width = @import("../../third-party/string-width.zig");
const Prompt = prompt_module.Prompt;
const PromptOptions = prompt_module.PromptOptions;
const PromptOutcome = prompt_module.PromptOutcome;

//
// Options of a PasswordPrompt.
//
pub const PasswordOptions = struct {
    // The options shared by every prompt.
    base: PromptOptions,

    // The character shown for each typed character.
    mask: ?[]const u8 = null,
};

//
// A text input prompt that masks what is typed.
//
pub const PasswordPrompt = struct {
    // The base prompt.
    prompt: Prompt,

    // The value (null stands for undefined).
    value: ?[]const u8,

    // The character shown for each typed character.
    _mask: []const u8,

    //
    // The cursor position in the user input.
    //
    pub fn cursor(self: *PasswordPrompt) usize {
        return self.prompt._cursor;
    }

    //
    // The text with each UTF-16 code unit replaced by the mask, one piece per code unit
    // (`text.replaceAll(/./g, mask)`): a character outside the Basic Multilingual Plane is two code units, and `.`
    // does not match a line terminator (\n, \r, U+2028, U+2029), which is kept.
    //
    fn maskedUnits(self: *PasswordPrompt, allocator: std.mem.Allocator, text: []const u8) !std.ArrayList([]const u8) {
        var pieces: std.ArrayList([]const u8) = .empty;
        errdefer pieces.deinit(allocator);
        var index: usize = 0;
        while (index < text.len) {
            const decoded = string_width.decodeAt(text, index);
            const codePoint = decoded.codePoint;
            if (codePoint == '\n' or codePoint == '\r' or codePoint == 0x2028 or codePoint == 0x2029) {
                try pieces.append(allocator, text[index .. index + decoded.length]);
            }
            else {
                try pieces.append(allocator, self._mask);
                if (codePoint > 0xFFFF) {
                    try pieces.append(allocator, self._mask);
                }
            }
            index += decoded.length;
        }
        return pieces;
    }

    //
    // The user input with every character replaced by the mask.
    //
    pub fn masked(self: *PasswordPrompt, allocator: std.mem.Allocator) ![]const u8 {
        var pieces = try self.maskedUnits(allocator, self.prompt.userInput);
        defer pieces.deinit(allocator);
        return std.mem.concat(allocator, u8, pieces.items);
    }

    //
    // The masked input with the cursor drawn. The cursor counts the UTF-16 code units of the input before it, and
    // `s2[0]` is the first code unit of the rest, which is one piece because both masks are one code unit.
    //
    pub fn userInputWithCursor(self: *PasswordPrompt, allocator: std.mem.Allocator) ![]const u8 {
        if (self.prompt.state == .submit or self.prompt.state == .cancel) {
            return self.masked(allocator);
        }
        const userInput = self.prompt.userInput;
        if (self.cursor() >= userInput.len) {
            const maskedInput = try self.masked(allocator);
            defer allocator.free(maskedInput);
            const hidden = try picocolors.hidden(allocator, "_");
            defer allocator.free(hidden);
            const inverted = try picocolors.inverse(allocator, hidden);
            defer allocator.free(inverted);
            return std.mem.concat(allocator, u8, &.{ maskedInput, inverted });
        }
        var pieces = try self.maskedUnits(allocator, userInput);
        defer pieces.deinit(allocator);
        var beforePieces = try self.maskedUnits(allocator, userInput[0..self.cursor()]);
        defer beforePieces.deinit(allocator);
        const unitsBefore = beforePieces.items.len;
        const s1 = try std.mem.concat(allocator, u8, pieces.items[0..unitsBefore]);
        defer allocator.free(s1);
        const rest = try std.mem.concat(allocator, u8, pieces.items[unitsBefore + 1 ..]);
        defer allocator.free(rest);
        const inverted = try picocolors.inverse(allocator, pieces.items[unitsBefore]);
        defer allocator.free(inverted);
        return std.mem.concat(allocator, u8, &.{ s1, inverted, rest });
    }

    //
    // Creates the prompt (the prompt must not move after init).
    //
    pub fn init(self: *PasswordPrompt, allocator: std.mem.Allocator, opts: PasswordOptions) void {
        self.* = .{
            .prompt = Prompt.init(allocator, opts.base, true, .{ .password = self }),
            .value = null,
            ._mask = opts.mask orelse "\u{2022}",
        };
    }

    //
    // Handles the 'userInput' event: the value follows the input.
    //
    pub fn onUserInput(self: *PasswordPrompt, input: []const u8) void {
        self.value = input;
    }

    //
    // Shows the prompt and waits for the input.
    //
    pub fn run(self: *PasswordPrompt) !PromptOutcome {
        return self.prompt.prompt();
    }
};
