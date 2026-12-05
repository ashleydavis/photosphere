//
// What this database has taken in, so a user can ask what came in and get an answer.
//
// Manual imports and automatic ones go into the same list, newest first, because a user wanting to
// know what arrived does not care which asked for it, only which photos are now here. Each entry
// says which it was, so an unexpected one can be told apart at a glance.
//
// It is capped, because the alternative is a file that grows without limit on the device with the
// least room. When the cap is reached the oldest entries are dropped and the interface says so,
// rather than quietly presenting a partial history as a complete one.
//
// It belongs to the machine that wrote it, not to the database it describes, and it is kept on that
// machine: a local file in that machine's cache directory for that database. It must never be
// copied or synced to another machine, because it is this machine's account of what it did, not
// part of the photo collection.
//
// This file holds no path. Working out where the record goes needs a filesystem, and only node-api
// has one, so `getImportRecordPath` lives there. Everything here is the record's contents and the
// rules for reading, writing and capping them, which every platform shares.
//

const std = @import("std");

//
// How many imports are remembered. Older ones are dropped.
//
pub const MAX_IMPORT_RECORD_ENTRIES = 1000;

//
// Who asked for an import.
//
pub const ImportSource = enum {
    // The user asked for it.
    manual,

    // It arrived on its own.
    automatic,
};

//
// What became of one file an import looked at.
//
pub const ImportOutcome = enum {
    // It was added to the database.
    imported,

    // The database already held it.
    skipped,

    // It could not be imported.
    failed,
};

//
// One import, as the Import page shows it.
// (The field order is the order JSON.stringify writes them in; the `= null` default lets micro be left out.)
//
pub const IImportRecordEntry = struct {
    // The id the asset was given in the database, or an empty string when it never got one.
    assetId: []const u8,

    // Where the file came from.
    logicalPath: []const u8,

    // What became of it.
    outcome: ImportOutcome,

    // When it happened, as an ISO date-time.
    importedAt: []const u8,

    // Whether the user asked for this import or it arrived on its own.
    source: ImportSource,

    // Base64-encoded JPEG micro thumbnail, when one was made. Absent for a skip or a failure.
    micro: ?[]const u8 = null,
};

//
// The whole record, as it is stored.
//
pub const IImportRecord = struct {
    // The imports, newest first.
    entries: []const IImportRecordEntry,

    // True once something has been dropped for being older than the cap, so the interface can say
    // that what it is showing is not the whole history.
    truncated: bool,
};

//
// An empty record, for a database that has imported nothing.
//
pub fn createImportRecord() IImportRecord {
    return .{
        .entries = &.{},
        .truncated = false,
    };
}

//
// Returns the record with the given imports added, newest first, capped.
//
// The new entries are taken as being in the order they happened, so the last of them ends up first.
// Nothing is mutated: the caller decides what to do with the result. The returned record's entries are
// allocated for the caller, which frees them with the same allocator.
//
pub fn addImportEntries(allocator: std.mem.Allocator, record: IImportRecord, newEntries: []const IImportRecordEntry) !IImportRecord {
    if (newEntries.len == 0) {
        return record;
    }

    var combined: std.ArrayList(IImportRecordEntry) = .empty;
    errdefer combined.deinit(allocator);
    try combined.ensureTotalCapacity(allocator, newEntries.len + record.entries.len);
    var newEntryIndex = newEntries.len;
    while (newEntryIndex > 0) {
        newEntryIndex -= 1;
        combined.appendAssumeCapacity(newEntries[newEntryIndex]);
    }
    combined.appendSliceAssumeCapacity(record.entries);

    if (combined.items.len <= MAX_IMPORT_RECORD_ENTRIES) {
        return .{
            .entries = try combined.toOwnedSlice(allocator),
            .truncated = record.truncated,
        };
    }

    combined.shrinkRetainingCapacity(MAX_IMPORT_RECORD_ENTRIES);
    return .{
        .entries = try combined.toOwnedSlice(allocator),
        // Once something has been dropped it stays true: the history has a hole in it from then on.
        .truncated = true,
    };
}

//
// Gets a string property of a JSON object, or null when it is absent or not a string.
//
fn stringProperty(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse {
        return null;
    };
    if (value != .string) {
        return null;
    }
    return value.string;
}

//
// Reads a record out of what was stored, repairing anything that is not a record.
//
// A record that cannot be read is not worth failing an import over, and it is not worth showing
// either: it is a log of what happened, not the photos themselves. An unreadable one is treated as
// empty and overwritten by the next import.
//
pub fn parseImportRecord(allocator: std.mem.Allocator, fileContents: []const u8) !IImportRecord {
    // The last value of a repeated key is kept.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, fileContents, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        if (err == error.OutOfMemory) {
            return err;
        }
        return createImportRecord();
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return createImportRecord();
    }
    const entriesValue = parsed.value.object.get("entries") orelse {
        return createImportRecord();
    };
    if (entriesValue != .array) {
        return createImportRecord();
    }

    var entries: std.ArrayList(IImportRecordEntry) = .empty;
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.assetId);
            allocator.free(entry.logicalPath);
            allocator.free(entry.importedAt);
            if (entry.micro) |micro| {
                allocator.free(micro);
            }
        }
        entries.deinit(allocator);
    }
    for (entriesValue.array.items) |candidate| {
        if (candidate != .object) {
            continue;
        }
        const fields = candidate.object;
        const logicalPathValue = stringProperty(fields, "logicalPath") orelse {
            continue;
        };
        const outcomeText = stringProperty(fields, "outcome") orelse "";
        const outcome = std.meta.stringToEnum(ImportOutcome, outcomeText) orelse {
            continue;
        };
        const sourceText = stringProperty(fields, "source") orelse "";
        const source = std.meta.stringToEnum(ImportSource, sourceText) orelse {
            continue;
        };

        // Each entry keeps its own copy of every string, so the parse can be freed before the record is returned.
        const assetId = try allocator.dupe(u8, stringProperty(fields, "assetId") orelse "");
        errdefer allocator.free(assetId);
        const logicalPath = try allocator.dupe(u8, logicalPathValue);
        errdefer allocator.free(logicalPath);
        const importedAt = try allocator.dupe(u8, stringProperty(fields, "importedAt") orelse "");
        errdefer allocator.free(importedAt);
        const microValue = stringProperty(fields, "micro");
        const micro = if (microValue) |text| try allocator.dupe(u8, text) else null;
        errdefer if (micro) |text| {
            allocator.free(text);
        };

        try entries.append(allocator, .{
            .assetId = assetId,
            .logicalPath = logicalPath,
            .outcome = outcome,
            .importedAt = importedAt,
            .source = source,
            .micro = micro,
        });
    }

    const truncatedValue = parsed.value.object.get("truncated");
    const storedTruncated = truncatedValue != null and truncatedValue.? == .bool and truncatedValue.?.bool;
    const truncated = storedTruncated or entries.items.len > MAX_IMPORT_RECORD_ENTRIES;
    if (entries.items.len > MAX_IMPORT_RECORD_ENTRIES) {
        // The entries past the cap go, and so do the strings only they hold.
        for (entries.items[MAX_IMPORT_RECORD_ENTRIES..]) |entry| {
            allocator.free(entry.assetId);
            allocator.free(entry.logicalPath);
            allocator.free(entry.importedAt);
            if (entry.micro) |micro| {
                allocator.free(micro);
            }
        }
        entries.shrinkRetainingCapacity(MAX_IMPORT_RECORD_ENTRIES);
    }
    return .{
        .entries = try entries.toOwnedSlice(allocator),
        .truncated = truncated,
    };
}

//
// Frees a record that parseImportRecord returned: the strings each entry owns, then the entries themselves.
//
// A record that addImportEntries returned is not freed with this. Its entries borrow their strings from the records
// and imports it was given, so only its entries slice belongs to the caller.
//
pub fn freeImportRecord(allocator: std.mem.Allocator, record: IImportRecord) void {
    for (record.entries) |entry| {
        allocator.free(entry.assetId);
        allocator.free(entry.logicalPath);
        allocator.free(entry.importedAt);
        if (entry.micro) |micro| {
            allocator.free(micro);
        }
    }
    allocator.free(record.entries);
}

//
// Renders a record for storage.
//
pub fn serializeImportRecord(allocator: std.mem.Allocator, record: IImportRecord) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, record, .{ .emit_null_optional_fields = false });
}
