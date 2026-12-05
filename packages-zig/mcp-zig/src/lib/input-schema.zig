const std = @import("std");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const jsonStringifyIndented = bdb.js_value.jsonStringifyIndented;
const writeNumber = serialization_zig.js_number.writeNumber;

//
// Puts a field with an owned copy of its key and an already owned value, so the document can be freed with deinit.
//
fn putOwned(allocator: std.mem.Allocator, document: *BsonDocument, key: []const u8, value: BsonValue) !void {
    try document.putOwnedKey(allocator, try allocator.dupe(u8, key), value);
}

//
// Puts a field whose value is a string, owning copies of the key and the text.
//
fn putString(allocator: std.mem.Allocator, document: *BsonDocument, key: []const u8, text: []const u8) !void {
    try putOwned(allocator, document, key, .{ .string = try allocator.dupe(u8, text) });
}

//
// Copies a value into memory the allocator owns, so a document of copies can be freed with BsonValue.deinit.
//
fn copyValue(allocator: std.mem.Allocator, value: BsonValue) std.mem.Allocator.Error!BsonValue {
    return switch (value) {
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .array => |elements| {
            const copied = try allocator.alloc(BsonValue, elements.len);
            for (elements, 0..) |element, elementIndex| {
                copied[elementIndex] = try copyValue(allocator, element);
            }
            return .{ .array = copied };
        },
        .document => |document| .{ .document = try copyDocument(allocator, document) },
        .binary => |binary| .{ .binary = .{ .subType = binary.subType, .data = try allocator.dupe(u8, binary.data) } },
        else => value,
    };
}

//
// Copies every field and value of a document into memory the allocator owns.
//
fn copyDocument(allocator: std.mem.Allocator, document: BsonDocument) std.mem.Allocator.Error!BsonDocument {
    var copied: BsonDocument = .empty;
    for (document.fields.items) |field| {
        try putOwned(allocator, &copied, field.key, try copyValue(allocator, field.value));
    }
    return copied;
}

//
// The input schemas of the tools: the JSON Schema that tools/list reports, and the check of the arguments of
// tools/call, whose issues become the text of the "Input validation error".
//
// The SDK checks the requests themselves with zod 4, whose issues are worded differently; invalidTypeIssue4 builds
// those.
//

//
// The type of a field of a tool's input (the zod type it is declared with).
//
pub const IFieldType = union(enum) {
    // z.string()
    string,

    // z.boolean()
    boolean,

    // z.number().int().min(minimum).max(maximum)
    integer: IIntegerRange,

    // z.array(z.string())
    stringArray,

    // z.enum(values)
    enumeration: []const []const u8,
};

//
// The bounds of an integer field (`.min(minimum).max(maximum)`, both inclusive).
//
pub const IIntegerRange = struct {
    // The smallest value allowed.
    minimum: f64,

    // The largest value allowed.
    maximum: f64,
};

//
// Whether a field may be left out of the arguments, and what it then becomes.
//
pub const IFieldPresence = union(enum) {
    // The field must be given (no modifier).
    required,

    // The field may be left out, and is then left out of the parsed arguments (`.optional()`).
    optional,

    // The field may be left out, and then has this value (`.default(value)`).
    default: BsonValue,
};

//
// One field of a tool's input: an entry of the zod raw shape.
//
pub const IField = struct {
    // The name of the field.
    name: []const u8,

    // The type of the field.
    fieldType: IFieldType,

    // Whether the field may be left out.
    presence: IFieldPresence,
};

//
// The outcome of checking the arguments of a tool call against its input (zod's SafeParseReturnType).
//
pub const IParseResult = union(enum) {
    // The arguments are valid: the parsed arguments, with the defaults filled in and unknown fields dropped.
    success: BsonDocument,

    // The arguments are not valid: the issues zod reports, as the objects it reports them as.
    failure: []const BsonValue,

    //
    // Frees the parsed arguments and every part of them, or the issues and every part of each issue.
    //
    pub fn deinit(self: *IParseResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |*document| {
                document.deinit(allocator);
            },
            .failure => |issues| {
                const mutable: []BsonValue = @constCast(issues);
                for (mutable) |*issue| {
                    issue.deinit(allocator);
                }
                allocator.free(mutable);
            },
        }
    }
};

//
// The JSON Schema the SDK reports for a tool whose input has no fields (EMPTY_OBJECT_JSON_SCHEMA).
//
fn emptyObjectJsonSchema(allocator: std.mem.Allocator) !BsonValue {
    var schema: BsonDocument = .empty;
    try putString(allocator, &schema, "$schema", "http://json-schema.org/draft-07/schema#");
    try putString(allocator, &schema, "type", "object");
    try putOwned(allocator, &schema, "properties", .{ .document = .empty });
    return .{ .document = schema };
}

//
// The JSON Schema of one field, like zod-to-json-schema writes it.
//
fn fieldJsonSchema(allocator: std.mem.Allocator, field: IField) !BsonValue {
    var schema: BsonDocument = .empty;
    switch (field.fieldType) {
        .string => {
            try putString(allocator, &schema, "type", "string");
        },
        .boolean => {
            try putString(allocator, &schema, "type", "boolean");
        },
        .integer => |range| {
            try putString(allocator, &schema, "type", "integer");
            try putOwned(allocator, &schema, "minimum", .{ .number = range.minimum });
            try putOwned(allocator, &schema, "maximum", .{ .number = range.maximum });
        },
        .stringArray => {
            var items: BsonDocument = .empty;
            try putString(allocator, &items, "type", "string");
            try putString(allocator, &schema, "type", "array");
            try putOwned(allocator, &schema, "items", .{ .document = items });
        },
        .enumeration => |values| {
            const valueList = try allocator.alloc(BsonValue, values.len);
            for (values, 0..) |value, valueIndex| {
                valueList[valueIndex] = .{ .string = try allocator.dupe(u8, value) };
            }
            try putString(allocator, &schema, "type", "string");
            try putOwned(allocator, &schema, "enum", .{ .array = valueList });
        },
    }
    switch (field.presence) {
        .default => |defaultValue| {
            try putOwned(allocator, &schema, "default", try copyValue(allocator, defaultValue));
        },
        .required, .optional => {},
    }
    return .{ .document = schema };
}

//
// The JSON Schema tools/list reports for a tool's input, like the SDK writes it (zod-to-json-schema for an input
// with fields, EMPTY_OBJECT_JSON_SCHEMA for one without).
//
pub fn toJsonSchema(allocator: std.mem.Allocator, shape: []const IField) !BsonValue {
    if (shape.len == 0) {
        return emptyObjectJsonSchema(allocator);
    }

    var properties: BsonDocument = .empty;
    var required: std.ArrayList(BsonValue) = .empty;
    for (shape) |field| {
        try putOwned(allocator, &properties, field.name, try fieldJsonSchema(allocator, field));
        if (field.presence == .required) {
            try required.append(allocator, .{ .string = try allocator.dupe(u8, field.name) });
        }
    }

    var schema: BsonDocument = .empty;
    try putString(allocator, &schema, "type", "object");
    try putOwned(allocator, &schema, "properties", .{ .document = properties });
    if (required.items.len > 0) {
        try putOwned(allocator, &schema, "required", .{ .array = try required.toOwnedSlice(allocator) });
    }
    try putOwned(allocator, &schema, "additionalProperties", .{ .boolean = false });
    try putString(allocator, &schema, "$schema", "http://json-schema.org/draft-07/schema#");
    return .{ .document = schema };
}

//
// The type zod names for a value in its issues (zod's getParsedType), null standing for undefined.
//
pub fn parsedType(value: ?BsonValue) []const u8 {
    const present = value orelse {
        return "undefined";
    };
    return switch (present) {
        .undefined => "undefined",
        .null => "null",
        .string => "string",
        .number, .int32, .int64, .double => "number",
        .boolean => "boolean",
        .array => "array",
        else => "object",
    };
}

//
// An issue path: the names and indexes that lead to the value an issue is about.
//
fn issuePath(allocator: std.mem.Allocator, elements: []const BsonValue) !BsonValue {
    const copied = try allocator.alloc(BsonValue, elements.len);
    for (elements, 0..) |element, elementIndex| {
        copied[elementIndex] = try copyValue(allocator, element);
    }
    return .{ .array = copied };
}

//
// A zod 3 invalid_type issue: `{ code, expected, received, path, message }`, the message being "Required" when the
// value is undefined.
//
fn invalidTypeIssue(allocator: std.mem.Allocator, expected: []const u8, value: ?BsonValue, path: BsonValue) !BsonValue {
    const received = parsedType(value);
    var issue: BsonDocument = .empty;
    try putString(allocator, &issue, "code", "invalid_type");
    try putString(allocator, &issue, "expected", expected);
    try putString(allocator, &issue, "received", received);
    try putOwned(allocator, &issue, "path", path);
    try putOwned(allocator, &issue, "message", .{ .string = try invalidTypeMessage(allocator, expected, received) });
    return .{ .document = issue };
}

//
// The message zod 3 gives an invalid_type issue.
//
fn invalidTypeMessage(allocator: std.mem.Allocator, expected: []const u8, received: []const u8) ![]const u8 {
    if (std.mem.eql(u8, received, "undefined")) {
        return try allocator.dupe(u8, "Required");
    }
    return std.fmt.allocPrint(allocator, "Expected {s}, received {s}", .{ expected, received });
}

//
// A zod 4 invalid_type issue, which is how the SDK reports a request whose params do not match the request's schema:
// `{ expected, code, path, message }`.
//
pub fn invalidTypeIssue4(allocator: std.mem.Allocator, expected: []const u8, value: ?BsonValue, path: []const BsonValue) !BsonValue {
    var issue: BsonDocument = .empty;
    try putString(allocator, &issue, "expected", expected);
    try putString(allocator, &issue, "code", "invalid_type");
    try putOwned(allocator, &issue, "path", try issuePath(allocator, path));
    try putOwned(allocator, &issue, "message", .{ .string = try std.fmt.allocPrint(allocator, "Invalid input: expected {s}, received {s}", .{ expected, parsedType(value) }) });
    return .{ .document = issue };
}

//
// Formats a number the way it is written in a message: whole numbers without a decimal point.
//
fn formatNumber(allocator: std.mem.Allocator, value: f64) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    try writeNumber(&output.writer, value);
    return output.toOwnedSlice();
}

//
// The values of an enum joined like zod's util.joinValues (`'a' | 'b'`).
//
fn joinValues(allocator: std.mem.Allocator, values: []const []const u8) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    for (values, 0..) |value, valueIndex| {
        if (valueIndex > 0) {
            try output.writer.writeAll(" | ");
        }
        try output.writer.print("'{s}'", .{value});
    }
    return output.toOwnedSlice();
}

//
// Appends the issues of an integer field with a number value (zod 3's ZodNumber checks: int, then min, then max;
// every failing check is reported).
//
fn checkInteger(allocator: std.mem.Allocator, issues: *std.ArrayList(BsonValue), range: IIntegerRange, number: f64, path: []const BsonValue) !void {
    const isInteger = std.math.isFinite(number) and @floor(number) == number;
    if (!isInteger) {
        var issue: BsonDocument = .empty;
        try putString(allocator, &issue, "code", "invalid_type");
        try putString(allocator, &issue, "expected", "integer");
        try putString(allocator, &issue, "received", "float");
        try putString(allocator, &issue, "message", "Expected integer, received float");
        try putOwned(allocator, &issue, "path", try issuePath(allocator, path));
        try issues.append(allocator, .{ .document = issue });
    }
    if (number < range.minimum) {
        var issue: BsonDocument = .empty;
        try putString(allocator, &issue, "code", "too_small");
        try putOwned(allocator, &issue, "minimum", .{ .number = range.minimum });
        try putString(allocator, &issue, "type", "number");
        try putOwned(allocator, &issue, "inclusive", .{ .boolean = true });
        try putOwned(allocator, &issue, "exact", .{ .boolean = false });
        const minimumText = try formatNumber(allocator, range.minimum);
        defer allocator.free(minimumText);
        try putOwned(allocator, &issue, "message", .{ .string = try std.fmt.allocPrint(allocator, "Number must be greater than or equal to {s}", .{minimumText}) });
        try putOwned(allocator, &issue, "path", try issuePath(allocator, path));
        try issues.append(allocator, .{ .document = issue });
    }
    if (number > range.maximum) {
        var issue: BsonDocument = .empty;
        try putString(allocator, &issue, "code", "too_big");
        try putOwned(allocator, &issue, "maximum", .{ .number = range.maximum });
        try putString(allocator, &issue, "type", "number");
        try putOwned(allocator, &issue, "inclusive", .{ .boolean = true });
        try putOwned(allocator, &issue, "exact", .{ .boolean = false });
        const maximumText = try formatNumber(allocator, range.maximum);
        defer allocator.free(maximumText);
        try putOwned(allocator, &issue, "message", .{ .string = try std.fmt.allocPrint(allocator, "Number must be less than or equal to {s}", .{maximumText}) });
        try putOwned(allocator, &issue, "path", try issuePath(allocator, path));
        try issues.append(allocator, .{ .document = issue });
    }
}

//
// Appends the issues of an enum field (zod 3's ZodEnum).
//
fn checkEnumeration(allocator: std.mem.Allocator, issues: *std.ArrayList(BsonValue), values: []const []const u8, value: ?BsonValue, path: []const BsonValue) !void {
    const text = if (value != null and value.? == .string) value.?.string else {
        const expected = try joinValues(allocator, values);
        const received = parsedType(value);
        var issue: BsonDocument = .empty;
        try putOwned(allocator, &issue, "expected", .{ .string = expected });
        try putString(allocator, &issue, "received", received);
        try putString(allocator, &issue, "code", "invalid_type");
        try putOwned(allocator, &issue, "path", try issuePath(allocator, path));
        try putOwned(allocator, &issue, "message", .{ .string = try invalidTypeMessage(allocator, expected, received) });
        try issues.append(allocator, .{ .document = issue });
        return;
    };
    for (values) |allowed| {
        if (std.mem.eql(u8, allowed, text)) {
            return;
        }
    }
    const options = try allocator.alloc(BsonValue, values.len);
    for (values, 0..) |allowed, valueIndex| {
        options[valueIndex] = .{ .string = try allocator.dupe(u8, allowed) };
    }
    const expectedText = try joinValues(allocator, values);
    defer allocator.free(expectedText);
    var issue: BsonDocument = .empty;
    try putString(allocator, &issue, "received", text);
    try putString(allocator, &issue, "code", "invalid_enum_value");
    try putOwned(allocator, &issue, "options", .{ .array = options });
    try putOwned(allocator, &issue, "path", try issuePath(allocator, path));
    try putOwned(allocator, &issue, "message", .{ .string = try std.fmt.allocPrint(allocator, "Invalid enum value. Expected {s}, received '{s}'", .{ expectedText, text }) });
    try issues.append(allocator, .{ .document = issue });
}

//
// Appends the issues of one field's value (null standing for undefined) and returns whether it is valid.
//
fn checkField(allocator: std.mem.Allocator, issues: *std.ArrayList(BsonValue), field: IField, value: ?BsonValue) !bool {
    const issueCount = issues.items.len;
    switch (field.fieldType) {
        .string => {
            if (value == null or value.? != .string) {
                try issues.append(allocator, try invalidTypeIssue(allocator, "string", value, try issuePath(allocator, &.{.{ .string = field.name }})));
            }
        },
        .boolean => {
            if (value == null or value.? != .boolean) {
                try issues.append(allocator, try invalidTypeIssue(allocator, "boolean", value, try issuePath(allocator, &.{.{ .string = field.name }})));
            }
        },
        .integer => |range| {
            if (value == null or value.? != .number) {
                try issues.append(allocator, try invalidTypeIssue(allocator, "number", value, try issuePath(allocator, &.{.{ .string = field.name }})));
            }
            else {
                try checkInteger(allocator, issues, range, value.?.number, &.{.{ .string = field.name }});
            }
        },
        .stringArray => {
            if (value == null or value.? != .array) {
                try issues.append(allocator, try invalidTypeIssue(allocator, "array", value, try issuePath(allocator, &.{.{ .string = field.name }})));
            }
            else {
                for (value.?.array, 0..) |element, elementIndex| {
                    if (element != .string) {
                        const elementPath = try issuePath(allocator, &.{ .{ .string = field.name }, .{ .number = @floatFromInt(elementIndex) } });
                        try issues.append(allocator, try invalidTypeIssue(allocator, "string", element, elementPath));
                    }
                }
            }
        },
        .enumeration => |values| {
            try checkEnumeration(allocator, issues, values, value, &.{.{ .string = field.name }});
        },
    }
    return issues.items.len == issueCount;
}

//
// Checks the arguments of a tool call against the tool's input, like the SDK's validateToolInput (zod 3 safeParse
// of `z.object(shape)`). `arguments` is null when the call has none (undefined). An input without fields is an
// object schema of zod 4 in the SDK, so its one possible issue is worded the zod 4 way.
//
pub fn parseArguments(allocator: std.mem.Allocator, shape: []const IField, arguments: ?BsonDocument) !IParseResult {
    var issues: std.ArrayList(BsonValue) = .empty;
    const input = arguments orelse {
        if (shape.len == 0) {
            try issues.append(allocator, try invalidTypeIssue4(allocator, "object", null, &.{}));
        }
        else {
            try issues.append(allocator, try invalidTypeIssue(allocator, "object", null, try issuePath(allocator, &.{})));
        }
        return .{ .failure = try issues.toOwnedSlice(allocator) };
    };

    var parsed: BsonDocument = .empty;
    for (shape) |field| {
        const value = input.get(field.name);
        if (value == null) {
            switch (field.presence) {
                .optional => {
                    continue;
                },
                .default => |defaultValue| {
                    try putOwned(allocator, &parsed, field.name, try copyValue(allocator, defaultValue));
                    continue;
                },
                .required => {},
            }
        }
        if (try checkField(allocator, &issues, field, value)) {
            try putOwned(allocator, &parsed, field.name, try copyValue(allocator, value.?));
        }
    }
    if (issues.items.len > 0) {
        parsed.deinit(allocator);
        return .{ .failure = try issues.toOwnedSlice(allocator) };
    }
    return .{ .success = parsed };
}

//
// Formats issues the way the SDK puts them in an error message (getParseErrorMessage:
// `JSON.stringify(error.issues, null, 2)`).
//
pub fn formatIssues(allocator: std.mem.Allocator, issues: []const BsonValue) ![]const u8 {
    return jsonStringifyIndented(allocator, .{ .array = @constCast(issues) });
}
