const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const node_path = @import("node-utils-zig").path;
const IStorage = storage_zig.storage.IStorage;
const BsonDocument = serialization_zig.bson.BsonDocument;
const parseDate = serialization_zig.js_date.parseDate;
const IBsonDatabase = bdb.database.BsonDatabase;
const errors = @import("utils-zig").errors;

//
// A media file record (Zig records are the BSON documents
// they are stored as).
//
pub const IAsset = BsonDocument;

//
// Result of a paginated asset listing.
//
pub const IListAssetsResult = struct {
    //
    // Page of assets. The caller frees this slice and each asset's field list (deinitFields) with the database's
    // allocator.
    //
    assets: []const IAsset,

    //
    // Opaque token to pass back for the next page. Null (undefined) when there are no more pages.
    //
    nextPageId: ?[]const u8 = null,
};

//
// Asset type used by export operations. Maps to a storage prefix.
//
pub const AssetExportType = enum {
    // The original file (asset/).
    original,

    // The display version (display/).
    display,

    // The thumbnail (thumb/).
    thumb,
};

//
// Returns one page of assets from the metadata collection, sorted by photoDate descending.
//
pub fn listAssetPage(io: std.Io, log: ILog, bsonDatabase: *IBsonDatabase, limit: usize, pageId: ?[]const u8) !IListAssetsResult {
    const metadataCollection = try bsonDatabase.collection("metadata");
    const sortIndex = try metadataCollection.sortIndex("photoDate", .desc);
    const page = try sortIndex.getPage(io, log, pageId);
    const pageLength = @min(limit, page.records.len);
    // The page's records are one allocation, and a caller cannot free a prefix of it, so the returned page is an
    // exact allocation of its own. The records beyond it are released here.
    const assets = sortIndex.allocator.alloc(IAsset, pageLength) catch |err| {
        for (page.records) |record| {
            var leftover = record;
            leftover.deinitFields(sortIndex.allocator);
        }
        sortIndex.allocator.free(page.records);
        return err;
    };
    @memcpy(assets, page.records[0..pageLength]);
    for (page.records[pageLength..]) |record| {
        var leftover = record;
        leftover.deinitFields(sortIndex.allocator);
    }
    sortIndex.allocator.free(page.records);
    return .{
        .assets = assets,
        .nextPageId = page.nextPageId,
    };
}

//
// Searches assets in the metadata collection using an in-memory filter.
// Matches case-insensitive substring on origFileName and location, prefix on contentType,
// and a date range on photoDate.
// The strings are lowercased with ASCII rules, so other letters are not lowercased.
// The returned slice is allocated with allocator; each record's field list is allocated with the collection's
// allocator, so the caller frees the field lists with deinitFields and the collection's allocator.
//
pub fn searchAssets(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    bsonDatabase: *IBsonDatabase,
    query: []const u8,
    contentType: ?[]const u8,
    dateFrom: ?[]const u8,
    dateTo: ?[]const u8,
    limit: usize,
) ![]const IAsset {
    const metadataCollection = try bsonDatabase.collection("metadata");

    // TODO: lowercases ASCII letters only, so names that differ in the case of a non-ASCII letter do not match.
    const queryLower = try std.ascii.allocLowerString(allocator, query);
    defer allocator.free(queryLower);
    const contentTypePrefix: ?[]const u8 = if (isTruthy(contentType)) try std.ascii.allocLowerString(allocator, contentType.?) else null;
    defer if (contentTypePrefix) |prefix| {
        allocator.free(prefix);
    };
    const dateFromMs: ?f64 = if (isTruthy(dateFrom)) parseDate(dateFrom.?) else null;
    const dateToMs: ?f64 = if (isTruthy(dateTo)) parseDate(dateTo.?) else null;

    var matches: std.ArrayList(IAsset) = .empty;
    errdefer {
        for (matches.items) |asset| {
            var mutable = asset;
            mutable.deinitFields(metadataCollection.allocator);
        }
        matches.deinit(allocator);
    }

    var nextToken: ?[]const u8 = null;
    while (true) {
        const pageResult = metadataCollection.getAll(io, log, nextToken) catch |err| {
            if (nextToken) |token| {
                metadataCollection.allocator.free(token);
            }
            return err;
        };
        // The records and the token are owned by the collection. A matched record's field list is handed to the
        // caller in matches, which frees it with the collection's allocator; the other field lists are freed here.
        defer metadataCollection.allocator.free(pageResult.records);
        if (nextToken) |token| {
            metadataCollection.allocator.free(token);
            nextToken = null;
        }
        for (pageResult.records, 0..) |asset, recordIndex| {
            const matched = matchesAsset(allocator, asset, queryLower, contentTypePrefix, dateFromMs, dateToMs) catch |err| {
                for (pageResult.records[recordIndex..]) |remaining| {
                    var leftover = remaining;
                    leftover.deinitFields(metadataCollection.allocator);
                }
                if (pageResult.next) |token| {
                    metadataCollection.allocator.free(token);
                }
                return err;
            };
            if (!matched) {
                var unmatched = asset;
                unmatched.deinitFields(metadataCollection.allocator);
                continue;
            }
            matches.append(allocator, asset) catch |err| {
                for (pageResult.records[recordIndex..]) |remaining| {
                    var leftover = remaining;
                    leftover.deinitFields(metadataCollection.allocator);
                }
                if (pageResult.next) |token| {
                    metadataCollection.allocator.free(token);
                }
                return err;
            };
            if (matches.items.len >= limit) {
                for (pageResult.records[recordIndex + 1 ..]) |remaining| {
                    var leftover = remaining;
                    leftover.deinitFields(metadataCollection.allocator);
                }
                if (pageResult.next) |token| {
                    metadataCollection.allocator.free(token);
                }
                return try matches.toOwnedSlice(allocator);
            }
        }
        nextToken = pageResult.next;
        if (!isTruthy(nextToken)) {
            break;
        }
    }
    if (nextToken) |token| {
        metadataCollection.allocator.free(token);
    }

    return try matches.toOwnedSlice(allocator);
}

//
// True when an optional string is set and not empty.
//
fn isTruthy(value: ?[]const u8) bool {
    return value != null and value.?.len > 0;
}

//
// The text of a field of an asset about to be lowercased (`(asset.field || "").toLowerCase()`): "" when the field is
// missing or falsy, its text when it is a string, and a TypeError when it is any other value, which has no toLowerCase.
//
fn stringField(asset: IAsset, name: []const u8) ![]const u8 {
    const value = asset.get(name) orelse {
        return "";
    };
    const isFalsy = switch (value) {
        .number, .double => |number| number == 0 or std.math.isNan(number),
        .int32 => |number| number == 0,
        .int64 => |number| number == 0,
        .string => |text| text.len == 0,
        .undefined, .null => true,
        .boolean => |boolean| !boolean,
        else => false,
    };
    if (isFalsy) {
        return "";
    }
    if (value == .string) {
        return value.string;
    }
    errors.recordError("TypeError", "(asset.{s} || \"\").toLowerCase is not a function. (In '(asset.{s} || \"\").toLowerCase()', '(asset.{s} || \"\").toLowerCase' is undefined)", .{ name, name, name });
    return error.Thrown;
}

//
// The milliseconds since the epoch of an asset's photoDate, or null when the asset has no photoDate. NaN when the
// date does not parse. A photoDate stored as a date is converted to a string first, which drops its milliseconds.
//
fn photoDateMs(asset: IAsset) ?f64 {
    const value = asset.get("photoDate") orelse {
        return null;
    };
    switch (value) {
        .string => |text| {
            if (text.len == 0) {
                return null;
            }
            return parseDate(text);
        },
        .date => |time| {
            return @floatFromInt(@divFloor(time, 1000) * 1000);
        },
        else => {
            return null;
        },
    }
}

//
// True if the asset matches all of the supplied filters.
//
fn matchesAsset(
    allocator: std.mem.Allocator,
    asset: IAsset,
    queryLower: []const u8,
    contentTypePrefix: ?[]const u8,
    dateFromMs: ?f64,
    dateToMs: ?f64,
) !bool {
    if (queryLower.len > 0) {
        const origFileName = try std.ascii.allocLowerString(allocator, try stringField(asset, "origFileName"));
        defer allocator.free(origFileName);
        const location = try std.ascii.allocLowerString(allocator, try stringField(asset, "location"));
        defer allocator.free(location);
        if (std.mem.indexOf(u8, origFileName, queryLower) == null and std.mem.indexOf(u8, location, queryLower) == null) {
            return false;
        }
    }
    if (contentTypePrefix) |prefix| {
        const assetContentType = try std.ascii.allocLowerString(allocator, try stringField(asset, "contentType"));
        defer allocator.free(assetContentType);
        if (!std.mem.startsWith(u8, assetContentType, prefix)) {
            return false;
        }
    }
    if (dateFromMs != null or dateToMs != null) {
        const photoMs = photoDateMs(asset) orelse {
            return false;
        };
        if (std.math.isNan(photoMs)) {
            return false;
        }
        if (dateFromMs != null and photoMs < dateFromMs.?) {
            return false;
        }
        if (dateToMs != null and photoMs > dateToMs.?) {
            return false;
        }
    }
    return true;
}

//
// Returns a single asset by id, or null (undefined) if not found.
//
pub fn getAsset(io: std.Io, log: ILog, bsonDatabase: *IBsonDatabase, assetId: []const u8) !?IAsset {
    const metadataCollection = try bsonDatabase.collection("metadata");
    return metadataCollection.getOne(io, log, assetId);
}

//
// Streams an asset from storage to a file on disk and returns the number of bytes written.
// Maps type to a storage prefix (asset/, display/, thumb/) and creates parent directories.
//
pub fn streamAssetToFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    assetId: []const u8,
    outputPath: []const u8,
    @"type": []const u8,
) !u64 {
    const storageKey = try mapAssetTypeToStorageKey(allocator, @"type", assetId);
    defer allocator.free(storageKey);
    try std.Io.Dir.cwd().createDirPath(io, node_path.dirname(outputPath));

    // The output file is created before the read stream is opened, so a missing asset fails with the output file
    // already made.
    const outputFile = try std.Io.Dir.cwd().createFile(io, outputPath, .{});
    defer outputFile.close(io);

    const readStream = try assetStorage.readStream(allocator, io, log, storageKey);
    defer readStream.destroy(allocator, io);
    var writeBuffer: [64 * 1024]u8 = undefined;
    var fileWriter = outputFile.writerStreaming(io, &writeBuffer);
    const bytesWritten = try readStream.reader().streamRemaining(&fileWriter.interface);
    try fileWriter.interface.flush();
    return bytesWritten;
}

//
// Maps an MCP asset export type to a storage path.
//
fn mapAssetTypeToStorageKey(allocator: std.mem.Allocator, @"type": []const u8, assetId: []const u8) ![]const u8 {
    if (std.mem.eql(u8, @"type", "display")) {
        return storage_zig.storage_factory.pathJoin(allocator, &.{ "display", assetId });
    }
    if (std.mem.eql(u8, @"type", "thumb")) {
        return storage_zig.storage_factory.pathJoin(allocator, &.{ "thumb", assetId });
    }
    return storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
}
