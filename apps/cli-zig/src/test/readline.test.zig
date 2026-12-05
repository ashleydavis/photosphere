const std = @import("std");
const cli = @import("cli-zig");
const readline = cli.readline;

//
// Parses the first keypress of the bytes (treating the end as the escape timeout).
//
fn parse(allocator: std.mem.Allocator, bytes: []const u8) !readline.Keypress {
    const result = (try readline.parseKeypress(allocator, bytes, true)).?;
    return result.keypress.?;
}

//
// Frees the sequence parseKeypress allocated for a keypress.
//
fn freeKeypress(allocator: std.mem.Allocator, keypress: readline.Keypress) void {
    allocator.free(keypress.key.sequence);
}

test "parseKeypress names keys like node's emitKeypressEvents" {
    const allocator = std.testing.allocator;

    const up = try parse(allocator, "\x1b[A");
    defer freeKeypress(allocator, up);
    try std.testing.expectEqualStrings("up", up.key.name.?);
    try std.testing.expect(up.char == null);

    const ctrl_c = try parse(allocator, "\x03");
    defer freeKeypress(allocator, ctrl_c);
    try std.testing.expectEqualStrings("c", ctrl_c.key.name.?);
    try std.testing.expect(ctrl_c.key.ctrl);
    try std.testing.expectEqualStrings("\x03", ctrl_c.char.?);

    const upper = try parse(allocator, "A");
    defer freeKeypress(allocator, upper);
    try std.testing.expectEqualStrings("a", upper.key.name.?);
    try std.testing.expect(upper.key.shift);

    const return_key = try parse(allocator, "\r");
    defer freeKeypress(allocator, return_key);
    try std.testing.expectEqualStrings("return", return_key.key.name.?);
    const enter_key = try parse(allocator, "\n");
    defer freeKeypress(allocator, enter_key);
    try std.testing.expectEqualStrings("enter", enter_key.key.name.?);
    const backspace = try parse(allocator, "\x7f");
    defer freeKeypress(allocator, backspace);
    try std.testing.expectEqualStrings("backspace", backspace.key.name.?);
    const tab = try parse(allocator, "\t");
    defer freeKeypress(allocator, tab);
    try std.testing.expectEqualStrings("tab", tab.key.name.?);
    const space = try parse(allocator, " ");
    defer freeKeypress(allocator, space);
    try std.testing.expectEqualStrings("space", space.key.name.?);
    const delete = try parse(allocator, "\x1b[3~");
    defer freeKeypress(allocator, delete);
    try std.testing.expectEqualStrings("delete", delete.key.name.?);
    const home = try parse(allocator, "\x1bOH");
    defer freeKeypress(allocator, home);
    try std.testing.expectEqualStrings("home", home.key.name.?);

    const escape = try parse(allocator, "\x1b");
    defer freeKeypress(allocator, escape);
    try std.testing.expectEqualStrings("escape", escape.key.name.?);
    try std.testing.expect(escape.key.meta);

    const meta_b = try parse(allocator, "\x1bb");
    defer freeKeypress(allocator, meta_b);
    try std.testing.expectEqualStrings("b", meta_b.key.name.?);
    try std.testing.expect(meta_b.key.meta);
    try std.testing.expect(meta_b.char == null);

    const ctrl_right = try parse(allocator, "\x1b[1;5C");
    defer freeKeypress(allocator, ctrl_right);
    try std.testing.expectEqualStrings("right", ctrl_right.key.name.?);
    try std.testing.expect(ctrl_right.key.ctrl);

    const accented = try parse(allocator, "\u{e9}x");
    defer freeKeypress(allocator, accented);
    try std.testing.expect(accented.key.name == null);
    try std.testing.expectEqualStrings("\u{e9}", accented.char.?);
}

test "parseKeypress waits for the rest of an escape sequence" {
    try std.testing.expect(try readline.parseKeypress(std.testing.allocator, "\x1b[", false) == null);
    try std.testing.expect(try readline.parseKeypress(std.testing.allocator, "\x1b", false) == null);
}

test "the interface edits the line like readline" {
    const allocator = std.testing.allocator;
    var interface = readline.Interface.init(allocator);
    defer interface.deinit();
    const keys = [_][]const u8{ "a", "b", "c", "\x1b[D", "X", "\x7f", "\x1b[H", "Z", "\x1b[F", "!" };
    for (keys) |key| {
        const keypress = try parse(allocator, key);
        defer freeKeypress(allocator, keypress);
        try interface.ttyWrite(keypress.char, keypress.key);
    }
    try std.testing.expectEqualStrings("Zabc!", interface.line.items);
    try std.testing.expectEqual(@as(usize, 5), interface.cursor);

    const ctrl_w = try parse(allocator, "\x17");
    defer freeKeypress(allocator, ctrl_w);
    try interface.write("  word", null);
    try interface.ttyWrite(ctrl_w.char, ctrl_w.key);
    try std.testing.expectEqualStrings("Zabc!  ", interface.line.items);

    const ctrl_u = try parse(allocator, "\x15");
    defer freeKeypress(allocator, ctrl_u);
    try interface.ttyWrite(ctrl_u.char, ctrl_u.key);
    try std.testing.expectEqualStrings("", interface.line.items);

    try interface.write("text", null);
    const ret = try parse(allocator, "\r");
    defer freeKeypress(allocator, ret);
    try interface.ttyWrite(ret.char, ret.key);
    try std.testing.expectEqualStrings("", interface.line.items);
    try interface.write("more", null);
    const enter = try parse(allocator, "\n");
    defer freeKeypress(allocator, enter);
    try interface.ttyWrite(enter.char, enter.key);
    try std.testing.expectEqualStrings("more", interface.line.items);
    try interface.ttyWrite(enter.char, enter.key);
    try std.testing.expectEqualStrings("", interface.line.items);

    const escape = try parse(allocator, "\x1b");
    defer freeKeypress(allocator, escape);
    try interface.ttyWrite(escape.char, escape.key);
    try std.testing.expectEqualStrings("", interface.line.items);
}

test "PromptInput reads keypresses until the end of the input" {
    var reader = std.Io.Reader.fixed("a\x1b[Bz\x1b");
    var input = readline.PromptInput.init(std.testing.allocator, &reader, null);
    try std.testing.expect(!input.isTTY());
    try input.setRawMode(true);
    const first = try input.nextKeypress();
    defer freeKeypress(std.testing.allocator, first);
    try std.testing.expectEqualStrings("a", first.key.name.?);
    const second = try input.nextKeypress();
    defer freeKeypress(std.testing.allocator, second);
    try std.testing.expectEqualStrings("down", second.key.name.?);
    const third = try input.nextKeypress();
    defer freeKeypress(std.testing.allocator, third);
    try std.testing.expectEqualStrings("z", third.key.name.?);
    const fourth = try input.nextKeypress();
    defer freeKeypress(std.testing.allocator, fourth);
    try std.testing.expectEqualStrings("escape", fourth.key.name.?);
    try std.testing.expectError(error.EndOfStream, input.nextKeypress());
}

// A modifier digit of 0 is the number -1 to emitKeys (the string "0" is truthy, so `(match[3] || 1) - 1` is -1),
// which sets every modifier. The colour reset of pasted coloured text, ESC [ 0 m, is one such sequence.
test "parseKeypress reads a modifier digit of 0 as -1, as emitKeys does" {
    const allocator = std.testing.allocator;

    const colour_reset = try parse(allocator, "\x1b[0m");
    defer freeKeypress(allocator, colour_reset);
    try std.testing.expectEqualStrings("undefined", colour_reset.key.name.?);
    try std.testing.expect(colour_reset.key.ctrl);
    try std.testing.expect(colour_reset.key.meta);
    try std.testing.expect(colour_reset.key.shift);
    try std.testing.expectEqualStrings("\x1b[0m", colour_reset.key.sequence);

    const with_modifier = try parse(allocator, "\x1b[1;0A");
    defer freeKeypress(allocator, with_modifier);
    try std.testing.expect(with_modifier.key.ctrl);
    try std.testing.expect(with_modifier.key.meta);
    try std.testing.expect(with_modifier.key.shift);

    const tilde = try parse(allocator, "\x1b[3;0~");
    defer freeKeypress(allocator, tilde);
    try std.testing.expect(tilde.key.ctrl);
    try std.testing.expect(tilde.key.meta);
    try std.testing.expect(tilde.key.shift);
}

// Ctrl+D on an empty line closes the interface, as readline does (`if (this.cursor === 0 && this.line.length === 0)
// this.close()`); anywhere else it deletes the character to the right of the cursor.
test "the interface closes on ctrl-d with an empty line, as readline does" {
    const allocator = std.testing.allocator;
    var interface = readline.Interface.init(allocator);
    defer interface.deinit();

    const ctrl_d = try parse(allocator, "\x04");
    defer freeKeypress(allocator, ctrl_d);
    try interface.ttyWrite(ctrl_d.char, ctrl_d.key);
    try std.testing.expect(interface.closed);

    var typed = readline.Interface.init(allocator);
    defer typed.deinit();
    for ([_][]const u8{ "a", "b", "c", "\x1b[H" }) |key| {
        const keypress = try parse(allocator, key);
        defer freeKeypress(allocator, keypress);
        try typed.ttyWrite(keypress.char, keypress.key);
    }
    try typed.ttyWrite(ctrl_d.char, ctrl_d.key);
    try std.testing.expect(!typed.closed);
    try std.testing.expectEqualStrings("bc", typed.line.items);
}
