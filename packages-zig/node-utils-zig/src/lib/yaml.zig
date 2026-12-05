//
// YAML load and dump. The loader covers the YAML that the news feed and
// the state file use:
// block mappings and sequences, flow sequences and mappings of scalars, plain, single-quoted and double-quoted
// scalars with the core schema (null, booleans, numbers), literal and folded block scalars (| and >, which the
// dump writes for long and multi-line strings), and comments. Anchors, aliases, tags and multi-document streams are
// not supported and report a YAMLException for malformed input.
//

// TODO: anchors, aliases, tags, plain scalars over several lines and documents of more than one part throw a
// YAMLException.
const std = @import("std");
const utils = @import("utils-zig");
const errors = utils.errors;

//
// A line of the document with its indentation.
//
const Line = struct {
    // The number of leading spaces.
    indent: usize,

    // The text after the indentation, with the comment and trailing spaces removed.
    text: []const u8,

    // The 1-based line number (for error messages).
    number: usize,
};

//
// Throws the error for malformed input.
//
fn yamlError(message: []const u8, lineNumber: usize) errors.ThrownError {
    errors.recordError("YAMLException", "{s} ({d}:1)", .{ message, lineNumber });
    return error.Thrown;
}

//
// Removes a comment (` #...` or a line starting with #) that is not inside quotes, and trailing spaces.
//
fn stripComment(text: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var index: usize = 0;
    while (index < text.len) {
        const character = text[index];
        if (in_double) {
            if (character == '\\') {
                index += 2;
                continue;
            }
            if (character == '"') {
                in_double = false;
            }
        }
        else if (in_single) {
            if (character == '\'') {
                in_single = false;
            }
        }
        else if (character == '"') {
            in_double = true;
        }
        else if (character == '\'') {
            in_single = true;
        }
        else if (character == '#' and (index == 0 or text[index - 1] == ' ' or text[index - 1] == '\t')) {
            return std.mem.trimEnd(u8, text[0..index], " \t");
        }
        index += 1;
    }
    return std.mem.trimEnd(u8, text, " \t\r");
}

//
// Splits the document into the lines that have content.
//
fn splitLines(allocator: std.mem.Allocator, source: []const u8) ![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    errdefer lines.deinit(allocator);
    var iterator = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (iterator.next()) |raw_line| {
        number += 1;
        var indent: usize = 0;
        while (indent < raw_line.len and raw_line[indent] == ' ') {
            indent += 1;
        }
        const text = stripComment(raw_line[indent..]);
        if (text.len == 0) {
            continue;
        }
        if (std.mem.eql(u8, text, "---") and indent == 0 and lines.items.len == 0) {
            continue;
        }
        try lines.append(allocator, .{ .indent = indent, .text = text, .number = number });
    }
    return try lines.toOwnedSlice(allocator);
}

//
// The parser state: the lines and the position of the next line.
//
const Parser = struct {
    // Allocates the values.
    allocator: std.mem.Allocator,

    // The lines with content.
    lines: []const Line,

    // The index of the next line.
    position: usize,

    // Every line of the document, without its line break, as if it ended with one (a final line break
    // is added when there is none), so the last entry is the empty text after that break. Block scalars read these, because
    // their empty lines and `#` characters are content.
    rawLines: []const []const u8,

    //
    // The line at `index` when it is read as structure (a key, a sequence entry or a value), refusing a tab where
    // the indentation ends.
    //
    fn structuralLine(self: *Parser, index: usize) !Line {
        const line = self.lines[index];
        if (line.text[0] == '\t') {
            return yamlError("tab characters must not be used in indentation", line.number);
        }
        return line;
    }

    //
    // Reads a literal (`|`) or folded (`>`) block scalar whose header is `header` on line `lineNumber`, in a node
    // whose parent is indented `parentIndent` (-1 at the top of the document),
    // with its chomping indicators (`-`, `+`) and indentation indicator. The lines it reads are skipped.
    //
    fn parseBlockScalar(self: *Parser, header: []const u8, parentIndent: i64, lineNumber: usize) !std.json.Value {
        const folding = header[0] == '>';
        const Chomping = enum {
            clip,
            strip,
            keep,
        };
        var chomping: Chomping = .clip;
        var detectedIndent = false;
        const nodeIndent = parentIndent + 1;
        var textIndent = nodeIndent;
        var index: usize = 1;
        while (index < header.len) : (index += 1) {
            const character = header[index];
            if (character == '+' or character == '-') {
                if (chomping != .clip) {
                    return yamlError("repeat of a chomping mode identifier", lineNumber);
                }
                chomping = if (character == '+') .keep else .strip;
            }
            else if (std.ascii.isDigit(character)) {
                const width: i64 = character - '0';
                if (width == 0) {
                    return yamlError("bad explicit indentation width of a block scalar; it cannot be less than one", lineNumber);
                }
                if (detectedIndent) {
                    return yamlError("repeat of an indentation width identifier", lineNumber);
                }
                textIndent = nodeIndent + width - 1;
                detectedIndent = true;
            }
            else {
                break;
            }
        }
        // Only white space may follow the indicators (a comment was already removed).
        if (std.mem.trim(u8, header[index..], " \t").len != 0) {
            return yamlError("a line break is expected", lineNumber);
        }

        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);
        var didReadContent = false;
        var emptyLines: usize = 0;
        var atMoreIndented = false;
        var rawIndex = lineNumber;
        while (rawIndex < self.rawLines.len) {
            const raw = self.rawLines[rawIndex];
            const atEnd = rawIndex == self.rawLines.len - 1;
            var lineIndent: i64 = 0;
            var position: usize = 0;
            while ((!detectedIndent or lineIndent < textIndent) and position < raw.len and raw[position] == ' ') {
                lineIndent += 1;
                position += 1;
            }
            if (!detectedIndent and lineIndent > textIndent) {
                textIndent = lineIndent;
            }
            if (!atEnd and position == raw.len) {
                emptyLines += 1;
                rawIndex += 1;
                continue;
            }

            // End of the scalar.
            if (lineIndent < textIndent) {
                if (chomping == .keep) {
                    try result.appendNTimes(self.allocator, '\n', if (didReadContent) 1 + emptyLines else emptyLines);
                }
                else if (chomping == .clip and didReadContent) {
                    try result.append(self.allocator, '\n');
                }
                break;
            }

            const first: u8 = if (position < raw.len) raw[position] else 0;
            if (folding) {
                if (first == ' ' or first == '\t') {
                    // Lines starting with white space (more-indented lines) are not folded.
                    atMoreIndented = true;
                    try result.appendNTimes(self.allocator, '\n', if (didReadContent) 1 + emptyLines else emptyLines);
                }
                else if (atMoreIndented) {
                    atMoreIndented = false;
                    try result.appendNTimes(self.allocator, '\n', emptyLines + 1);
                }
                else if (emptyLines == 0) {
                    if (didReadContent) {
                        try result.append(self.allocator, ' ');
                    }
                }
                else {
                    try result.appendNTimes(self.allocator, '\n', emptyLines);
                }
            }
            else {
                try result.appendNTimes(self.allocator, '\n', if (didReadContent) 1 + emptyLines else emptyLines);
            }
            didReadContent = true;
            detectedIndent = true;
            emptyLines = 0;
            try result.appendSlice(self.allocator, raw[position..]);
            rawIndex += 1;
            if (atEnd) {
                break;
            }
        }

        // Skip the structural lines the scalar covered (rawIndex is the 0-based index of the line that ended it, so
        // the 1-based numbers of the lines it covered are at most rawIndex).
        while (self.position < self.lines.len and self.lines[self.position].number <= rawIndex) {
            self.position += 1;
        }
        return .{ .string = try result.toOwnedSlice(self.allocator) };
    }

    //
    // Parses a value written after a key or a sequence dash: a block scalar, or a value on one line.
    //
    fn parseValue(self: *Parser, text: []const u8, parentIndent: i64, lineNumber: usize) anyerror!std.json.Value {
        if (text[0] == '|' or text[0] == '>') {
            return self.parseBlockScalar(text, parentIndent, lineNumber);
        }
        return parseInlineValue(self.allocator, text, lineNumber);
    }

    //
    // Parses the block node whose lines are indented at least `minIndent`, starting at the next line.
    //
    fn parseBlock(self: *Parser, minIndent: usize) anyerror!std.json.Value {
        if (self.position >= self.lines.len) {
            return .null;
        }
        const line = try self.structuralLine(self.position);
        if (line.indent < minIndent) {
            return .null;
        }
        if (isSequenceEntry(line.text)) {
            return self.parseSequence(line.indent);
        }
        if (findMappingColon(line.text) != null) {
            return self.parseMapping(line.indent, null);
        }
        self.position += 1;
        return self.parseValue(line.text, @as(i64, @intCast(minIndent)) - 1, line.number);
    }

    //
    // Parses a block sequence whose entries are at `indent`.
    //
    fn parseSequence(self: *Parser, indent: usize) anyerror!std.json.Value {
        var array = std.json.Array.init(self.allocator);
        errdefer {
            var partial: std.json.Value = .{ .array = array };
            deinit(self.allocator, &partial);
        }
        while (self.position < self.lines.len) {
            const line = try self.structuralLine(self.position);
            if (line.indent != indent or !isSequenceEntry(line.text)) {
                if (line.indent > indent) {
                    return yamlError("bad indentation of a sequence entry", line.number);
                }
                break;
            }
            const rest = std.mem.trimStart(u8, line.text[1..], " ");
            if (rest.len == 0) {
                self.position += 1;
                try array.append(try self.parseBlock(indent + 1));
                continue;
            }
            const itemIndent = indent + (line.text.len - rest.len);
            if (isSequenceEntry(rest)) {
                // A nested sequence on the same line ("- - a").
                self.lines = try self.replaceCurrent(itemIndent, rest);
                try array.append(try self.parseSequence(itemIndent));
                continue;
            }
            if (findMappingColon(rest) != null) {
                self.lines = try self.replaceCurrent(itemIndent, rest);
                try array.append(try self.parseMapping(itemIndent, null));
                continue;
            }
            self.position += 1;
            try array.append(try self.parseValue(rest, @intCast(indent), line.number));
        }
        return .{ .array = array };
    }

    //
    // Replaces the current line with the text after a sequence dash (so the entry's mapping starts at itemIndent).
    //
    fn replaceCurrent(self: *Parser, itemIndent: usize, rest: []const u8) ![]const Line {
        const copy = try self.allocator.dupe(Line, self.lines);
        errdefer self.allocator.free(copy);
        copy[self.position] = .{ .indent = itemIndent, .text = rest, .number = self.lines[self.position].number };
        self.allocator.free(self.lines);
        return copy;
    }

    //
    // Parses a block mapping whose keys are at `indent`.
    //
    fn parseMapping(self: *Parser, indent: usize, initial: ?std.json.ObjectMap) anyerror!std.json.Value {
        var object: std.json.ObjectMap = initial orelse .empty;
        errdefer {
            var partial: std.json.Value = .{ .object = object };
            deinit(self.allocator, &partial);
        }
        while (self.position < self.lines.len) {
            const line = try self.structuralLine(self.position);
            if (line.indent != indent) {
                if (line.indent > indent) {
                    return yamlError("bad indentation of a mapping entry", line.number);
                }
                break;
            }
            if (isSequenceEntry(line.text)) {
                break;
            }
            const colon = findMappingColon(line.text) orelse {
                return yamlError("can not read a block mapping entry; a multiline key may not be an implicit key", line.number);
            };
            const key = try parseKey(self.allocator, std.mem.trimEnd(u8, line.text[0..colon], " "), line.number);
            errdefer self.allocator.free(key);
            const rest = std.mem.trimStart(u8, line.text[colon + 1 ..], " ");
            self.position += 1;
            var value: std.json.Value = undefined;
            if (rest.len == 0) {
                if (self.position < self.lines.len and self.lines[self.position].indent == indent and isSequenceEntry(self.lines[self.position].text)) {
                    // A sequence may be at the same indentation as its key.
                    value = try self.parseSequence(indent);
                }
                else {
                    value = try self.parseBlock(indent + 1);
                }
            }
            else {
                value = try self.parseValue(rest, @intCast(indent), line.number);
            }
            if (object.contains(key)) {
                deinit(self.allocator, &value);
                return yamlError("duplicated mapping key", line.number);
            }
            object.put(self.allocator, key, value) catch |err| {
                deinit(self.allocator, &value);
                return err;
            };
        }
        return .{ .object = object };
    }
};

//
// True when the text is a block sequence entry ("-" alone or followed by a space).
//
fn isSequenceEntry(text: []const u8) bool {
    return text.len > 0 and text[0] == '-' and (text.len == 1 or text[1] == ' ');
}

//
// Finds the colon that separates a mapping key from its value (followed by a space or the end of the line,
// outside quotes and flow collections), or null.
//
fn findMappingColon(text: []const u8) ?usize {
    if (text.len > 0 and (text[0] == '[' or text[0] == '{')) {
        return null;
    }
    var index: usize = 0;
    if (text.len > 0 and (text[0] == '"' or text[0] == '\'')) {
        const quote = text[0];
        index = 1;
        while (index < text.len) {
            if (quote == '"' and text[index] == '\\') {
                index += 2;
                continue;
            }
            if (text[index] == quote) {
                if (quote == '\'' and index + 1 < text.len and text[index + 1] == '\'') {
                    index += 2;
                    continue;
                }
                index += 1;
                break;
            }
            index += 1;
        }
    }
    while (index < text.len) {
        if (text[index] == ':' and (index + 1 == text.len or text[index + 1] == ' ')) {
            return index;
        }
        index += 1;
    }
    return null;
}

//
// Parses a mapping key (a plain or quoted scalar, used as a string).
//
fn parseKey(allocator: std.mem.Allocator, text: []const u8, lineNumber: usize) ![]const u8 {
    if (text.len > 0 and (text[0] == '"' or text[0] == '\'')) {
        const parsed = try parseQuoted(allocator, text, lineNumber);
        return parsed.value;
    }
    return try allocator.dupe(u8, text);
}

//
// A quoted scalar and the number of bytes it used.
//
const QuotedScalar = struct {
    // The unescaped value.
    value: []const u8,

    // The length of the quoted text, including the quotes.
    length: usize,
};

//
// Parses a single-quoted or double-quoted scalar at the start of the text.
//
fn parseQuoted(allocator: std.mem.Allocator, text: []const u8, lineNumber: usize) !QuotedScalar {
    const quote = text[0];
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var index: usize = 1;
    while (index < text.len) {
        const character = text[index];
        if (quote == '\'') {
            if (character == '\'') {
                if (index + 1 < text.len and text[index + 1] == '\'') {
                    try result.append(allocator, '\'');
                    index += 2;
                    continue;
                }
                return .{ .value = try result.toOwnedSlice(allocator), .length = index + 1 };
            }
            try result.append(allocator, character);
            index += 1;
            continue;
        }
        if (character == '"') {
            return .{ .value = try result.toOwnedSlice(allocator), .length = index + 1 };
        }
        if (character == '\\' and index + 1 < text.len) {
            const escaped = text[index + 1];
            index += 2;
            switch (escaped) {
                'n' => try result.append(allocator, '\n'),
                't' => try result.append(allocator, '\t'),
                'r' => try result.append(allocator, '\r'),
                '0' => try result.append(allocator, 0),
                '"' => try result.append(allocator, '"'),
                '\\' => try result.append(allocator, '\\'),
                '/' => try result.append(allocator, '/'),
                ' ' => try result.append(allocator, ' '),
                'u', 'x', 'U' => {
                    const digits: usize = switch (escaped) {
                        'x' => 2,
                        'u' => 4,
                        else => 8,
                    };
                    if (index + digits > text.len) {
                        return yamlError("expected hexadecimal character", lineNumber);
                    }
                    const codePoint = std.fmt.parseInt(u21, text[index .. index + digits], 16) catch return yamlError("expected hexadecimal character", lineNumber);
                    var buffer: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(codePoint, &buffer) catch return yamlError("expected hexadecimal character", lineNumber);
                    try result.appendSlice(allocator, buffer[0..length]);
                    index += digits;
                },
                else => return yamlError("unknown escape sequence", lineNumber),
            }
            continue;
        }
        try result.append(allocator, character);
        index += 1;
    }
    return yamlError("unexpected end of the stream within a quoted scalar", lineNumber);
}

//
// Resolves a plain scalar with the core schema (null, booleans, integers, floats, else a string).
//
fn resolvePlain(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    const nulls = [_][]const u8{ "~", "null", "Null", "NULL" };
    for (nulls) |candidate| {
        if (std.mem.eql(u8, text, candidate)) {
            return .null;
        }
    }
    const trues = [_][]const u8{ "true", "True", "TRUE" };
    for (trues) |candidate| {
        if (std.mem.eql(u8, text, candidate)) {
            return .{ .bool = true };
        }
    }
    const falses = [_][]const u8{ "false", "False", "FALSE" };
    for (falses) |candidate| {
        if (std.mem.eql(u8, text, candidate)) {
            return .{ .bool = false };
        }
    }
    if (isDecimalInteger(text)) {
        if (std.fmt.parseInt(i64, text, 10)) |integer| {
            return .{ .integer = integer };
        }
        else |_| {}
    }
    if (isFloat(text)) {
        if (std.fmt.parseFloat(f64, text)) |float| {
            return .{ .float = float };
        }
        else |_| {}
    }
    return .{ .string = try allocator.dupe(u8, text) };
}

//
// True for a decimal integer ([-+]?[0-9_]+ without underscores at the start).
//
fn isDecimalInteger(text: []const u8) bool {
    var index: usize = 0;
    if (index < text.len and (text[index] == '-' or text[index] == '+')) {
        index += 1;
    }
    if (index >= text.len) {
        return false;
    }
    while (index < text.len) {
        if (!std.ascii.isDigit(text[index])) {
            return false;
        }
        index += 1;
    }
    return true;
}

//
// True for a float ([-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?).
//
fn isFloat(text: []const u8) bool {
    var index: usize = 0;
    if (index < text.len and (text[index] == '-' or text[index] == '+')) {
        index += 1;
    }
    var digits: usize = 0;
    while (index < text.len and std.ascii.isDigit(text[index])) {
        index += 1;
        digits += 1;
    }
    if (index < text.len and text[index] == '.') {
        index += 1;
        while (index < text.len and std.ascii.isDigit(text[index])) {
            index += 1;
            digits += 1;
        }
    }
    if (digits == 0) {
        return false;
    }
    if (index < text.len and (text[index] == 'e' or text[index] == 'E')) {
        index += 1;
        if (index < text.len and (text[index] == '-' or text[index] == '+')) {
            index += 1;
        }
        var exponent_digits: usize = 0;
        while (index < text.len and std.ascii.isDigit(text[index])) {
            index += 1;
            exponent_digits += 1;
        }
        if (exponent_digits == 0) {
            return false;
        }
    }
    return index == text.len;
}

//
// Splits the items of a flow collection at top-level commas.
//
fn splitFlowItems(allocator: std.mem.Allocator, inner: []const u8) ![]const []const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(allocator);
    var depth: usize = 0;
    var start: usize = 0;
    var index: usize = 0;
    var quote: u8 = 0;
    while (index < inner.len) {
        const character = inner[index];
        if (quote != 0) {
            if (character == quote) {
                quote = 0;
            }
        }
        else if (character == '"' or character == '\'') {
            quote = character;
        }
        else if (character == '[' or character == '{') {
            depth += 1;
        }
        else if ((character == ']' or character == '}') and depth > 0) {
            depth -= 1;
        }
        else if (character == ',' and depth == 0) {
            try items.append(allocator, std.mem.trim(u8, inner[start..index], " "));
            start = index + 1;
        }
        index += 1;
    }
    const last = std.mem.trim(u8, inner[start..], " ");
    if (last.len > 0) {
        try items.append(allocator, last);
    }
    return try items.toOwnedSlice(allocator);
}

//
// Parses a value written on one line: a flow collection, a quoted scalar or a plain scalar.
//
fn parseInlineValue(allocator: std.mem.Allocator, text: []const u8, lineNumber: usize) anyerror!std.json.Value {
    // An empty item between two commas of a flow collection.
    if (text.len == 0) {
        return yamlError("expected the node content, but found ','", lineNumber);
    }
    if (text[0] == '[') {
        if (text[text.len - 1] != ']') {
            return yamlError("unexpected end of the stream within a flow collection", lineNumber);
        }
        var array = std.json.Array.init(allocator);
        errdefer {
            var partial: std.json.Value = .{ .array = array };
            deinit(allocator, &partial);
        }
        const arrayItems = try splitFlowItems(allocator, text[1 .. text.len - 1]);
        defer allocator.free(arrayItems);
        for (arrayItems) |item| {
            try array.append(try parseInlineValue(allocator, item, lineNumber));
        }
        return .{ .array = array };
    }
    if (text[0] == '{') {
        if (text[text.len - 1] != '}') {
            return yamlError("unexpected end of the stream within a flow collection", lineNumber);
        }
        var object: std.json.ObjectMap = .empty;
        errdefer {
            var partial: std.json.Value = .{ .object = object };
            deinit(allocator, &partial);
        }
        const objectItems = try splitFlowItems(allocator, text[1 .. text.len - 1]);
        defer allocator.free(objectItems);
        for (objectItems) |item| {
            if (item.len == 0) {
                return yamlError("expected the node content, but found ','", lineNumber);
            }
            const colon = findMappingColon(item) orelse {
                try object.put(allocator, try parseKey(allocator, item, lineNumber), .null);
                continue;
            };
            const key = try parseKey(allocator, std.mem.trimEnd(u8, item[0..colon], " "), lineNumber);
            errdefer allocator.free(key);
            const rest = std.mem.trimStart(u8, item[colon + 1 ..], " ");
            try object.put(allocator, key, if (rest.len == 0) .null else try parseInlineValue(allocator, rest, lineNumber));
        }
        return .{ .object = object };
    }
    if (text[0] == '"' or text[0] == '\'') {
        const quoted = try parseQuoted(allocator, text, lineNumber);
        if (quoted.length != text.len) {
            allocator.free(quoted.value);
            return yamlError("end of the stream or a document separator is expected", lineNumber);
        }
        return .{ .string = quoted.value };
    }
    if (text[0] == '|' or text[0] == '>' or text[0] == '&' or text[0] == '*' or text[0] == '!' or text[0] == '@' or text[0] == '`') {
        return yamlError("unsupported YAML construct", lineNumber);
    }
    return resolvePlain(allocator, text);
}

//
// Parses a YAML document (`yaml.load(source)`). An empty document is null.
// Values are allocated with the allocator (strings may point into source).
//
pub fn load(allocator: std.mem.Allocator, documentWithBom: []const u8) !std.json.Value {
    // js-yaml drops a byte order mark at the start of the document.
    const source = if (std.mem.startsWith(u8, documentWithBom, "\xEF\xBB\xBF")) documentWithBom[3..] else documentWithBom;
    const lines = try splitLines(allocator, source);

    var rawLines: std.ArrayList([]const u8) = .empty;
    defer rawLines.deinit(allocator);
    var rawIterator = std.mem.splitScalar(u8, source, '\n');
    while (rawIterator.next()) |rawLine| {
        try rawLines.append(allocator, std.mem.trimEnd(u8, rawLine, "\r"));
    }
    if (source.len > 0 and source[source.len - 1] != '\n') {
        // A line break is added to a document that does not end with one.
        try rawLines.append(allocator, "");
    }

    var parser: Parser = .{ .allocator = allocator, .lines = lines, .position = 0, .rawLines = rawLines.items };
    defer allocator.free(parser.lines);
    if (lines.len == 0) {
        return .null;
    }
    var value = try parser.parseBlock(0);
    errdefer deinit(allocator, &value);
    if (parser.position < parser.lines.len) {
        return yamlError("end of the stream or a document separator is expected", parser.lines[parser.position].number);
    }
    return value;
}

//
// Frees a value load parsed: its objects, arrays, keys and strings. Every string of a loaded value is copied, so this
// frees the whole value. Do not call it on a value built from string literals, whose strings belong to the code that
// wrote them.
//
pub fn deinit(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .string => |text| allocator.free(text),
        .array => |*array| {
            for (array.items) |*item| {
                deinit(allocator, item);
            }
            array.deinit();
        },
        .object => |*object| {
            for (object.keys(), object.values()) |key, *item| {
                allocator.free(key);
                deinit(allocator, item);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}

//
// The dumper: indent 2, lineWidth 80, flowLevel -1, single quotes, compatibility mode on, no sorting, no
// replacer, for the values a JSON value can hold. Strings are handled as UTF-16 code units, so widths and
// positions match the YAML that is already on disk.
// (Anchors for an object that appears twice in the input (`&ref_0`) cannot happen here, because a
// std.json.Value is a tree.)
//

//
// The number of spaces per indentation level (state.indent).
//
const DUMP_INDENT: usize = 2;

//
// The preferred line width (state.lineWidth).
//
const DUMP_LINE_WIDTH: usize = 80;

//
// The strings YAML 1.1 read as booleans, which the dumper quotes.
//
const DEPRECATED_BOOLEANS_SYNTAX = [_][]const u8{ "y", "Y", "yes", "Yes", "YES", "on", "On", "ON", "n", "N", "no", "No", "NO", "off", "Off", "OFF" };

//
// The scalar styles of chooseScalarStyle.
//
const ScalarStyle = enum {
    // Written as it is.
    plain,

    // Written in single quotes.
    single,

    // Written as a literal block scalar (|).
    literal,

    // Written as a folded block scalar (>).
    folded,

    // Written in double quotes with escapes.
    double,
};

//
// A string as UTF-16 code units.
//
const Utf16 = []const u16;

//
// Growing UTF-16 output.
//
const Utf16Builder = std.ArrayList(u16);

//
// Appends ASCII text to UTF-16 output.
//
fn appendAscii(allocator: std.mem.Allocator, builder: *Utf16Builder, text: []const u8) !void {
    for (text) |character| {
        try builder.append(allocator, character);
    }
}

//
// Appends `count` spaces (common.repeat(' ', count)).
//
fn appendSpaces(allocator: std.mem.Allocator, builder: *Utf16Builder, count: usize) !void {
    var index: usize = 0;
    while (index < count) {
        try builder.append(allocator, ' ');
        index += 1;
    }
}

//
// True when the ASCII text equals the UTF-16 string.
//
fn utf16EqualsAscii(string: Utf16, text: []const u8) bool {
    if (string.len != text.len) {
        return false;
    }
    for (string, text) |unit, character| {
        if (unit != character) {
            return false;
        }
    }
    return true;
}

//
// Same as 'string'.codePointAt(pos).
//
fn codePointAt(string: Utf16, position: usize) u21 {
    const first = string[position];
    if (first >= 0xD800 and first <= 0xDBFF and position + 1 < string.len) {
        const second = string[position + 1];
        if (second >= 0xDC00 and second <= 0xDFFF) {
            return @intCast((@as(u32, first) - 0xD800) * 0x400 + second - 0xDC00 + 0x10000);
        }
    }
    return first;
}

//
// [33] s-white ::= s-space | s-tab
//
fn isWhitespace(character: u21) bool {
    return character == ' ' or character == '\t';
}

//
// Returns true if the character can be printed without escaping.
//
fn isPrintable(character: u21) bool {
    return (0x00020 <= character and character <= 0x00007E) or
        ((0x000A1 <= character and character <= 0x00D7FF) and character != 0x2028 and character != 0x2029) or
        ((0x0E000 <= character and character <= 0x00FFFD) and character != 0xFEFF) or
        (0x10000 <= character and character <= 0x10FFFF);
}

//
// ns-char ::= c-printable - b-line-feed - b-carriage-return - c-byte-order-mark
//
fn isNsCharOrWhitespace(character: u21) bool {
    return isPrintable(character) and character != 0xFEFF and character != '\r' and character != '\n';
}

//
// [130] ns-plain-char(c): whether the character can be in a plain scalar after `previous`.
//
fn isPlainSafe(character: u21, previous: ?u21, inblock: bool) bool {
    const characterIsNsCharOrWhitespace = isNsCharOrWhitespace(character);
    const characterIsNsChar = characterIsNsCharOrWhitespace and !isWhitespace(character);
    const previousIsColon = previous != null and previous.? == ':';
    const safe = if (inblock)
        characterIsNsCharOrWhitespace
    else
        characterIsNsCharOrWhitespace and character != ',' and character != '[' and character != ']' and character != '{' and character != '}';
    return (safe and character != '#' and !(previousIsColon and !characterIsNsChar)) or
        (previous != null and isNsCharOrWhitespace(previous.?) and !isWhitespace(previous.?) and character == '#') or
        (previousIsColon and characterIsNsChar);
}

//
// Simplified test for values allowed as the first character in plain style.
//
fn isPlainSafeFirst(character: u21) bool {
    if (!isPrintable(character) or character == 0xFEFF or isWhitespace(character)) {
        return false;
    }
    return std.mem.indexOfScalar(u8, "-?:,[]{}#&*!|=>'\"%@`", if (character < 0x80) @intCast(character) else 0) == null;
}

//
// Simplified test for values allowed as the last character in plain style.
//
fn isPlainSafeLast(character: u21) bool {
    return !isWhitespace(character) and character != ':';
}

//
// Determines whether block indentation indicator is required (/^\n* /).
//
fn needIndentIndicator(string: Utf16) bool {
    var index: usize = 0;
    while (index < string.len and string[index] == '\n') {
        index += 1;
    }
    return index < string.len and string[index] == ' ';
}

//
// True for a string that resolves as null.
//
fn resolvesAsNull(string: Utf16) bool {
    return string.len == 0 or utf16EqualsAscii(string, "~") or utf16EqualsAscii(string, "null") or
        utf16EqualsAscii(string, "Null") or utf16EqualsAscii(string, "NULL");
}

//
// True for a string that resolves as a boolean.
//
fn resolvesAsBool(string: Utf16) bool {
    const candidates = [_][]const u8{ "true", "True", "TRUE", "false", "False", "FALSE" };
    for (candidates) |candidate| {
        if (utf16EqualsAscii(string, candidate)) {
            return true;
        }
    }
    return false;
}

//
// True for a digit of the given base (isHexCode, isOctCode, isDecCode).
//
fn isDigitOfBase(unit: u16, base: u8) bool {
    if (unit > 0x7f) {
        return false;
    }
    const character: u8 = @intCast(unit);
    return switch (base) {
        2 => character == '0' or character == '1',
        8 => character >= '0' and character <= '7',
        10 => character >= '0' and character <= '9',
        else => std.ascii.isHex(character),
    };
}

//
// True for a string that resolves as an integer.
//
fn resolvesAsInteger(string: Utf16) bool {
    const max = string.len;
    if (max == 0) {
        return false;
    }
    var index: usize = 0;
    var character: u16 = string[index];

    // sign
    if (character == '-' or character == '+') {
        index += 1;
        character = if (index < max) string[index] else 0;
    }

    if (character == '0') {
        // 0
        if (index + 1 == max) {
            return true;
        }
        index += 1;
        character = string[index];

        // base 2, base 8, base 16
        const base: u8 = switch (character) {
            'b' => 2,
            'x' => 16,
            'o' => 8,
            else => 0,
        };
        if (base != 0) {
            index += 1;
            var hasDigits = false;
            while (index < max) {
                character = string[index];
                index += 1;
                if (character == '_') {
                    continue;
                }
                if (!isDigitOfBase(character, base)) {
                    return false;
                }
                hasDigits = true;
            }
            return hasDigits and character != '_';
        }
    }

    // base 10 (except 0)

    // value should not start with `_`;
    if (character == '_') {
        return false;
    }

    var hasDigits = false;
    while (index < max) {
        character = string[index];
        index += 1;
        if (character == '_') {
            continue;
        }
        if (!isDigitOfBase(character, 10)) {
            return false;
        }
        hasDigits = true;
    }

    // Should have digits and should not end with `_`
    return hasDigits and character != '_';
}

//
// A cursor over a UTF-16 string for the regular expressions below.
//
const Cursor = struct {
    // The string.
    string: Utf16,

    // The position of the next unit.
    position: usize,

    //
    // Consumes the unit when it is one of the ASCII characters.
    //
    fn accept(self: *Cursor, characters: []const u8) bool {
        if (self.position < self.string.len and self.string[self.position] < 0x80 and std.mem.indexOfScalar(u8, characters, @intCast(self.string[self.position])) != null) {
            self.position += 1;
            return true;
        }
        return false;
    }

    //
    // Consumes the ASCII text when it is next.
    //
    fn acceptText(self: *Cursor, text: []const u8) bool {
        if (self.position + text.len <= self.string.len and utf16EqualsAscii(self.string[self.position .. self.position + text.len], text)) {
            self.position += text.len;
            return true;
        }
        return false;
    }

    //
    // Consumes as many of the characters as there are, returning how many.
    //
    fn acceptMany(self: *Cursor, characters: []const u8) usize {
        var count: usize = 0;
        while (self.accept(characters)) {
            count += 1;
        }
        return count;
    }

    //
    // True when the whole string has been consumed.
    //
    fn atEnd(self: *const Cursor) bool {
        return self.position == self.string.len;
    }
};

//
// The digits of YAML_FLOAT_PATTERN and the timestamp patterns.
//
const DIGITS = "0123456789";

//
// True for a string that resolves as a float.
//
fn resolvesAsFloat(string: Utf16) bool {
    if (string.len == 0 or string[string.len - 1] == '_') {
        return false;
    }

    // [-+]?(?:[0-9][0-9_]*)(?:\.[0-9_]*)?(?:[eE][-+]?[0-9]+)?
    var cursor: Cursor = .{ .string = string, .position = 0 };
    _ = cursor.accept("-+");
    if (cursor.accept(DIGITS)) {
        _ = cursor.acceptMany(DIGITS ++ "_");
        if (cursor.accept(".")) {
            _ = cursor.acceptMany(DIGITS ++ "_");
        }
        if (acceptExponent(&cursor) and cursor.atEnd()) {
            return true;
        }
    }

    // \.[0-9_]+(?:[eE][-+]?[0-9]+)?
    cursor = .{ .string = string, .position = 0 };
    if (cursor.accept(".") and cursor.acceptMany(DIGITS ++ "_") > 0 and acceptExponent(&cursor) and cursor.atEnd()) {
        return true;
    }

    // [-+]?\.(?:inf|Inf|INF)
    cursor = .{ .string = string, .position = 0 };
    _ = cursor.accept("-+");
    if (cursor.acceptText(".inf") or cursor.acceptText(".Inf") or cursor.acceptText(".INF")) {
        if (cursor.atEnd()) {
            return true;
        }
    }

    // \.(?:nan|NaN|NAN)
    return utf16EqualsAscii(string, ".nan") or utf16EqualsAscii(string, ".NaN") or utf16EqualsAscii(string, ".NAN");
}

//
// Consumes an optional exponent ([eE][-+]?[0-9]+); false when an exponent is started but has no digits.
//
fn acceptExponent(cursor: *Cursor) bool {
    const start = cursor.position;
    if (!cursor.accept("eE")) {
        return true;
    }
    _ = cursor.accept("-+");
    if (cursor.acceptMany(DIGITS) == 0) {
        cursor.position = start;
        return false;
    }
    return true;
}

//
// Consumes between min and max digits.
//
fn acceptDigits(cursor: *Cursor, min: usize, max: usize) bool {
    var count: usize = 0;
    while (count < max and cursor.accept(DIGITS)) {
        count += 1;
    }
    return count >= min;
}

//
// True for a string that resolves as a timestamp.
//
fn resolvesAsTimestamp(string: Utf16) bool {
    // ^[0-9]{4}-[0-9]{2}-[0-9]{2}$
    var cursor: Cursor = .{ .string = string, .position = 0 };
    if (acceptDigits(&cursor, 4, 4) and cursor.accept("-") and acceptDigits(&cursor, 2, 2) and cursor.accept("-") and acceptDigits(&cursor, 2, 2) and cursor.atEnd()) {
        return true;
    }

    cursor = .{ .string = string, .position = 0 };
    if (!(acceptDigits(&cursor, 4, 4) and cursor.accept("-") and acceptDigits(&cursor, 1, 2) and cursor.accept("-") and acceptDigits(&cursor, 1, 2))) {
        return false;
    }
    // (?:[Tt]|[ \t]+)
    if (!cursor.accept("Tt") and cursor.acceptMany(" \t") == 0) {
        return false;
    }
    // hour:minute:second
    if (!(acceptDigits(&cursor, 1, 2) and cursor.accept(":") and acceptDigits(&cursor, 2, 2) and cursor.accept(":") and acceptDigits(&cursor, 2, 2))) {
        return false;
    }
    // (?:\.([0-9]*))?
    if (cursor.accept(".")) {
        _ = cursor.acceptMany(DIGITS);
    }
    if (cursor.atEnd()) {
        return true;
    }
    // (?:[ \t]*(Z|([-+])([0-9][0-9]?)(?::([0-9][0-9]))?))?$
    _ = cursor.acceptMany(" \t");
    if (cursor.accept("Z")) {
        return cursor.atEnd();
    }
    if (!cursor.accept("-+") or !acceptDigits(&cursor, 1, 2)) {
        return false;
    }
    if (cursor.accept(":") and !acceptDigits(&cursor, 2, 2)) {
        return false;
    }
    return cursor.atEnd();
}

//
// Whether the string would read back as another type (testImplicitResolving over the default schema's
// implicit types: null, bool, int, float, timestamp and merge).
//
fn testImplicitResolving(string: Utf16) bool {
    return resolvesAsNull(string) or resolvesAsBool(string) or resolvesAsInteger(string) or resolvesAsFloat(string) or
        resolvesAsTimestamp(string) or utf16EqualsAscii(string, "<<");
}

//
// True for DEPRECATED_BASE60_SYNTAX (/^[-+]?[0-9_]+(?::[0-9_]+)+(?:\.[0-9_]*)?$/).
//
fn isDeprecatedBase60(string: Utf16) bool {
    var cursor: Cursor = .{ .string = string, .position = 0 };
    _ = cursor.accept("-+");
    if (cursor.acceptMany(DIGITS ++ "_") == 0) {
        return false;
    }
    var groups: usize = 0;
    while (cursor.accept(":")) {
        if (cursor.acceptMany(DIGITS ++ "_") == 0) {
            return false;
        }
        groups += 1;
    }
    if (groups == 0) {
        return false;
    }
    if (cursor.accept(".")) {
        _ = cursor.acceptMany(DIGITS ++ "_");
    }
    return cursor.atEnd();
}

//
// Determines which scalar styles are possible and returns the preferred style (quoting type single, no forced
// quotes).
//
fn chooseScalarStyle(string: Utf16, singleLineOnly: bool, indentPerLevel: usize, lineWidth: usize, inblock: bool) ScalarStyle {
    var index: usize = 0;
    var character: u21 = 0;
    var previousCharacter: ?u21 = null;
    var hasLineBreak = false;
    var hasFoldableLine = false;
    var previousLineBreak: isize = -1;
    var plain = isPlainSafeFirst(codePointAt(string, 0)) and isPlainSafeLast(codePointAt(string, string.len - 1));

    if (singleLineOnly) {
        // Case: no block styles.
        // Check for disallowed characters to rule out plain and single.
        while (index < string.len) {
            character = codePointAt(string, index);
            if (!isPrintable(character)) {
                return .double;
            }
            plain = plain and isPlainSafe(character, previousCharacter, inblock);
            previousCharacter = character;
            index += if (character >= 0x10000) 2 else 1;
        }
    }
    else {
        // Case: block styles permitted.
        while (index < string.len) {
            character = codePointAt(string, index);
            if (character == '\n') {
                hasLineBreak = true;
                // Check if any line can be folded.
                hasFoldableLine = hasFoldableLine or
                    // Foldable line = too long, and not more-indented.
                    (@as(isize, @intCast(index)) - previousLineBreak - 1 > @as(isize, @intCast(lineWidth)) and
                        string[@intCast(previousLineBreak + 1)] != ' ');
                previousLineBreak = @intCast(index);
            }
            else if (!isPrintable(character)) {
                return .double;
            }
            plain = plain and isPlainSafe(character, previousCharacter, inblock);
            previousCharacter = character;
            index += if (character >= 0x10000) 2 else 1;
        }
        // in case the end is missing a \n
        hasFoldableLine = hasFoldableLine or
            (@as(isize, @intCast(index)) - previousLineBreak - 1 > @as(isize, @intCast(lineWidth)) and
                string[@intCast(previousLineBreak + 1)] != ' ');
    }
    // Although every style can represent \n without escaping, prefer block styles
    // for multiline, since they're more readable and they don't add empty lines.
    // Also prefer folding a super-long line.
    if (!hasLineBreak and !hasFoldableLine) {
        // Strings interpretable as another type have to be quoted;
        // e.g. the string 'true' vs. the boolean true.
        if (plain and !testImplicitResolving(string)) {
            return .plain;
        }
        return .single;
    }
    // Edge case: block indentation indicator can only have one digit.
    if (indentPerLevel > 9 and needIndentIndicator(string)) {
        return .double;
    }
    // At this point we know block styles are valid.
    // Prefer literal style unless we want to fold.
    return if (hasFoldableLine) .folded else .literal;
}

//
// The header of a block scalar: the indentation indicator when needed and the chomping indicator.
//
fn blockHeader(allocator: std.mem.Allocator, builder: *Utf16Builder, string: Utf16, indentPerLevel: usize) !void {
    if (needIndentIndicator(string)) {
        try builder.append(allocator, @intCast('0' + indentPerLevel));
    }

    // note the special case: the string '\n' counts as a "trailing" empty line.
    const clip = string[string.len - 1] == '\n';
    const keep = clip and ((string.len >= 2 and string[string.len - 2] == '\n') or string.len == 1);
    if (keep) {
        try builder.append(allocator, '+');
    }
    else if (!clip) {
        try builder.append(allocator, '-');
    }
    try builder.append(allocator, '\n');
}

//
// Indents every line in a string. Empty lines (\n only) are not indented.
//
fn indentString(allocator: std.mem.Allocator, string: Utf16, spaces: usize) !Utf16 {
    var result: Utf16Builder = .empty;
    var position: usize = 0;
    while (position < string.len) {
        const next = std.mem.indexOfScalarPos(u16, string, position, '\n');
        var line: Utf16 = undefined;
        if (next) |lineFeed| {
            line = string[position .. lineFeed + 1];
            position = lineFeed + 1;
        }
        else {
            line = string[position..];
            position = string.len;
        }
        if (line.len > 0 and !(line.len == 1 and line[0] == '\n')) {
            try appendSpaces(allocator, &result, spaces);
        }
        try result.appendSlice(allocator, line);
    }
    return try result.toOwnedSlice(allocator);
}

//
// Drops the last line feed of a block scalar (the dumper adds its own).
//
fn dropEndingNewline(string: Utf16) Utf16 {
    if (string.len > 0 and string[string.len - 1] == '\n') {
        return string[0 .. string.len - 1];
    }
    return string;
}

//
// Greedy line breaking: picks the longest line under the limit each time, otherwise settles for the shortest
// line over the limit. More-indented lines cannot be folded.
//
fn foldLine(allocator: std.mem.Allocator, line: Utf16, width: usize) !Utf16 {
    if (line.len == 0 or line[0] == ' ') {
        return try allocator.dupe(u16, line);
    }

    var start: usize = 0;
    var current: usize = 0;
    var result: Utf16Builder = .empty;
    defer result.deinit(allocator);

    // Since a more-indented line adds a \n, breaks can't be followed by a space (/ [^ ]/g).
    var searchFrom: usize = 0;
    while (searchFrom + 1 < line.len) {
        if (line[searchFrom] != ' ' or line[searchFrom + 1] == ' ') {
            searchFrom += 1;
            continue;
        }
        const next = searchFrom;
        searchFrom += 2;
        // maintain invariant: curr - start <= width
        if (next - start > width) {
            const end = if (current > start) current else next;
            try result.append(allocator, '\n');
            try result.appendSlice(allocator, line[start..end]);
            // skip the space that was output as \n
            start = end + 1;
        }
        current = next;
    }

    // By the invariants, start <= length-1, so there is something left over.
    try result.append(allocator, '\n');
    // Insert a break if the remainder is too long and there is a break available.
    if (line.len - start > width and current > start) {
        try result.appendSlice(allocator, line[start..current]);
        try result.append(allocator, '\n');
        try result.appendSlice(allocator, line[current + 1 ..]);
    }
    else {
        try result.appendSlice(allocator, line[start..]);
    }

    // Drop the extra \n joiner, copying the rest into a slice of its own.
    return try allocator.dupe(u16, result.items[1..]);
}

//
// Folds a string for the folded style: consecutive line feeds are kept apart from the lines around them.
//
fn foldString(allocator: std.mem.Allocator, string: Utf16, width: usize) !Utf16 {
    var result: Utf16Builder = .empty;

    // first line (possibly an empty line)
    const firstLineFeed = std.mem.indexOfScalar(u16, string, '\n') orelse string.len;
    const firstFolded = try foldLine(allocator, string[0..firstLineFeed], width);
    defer allocator.free(firstFolded);
    try result.appendSlice(allocator, firstFolded);

    // If we haven't reached the first content line yet, don't add an extra \n.
    var previousMoreIndented = string[0] == '\n' or string[0] == ' ';

    // rest of the lines (/(\n+)([^\n]*)/g)
    var position = firstLineFeed;
    while (position < string.len) {
        const prefixStart = position;
        while (position < string.len and string[position] == '\n') {
            position += 1;
        }
        const prefix = string[prefixStart..position];
        const lineStart = position;
        while (position < string.len and string[position] != '\n') {
            position += 1;
        }
        const line = string[lineStart..position];
        const moreIndented = line.len > 0 and line[0] == ' ';
        try result.appendSlice(allocator, prefix);
        if (!previousMoreIndented and !moreIndented and line.len > 0) {
            try result.append(allocator, '\n');
        }
        const foldedLine = try foldLine(allocator, line, width);
        defer allocator.free(foldedLine);
        try result.appendSlice(allocator, foldedLine);
        previousMoreIndented = moreIndented;
    }

    return try result.toOwnedSlice(allocator);
}

//
// Escapes a double-quoted string.
//
fn escapeString(allocator: std.mem.Allocator, builder: *Utf16Builder, string: Utf16) !void {
    var index: usize = 0;
    while (index < string.len) {
        const character = codePointAt(string, index);
        const escapeSequence: ?[]const u8 = switch (character) {
            0x00 => "\\0",
            0x07 => "\\a",
            0x08 => "\\b",
            0x09 => "\\t",
            0x0A => "\\n",
            0x0B => "\\v",
            0x0C => "\\f",
            0x0D => "\\r",
            0x1B => "\\e",
            0x22 => "\\\"",
            0x5C => "\\\\",
            0x85 => "\\N",
            0xA0 => "\\_",
            0x2028 => "\\L",
            0x2029 => "\\P",
            else => null,
        };
        if (escapeSequence == null and isPrintable(character)) {
            try builder.append(allocator, string[index]);
            if (character >= 0x10000) {
                try builder.append(allocator, string[index + 1]);
            }
        }
        else if (escapeSequence) |sequence| {
            try appendAscii(allocator, builder, sequence);
        }
        else {
            // encodeHex
            var buffer: [16]u8 = undefined;
            const encoded = if (character <= 0xFF)
                try std.fmt.bufPrint(&buffer, "\\x{X:0>2}", .{character})
            else if (character <= 0xFFFF)
                try std.fmt.bufPrint(&buffer, "\\u{X:0>4}", .{character})
            else
                try std.fmt.bufPrint(&buffer, "\\U{X:0>8}", .{character});
            try appendAscii(allocator, builder, encoded);
        }
        index += if (character >= 0x10000) 2 else 1;
    }
}

//
// Writes a string scalar (writeScalar).
//
fn writeScalar(allocator: std.mem.Allocator, string: Utf16, level: usize, iskey: bool, inblock: bool) !Utf16 {
    var builder: Utf16Builder = .empty;
    if (string.len == 0) {
        try appendAscii(allocator, &builder, "''");
        return try builder.toOwnedSlice(allocator);
    }
    for (DEPRECATED_BOOLEANS_SYNTAX) |deprecated| {
        if (utf16EqualsAscii(string, deprecated)) {
            try builder.append(allocator, '\'');
            try builder.appendSlice(allocator, string);
            try builder.append(allocator, '\'');
            return try builder.toOwnedSlice(allocator);
        }
    }
    if (isDeprecatedBase60(string)) {
        try builder.append(allocator, '\'');
        try builder.appendSlice(allocator, string);
        try builder.append(allocator, '\'');
        return try builder.toOwnedSlice(allocator);
    }

    const indent = DUMP_INDENT * @max(1, level); // no 0-indent scalars
    // As indentation gets deeper, let the width decrease monotonically
    // to the lower bound min(state.lineWidth, 40).
    const lineWidth = @max(@min(DUMP_LINE_WIDTH, 40), DUMP_LINE_WIDTH -| indent);

    // Without knowing if keys are implicit/explicit, assume implicit for safety.
    const singleLineOnly = iskey;

    switch (chooseScalarStyle(string, singleLineOnly, DUMP_INDENT, lineWidth, inblock)) {
        .plain => try builder.appendSlice(allocator, string),
        .single => {
            try builder.append(allocator, '\'');
            for (string) |unit| {
                if (unit == '\'') {
                    try appendAscii(allocator, &builder, "''");
                }
                else {
                    try builder.append(allocator, unit);
                }
            }
            try builder.append(allocator, '\'');
        },
        .literal => {
            try builder.append(allocator, '|');
            try blockHeader(allocator, &builder, string, DUMP_INDENT);

            const indented = try indentString(allocator, string, indent);
            defer allocator.free(indented);
            try builder.appendSlice(allocator, dropEndingNewline(indented));
        },
        .folded => {
            try builder.append(allocator, '>');
            try blockHeader(allocator, &builder, string, DUMP_INDENT);

            const folded = try foldString(allocator, string, lineWidth);
            defer allocator.free(folded);
            const indented = try indentString(allocator, folded, indent);
            defer allocator.free(indented);
            try builder.appendSlice(allocator, dropEndingNewline(indented));
        },
        .double => {
            try builder.append(allocator, '"');
            try escapeString(allocator, &builder, string);
            try builder.append(allocator, '"');
        },
    }
    return try builder.toOwnedSlice(allocator);
}

//
// Appends generateNextLine(state, level): a line feed and the indentation of the level.
//
fn appendNextLine(allocator: std.mem.Allocator, builder: *Utf16Builder, level: usize) !void {
    try builder.append(allocator, '\n');
    try appendSpaces(allocator, builder, DUMP_INDENT * level);
}

//
// Writes a block sequence (writeBlockSequence).
//
fn writeBlockSequence(allocator: std.mem.Allocator, level: usize, array: std.json.Array, compact: bool) anyerror!Utf16 {
    var result: Utf16Builder = .empty;
    for (array.items) |value| {
        const dumped = try writeNode(allocator, level + 1, value, true, true, false);
        defer allocator.free(dumped);
        if (!compact or result.items.len > 0) {
            try appendNextLine(allocator, &result, level);
        }
        if (dumped.len > 0 and dumped[0] == '\n') {
            try result.append(allocator, '-');
        }
        else {
            try appendAscii(allocator, &result, "- ");
        }
        try result.appendSlice(allocator, dumped);
    }
    return try result.toOwnedSlice(allocator);
}

//
// The array index a key names (a canonical decimal below 2^32 - 1), or null.
//
fn arrayIndexOf(key: []const u8) ?u32 {
    if (key.len == 0 or (key.len > 1 and key[0] == '0')) {
        return null;
    }
    const index = std.fmt.parseInt(u32, key, 10) catch {
        return null;
    };
    if (index == std.math.maxInt(u32)) {
        return null;
    }
    return index;
}

//
// Orders array index keys by their index before the other keys.
//
fn keyOrderLessThan(context: void, left: []const u8, right: []const u8) bool {
    _ = context;
    const leftIndex = arrayIndexOf(left) orelse {
        return false;
    };
    const rightIndex = arrayIndexOf(right) orelse {
        return true;
    };
    return leftIndex < rightIndex;
}

//
// Writes a block mapping (writeBlockMapping). The keys are taken in the order Object.keys gives them.
//
fn writeBlockMapping(allocator: std.mem.Allocator, level: usize, object: std.json.ObjectMap, compact: bool) anyerror!Utf16 {
    var result: Utf16Builder = .empty;
    const objectKeyList = try allocator.dupe([]const u8, object.keys());
    defer allocator.free(objectKeyList);
    std.sort.insertion([]const u8, objectKeyList, {}, keyOrderLessThan);
    for (objectKeyList) |objectKey| {
        const entry = .{ .key_ptr = &objectKey, .value_ptr = object.getPtr(objectKey).? };
        var pair: Utf16Builder = .empty;
        defer pair.deinit(allocator);
        if (!compact or result.items.len > 0) {
            try appendNextLine(allocator, &pair, level);
        }

        const dumpedKey = try writeNode(allocator, level + 1, .{ .string = entry.key_ptr.* }, true, true, true);
        defer allocator.free(dumpedKey);
        const explicitPair = dumpedKey.len > 1024;
        if (explicitPair) {
            if (dumpedKey.len > 0 and dumpedKey[0] == '\n') {
                try pair.append(allocator, '?');
            }
            else {
                try appendAscii(allocator, &pair, "? ");
            }
        }
        try pair.appendSlice(allocator, dumpedKey);
        if (explicitPair) {
            try appendNextLine(allocator, &pair, level);
        }

        const dumpedValue = try writeNode(allocator, level + 1, entry.value_ptr.*, true, explicitPair, false);
        defer allocator.free(dumpedValue);
        if (dumpedValue.len > 0 and dumpedValue[0] == '\n') {
            try pair.append(allocator, ':');
        }
        else {
            try appendAscii(allocator, &pair, ": ");
        }
        try pair.appendSlice(allocator, dumpedValue);

        // Both key and value are valid.
        try result.appendSlice(allocator, pair.items);
    }
    return try result.toOwnedSlice(allocator);
}

//
// Represents a number as YAML text: an integer in base 10, anything else as a float in base 10, where an
// exponent without a dot gets one (`1e-7` is written `1.e-7`).
//
fn representNumber(allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    switch (value) {
        .integer => |integer| return std.fmt.allocPrint(allocator, "{d}", .{integer}),
        .float => |float| {
            if (std.math.isNan(float)) {
                return try allocator.dupe(u8, ".nan");
            }
            if (std.math.isInf(float)) {
                return try allocator.dupe(u8, if (float > 0) ".inf" else "-.inf");
            }
            if (float == 0 and std.math.signbit(float)) {
                return try allocator.dupe(u8, "-0.0");
            }
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            try utils.js_number.writeNumber(&output.writer, float);
            const text = output.written();
            if (@floor(float) == float) {
                // Number.isInteger: the int type's representer.
                return try allocator.dupe(u8, text);
            }
            // SCIENTIFIC_WITHOUT_DOT: /^[-+]?[0-9]+e/.
            var index: usize = if (text[0] == '-' or text[0] == '+') 1 else 0;
            const digitsStart = index;
            while (index < text.len and std.ascii.isDigit(text[index])) {
                index += 1;
            }
            if (index > digitsStart and index < text.len and text[index] == 'e') {
                return std.mem.concat(allocator, u8, &.{ text[0..index], ".", text[index..] });
            }
            return try allocator.dupe(u8, text);
        },
        .number_string => |text| return try allocator.dupe(u8, text),
        else => unreachable,
    }
}

//
// Serializes a value (writeNode) and returns what it dumped. `block` is the block flag, which with flowLevel -1
// stays as given; a flow collection is therefore only ever an empty one.
//
fn writeNode(allocator: std.mem.Allocator, level: usize, value: std.json.Value, block: bool, compact: bool, iskey: bool) anyerror!Utf16 {
    var builder: Utf16Builder = .empty;
    errdefer builder.deinit(allocator);
    switch (value) {
        .null => try appendAscii(allocator, &builder, "null"),
        .bool => |flag| try appendAscii(allocator, &builder, if (flag) "true" else "false"),
        .integer, .float, .number_string => {
            const numberText = try representNumber(allocator, value);
            defer allocator.free(numberText);
            try appendAscii(allocator, &builder, numberText);
        },
        .string => |text| {
            const utf16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
            defer allocator.free(utf16);
            return try writeScalar(allocator, utf16, level, iskey, block);
        },
        .object => |object| {
            if (block and object.count() != 0) {
                return writeBlockMapping(allocator, level, object, compact);
            }
            try appendAscii(allocator, &builder, "{}");
        },
        .array => |array| {
            if (block and array.items.len != 0) {
                return writeBlockSequence(allocator, level, array, compact);
            }
            try appendAscii(allocator, &builder, "[]");
        },
    }
    return try builder.toOwnedSlice(allocator);
}

//
// Serializes a value to YAML (`yaml.dump(value)` with the default options).
//
pub fn dump(allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    const dumped = try writeNode(allocator, 0, value, true, true, false);
    defer allocator.free(dumped);

    var result: Utf16Builder = .empty;
    defer result.deinit(allocator);
    try result.appendSlice(allocator, dumped);
    try result.append(allocator, '\n');
    return std.unicode.utf16LeToUtf8Alloc(allocator, result.items);
}
