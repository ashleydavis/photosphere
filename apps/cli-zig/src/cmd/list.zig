const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const serialization = @import("serialization-zig");
const bdb = @import("bdb-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const format = @import("../lib/format.zig");
const common = @import("../lib/clack/prompts/common.zig");
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const readEncryptionHeader = storage_zig.read_encryption_header.readEncryptionHeader;
const parseInt = utils.js_number.parseInt;
const js_value = bdb.js_value;
const js_date = serialization.js_date;
const BsonValue = serialization.bson.BsonValue;
const BsonDocument = serialization.bson.BsonDocument;

//
// An asset record from the metadata collection's sort index.
//
const IAsset = bdb.sort_index.ISortIndexRecord;

//
// Options of the list command.
// The base options are in `base`.
//
pub const IListCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Number of files to display per page
    //
    pageSize: ?[]const u8 = null,
};

//
// Command that lists all files in the database with pagination
//
pub fn listCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IListCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const bsonDatabase = loaded.bsonDatabase;
    const rawAssetStorage = loaded.rawAssetStorage;
    const pageSizeText = if (options.pageSize) |pageSize| (if (pageSize.len > 0) pageSize else "20") else "20";
    const pageSize = parseInt(pageSizeText, 10);

    const metadataDatabase = bsonDatabase;
    const metadataCollection = try metadataDatabase.collection("metadata");

    log.info("");
    const message_59_1 = try pc.blue(allocator, "\u{1F4C1} Database Files");
    defer allocator.free(message_59_1);
    const message_59_2 = try pc.bold(allocator, message_59_1);
    defer allocator.free(message_59_2);
    log.info(message_59_2);
    log.info("");
    log.info("Files are sorted by date (newest first).");
    log.info("");

    var nextPageId: ?[]const u8 = null;
    var pageNumber: u32 = 1;
    var totalDisplayed: usize = 0;

    //
    // The sort index page being shown and how many of its records have been shown. A sort index page holds up
    // to 1500 records, far more than a page of the list, so it is shown a page size at a time before the next
    // sort index page is read.
    //
    var sortIndexPage: ?bdb.sort_index.ISortIndexResult = null;
    var sortIndexPageShown: usize = 0;

    while (true) {
        if (sortIndexPage == null) {
            sortIndexPage = try (try metadataCollection.sortIndex("photoDate", .desc)).getPage(io, log, nextPageId);
        }
        const result = sortIndexPage.?;
        std.debug.assert(sortIndexPageShown <= result.records.len);

        if (result.records.len == 0) {
            if (totalDisplayed == 0) {
                const message_82_1 = try pc.yellow(allocator, "No files found in the database.");
                defer allocator.free(message_82_1);
                log.info(message_82_1);
            }
            else {
                const message_85_1 = try std.fmt.allocPrint(allocator, "\nEnd of results. Displayed {d} files total.", .{totalDisplayed});
                defer allocator.free(message_85_1);
                const message_85_2 = try pc.green(allocator, message_85_1);
                defer allocator.free(message_85_2);
                log.info(message_85_2);
            }
            break;
        }

        const unshownRecords = result.records[sortIndexPageShown..];
        const pageRecords = unshownRecords[0..sliceEnd(unshownRecords.len, pageSize)];

        //
        // Read encryption headers for each record. Each record id and asset path is freed once its header has
        // been read; the headers themselves are freed once the page has been displayed.
        //
        {
            const encryptionHeaders = try allocator.alloc(?[]const u8, pageRecords.len);
            for (encryptionHeaders) |*header| {
                header.* = null;
            }
            errdefer {
                for (encryptionHeaders) |header| {
                    if (header) |hash| {
                        allocator.free(hash);
                    }
                }
                allocator.free(encryptionHeaders);
            }
            for (pageRecords, 0..) |record, recordIndex| {
                const recordId = try js_value.toString(allocator, record.get("_id").?);
                defer allocator.free(recordId);
                const assetPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", recordId });
                defer allocator.free(assetPath);
                const hash = try readEncryptionHeader(allocator, io, log, rawAssetStorage, assetPath);
                encryptionHeaders[recordIndex] = hash;
            }

            // Display current page
            try displayPage(log, allocator, pageRecords, pageNumber, pageSize, encryptionHeaders);

            //
            // The page has been displayed, so free the headers and their array. This happens before the wait for
            // input, whose end-of-input path exits the process without running any defers.
            //
            for (encryptionHeaders) |header| {
                if (header) |hash| {
                    allocator.free(hash);
                }
            }
            allocator.free(encryptionHeaders);
        }
        totalDisplayed += pageRecords.len;

        //
        // A page size under 1 (0, negative or not a number) shows one slice of the sort index page and stops.
        //
        const hasMoreInSortIndexPage = pageSize >= 1 and sortIndexPageShown + pageRecords.len < result.records.len;

        // Check if there are more pages
        // Either we have a nextPageId from database or we displayed less than pageSize
        const hasMorePages = hasMoreInSortIndexPage or (isSet(result.nextPageId) and @as(f64, @floatFromInt(pageRecords.len)) == pageSize);

        if (!hasMorePages) {
            const message_115_1 = try std.fmt.allocPrint(allocator, "\nEnd of results. Displayed {d} files total.", .{totalDisplayed});
            defer allocator.free(message_115_1);
            const message_115_2 = try pc.green(allocator, message_115_1);
            defer allocator.free(message_115_2);
            log.info(message_115_2);
            break;
        }

        // Wait for user input
        const message_120_1 = try pc.dim(allocator, "Press Enter or any key for next page, Ctrl+C to exit...");
        log.info(message_120_1);
        allocator.free(message_120_1);
        const shouldContinue = try waitForUserInput(io);
        if (!shouldContinue) {
            const message_123_1 = try std.fmt.allocPrint(allocator, "\nDisplayed {d} files. Exiting.", .{totalDisplayed});
            defer allocator.free(message_123_1);
            const message_123_2 = try pc.cyan(allocator, message_123_1);
            defer allocator.free(message_123_2);
            log.info(message_123_2);
            break;
        }

        if (hasMoreInSortIndexPage) {
            sortIndexPage = result;
            sortIndexPageShown += pageRecords.len;
        }
        else {
            //
            // The sort index page is finished: free its records and each record's field list,
            // which the caller owns.
            //
            nextPageId = result.nextPageId;
            for (result.records) |record| {
                var mutableRecord = record;
                mutableRecord.deinitFields(metadataCollection.allocator);
            }
            metadataCollection.allocator.free(result.records);
            sortIndexPage = null;
            sortIndexPageShown = 0;
        }
        pageNumber += 1;
    }

    //
    // The loop broke while a sort index page was still being shown: free its records and each
    // record's field list.
    //
    if (sortIndexPage) |page| {
        for (page.records) |record| {
            var mutableRecord = record;
            mutableRecord.deinitFields(metadataCollection.allocator);
        }
        metadataCollection.allocator.free(page.records);
    }

    exit(io, allocator, log, 0);
}

//
// The end index of the records on a page for a floating point page size: NaN is 0, a negative end
// counts back from the length, and the end is clamped to the length.
//
fn sliceEnd(length: usize, pageSize: f64) usize {
    if (std.math.isNan(pageSize)) {
        return 0;
    }
    const lengthValue: f64 = @floatFromInt(length);
    const end = @trunc(pageSize);
    if (end < 0) {
        return @intFromFloat(@max(lengthValue + end, 0));
    }
    return @intFromFloat(@min(end, lengthValue));
}

//
// Whether an optional page id is present and not empty.
//
fn isSet(pageId: ?[]const u8) bool {
    return pageId != null and pageId.?.len > 0;
}

//
// Whether an optional field value counts as set (a missing field is undefined, which does not).
//
fn isTruthy(value: ?BsonValue) bool {
    const present = value orelse return false;
    return switch (present) {
        .number, .double => |number| number != 0 and !std.math.isNan(number),
        .int32 => |number| number != 0,
        .int64 => |number| number != 0,
        .string => |text| text.len > 0,
        .undefined, .null => false,
        .boolean => |boolean| boolean,
        else => true,
    };
}

//
// The time value of `new Date(value)` for a photo date: an ISO string is parsed, a Date keeps its time and a
// number is the time itself; anything else is an invalid date.
//
fn dateTime(allocator: std.mem.Allocator, value: BsonValue) !f64 {
    return switch (value) {
        .string => |text| js_date.parseDate(text),
        .date => |milliseconds| @floatFromInt(milliseconds),
        .number, .double => |number| number,
        .int32 => |number| @floatFromInt(number),
        .int64 => |number| @floatFromInt(number),
        else => blk: {
            const text = try js_value.toString(allocator, value);
            defer allocator.free(text);
            break :blk js_date.parseDate(text);
        },
    };
}

//
// Formats `new Date(value).toLocaleDateString()`.
//
fn toLocaleDateString(allocator: std.mem.Allocator, value: BsonValue) ![]const u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try js_date.writeLocaleDateString(&writer.writer, try dateTime(allocator, value));
    // The caller frees the result, so it must be an allocation of exactly the written length.
    return try writer.toOwnedSlice();
}

//
// Gets the properties of an asset, or null when it is missing.
//
fn getProperties(record: IAsset) ?BsonDocument {
    const properties = record.get("properties") orelse return null;
    return switch (properties) {
        .document => |document| document,
        else => null,
    };
}

//
// Displays one page of records.
//
fn displayPage(log: ILog, allocator: std.mem.Allocator, records: []const IAsset, pageNumber: u32, pageSize: f64, encryptionHeaders: []const ?[]const u8) !void {
    _ = pageSize;
    const message_221_1 = try std.fmt.allocPrint(allocator, "--- Page {d} ---", .{pageNumber});
    defer allocator.free(message_221_1);
    const message_221_2 = try pc.cyan(allocator, message_221_1);
    defer allocator.free(message_221_2);
    const message_221_3 = try pc.bold(allocator, message_221_2);
    defer allocator.free(message_221_3);
    log.info(message_221_3);

    for (records, 0..) |record, recordIndex| {
        const photoDate = record.get("photoDate");
        const date = if (isTruthy(photoDate)) try toLocaleDateString(allocator, photoDate.?) else "Unknown";
        defer {
            if (isTruthy(photoDate)) {
                allocator.free(date);
            }
        }
        const fileSize = if (getProperties(record)) |properties| properties.get("fileSize") else null;
        const size = if (isTruthy(fileSize)) try format.formatBytes(allocator, try js_value.toNumber(allocator, fileSize.?), format.defaultFormatBytesOptions) else "Unknown";
        defer {
            if (isTruthy(fileSize)) {
                allocator.free(size);
            }
        }
        const width = record.get("width");
        const height = record.get("height");
        const hasDimensions = isTruthy(width) and isTruthy(height);
        const widthText = if (hasDimensions) try js_value.toString(allocator, width.?) else "";
        defer {
            if (hasDimensions) {
                allocator.free(widthText);
            }
        }
        const heightText = if (hasDimensions) try js_value.toString(allocator, height.?) else "";
        defer {
            if (hasDimensions) {
                allocator.free(heightText);
            }
        }
        const dimensions = if (hasDimensions) try std.fmt.allocPrint(allocator, "{s}\u{00D7}{s}", .{ widthText, heightText }) else "";
        defer {
            if (hasDimensions) {
                allocator.free(dimensions);
            }
        }
        const encHeader = encryptionHeaders[recordIndex];
        const encStatus = if (encHeader) |header|
            try std.fmt.allocPrint(allocator, "encrypted (key: {x})", .{header})
        else
            "unencrypted";
        defer {
            if (encHeader != null) {
                allocator.free(encStatus);
            }
        }

        const origFileName = record.get("origFileName");
        const contentType = record.get("contentType");
        const fileName = if (isTruthy(origFileName)) try js_value.toString(allocator, origFileName.?) else "Unknown";
        defer {
            if (isTruthy(origFileName)) {
                allocator.free(fileName);
            }
        }
        const typeName = if (isTruthy(contentType)) try js_value.toString(allocator, contentType.?) else "Unknown";
        defer {
            if (isTruthy(contentType)) {
                allocator.free(typeName);
            }
        }
        const dimensionsText = if (dimensions.len > 0) try std.fmt.allocPrint(allocator, " | {s}", .{dimensions}) else "";
        defer {
            if (dimensions.len > 0) {
                allocator.free(dimensionsText);
            }
        }

        const message_243_1 = try js_value.toString(allocator, record.get("_id").?);
        defer allocator.free(message_243_1);
        const message_243_2 = try pc.blue(allocator, message_243_1);
        defer allocator.free(message_243_2);
        const message_243_3 = try pc.green(allocator, fileName);
        defer allocator.free(message_243_3);
        const message_243_4 = try std.fmt.allocPrint(allocator, "{s} {s}", .{ message_243_2, message_243_3 });
        defer allocator.free(message_243_4);
        log.info(message_243_4);
        const message_244_1 = try std.fmt.allocPrint(allocator, "  Date: {s} | Size: {s} | Type: {s}{s}", .{ date, size, typeName, dimensionsText });
        defer allocator.free(message_244_1);
        log.info(message_244_1);
        const message_245_1 = try std.fmt.allocPrint(allocator, "  Encryption: {s}", .{encStatus});
        defer allocator.free(message_245_1);
        log.info(message_245_1);

        const origPath = record.get("origPath");
        if (isTruthy(origPath)) {
            const message_249_1 = try js_value.toString(allocator, origPath.?);
            defer allocator.free(message_249_1);
            const message_249_2 = try std.fmt.allocPrint(allocator, "  Path: {s}", .{message_249_1});
            defer allocator.free(message_249_2);
            log.info(message_249_2);
        }

        const coordinates = record.get("coordinates");
        if (coordinates) |coordinateValue| {
            if (coordinateValue == .document) {
                const latitude = coordinateValue.document.get("lat") orelse BsonValue.undefined;
                const longitude = coordinateValue.document.get("lng") orelse BsonValue.undefined;
                if (isTruthy(latitude) and isTruthy(longitude)) {
                    const message_258_1 = try js_value.toString(allocator, longitude);
                    defer allocator.free(message_258_1);
                    const message_258_2 = try js_value.toString(allocator, latitude);
                    defer allocator.free(message_258_2);
                    const message_258_3 = try std.fmt.allocPrint(allocator, "  Coordinates: {s}, {s}", .{ message_258_1, message_258_2 });
                    defer allocator.free(message_258_3);
                    log.info(message_258_3);
                }
            }
        }

        const location = record.get("location");
        if (isTruthy(location)) {
            const message_265_1 = try js_value.toString(allocator, location.?);
            defer allocator.free(message_265_1);
            const message_265_2 = try std.fmt.allocPrint(allocator, "  Location: {s}", .{message_265_1});
            defer allocator.free(message_265_2);
            log.info(message_265_2);
        }

        log.info("");
    }
}

//
// Waits for a key press on stdin: Ctrl+C returns false, any other key true. stdin must be a TTY, otherwise
// setting raw mode fails and the command throws.
//
fn waitForUserInput(io: std.Io) !bool {
    const stdin = common.resolveInput(io, .{});
    if (!stdin.isTTY()) {
        return utils.errors.throwError("stdin.setRawMode is not a function", .{});
    }
    try stdin.setRawMode(true);

    // The first chunk of input is the key.
    stdin.reader.fillMore() catch |err| switch (err) {
        error.EndOfStream => {
            // Nothing keeps the process alive once stdin ends, so it exits with 0.
            try stdin.setRawMode(false);
            std.process.exit(0);
        },
        else => return err,
    };
    const key = stdin.reader.buffered();
    const isEnter = std.mem.eql(u8, key, "\r") or std.mem.eql(u8, key, "\n");
    const isCtrlC = std.mem.eql(u8, key, "\u{0003}");
    stdin.reader.tossBuffered();
    try stdin.setRawMode(false);

    if (isEnter) {
        // Enter key - continue to next page
        return true;
    }
    else if (isCtrlC) {
        // Ctrl+C - exit
        return false;
    }
    else {
        // Any other key - continue
        return true;
    }
}
