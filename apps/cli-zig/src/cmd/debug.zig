const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const serialization_zig = @import("serialization-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const bdb = @import("bdb-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const api = @import("api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const errorMessage = utils.errors.errorMessage;
const throwError = utils.errors.throwError;
const exit = node_utils.termination.exit;
const path = node_utils.path;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const merkle_tree = merkle_tree_zig.merkle_tree;
const visualizeTree = merkle_tree_zig.visualize.visualizeTree;
const iterateLeaves = merkle_tree.iterateLeaves;
const MerkleNode = merkle_tree.MerkleNode;
const SortNode = merkle_tree.SortNode;
const compareNames = merkle_tree.compareNames;
const getItemInfo = merkle_tree.getItemInfo;
const loadDatabaseMerkleTree = bdb.merkle_tree.loadDatabaseMerkleTree;
const loadCollectionMerkleTree = bdb.merkle_tree.loadCollectionMerkleTree;
const loadShardMerkleTree = bdb.merkle_tree.loadShardMerkleTree;
const listShards = bdb.merkle_tree.listShards;
const hashRecord = bdb.merkle_tree.hashRecord;
const js_value = bdb.js_value;
const loadMerkleTree = node_api.tree.loadMerkleTree;
const buildFilesTree = node_api.tree.buildFilesTree;
const getDatabaseSummary = node_api.media_file_database.getDatabaseSummary;
const removeAsset = node_api.media_file_database.removeAsset;
const ensureSortIndex = node_api.media_file_database.ensureSortIndex;
const stampDatabaseModified = node_api.tree.stampDatabaseModified;
const acquireWriteLock = api.write_lock.acquireWriteLock;
const releaseWriteLock = api.write_lock.releaseWriteLock;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const bson = serialization_zig.bson;
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;
const jsonParse = serialization_zig.json_parse.jsonParse;
const writeIsoString = serialization_zig.js_date.writeIsoString;

//
// Options of the debug merkle-tree command.
// The base options are in `base`.
//
pub const IDebugMerkleTreeCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    // Shows the records of each shard.
    records: ?bool = null,

    // Shows every field of the records, without truncating long strings.
    all: ?bool = null,

    // Prints each files tree leaf's path, size, modified time and hash instead of the tree visualization.
    leaf_details: ?bool = null,
};

//
// Helper function to truncate long string values and limit object fields for display
// The caller passes the limits (the usual values being 100, 5 and false). A string is cut after
// maxLength UTF-16 code units.
//
fn truncateLongStrings(allocator: std.mem.Allocator, obj: BsonValue, maxLength: usize, maxFields: usize, showAllFields: bool) !BsonValue {
    if (obj == .string) {
        if (js_value.utf16Length(obj.string) > maxLength) {
            return .{
                .string = try std.mem.concat(allocator, u8, &.{ try utf16Substring(allocator, obj.string, maxLength), "..." }),
            };
        }
        return obj;
    }

    if (obj == .array) {
        const truncated = try allocator.alloc(BsonValue, obj.array.len);
        for (obj.array, 0..) |item, itemIndex| {
            truncated[itemIndex] = try truncateLongStrings(allocator, item, maxLength, maxFields, showAllFields);
        }
        return .{
            .array = truncated,
        };
    }

    if (obj != .null and std.mem.eql(u8, js_value.typeOf(obj), "object")) {
        const entries = try objectEntries(allocator, obj);
        var result: BsonDocument = .empty;

        // If showAllFields is true, use all entries; otherwise limit to maxFields
        const limitedEntries = if (showAllFields) entries else entries[0..@min(maxFields, entries.len)];

        for (limitedEntries) |entry| {
            try result.put(allocator, entry.key, try truncateLongStrings(allocator, entry.value, maxLength, maxFields, showAllFields));
        }

        // If there are more fields than the limit and we're not showing all, add an indicator
        if (!showAllFields and entries.len > maxFields) {
            try result.put(allocator, "...", .{
                .string = try std.fmt.allocPrint(allocator, "{d} more fields", .{entries.len - maxFields}),
            });
        }

        return .{
            .document = result,
        };
    }

    return obj;
}

//
// Returns the first `length` UTF-16 code units of a string. Cut in the middle of a surrogate pair, the string ends
// with the lone high surrogate, held as WTF-8, which the JSON writer writes as a `\u` escape.
//
pub fn utf16Substring(allocator: std.mem.Allocator, text: []const u8, length: usize) ![]const u8 {
    var units: usize = 0;
    const view = try std.unicode.Utf8View.init(text);
    var iterator = view.iterator();
    while (units < length) {
        const codePoint = iterator.nextCodepoint() orelse {
            break;
        };
        const codePointUnits: usize = if (codePoint >= 0x10000) 2 else 1;
        if (units + codePointUnits > length) {
            const highSurrogate: u16 = @intCast(0xD800 + ((codePoint - 0x10000) >> 10));
            const start = iterator.i - 4;
            return std.mem.concat(allocator, u8, &.{ text[0..start], &.{ 0xED, 0xA0 | @as(u8, @intCast((highSurrogate >> 6) & 0x0F)), 0x80 | @as(u8, @intCast(highSurrogate & 0x3F)) } });
        }
        units += codePointUnits;
    }
    return text[0..iterator.i];
}

//
// Returns the name and value of each field of an object. A document gives its fields, a Date has no fields and a
// Long has low, high and unsigned.
//
fn objectEntries(allocator: std.mem.Allocator, value: BsonValue) ![]const bson.BsonField {
    switch (value) {
        .document => |document| {
            return document.fields.items;
        },
        .date => {
            return &.{};
        },
        .int64 => {
            const long = try js_value.applyToJson(allocator, value);
            return long.document.fields.items;
        },
        else => {
            return throwError("Object.entries of a {s} is not ported.", .{@tagName(value)});
        },
    }
}

//
// Indents each line of a text.
//
fn indentLines(allocator: std.mem.Allocator, text: []const u8, indent: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |line| {
            allocator.free(line);
        }
        lines.deinit(allocator);
    }
    var iterator = std.mem.splitScalar(u8, text, '\n');
    while (iterator.next()) |line| {
        const indented = try std.mem.concat(allocator, u8, &.{ indent, line });
        errdefer allocator.free(indented);
        try lines.append(allocator, indented);
    }
    return std.mem.join(allocator, "\n", lines.items);
}

//
// Returns a line of repeated characters.
//
fn repeat(allocator: std.mem.Allocator, character: u8, count: usize) ![]const u8 {
    const line = try allocator.alloc(u8, count);
    @memset(line, character);
    return line;
}

//
// Command to visualize all merkle trees in a media file database.
//
pub fn debugMerkleTreeCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IDebugMerkleTreeCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const assetStorage = loaded.assetStorage;
    const bsonDatabase = loaded.bsonDatabase;

    if (options.leaf_details orelse false) {
        const merkleTree = try loadMerkleTree(allocator, io, log, assetStorage) orelse {
            log.err("No files merkle tree found.");
            exit(io, allocator, log, 1);
        };
        var ownedTree = merkleTree;
        defer ownedTree.deinit(allocator);
        var leaves = iterateLeaves(SortNode, allocator, ownedTree.sort);
        defer leaves.deinit();
        while (try leaves.next()) |leaf| {
            const name = leaf.name orelse {
                continue;
            };
            const contentHash = leaf.contentHash orelse {
                continue;
            };
            const lastModified = leaf.lastModified orelse {
                continue;
            };
            const hashHex = try std.fmt.allocPrint(allocator, "{x}", .{contentHash});
            defer allocator.free(hashHex);
            const line = try std.fmt.allocPrint(allocator, "LEAF\t{s}\t{d}\t{d}\t{s}", .{ name, leaf.size, lastModified, hashHex });
            defer allocator.free(line);
            log.info(line);
        }
        exit(io, allocator, log, 0);
    }

    log.info("");
    const message_196_1 = try pc.blue(allocator, "\u{1F333} Merkle Trees Visualization");
    defer allocator.free(message_196_1);
    const message_196_2 = try pc.bold(allocator, message_196_1);
    defer allocator.free(message_196_2);
    log.info(message_196_2);
    log.info("");

    // Get and display the aggregate root hash
    const summary = try getDatabaseSummary(allocator, io, log, assetStorage);
    const message_201_1 = try pc.cyan(allocator, "Aggregate Root Hash:");
    defer allocator.free(message_201_1);
    log.info(message_201_1);
    const message_202_1 = try repeat(allocator, '=', 60);
    defer allocator.free(message_202_1);
    log.info(message_202_1);
    const message_203_1 = try pc.white(allocator, summary.fullHash);
    defer allocator.free(message_203_1);
    log.info(message_203_1);
    log.info("");

    // Show files merkle tree
    const message_207_1 = try pc.cyan(allocator, "Files Merkle Tree (.db/files.dat):");
    defer allocator.free(message_207_1);
    log.info(message_207_1);
    const message_208_1 = try repeat(allocator, '=', 60);
    defer allocator.free(message_208_1);
    log.info(message_208_1);
    const filesTree = try loadMerkleTree(allocator, io, log, assetStorage);
    if (filesTree) |tree| {
        const filesVisualization = try visualizeTree(allocator, &tree);
        log.info(filesVisualization);
    }
    else {
        const message_215_1 = try pc.yellow(allocator, "No files merkle tree found.");
        defer allocator.free(message_215_1);
        log.info(message_215_1);
    }

    // Show BSON database merkle tree if it exists (v6: .db/bson)
    const databaseTree = try loadDatabaseMerkleTree(allocator, io, log, assetStorage, ".db/bson");

    if (databaseTree) |tree| {
        log.info("");
        const message_223_1 = try pc.cyan(allocator, "BSON Database Merkle Tree (.db/bson/db.dat):");
        defer allocator.free(message_223_1);
        log.info(message_223_1);
        const message_224_1 = try repeat(allocator, '=', 60);
        defer allocator.free(message_224_1);
        log.info(message_224_1);
        const databaseVisualization = try visualizeTree(allocator, &tree);
        log.info(databaseVisualization);

        // Show all collection trees
        log.info("");
        const message_230_1 = try pc.cyan(allocator, "Collection Merkle Trees:");
        defer allocator.free(message_230_1);
        log.info(message_230_1);
        const message_231_1 = try repeat(allocator, '=', 60);
        defer allocator.free(message_231_1);
        log.info(message_231_1);

        const collections = try bsonDatabase.collections(io);
        defer {
            for (collections) |collectionName| {
                allocator.free(collectionName);
            }
            allocator.free(collections);
        }

        if (collections.len == 0) {
            const message_236_1 = try pc.yellow(allocator, "No collections found in database.");
            defer allocator.free(message_236_1);
            log.info(message_236_1);
        }
        else {
            for (collections) |collectionName| {
                const collectionTree = try loadCollectionMerkleTree(allocator, io, log, assetStorage, ".db/bson", collectionName);
                if (collectionTree) |loadedCollectionTree| {
                    log.info("");
                    const message_243_1 = try std.fmt.allocPrint(allocator, "Collection: {s}", .{collectionName});
                    defer allocator.free(message_243_1);
                    const message_243_2 = try pc.cyan(allocator, message_243_1);
                    defer allocator.free(message_243_2);
                    log.info(message_243_2);
                    const message_244_1 = try repeat(allocator, '-', 60);
                    defer allocator.free(message_244_1);
                    log.info(message_244_1);
                    const collectionVisualization = try visualizeTree(allocator, &loadedCollectionTree);
                    log.info(collectionVisualization);
                }
                else {
                    log.info("");
                    const message_250_1 = try std.fmt.allocPrint(allocator, "Collection: {s}", .{collectionName});
                    defer allocator.free(message_250_1);
                    const message_250_2 = try pc.cyan(allocator, message_250_1);
                    defer allocator.free(message_250_2);
                    log.info(message_250_2);
                    const message_251_1 = try pc.yellow(allocator, "  (no merkle tree found)");
                    defer allocator.free(message_251_1);
                    log.info(message_251_1);
                }

                const collection = try bsonDatabase.collection(collectionName);

                // Show all shard trees for this collection
                const shardIds = try listShards(allocator, io, assetStorage, ".db/bson", collectionName);
                defer {
                    for (shardIds) |shardId| {
                        allocator.free(shardId);
                    }
                    allocator.free(shardIds);
                }
                for (shardIds) |shardId| {
                    const shardTree = try loadShardMerkleTree(allocator, io, log, assetStorage, ".db/bson", collectionName, shardId);
                    if (shardTree) |loadedShardTree| {
                        log.info("");
                        const message_262_1 = try std.fmt.allocPrint(allocator, "  Shard: {s}", .{shardId});
                        defer allocator.free(message_262_1);
                        const message_262_2 = try pc.cyan(allocator, message_262_1);
                        defer allocator.free(message_262_2);
                        log.info(message_262_2);
                        const message_263_1 = try repeat(allocator, '-', 58);
                        defer allocator.free(message_263_1);
                        const message_263_2 = try std.mem.concat(allocator, u8, &.{ "  ", message_263_1 });
                        defer allocator.free(message_263_2);
                        log.info(message_263_2);
                        const shardVisualization = try visualizeTree(allocator, &loadedShardTree);
                        // Indent shard visualization
                        const indentedVisualization = try indentLines(allocator, shardVisualization, "  ");
                        log.info(indentedVisualization);
                    }
                    else {
                        log.info("");
                        const message_271_1 = try std.fmt.allocPrint(allocator, "    No shard tree found for shard {s}", .{shardId});
                        defer allocator.free(message_271_1);
                        const message_271_2 = try pc.yellow(allocator, message_271_1);
                        defer allocator.free(message_271_2);
                        log.info(message_271_2);
                    }

                    // Show records if --records flag is set (even if no shard tree)
                    if (options.records orelse false) {
                        const shard = try collection.shard(shardId);

                        const shardRecords = try shard.records(io, log);
                        if (shardRecords.count() > 0) {
                            log.info("");
                            const message_281_1 = try std.fmt.allocPrint(allocator, "    Records in shard {s}:", .{shardId});
                            defer allocator.free(message_281_1);
                            const message_281_2 = try pc.cyan(allocator, message_281_1);
                            defer allocator.free(message_281_2);
                            log.info(message_281_2);
                            for (shardRecords.keys(), shardRecords.values()) |recordId, record| {
                                // Compute hash for the record
                                const hashedItem = try hashRecord(allocator, io, record._id, record.fields);
                                const hashHex = try std.fmt.allocPrint(allocator, "{x}", .{hashedItem.hash});

                                const message_287_1 = try std.fmt.allocPrint(allocator, "      {s}:", .{recordId});
                                defer allocator.free(message_287_1);
                                const message_287_2 = try pc.white(allocator, message_287_1);
                                defer allocator.free(message_287_2);
                                log.info(message_287_2);
                                const message_288_1 = try std.fmt.allocPrint(allocator, "        Hash: {s}", .{hashHex});
                                defer allocator.free(message_288_1);
                                log.info(message_288_1);
                                // Truncate long strings unless --all is used
                                const recordValue: BsonValue = .{
                                    .document = try BsonDocument.fromFields(allocator, &.{
                                        .{
                                            .key = "_id",
                                            .value = .{
                                                .string = record._id,
                                            },
                                        },
                                        .{
                                            .key = "fields",
                                            .value = .{
                                                .document = record.fields,
                                            },
                                        },
                                        .{
                                            .key = "metadata",
                                            .value = .{
                                                .document = record.metadata,
                                            },
                                        },
                                    }),
                                };
                                const recordToDisplay = if (options.all orelse false) recordValue else try truncateLongStrings(allocator, recordValue, 100, 5, false);
                                const recordJson = try js_value.jsonStringifyIndented(allocator, recordToDisplay);
                                // Indent each line of the JSON
                                const indentedJson = try indentLines(allocator, recordJson, "        ");
                                log.info(indentedJson);
                            }
                        }
                        else {
                            log.info("");
                            const message_321_1 = try std.fmt.allocPrint(allocator, "    No records in shard {s}", .{shardId});
                            defer allocator.free(message_321_1);
                            const message_321_2 = try pc.yellow(allocator, message_321_1);
                            defer allocator.free(message_321_2);
                            log.info(message_321_2);
                        }
                    }
                }
            }
        }
    }
    else {
        log.info("");
        const message_330_1 = try pc.yellow(allocator, "No BSON database merkle tree found (database may not have BSON collections yet).");
        defer allocator.free(message_330_1);
        log.info(message_330_1);
    }

    log.info("");

    exit(io, allocator, log, 0);
}

//
// Options of the debug find-collisions command
// The base options, which include the
// source database directory (`db`), are in `base`.
//
pub const IDebugFindCollisionsCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Output JSON file path.
    //
    output: ?[]const u8 = null,
};

//
// Options of the debug find-duplicates command
// The base options, which include the
// source database directory (`db`, needed to read files), are in `base`.
//
pub const IDebugFindDuplicatesCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Input JSON file path from find-collisions.
    //
    input: ?[]const u8 = null,

    //
    // Output JSON file path.
    //
    output: ?[]const u8 = null,
};

//
// Options of the debug remove-duplicates command
// The base options, which include the
// source database directory (`db`), are in `base`.
//
pub const IDebugRemoveDuplicatesCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Input JSON file path from find-duplicates.
    //
    input: ?[]const u8 = null,
};

//
// The asset IDs found for one hash.
//
const IHashAssetIds = struct {
    // The hash, in hex.
    hash: []const u8,

    // The asset IDs whose files have the hash.
    assetIds: []const []const u8,
};

//
// Sorts collisions by the number of asset IDs, most first. The sort is stable.
//
fn moreAssetIds(context: void, left: IHashAssetIds, right: IHashAssetIds) bool {
    _ = context;
    return left.assetIds.len > right.assetIds.len;
}

//
// Resolves an input or output path of the collision commands: an absolute path is used as it is and a relative path
// is joined to the database directory, while no path gives the default file in the database directory.
//
fn resolveDatabaseFilePath(allocator: std.mem.Allocator, option: ?[]const u8, dbDirResolved: []const u8, defaultFileName: []const u8) ![]const u8 {
    if (option) |filePath| {
        if (filePath.len > 0) {
            return if (path.isAbsolute(filePath)) filePath else try path.join(allocator, &.{ dbDirResolved, filePath });
        }
    }
    return path.join(allocator, &.{ dbDirResolved, defaultFileName });
}

//
// What reading a JSON input file of find-duplicates and remove-duplicates gives: the parsed JSON, or the message
// printed when it fails.
//
const IInputFileResult = union(enum) {
    // The parsed JSON.
    parsed: BsonValue,

    // The message of the error that reading or parsing the file threw.
    failure: []const u8,
};

//
// Reads and parses a JSON input file.
//
fn readInputFile(allocator: std.mem.Allocator, io: std.Io, inputPath: []const u8) !IInputFileResult {
    const inputContent = node_utils.node_fs.readFile(allocator, io, inputPath) catch |err| {
        return .{
            .failure = errorMessage(err),
        };
    };
    const parsed = jsonParse(allocator, inputContent) catch |err| {
        return .{
            .failure = try std.fmt.allocPrint(allocator, "JSON Parse error: {s}", .{@errorName(err)}),
        };
    };
    return .{
        .parsed = parsed,
    };
}

//
// Gets the fields of a parsed JSON object. The contents are not checked. Anything but an object throws.
//
fn expectObject(value: BsonValue, description: []const u8) ![]const bson.BsonField {
    if (value != .document) {
        return throwError("{s} that is not an object is not ported.", .{description});
    }
    return value.document.fields.items;
}

//
// Gets the elements of a parsed JSON array. Anything but an array throws.
//
fn expectArray(value: BsonValue, description: []const u8) ![]const BsonValue {
    if (value != .array) {
        return throwError("{s} that is not an array is not ported.", .{description});
    }
    return value.array;
}

//
// Gets a property of a parsed JSON object, undefined when it is not there.
//
fn property(value: BsonValue, name: []const u8, description: []const u8) !BsonValue {
    const fields = try expectObject(value, description);
    for (fields) |field| {
        if (std.mem.eql(u8, field.key, name)) {
            return field.value;
        }
    }
    return .undefined;
}

//
// Resolves the database directory of the collision commands: --db, or the directory picked for an existing
// database.
//
fn resolveDbDir(allocator: std.mem.Allocator, io: std.Io, log: ILog, options: *const IBaseCommandOptions) ![]const u8 {
    const nonInteractive = options.yes orelse false;

    if (options.db) |db| {
        return db;
    }
    const cwd = if (options.cwd != null and options.cwd.?.len > 0) options.cwd.? else try std.process.currentPathAlloc(io, allocator);
    return getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
}

//
// Command that finds hash collisions (same hash, different asset IDs).
//
pub fn debugFindCollisionsCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IDebugFindCollisionsCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const dbDir = try resolveDbDir(allocator, io, log, &options.base);

    // Load the database
    const loaded = try loadDatabase(allocator, io, log, dbDir, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const assetStorage = loaded.assetStorage;
    const dbDirResolved = loaded.databaseDir;

    log.info("");
    log.info("Finding hash collisions in database:");
    const message_515_1 = try pc.cyan(allocator, dbDirResolved);
    defer allocator.free(message_515_1);
    const message_515_2 = try std.fmt.allocPrint(allocator, "  Database: {s}", .{message_515_1});
    defer allocator.free(message_515_2);
    log.info(message_515_2);
    log.info("");

    // Load merkle tree from the database
    writeProgress(log, "Loading merkle tree...");
    const merkleTree = try loadMerkleTree(allocator, io, log, assetStorage);
    if (merkleTree == null or merkleTree.?.merkle == null) {
        clearProgressMessage(log);
        const message_523_1 = try pc.red(allocator, "Error: Failed to load database merkle tree");
        defer allocator.free(message_523_1);
        log.info(message_523_1);
        exit(io, allocator, log, 1);
    }

    // Collect all leaf nodes from asset subdirectory and group by hash
    writeProgress(log, "Walking merkle tree to find collisions...");
    var hashMap: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty; // hash -> array of asset IDs

    const merkleRoot = merkleTree.?.merkle.?;
    var leaves = iterateLeaves(MerkleNode, allocator, merkleRoot);
    while (try leaves.next()) |leaf| {
        const leafName = leaf.name orelse {
            continue;
        };
        if (leafName.len == 0) {
            continue;
        }

        // Only consider files in the asset subdirectory
        if (!std.mem.startsWith(u8, leafName, "asset/")) {
            continue;
        }

        // Extract asset ID from path (asset/{assetId})
        const assetId = leafName[6..];

        const hashHex = try std.fmt.allocPrint(allocator, "{x}", .{leaf.hash});
        const assetIds = try hashMap.getOrPut(allocator, hashHex);
        if (!assetIds.found_existing) {
            assetIds.value_ptr.* = .empty;
        }
        try assetIds.value_ptr.append(allocator, assetId);
    }

    clearProgressMessage(log);

    // Find collisions (hashes with more than one asset ID)
    var collisions: std.ArrayList(IHashAssetIds) = .empty;
    for (hashMap.keys(), hashMap.values()) |hash, assetIds| {
        if (assetIds.items.len > 1) {
            try collisions.append(allocator, .{
                .hash = hash,
                .assetIds = assetIds.items,
            });
        }
    }
    std.sort.block(IHashAssetIds, collisions.items, {}, moreAssetIds);

    // Build collisions data structure
    var collisionsData: BsonDocument = .empty;
    for (collisions.items) |collision| {
        var files: std.ArrayList(BsonValue) = .empty;
        for (collision.assetIds) |assetId| {
            const filePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
            const fileInfo = try getItemInfo(&merkleTree.?, filePath);
            if (fileInfo) |info| {
                var time: std.Io.Writer.Allocating = .init(allocator);
                try writeIsoString(&time.writer, info.lastModified);
                try files.append(allocator, .{
                    .document = try BsonDocument.fromFields(allocator, &.{
                        .{
                            .key = "assetId",
                            .value = .{
                                .string = assetId,
                            },
                        },
                        .{
                            .key = "size",
                            .value = .{
                                .number = @floatFromInt(info.length),
                            },
                        },
                        .{
                            .key = "time",
                            .value = .{
                                .string = time.written(),
                            },
                        },
                    }),
                });
            }
            else {
                try files.append(allocator, .{
                    .document = try BsonDocument.fromFields(allocator, &.{
                        .{
                            .key = "assetId",
                            .value = .{
                                .string = assetId,
                            },
                        },
                        .{
                            .key = "size",
                            .value = .{
                                .number = 0,
                            },
                        },
                        .{
                            .key = "time",
                            .value = .{
                                .string = "",
                            },
                        },
                    }),
                });
            }
        }
        try collisionsData.put(allocator, collision.hash, .{
            .array = files.items,
        });
    }

    // Write JSON file (default to collisions.json in database directory if relative path)
    const outputPath = try resolveDatabaseFilePath(allocator, options.output, dbDirResolved, "collisions.json");
    const collisionsJson = try js_value.jsonStringifyIndented(allocator, .{
        .document = collisionsData,
    });
    try node_utils.node_fs.writeFile(io, outputPath, collisionsJson);

    var totalAssetIds: usize = 0;
    for (collisions.items) |collision| {
        totalAssetIds += collision.assetIds.len;
    }

    log.info("");
    const message_647_1 = try pc.blue(allocator, "\u{1F4CA} Summary");
    defer allocator.free(message_647_1);
    const message_647_2 = try pc.bold(allocator, message_647_1);
    defer allocator.free(message_647_2);
    log.info(message_647_2);
    const message_648_1 = try std.fmt.allocPrint(allocator, "{d}", .{collisions.items.len});
    defer allocator.free(message_648_1);
    const message_648_2 = try pc.cyan(allocator, message_648_1);
    defer allocator.free(message_648_2);
    const message_648_3 = try std.fmt.allocPrint(allocator, "Total collisions: {s}", .{message_648_2});
    defer allocator.free(message_648_3);
    log.info(message_648_3);
    const message_649_1 = try std.fmt.allocPrint(allocator, "{d}", .{totalAssetIds});
    defer allocator.free(message_649_1);
    const message_649_2 = try pc.cyan(allocator, message_649_1);
    defer allocator.free(message_649_2);
    const message_649_3 = try std.fmt.allocPrint(allocator, "Total asset IDs in collisions: {s}", .{message_649_2});
    defer allocator.free(message_649_3);
    log.info(message_649_3);
    const message_650_1 = try pc.cyan(allocator, outputPath);
    defer allocator.free(message_650_1);
    const message_650_2 = try std.fmt.allocPrint(allocator, "Output file: {s}", .{message_650_1});
    defer allocator.free(message_650_2);
    log.info(message_650_2);
    log.info("");

    exit(io, allocator, log, 0);
}

//
// The asset IDs of the files of one size.
//
const ISizeGroup = struct {
    // The file size, as a floating point number.
    size: f64,

    // The asset IDs of the files of that size.
    assetIds: std.ArrayList(BsonValue),
};

//
// Command that finds duplicate assets by comparing file content.
//
pub fn debugFindDuplicatesCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IDebugFindDuplicatesCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    // Load the database first to get the directory for default paths
    const dbDir = try resolveDbDir(allocator, io, log, &options.base);

    const loaded = try loadDatabase(allocator, io, log, dbDir, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const dbDirResolved = loaded.databaseDir;

    // Get input file path (default to collisions.json in database directory)
    const inputPath = try resolveDatabaseFilePath(allocator, options.input, dbDirResolved, "collisions.json");

    const collisionsData = switch (try readInputFile(allocator, io, inputPath)) {
        .parsed => |parsed| parsed,
        .failure => |message| {
            const message_687_1 = try std.fmt.allocPrint(allocator, "Error: Failed to read input file {s}: {s}", .{ inputPath, message });
            defer allocator.free(message_687_1);
            const message_687_2 = try pc.red(allocator, message_687_1);
            defer allocator.free(message_687_2);
            log.info(message_687_2);
            exit(io, allocator, log, 1);
        },
    };

    log.info("");
    log.info("Finding duplicate assets by comparing file sizes:");
    const message_694_1 = try pc.cyan(allocator, inputPath);
    defer allocator.free(message_694_1);
    const message_694_2 = try std.fmt.allocPrint(allocator, "  Input file: {s}", .{message_694_1});
    defer allocator.free(message_694_2);
    log.info(message_694_2);
    const message_695_1 = try pc.cyan(allocator, dbDirResolved);
    defer allocator.free(message_695_1);
    const message_695_2 = try std.fmt.allocPrint(allocator, "  Database: {s}", .{message_695_1});
    defer allocator.free(message_695_2);
    log.info(message_695_2);
    log.info("");

    // Group asset IDs by file size (files with same hash and same size are duplicates)
    var duplicatesData: BsonDocument = .empty;
    const hashes = try expectObject(collisionsData, "A collisions file");

    writeProgress(log, "Grouping files by size...");
    for (hashes) |hashField| {
        const files = try expectArray(hashField.value, "A collisions entry");
        var sizeGroups: std.ArrayList(ISizeGroup) = .empty; // size -> asset IDs[]

        // Group asset IDs by their file size
        for (files) |file| {
            const sizeValue = try property(file, "size", "A collision file");
            if (sizeValue != .number) {
                return throwError("A collision file size that is not a number is not ported.", .{});
            }
            const size = sizeValue.number;
            var sizeGroup: ?*ISizeGroup = null;
            for (sizeGroups.items) |*existing| {
                // Map keys compare with SameValueZero: NaN matches NaN.
                if (existing.size == size or (std.math.isNan(existing.size) and std.math.isNan(size))) {
                    sizeGroup = existing;
                    break;
                }
            }
            if (sizeGroup == null) {
                try sizeGroups.append(allocator, .{
                    .size = size,
                    .assetIds = .empty,
                });
                sizeGroup = &sizeGroups.items[sizeGroups.items.len - 1];
            }
            try sizeGroup.?.assetIds.append(allocator, try property(file, "assetId", "A collision file"));
        }

        // Convert to output format (array of content groups)
        var contentGroups: std.ArrayList(BsonValue) = .empty;
        for (sizeGroups.items) |sizeGroup| {
            if (sizeGroup.assetIds.items.len > 0) {
                try contentGroups.append(allocator, .{
                    .document = try BsonDocument.fromFields(allocator, &.{
                        .{
                            .key = "assetIds",
                            .value = .{
                                .array = sizeGroup.assetIds.items,
                            },
                        },
                    }),
                });
            }
        }
        try duplicatesData.put(allocator, hashField.key, .{
            .array = contentGroups.items,
        });
    }
    clearProgressMessage(log);

    // Write JSON file (default to duplicates.json in database directory if relative path)
    const outputPath = try resolveDatabaseFilePath(allocator, options.output, dbDirResolved, "duplicates.json");
    const duplicatesJson = try js_value.jsonStringifyIndented(allocator, .{
        .document = duplicatesData,
    });
    try node_utils.node_fs.writeFile(io, outputPath, duplicatesJson);

    // Calculate statistics
    const totalCollisions = hashes.len;
    // True duplicates: hashes where all files have the same size (only one content group)
    var trueDuplicates: usize = 0;
    // Hash collisions: hashes where files have different sizes (multiple content groups)
    var hashCollisions: usize = 0;
    for (duplicatesData.fields.items) |field| {
        if (field.value.array.len == 1) {
            trueDuplicates += 1;
        }
        if (field.value.array.len > 1) {
            hashCollisions += 1;
        }
    }

    log.info("");
    const message_777_1 = try pc.blue(allocator, "\u{1F4CA} Summary");
    defer allocator.free(message_777_1);
    const message_777_2 = try pc.bold(allocator, message_777_1);
    defer allocator.free(message_777_2);
    log.info(message_777_2);
    const message_778_1 = try std.fmt.allocPrint(allocator, "{d}", .{totalCollisions});
    defer allocator.free(message_778_1);
    const message_778_2 = try pc.cyan(allocator, message_778_1);
    defer allocator.free(message_778_2);
    const message_778_3 = try std.fmt.allocPrint(allocator, "Total collisions: {s}", .{message_778_2});
    defer allocator.free(message_778_3);
    log.info(message_778_3);
    const message_779_1 = try std.fmt.allocPrint(allocator, "{d}", .{trueDuplicates});
    defer allocator.free(message_779_1);
    const message_779_2 = try pc.green(allocator, message_779_1);
    defer allocator.free(message_779_2);
    const message_779_3 = try std.fmt.allocPrint(allocator, "True duplicates (same content): {s}", .{message_779_2});
    defer allocator.free(message_779_3);
    log.info(message_779_3);
    const hashCollisionsText = if (hashCollisions > 0) blk: {
        const countText = try std.fmt.allocPrint(allocator, "{d}", .{hashCollisions});
        defer allocator.free(countText);
        break :blk try pc.red(allocator, countText);
    } else try pc.green(allocator, "0");
    defer allocator.free(hashCollisionsText);
    const message_781_1 = try std.fmt.allocPrint(allocator, "Hash collisions (different content): {s}", .{hashCollisionsText});
    defer allocator.free(message_781_1);
    log.info(message_781_1);
    const message_782_1 = try pc.cyan(allocator, outputPath);
    defer allocator.free(message_782_1);
    const message_782_2 = try std.fmt.allocPrint(allocator, "Output file: {s}", .{message_782_1});
    defer allocator.free(message_782_2);
    log.info(message_782_2);
    log.info("");

    exit(io, allocator, log, 0);
}

//
// Command that removes duplicate assets based on content comparison results.
//
pub fn debugRemoveDuplicatesCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IDebugRemoveDuplicatesCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    // Load the database first to get the directory for default paths
    const dbDir = try resolveDbDir(allocator, io, log, &options.base);

    const loaded = try loadDatabase(allocator, io, log, dbDir, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const dbDirResolved = loaded.databaseDir;

    // Get input file path (default to duplicates.json in database directory)
    const inputPath = try resolveDatabaseFilePath(allocator, options.input, dbDirResolved, "duplicates.json");

    // Load duplicates JSON file
    const duplicatesData = switch (try readInputFile(allocator, io, inputPath)) {
        .parsed => |parsed| parsed,
        .failure => |message| {
            const message_809_1 = try std.fmt.allocPrint(allocator, "Error: Failed to read input file {s}: {s}", .{ inputPath, message });
            defer allocator.free(message_809_1);
            const message_809_2 = try pc.red(allocator, message_809_1);
            defer allocator.free(message_809_2);
            log.info(message_809_2);
            exit(io, allocator, log, 1);
        },
    };

    log.info("");
    log.info("Removing duplicate assets:");
    const message_816_1 = try pc.cyan(allocator, inputPath);
    defer allocator.free(message_816_1);
    const message_816_2 = try std.fmt.allocPrint(allocator, "  Input file: {s}", .{message_816_1});
    defer allocator.free(message_816_2);
    log.info(message_816_2);
    const message_817_1 = try pc.cyan(allocator, dbDirResolved);
    defer allocator.free(message_817_1);
    const message_817_2 = try std.fmt.allocPrint(allocator, "  Database: {s}", .{message_817_1});
    defer allocator.free(message_817_2);
    log.info(message_817_2);
    log.info("");

    // Collect all asset IDs to remove (keep first in each content group, remove the rest)
    var assetIdsToRemove: std.ArrayList([]const u8) = .empty;
    const hashes = try expectObject(duplicatesData, "A duplicates file");

    writeProgress(log, "Analyzing duplicates...");
    for (hashes) |hashField| {
        const contentGroups = try expectArray(hashField.value, "A duplicates entry");
        for (contentGroups) |group| {
            const groupAssetIds = try expectArray(try property(group, "assetIds", "A content group"), "A content group's assetIds");
            // Keep the first asset ID, remove the rest
            if (groupAssetIds.len > 1) {
                for (groupAssetIds[1..]) |assetId| {
                    if (assetId != .string) {
                        return throwError("An asset ID that is not a string is not ported.", .{});
                    }
                    try assetIdsToRemove.append(allocator, assetId.string);
                }
            }
        }
    }
    clearProgressMessage(log);

    if (assetIdsToRemove.items.len == 0) {
        const message_843_1 = try pc.green(allocator, "No duplicate assets to remove.");
        defer allocator.free(message_843_1);
        log.info(message_843_1);
        log.info("");
        exit(io, allocator, log, 0);
    }

    const plural = if (assetIdsToRemove.items.len == 1) "" else "s";
    const message_849_1 = try std.fmt.allocPrint(allocator, "Found {d} duplicate asset{s} to remove", .{ assetIdsToRemove.items.len, plural });
    defer allocator.free(message_849_1);
    const message_849_2 = try pc.yellow(allocator, message_849_1);
    defer allocator.free(message_849_2);
    log.info(message_849_2);
    log.info("");

    // Remove each duplicate asset
    writeProgress(log, "Removing duplicate assets...");
    var removed: usize = 0;
    var errorCount: usize = 0;

    for (assetIdsToRemove.items, 0..) |assetId, index| {
        if (removeAsset(allocator, io, log, loaded.assetStorage, loaded.rawAssetStorage, sessionId, loaded.bsonDatabase, loaded.metadataCollection, assetId, false)) {
            removed += 1;
            if ((index + 1) % 10 == 0) {
                writeProgress(log, try std.fmt.allocPrint(allocator, "Removing duplicate assets... ({d}/{d})", .{ index + 1, assetIdsToRemove.items.len }));
            }
        }
        else |err| {
            errorCount += 1;
            const message_866_1 = try std.fmt.allocPrint(allocator, "Failed to remove asset {s}: {s}", .{ assetId, errorMessage(err) });
            defer allocator.free(message_866_1);
            log.verbose(message_866_1);
        }
    }
    clearProgressMessage(log);

    log.info("");
    const message_872_1 = try pc.blue(allocator, "\u{1F4CA} Summary");
    defer allocator.free(message_872_1);
    const message_872_2 = try pc.bold(allocator, message_872_1);
    defer allocator.free(message_872_2);
    log.info(message_872_2);
    const message_873_1 = try std.fmt.allocPrint(allocator, "{d}", .{removed});
    defer allocator.free(message_873_1);
    const message_873_2 = try pc.green(allocator, message_873_1);
    defer allocator.free(message_873_2);
    const message_873_3 = try std.fmt.allocPrint(allocator, "Assets removed: {s}", .{message_873_2});
    defer allocator.free(message_873_3);
    log.info(message_873_3);
    if (errorCount > 0) {
        const message_875_1 = try std.fmt.allocPrint(allocator, "{d}", .{errorCount});
        defer allocator.free(message_875_1);
        const message_875_2 = try pc.red(allocator, message_875_1);
        defer allocator.free(message_875_2);
        const message_875_3 = try std.fmt.allocPrint(allocator, "Errors: {s}", .{message_875_2});
        defer allocator.free(message_875_3);
        log.info(message_875_3);
    }
    log.info("");

    exit(io, allocator, log, 0);
}

//
// Command that deletes all sort indexes and rebuilds them completely.
//
pub fn debugBuildSortIndexCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IBaseCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const loaded = try loadDatabase(allocator, io, log, options.db, options, uuidGenerator, timestampProvider, sessionId, false);
    const metadataCollection = loaded.metadataCollection;
    const databaseDir = loaded.databaseDir;

    log.info("");
    const message_894_1 = try pc.blue(allocator, "\u{1F528} Rebuilding Sort Indexes");
    defer allocator.free(message_894_1);
    const message_894_2 = try pc.bold(allocator, message_894_1);
    defer allocator.free(message_894_2);
    log.info(message_894_2);
    const message_895_1 = try pc.cyan(allocator, databaseDir);
    defer allocator.free(message_895_1);
    const message_895_2 = try std.fmt.allocPrint(allocator, "  Database: {s}", .{message_895_1});
    defer allocator.free(message_895_2);
    log.info(message_895_2);
    log.info("");

    // List all existing sort indexes
    writeProgress(log, "Listing existing sort indexes...");
    var existingIndexes = try metadataCollection.sortIndexes(io);
    defer {
        for (existingIndexes) |index| {
            if (index.ownsFieldName) {
                allocator.free(index.fieldName);
            }
        }
        allocator.free(existingIndexes);
    }
    clearProgressMessage(log);

    if (existingIndexes.len > 0) {
        const existingPlural = if (existingIndexes.len == 1) "" else "es";
        const message_905_1 = try std.fmt.allocPrint(allocator, "Found {d} existing sort index{s}:", .{ existingIndexes.len, existingPlural });
        defer allocator.free(message_905_1);
        const message_905_2 = try pc.yellow(allocator, message_905_1);
        defer allocator.free(message_905_2);
        log.info(message_905_2);
        for (existingIndexes) |index| {
            const message_907_1 = try std.fmt.allocPrint(allocator, "  - {s} ({s})", .{ index.fieldName, @tagName(index.direction) });
            defer allocator.free(message_907_1);
            log.info(message_907_1);
        }
        log.info("");

        // Delete all existing sort indexes
        writeProgress(log, "Deleting existing sort indexes...");
        var deletedCount: usize = 0;
        for (existingIndexes) |index| {
            const sortIndex = try metadataCollection.sortIndex(index.fieldName, index.direction);
            const deleted = try sortIndex.drop(io);
            if (deleted) {
                deletedCount += 1;
            }
        }
        clearProgressMessage(log);

        const deletedPlural = if (deletedCount == 1) "" else "es";
        const message_924_1 = try std.fmt.allocPrint(allocator, "Deleted {d} sort index{s}.", .{ deletedCount, deletedPlural });
        defer allocator.free(message_924_1);
        const message_924_2 = try pc.green(allocator, message_924_1);
        defer allocator.free(message_924_2);
        log.info(message_924_2);
        log.info("");
    }
    else {
        const message_928_1 = try pc.yellow(allocator, "No existing sort indexes found.");
        defer allocator.free(message_928_1);
        log.info(message_928_1);
        log.info("");
    }

    // The command exits through `exit`, which does not run defers, so the indexes are freed here and the defer above
    // then frees nothing on an error return.
    for (existingIndexes) |index| {
        if (index.ownsFieldName) {
            allocator.free(index.fieldName);
        }
    }
    allocator.free(existingIndexes);
    existingIndexes = &.{};

    // Rebuild the expected sort indexes
    const message_933_1 = try pc.cyan(allocator, "Rebuilding sort indexes...");
    defer allocator.free(message_933_1);
    log.info(message_933_1);
    log.info("");

    writeProgress(log, "Rebuilding hash index (asc)...");
    try ensureSortIndex(allocator, io, log, metadataCollection);
    clearProgressMessage(log);

    const message_940_1 = try pc.green(allocator, "\u{2705} Sort indexes rebuilt successfully.");
    defer allocator.free(message_940_1);
    log.info(message_940_1);
    log.info("");
    const message_942_1 = try pc.bold(allocator, "Rebuilt indexes:");
    defer allocator.free(message_942_1);
    log.info(message_942_1);
    log.info("  - hash (asc, string)");
    log.info("  - photoDate (desc, date)");
    log.info("");

    exit(io, allocator, log, 0);
}

//
// Writes the progress of buildFilesTree every 50 files, to the log.
//
fn onFilesHashed(_: ?*anyopaque, log: ILog, count: u64) void {
    if (count % 50 == 0) {
        var buffer: [64]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "Hashed {d} files...", .{count}) catch unreachable;
        writeProgress(log, message);
    }
}

//
// Rebuilds the files merkle tree (.db/files.dat) from the actual files on storage.
// Walks storage, hashes each file (logical/decrypted content when encrypted), and builds
// a new tree with logical hash, length, and lastModified per file. This is the single
// source of truth for "rebuild tree from files".
//
pub fn debugBuildFilesTreeCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IBaseCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const dbDir = try resolveDbDir(allocator, io, log, options);

    const loaded = try loadDatabase(allocator, io, log, dbDir, options, uuidGenerator, timestampProvider, sessionId, false);
    const dbDirResolved = loaded.databaseDir;

    log.info("");
    const message_978_1 = try pc.blue(allocator, "Rebuilding files merkle tree from storage");
    defer allocator.free(message_978_1);
    const message_978_2 = try pc.bold(allocator, message_978_1);
    defer allocator.free(message_978_2);
    log.info(message_978_2);
    const message_979_1 = try pc.cyan(allocator, dbDirResolved);
    defer allocator.free(message_979_1);
    const message_979_2 = try std.fmt.allocPrint(allocator, "  Database: {s}", .{message_979_1});
    defer allocator.free(message_979_2);
    log.info(message_979_2);
    log.info("");

    const result = try buildFilesTree(allocator, io, log, loaded.assetStorage, .{
        .context = null,
        .function = onFilesHashed,
    }, uuidGenerator);
    clearProgressMessage(log);

    const message_988_1 = try std.fmt.allocPrint(allocator, "Rebuilt files merkle tree: {d} files.", .{result.fileCount});
    defer allocator.free(message_988_1);
    const message_988_2 = try pc.green(allocator, message_988_1);
    defer allocator.free(message_988_2);
    log.info(message_988_2);
    log.info("");
    exit(io, allocator, log, 0);
}

//
// Options of the debug record command.
// The base options are in `base`.
//
pub const IDebugRecordCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    // Shows every field of the record, without truncating long strings.
    all: ?bool = null,
};

//
// Shows one record of the metadata collection, as JSON. Long strings are truncated and only the first five fields are
// shown unless --all is given. A record that is not there is reported and is not an error.
//
pub fn debugRecordCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, recordId: []const u8, options: *IDebugRecordCommandOptions) !void {
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, context.uuidGenerator, context.timestampProvider, context.sessionId, false);

    const message_1012_1 = try pc.green(allocator, "Collection: metadata");
    defer allocator.free(message_1012_1);
    log.info(message_1012_1);
    const message_1013_1 = try std.fmt.allocPrint(allocator, "Record ID: {s}", .{recordId});
    defer allocator.free(message_1013_1);
    const message_1013_2 = try pc.green(allocator, message_1013_1);
    defer allocator.free(message_1013_2);
    log.info(message_1013_2);

    const record = try loaded.metadataCollection.getOne(io, log, recordId) orelse {
        log.info("");
        const message_1017_1 = try pc.yellow(allocator, "Record not found.");
        defer allocator.free(message_1017_1);
        log.info(message_1017_1);
        exit(io, allocator, log, 0);
    };

    const recordValue: BsonValue = .{
        .document = record,
    };
    const recordToDisplay = if (options.all orelse false) recordValue else try truncateLongStrings(allocator, recordValue, 100, 5, false);
    log.info("");
    const message_1026_1 = try pc.cyan(allocator, "Record data:");
    defer allocator.free(message_1026_1);
    log.info(message_1026_1);
    const message_1027_1 = try js_value.jsonStringifyIndented(allocator, recordToDisplay);
    // jsonStringifyIndented returns the borrowed text "undefined" for an undefined value and an
    // allocation for every other value, so only the allocation is freed.
    defer {
        if (recordToDisplay != .undefined) {
            allocator.free(message_1027_1);
        }
    }
    const message_1027_2 = try pc.white(allocator, message_1027_1);
    defer allocator.free(message_1027_2);
    log.info(message_1027_2);

    exit(io, allocator, log, 0);
}

//
// Options of the debug set-field command.
// The base options are in `base`.
//
pub const IDebugSetFieldCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    // Reads the value as JSON (a number, boolean, array, object or quoted string) rather than as a string.
    json: ?bool = null,
};

//
// Reads the value given to debug set-field: the text itself, or the JSON value it holds when isJson is set.
//
pub fn parseFieldValue(allocator: std.mem.Allocator, value: []const u8, isJson: bool) !BsonValue {
    if (isJson) {
        return jsonParse(allocator, value);
    }
    return .{
        .string = value,
    };
}

//
// Sets one field of a record of the metadata collection, the way the app edits an asset: holding the database write
// lock, it updates the record, commits the BSON database and stamps the database as modified, so sync sees the change.
// A record that is not there is an error.
//
pub fn debugSetFieldCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, recordId: []const u8, fieldName: []const u8, value: []const u8, options: *IDebugSetFieldCommandOptions) !void {
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, context.uuidGenerator, context.timestampProvider, context.sessionId, false);

    const parsedValue = parseFieldValue(allocator, value, options.json orelse false) catch {
        const message_1065_1 = try std.fmt.allocPrint(allocator, "\u{2717} Invalid JSON value: {s}", .{value});
        defer allocator.free(message_1065_1);
        const message_1065_2 = try pc.red(allocator, message_1065_1);
        defer allocator.free(message_1065_2);
        log.err(message_1065_2);
        exit(io, allocator, log, 1);
    };

    if (!try acquireWriteLock(allocator, io, log, loaded.rawAssetStorage, loaded.sessionId, 3)) {
        const message_1070_1 = try pc.red(allocator, "\u{2717} Failed to acquire the database write lock.");
        defer allocator.free(message_1070_1);
        log.err(message_1070_1);
        exit(io, allocator, log, 1);
    }
    const updated = setFieldUnderLock(allocator, io, log, loaded, recordId, fieldName, parsedValue);
    try releaseWriteLock(allocator, io, log, loaded.rawAssetStorage);

    if (!try updated) {
        const message_1077_1 = try std.fmt.allocPrint(allocator, "\u{2717} Record '{s}' not found in the metadata collection.", .{recordId});
        defer allocator.free(message_1077_1);
        const message_1077_2 = try pc.red(allocator, message_1077_1);
        defer allocator.free(message_1077_2);
        log.err(message_1077_2);
        exit(io, allocator, log, 1);
    }

    const message_1081_1 = try std.fmt.allocPrint(allocator, "\u{2713} Successfully updated field '{s}' in record '{s}'", .{ fieldName, recordId });
    defer allocator.free(message_1081_1);
    const message_1081_2 = try pc.green(allocator, message_1081_1);
    defer allocator.free(message_1081_2);
    log.info(message_1081_2);
    exit(io, allocator, log, 0);
}

//
// The part of debug set-field run holding the write lock, so the lock is released whether it fails or not. Returns
// false, changing nothing, when the record is not there.
//
fn setFieldUnderLock(allocator: std.mem.Allocator, io: std.Io, log: ILog, loaded: init_cmd.IInitResult, recordId: []const u8, fieldName: []const u8, value: BsonValue) !bool {
    if (try loaded.metadataCollection.getOne(io, log, recordId) == null) {
        return false;
    }

    var updates: BsonDocument = .empty;
    try updates.put(allocator, fieldName, value);
    if (!try loaded.metadataCollection.updateOne(io, log, recordId, updates, .{})) {
        return false;
    }
    try loaded.bsonDatabase.commit(io, log);
    try stampDatabaseModified(allocator, io, log, loaded.assetStorage, loaded.rawAssetStorage);
    return true;
}

//
// Returns the index of the first name that sorts before the name ahead of it, or null when the names are in order.
//
pub fn findUnsortedName(names: []const []const u8) ?usize {
    var index: usize = 1;
    while (index < names.len) : (index += 1) {
        if (compareNames(names[index - 1], names[index]) > 0) {
            return index;
        }
    }
    return null;
}

//
// Returns the names of the leaves of a tree, left to right.
//
fn leafNames(comptime NodeT: type, allocator: std.mem.Allocator, root: *NodeT) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var leaves = iterateLeaves(NodeT, allocator, root);
    while (try leaves.next()) |leaf| {
        try names.append(allocator, leaf.name orelse "");
    }
    return names.items;
}

//
// Checks that the leaves of the files merkle tree (.db/files.dat) are in sorted order, in both its sort tree and its
// merkle tree. A tree that is missing or out of order is an error, and the first leaf out of order is named.
//
pub fn debugCheckMerkleTreeCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IBaseCommandOptions) !void {
    const loaded = try loadDatabase(allocator, io, log, options.db, options, context.uuidGenerator, context.timestampProvider, context.sessionId, false);

    const filesTree = try loadMerkleTree(allocator, io, log, loaded.assetStorage) orelse {
        const message_1137_1 = try pc.red(allocator, "\u{2717} Failed to load the files merkle tree");
        defer allocator.free(message_1137_1);
        log.err(message_1137_1);
        exit(io, allocator, log, 1);
    };
    const sortRoot = filesTree.sort orelse {
        const message_1141_1 = try pc.red(allocator, "\u{2717} The files merkle tree has no sort tree");
        defer allocator.free(message_1141_1);
        log.err(message_1141_1);
        exit(io, allocator, log, 1);
    };
    const merkleRoot = filesTree.merkle orelse {
        const message_1145_1 = try pc.red(allocator, "\u{2717} The files merkle tree has no merkle tree");
        defer allocator.free(message_1145_1);
        log.err(message_1145_1);
        exit(io, allocator, log, 1);
    };

    const sortNames = try leafNames(SortNode, allocator, sortRoot);
    if (findUnsortedName(sortNames)) |index| {
        const message_1151_1 = try std.fmt.allocPrint(allocator, "\u{2717} Sort tree leaf nodes are not in sorted order: {s} comes after {s}", .{ sortNames[index], sortNames[index - 1] });
        defer allocator.free(message_1151_1);
        const message_1151_2 = try pc.red(allocator, message_1151_1);
        defer allocator.free(message_1151_2);
        log.err(message_1151_2);
        exit(io, allocator, log, 1);
    }

    const merkleNames = try leafNames(MerkleNode, allocator, merkleRoot);
    if (findUnsortedName(merkleNames)) |index| {
        const message_1157_1 = try std.fmt.allocPrint(allocator, "\u{2717} Merkle tree leaf nodes are not in sorted order: {s} comes after {s}", .{ merkleNames[index], merkleNames[index - 1] });
        defer allocator.free(message_1157_1);
        const message_1157_2 = try pc.red(allocator, message_1157_1);
        defer allocator.free(message_1157_2);
        log.err(message_1157_2);
        exit(io, allocator, log, 1);
    }

    const message_1161_1 = try std.fmt.allocPrint(allocator, "\u{2713} Leaf nodes are in sorted order (sort tree: {d}, merkle tree: {d} nodes)", .{ sortNames.len, merkleNames.len });
    defer allocator.free(message_1161_1);
    const message_1161_2 = try pc.green(allocator, message_1161_1);
    defer allocator.free(message_1161_2);
    log.info(message_1161_2);
    exit(io, allocator, log, 0);
}
