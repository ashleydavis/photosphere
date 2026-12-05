const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const BsonValue = serialization_zig.bson.BsonValue;

//
// Returns the record ids of a sort index in page order (a stand in for walking getPage), reading
// the leaves from the leaf cache or from storage.
//
pub fn walkSortIndex(allocator: std.mem.Allocator, io: std.Io, log: ILog, sortIndex: *bdb.sort_index.SortIndex) ![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(allocator);
    var currentId = sortIndex.rootPageId orelse {
        return try ids.toOwnedSlice(allocator);
    };
    var node = sortIndex.treeNodes.get(currentId).?;
    while (node.children.items.len > 0) {
        currentId = node.children.items[0];
        node = sortIndex.treeNodes.get(currentId).?;
    }
    while (true) {
        if (sortIndex.leafCache.get(currentId)) |cached| {
            for (cached.records.items) |entry| {
                try ids.append(allocator, entry._id);
            }
        }
        else {
            // Leaf pages are loaded through findByValue, which caches every leaf it reads.
            const loadedResult = try sortIndex.findByValue(io, log, .{ .string = "\x00never-matches" }, null);
            for (loadedResult) |*record| {
                record.deinitFields(allocator);
            }
            allocator.free(loadedResult);
            if (sortIndex.leafCache.get(currentId)) |loaded| {
                for (loaded.records.items) |entry| {
                    try ids.append(allocator, entry._id);
                }
            }
        }
        const nextLeaf = node.nextLeaf orelse {
            break;
        };
        currentId = nextLeaf;
        node = sortIndex.treeNodes.get(currentId).?;
    }
    return try ids.toOwnedSlice(allocator);
}

//
// Returns the values of a sort index in page order.
//
pub fn sortIndexValues(allocator: std.mem.Allocator, io: std.Io, log: ILog, sortIndex: *bdb.sort_index.SortIndex) ![]const BsonValue {
    const ids = try walkSortIndex(allocator, io, log, sortIndex);
    allocator.free(ids);
    var values: std.ArrayList(BsonValue) = .empty;
    errdefer values.deinit(allocator);
    var currentId = sortIndex.rootPageId orelse {
        return try values.toOwnedSlice(allocator);
    };
    var node = sortIndex.treeNodes.get(currentId).?;
    while (node.children.items.len > 0) {
        currentId = node.children.items[0];
        node = sortIndex.treeNodes.get(currentId).?;
    }
    while (true) {
        if (sortIndex.leafCache.get(currentId)) |cached| {
            for (cached.records.items) |entry| {
                try values.append(allocator, entry.value);
            }
        }
        const nextLeaf = node.nextLeaf orelse {
            break;
        };
        currentId = nextLeaf;
        node = sortIndex.treeNodes.get(currentId).?;
    }
    return try values.toOwnedSlice(allocator);
}
