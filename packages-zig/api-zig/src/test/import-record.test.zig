const std = @import("std");
const utils = @import("utils-zig");
const api_zig = @import("api-zig");
const import_record = api_zig.import_record;
const IImportRecord = import_record.IImportRecord;
const IImportRecordEntry = import_record.IImportRecordEntry;
const ImportSource = import_record.ImportSource;
const MAX_IMPORT_RECORD_ENTRIES = import_record.MAX_IMPORT_RECORD_ENTRIES;
const addImportEntries = import_record.addImportEntries;
const createImportRecord = import_record.createImportRecord;
const parseImportRecord = import_record.parseImportRecord;
const freeImportRecord = import_record.freeImportRecord;
const serializeImportRecord = import_record.serializeImportRecord;

//
// One import, with everything filled in.
//
fn makeEntry(allocator: std.mem.Allocator, logicalPath: []const u8, source: ImportSource) !IImportRecordEntry {
    return .{
        .assetId = try std.mem.concat(allocator, u8, &.{ "asset-", logicalPath }),
        .logicalPath = logicalPath,
        .outcome = .imported,
        .importedAt = "2026-01-01T00:00:00.000Z",
        .source = source,
        .micro = "abc",
    };
}

//
// Makes `count` manual entries named file-0, file-1 and so on.
//
fn makeEntries(allocator: std.mem.Allocator, count: usize) ![]const IImportRecordEntry {
    const entries = try allocator.alloc(IImportRecordEntry, count);
    for (entries, 0..) |*entry, index| {
        entry.* = try makeEntry(allocator, try std.fmt.allocPrint(allocator, "file-{d}", .{index}), .manual);
    }
    return entries;
}

//
// Frees everything makeEntries allocated: each entry's asset id and logical path, then the list.
//
fn freeMadeEntries(allocator: std.mem.Allocator, entries: []const IImportRecordEntry) void {
    for (entries) |entry| {
        allocator.free(entry.assetId);
        allocator.free(entry.logicalPath);
    }
    allocator.free(entries);
}

//
// Asserts that the logical paths of the entries are the expected ones, in order.
//
fn expectLogicalPaths(expected: []const []const u8, entries: []const IImportRecordEntry) !void {
    try std.testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |expectedPath, entry| {
        try std.testing.expectEqualStrings(expectedPath, entry.logicalPath);
    }
}

//
// Asserts that two optional strings are equal.
//
fn expectOptionalString(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |expectedText| {
        try std.testing.expectEqualStrings(expectedText, actual.?);
    }
    else {
        try std.testing.expect(actual == null);
    }
}

//
// Asserts that two records are equal.
//
fn expectRecord(expected: IImportRecord, actual: IImportRecord) !void {
    try std.testing.expectEqual(expected.truncated, actual.truncated);
    try std.testing.expectEqual(expected.entries.len, actual.entries.len);
    for (expected.entries, actual.entries) |expectedEntry, actualEntry| {
        try std.testing.expectEqualStrings(expectedEntry.assetId, actualEntry.assetId);
        try std.testing.expectEqualStrings(expectedEntry.logicalPath, actualEntry.logicalPath);
        try std.testing.expectEqual(expectedEntry.outcome, actualEntry.outcome);
        try std.testing.expectEqualStrings(expectedEntry.importedAt, actualEntry.importedAt);
        try std.testing.expectEqual(expectedEntry.source, actualEntry.source);
        try expectOptionalString(expectedEntry.micro, actualEntry.micro);
    }
}

test "a new record has nothing in it and nothing dropped" {
    const record = createImportRecord();

    try std.testing.expectEqual(@as(usize, 0), record.entries.len);
    try std.testing.expectEqual(false, record.truncated);
}

test "imports are kept newest first" {
    const allocator = std.testing.allocator;

    // They arrive oldest first, in the order they happened, and are shown the other way round.
    const one = try makeEntry(allocator, "one", .manual);
    defer allocator.free(one.assetId);
    const two = try makeEntry(allocator, "two", .manual);
    defer allocator.free(two.assetId);
    const record = try addImportEntries(allocator, createImportRecord(), &.{ one, two });
    defer allocator.free(record.entries);

    try expectLogicalPaths(&.{ "two", "one" }, record.entries);
}

test "a later import goes above an earlier one" {
    const allocator = std.testing.allocator;
    const firstEntry = try makeEntry(allocator, "one", .manual);
    defer allocator.free(firstEntry.assetId);
    const first = try addImportEntries(allocator, createImportRecord(), &.{firstEntry});
    defer allocator.free(first.entries);
    const secondEntry = try makeEntry(allocator, "two", .manual);
    defer allocator.free(secondEntry.assetId);
    const second = try addImportEntries(allocator, first, &.{secondEntry});
    defer allocator.free(second.entries);

    try expectLogicalPaths(&.{ "two", "one" }, second.entries);
}

test "manual and automatic imports go into the same list" {
    const allocator = std.testing.allocator;
    const askedFor = try makeEntry(allocator, "asked-for", .manual);
    defer allocator.free(askedFor.assetId);
    const arrived = try makeEntry(allocator, "arrived", .automatic);
    defer allocator.free(arrived.assetId);
    const record = try addImportEntries(allocator, createImportRecord(), &.{
        askedFor,
        arrived,
    });
    defer allocator.free(record.entries);

    try std.testing.expectEqual(@as(usize, 2), record.entries.len);
    try std.testing.expectEqual(ImportSource.automatic, record.entries[0].source);
    try std.testing.expectEqual(ImportSource.manual, record.entries[1].source);
}

test "adding nothing leaves the record alone" {
    const allocator = std.testing.allocator;
    const one = try makeEntry(allocator, "one", .manual);
    defer allocator.free(one.assetId);
    const before = try addImportEntries(allocator, createImportRecord(), &.{one});
    defer allocator.free(before.entries);
    const after = try addImportEntries(allocator, before, &.{});

    // The same entries.
    try std.testing.expectEqual(before.entries.ptr, after.entries.ptr);
    try std.testing.expectEqual(before.entries.len, after.entries.len);
    try std.testing.expectEqual(before.truncated, after.truncated);
}

test "nothing is dropped until the cap is reached" {
    const allocator = std.testing.allocator;
    const entries = try makeEntries(allocator, MAX_IMPORT_RECORD_ENTRIES);
    defer freeMadeEntries(allocator, entries);

    const record = try addImportEntries(allocator, createImportRecord(), entries);
    defer allocator.free(record.entries);

    try std.testing.expectEqual(@as(usize, MAX_IMPORT_RECORD_ENTRIES), record.entries.len);
    try std.testing.expectEqual(false, record.truncated);
}

test "past the cap the oldest go, and the record says so" {
    const allocator = std.testing.allocator;
    const entries = try makeEntries(allocator, MAX_IMPORT_RECORD_ENTRIES + 1);
    defer freeMadeEntries(allocator, entries);

    const record = try addImportEntries(allocator, createImportRecord(), entries);
    defer allocator.free(record.entries);

    try std.testing.expectEqual(@as(usize, MAX_IMPORT_RECORD_ENTRIES), record.entries.len);

    // The newest survives and the oldest is the one that went.
    const newestPath = try std.fmt.allocPrint(allocator, "file-{d}", .{MAX_IMPORT_RECORD_ENTRIES});
    defer allocator.free(newestPath);
    try std.testing.expectEqualStrings(newestPath, record.entries[0].logicalPath);
    for (record.entries) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.logicalPath, "file-0"));
    }

    // Saying so matters: a list that silently stops is read as the whole history.
    try std.testing.expectEqual(true, record.truncated);
}

test "once something has been dropped the record stays truncated" {
    const allocator = std.testing.allocator;
    const entries = try makeEntries(allocator, MAX_IMPORT_RECORD_ENTRIES + 1);
    defer freeMadeEntries(allocator, entries);
    const full = try addImportEntries(allocator, createImportRecord(), entries);
    defer allocator.free(full.entries);

    const newest = try makeEntry(allocator, "newest", .manual);
    defer allocator.free(newest.assetId);
    const later = try addImportEntries(allocator, full, &.{newest});
    defer allocator.free(later.entries);

    // The hole in the history does not heal by adding more.
    try std.testing.expectEqual(true, later.truncated);
}

test "adding does not change the record it was given" {
    const allocator = std.testing.allocator;
    const one = try makeEntry(allocator, "one", .manual);
    defer allocator.free(one.assetId);
    const before = try addImportEntries(allocator, createImportRecord(), &.{one});
    defer allocator.free(before.entries);

    const two = try makeEntry(allocator, "two", .manual);
    defer allocator.free(two.assetId);
    const discarded = try addImportEntries(allocator, before, &.{two});
    defer allocator.free(discarded.entries);

    try expectLogicalPaths(&.{"one"}, before.entries);
}

test "a record survives being written and read back" {
    const allocator = std.testing.allocator;
    const one = try makeEntry(allocator, "one", .manual);
    defer allocator.free(one.assetId);
    const two = try makeEntry(allocator, "two", .automatic);
    defer allocator.free(two.assetId);
    const record = try addImportEntries(allocator, createImportRecord(), &.{ one, two });
    defer allocator.free(record.entries);

    const stored = try serializeImportRecord(allocator, record);
    defer allocator.free(stored);
    const readBack = try parseImportRecord(allocator, stored);
    defer freeImportRecord(allocator, readBack);

    try expectRecord(record, readBack);
}

test "a file that is not a record reads as empty rather than throwing" {
    const allocator = std.testing.allocator;

    const notJson = try parseImportRecord(allocator, "not json at all");
    defer freeImportRecord(allocator, notJson);
    const emptyArray = try parseImportRecord(allocator, "[]");
    defer freeImportRecord(allocator, emptyArray);
    const nullValue = try parseImportRecord(allocator, "null");
    defer freeImportRecord(allocator, nullValue);
    const emptyObject = try parseImportRecord(allocator, "{}");
    defer freeImportRecord(allocator, emptyObject);

    try std.testing.expectEqual(@as(usize, 0), notJson.entries.len);
    try std.testing.expectEqual(@as(usize, 0), emptyArray.entries.len);
    try std.testing.expectEqual(@as(usize, 0), nullValue.entries.len);
    try std.testing.expectEqual(@as(usize, 0), emptyObject.entries.len);
}

test "a repeated key keeps its last value, as JSON.parse does" {
    const allocator = std.testing.allocator;
    const contents =
        \\{"entries":[],"entries":[{"assetId":"asset-good","logicalPath":"good","outcome":"imported","importedAt":"2026-01-01T00:00:00.000Z","source":"manual"}],"truncated":false}
    ;

    const record = try parseImportRecord(allocator, contents);
    defer freeImportRecord(allocator, record);

    try expectLogicalPaths(&.{"good"}, record.entries);
}

test "entries that are not imports are dropped rather than shown" {
    const allocator = std.testing.allocator;
    const contents =
        \\{"entries":[{"assetId":"asset-good","logicalPath":"good","outcome":"imported","importedAt":"2026-01-01T00:00:00.000Z","source":"manual","micro":"abc"},{"logicalPath":"no outcome","source":"manual"},{"outcome":"imported","source":"manual"},{"logicalPath":"bad source","outcome":"imported","source":"somewhere"},null,"not an object"],"truncated":false}
    ;

    const record = try parseImportRecord(allocator, contents);
    defer freeImportRecord(allocator, record);

    try expectLogicalPaths(&.{"good"}, record.entries);
}

test "a stored record longer than the cap is trimmed and marked truncated" {
    const allocator = std.testing.allocator;
    const entries = try makeEntries(allocator, MAX_IMPORT_RECORD_ENTRIES + 5);
    defer freeMadeEntries(allocator, entries);
    const contents = try serializeImportRecord(allocator, .{
        .entries = entries,
        .truncated = false,
    });
    defer allocator.free(contents);

    const record = try parseImportRecord(allocator, contents);
    defer freeImportRecord(allocator, record);

    try std.testing.expectEqual(@as(usize, MAX_IMPORT_RECORD_ENTRIES), record.entries.len);
    try std.testing.expectEqual(true, record.truncated);
}

//
// The stored form is what JSON.stringify writes, so a record written by one CLI reads in the other.
//
test "a record is stored as JSON.stringify writes it" {
    const allocator = std.testing.allocator;
    const one = try makeEntry(allocator, "one", .manual);
    defer allocator.free(one.assetId);
    const record = try addImportEntries(allocator, createImportRecord(), &.{
        one,
        .{
            .assetId = "",
            .logicalPath = "two",
            .outcome = .failed,
            .importedAt = "2026-01-01T00:00:00.000Z",
            .source = .automatic,
        },
    });
    defer allocator.free(record.entries);

    const stored = try serializeImportRecord(allocator, record);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings(
        "{\"entries\":[{\"assetId\":\"\",\"logicalPath\":\"two\",\"outcome\":\"failed\",\"importedAt\":\"2026-01-01T00:00:00.000Z\",\"source\":\"automatic\"},{\"assetId\":\"asset-one\",\"logicalPath\":\"one\",\"outcome\":\"imported\",\"importedAt\":\"2026-01-01T00:00:00.000Z\",\"source\":\"manual\",\"micro\":\"abc\"}],\"truncated\":false}",
        stored,
    );
}

test "entries is not a list, or an entry's text field is not text, and the record reads as empty or drops the entry" {
    const allocator = std.testing.allocator;

    const notList = try parseImportRecord(allocator, "{\"entries\":5}");
    defer freeImportRecord(allocator, notList);
    try std.testing.expectEqual(@as(usize, 0), notList.entries.len);
    const record = try parseImportRecord(allocator,
        \\{"entries":[{"logicalPath":7,"outcome":"imported","source":"manual"}]}
    );
    defer freeImportRecord(allocator, record);
    try std.testing.expectEqual(@as(usize, 0), record.entries.len);
}

test "parseImportRecord passes running out of memory on instead of reading the file as empty" {
    const allocator = std.testing.allocator;
    const contents =
        \\{"entries":[{"assetId":"asset-good","logicalPath":"good","outcome":"imported","importedAt":"2026-01-01T00:00:00.000Z","source":"manual","micro":"abc"}],"truncated":false}
    ;

    // Every allocation fails in turn, until one run gets through.
    var failIndex: usize = 0;
    while (true) : (failIndex += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = failIndex });
        if (parseImportRecord(failing.allocator(), contents)) |record| {
            defer freeImportRecord(failing.allocator(), record);
            try std.testing.expectEqual(@as(usize, 1), record.entries.len);
            break;
        }
        else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(failIndex > 0);
}
