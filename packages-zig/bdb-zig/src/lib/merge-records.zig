const std = @import("std");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const js_value = @import("js-value.zig");
const collection = @import("collection.zig");
const shard = @import("shard.zig");
const errors = utils.errors;
const bson = serialization_zig.bson;
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;
const Metadata = collection.Metadata;
const IInternalRecord = shard.IInternalRecord;

//
// Checks if a value is a primitive, undefined, null, or array.
// Arrays are treated as atomic values (winner-takes-all) rather than merged field-by-field.
//
fn isPrimitive(value: BsonValue) bool {
    return !js_value.isObject(value);
}

//
// The metadata of a value to be merged.
//
pub const MergeValueMetadata = struct {
    //
    // The timestamp of the value.
    //
    timestamp: f64,

    //
    // Metadata for nested fields (null for undefined).
    //
    fields: ?BsonDocument,

    //
    // True when `fields` is a document tree the merge built and owns, false when it is borrowed from a value being
    // merged. mergeFields copies a borrowed tree before embedding it, so the result's metadata is the merge's to free.
    //
    fields_owned: bool = false,
};

//
// A value to be merged.
// A simplified data structure with minimal optional fields.
//
pub const MergeValue = struct {
    //
    // The value to be merged.
    //
    value: BsonValue,

    //
    // The metadata for the value.
    //
    metadata: MergeValueMetadata,
};

//
// Reads a number that may be missing: null for a missing, undefined or null value. Throws for a value that is not a
// number.
//
fn optionalNumber(value: ?BsonValue) !?f64 {
    const present = value orelse {
        return null;
    };
    switch (present) {
        .number => |number| {
            return number;
        },
        .null, .undefined => {
            return null;
        },
        else => {
            return errors.throwError("A metadata timestamp that is a {s} value is not ported", .{@tagName(present)});
        },
    }
}

//
// Reads a number as a condition: the number when it is truthy, null when it is missing, zero or NaN.
//
fn truthyNumber(value: ?BsonValue) !?f64 {
    const number = try optionalNumber(value) orelse {
        return null;
    };
    if (number == 0 or std.math.isNan(number)) {
        return null;
    }
    return number;
}

//
// Reads a metadata object that may be missing: null for a missing, undefined or null value. Throws for a value that is
// not an object.
//
fn optionalMetadata(value: ?BsonValue) !?Metadata {
    const present = value orelse {
        return null;
    };
    switch (present) {
        .document => |document| {
            return document;
        },
        .null, .undefined => {
            return null;
        },
        else => {
            return errors.throwError("Metadata that is a {s} value is not ported", .{@tagName(present)});
        },
    }
}

//
// Converts the metadata of a merge value to the Metadata object it is stored as.
//
fn metadataToDocument(allocator: std.mem.Allocator, metadata: MergeValueMetadata) !Metadata {
    return BsonDocument.fromFields(allocator, &.{
        .{
            .key = "timestamp",
            .value = .{ .number = metadata.timestamp },
        },
        .{
            .key = "fields",
            .value = if (metadata.fields) |fields| .{ .document = fields } else .undefined,
        },
    });
}

//
// Merges two sets of fields recursively based on their metadata timestamps.
//
pub fn mergeFields(allocator: std.mem.Allocator, value1: MergeValue, value2: MergeValue) anyerror!MergeValue {

    var allKeys: std.StringArrayHashMapUnmanaged(void) = .empty;
    // The set's backing arrays are this function's to free; its keys point into the merged documents.
    defer allKeys.deinit(allocator);
    const value1Keys = try js_value.objectKeys(allocator, value1.value);
    defer allocator.free(value1Keys);
    for (value1Keys) |key| {
        try allKeys.put(allocator, key, {});
    }
    const value2Keys = try js_value.objectKeys(allocator, value2.value);
    defer allocator.free(value2Keys);
    for (value2Keys) |key| {
        try allKeys.put(allocator, key, {});
    }

    if (value1.metadata.fields) |fields| { // Accounts for deleted fields.
        for (fields.fields.items) |field| {
            try allKeys.put(allocator, field.key, {});
        }
    }

    if (value2.metadata.fields) |fields| { // Accounts for deleted fields.
        for (fields.fields.items) |field| {
            try allKeys.put(allocator, field.key, {});
        }
    }

    var mergeResultValue: BsonDocument = .empty;
    // Every value put into the merged document is this function's own, with its nested documents, so free the whole
    // tree on an error. The field names are borrowed from the inputs.
    errdefer mergeResultValue.deinit(allocator);
    var mergeResultFields: BsonDocument = .empty;
    // Each metadata document here is this function's own, with its nested documents, so free the whole tree on an
    // error. The field names are borrowed from the inputs.
    errdefer mergeResultFields.deinit(allocator);

    for (allKeys.keys()) |key| {
        const fieldMetadata1 = if (value1.metadata.fields) |fields| try optionalMetadata(fields.get(key)) else null;
        const fieldMetadata2 = if (value2.metadata.fields) |fields| try optionalMetadata(fields.get(key)) else null;
        const field1: MergeValue = .{
            .value = try js_value.getProperty(value1.value, key),
            .metadata = .{
                .timestamp = (if (fieldMetadata1) |metadata| try optionalNumber(metadata.get("timestamp")) else null) orelse value1.metadata.timestamp,
                .fields = (if (fieldMetadata1) |metadata| try optionalMetadata(metadata.get("fields")) else null) orelse .empty,
            },
        };
        const field2: MergeValue = .{
            .value = try js_value.getProperty(value2.value, key),
            .metadata = .{
                .timestamp = (if (fieldMetadata2) |metadata| try optionalNumber(metadata.get("timestamp")) else null) orelse value2.metadata.timestamp,
                .fields = (if (fieldMetadata2) |metadata| try optionalMetadata(metadata.get("fields")) else null) orelse .empty,
            },
        };
        const merged = try mergeValues(allocator, field1, field2);
        // A value that came from an input is borrowed, which this result cannot own or free. Copy it, as its metadata
        // is copied below, so the merged value tree is this function's to free.
        var mergedValue = if (merged.metadata.fields_owned) merged.value else try js_value.cloneValue(allocator, merged.value);
        mergeResultValue.put(allocator, key, mergedValue) catch |err| {
            mergedValue.deinit(allocator);
            return err;
        };
        var mergedMetadata = merged.metadata;
        // A value that came from an input borrows its nested metadata, which this result cannot own or free. Copy it so
        // the merged metadata tree is this function's to free.
        if (!mergedMetadata.fields_owned) {
            mergedMetadata.fields = try js_value.cloneDocument(allocator, mergedMetadata.fields orelse .empty);
        }
        var metadataDocument = metadataToDocument(allocator, mergedMetadata) catch |err| {
            // metadataToDocument allocates only its own field list, so the nested metadata tree is freed here.
            if (mergedMetadata.fields) |*fields| {
                fields.deinit(allocator);
            }
            return err;
        };
        mergeResultFields.put(allocator, key, .{ .document = metadataDocument }) catch |err| {
            metadataDocument.deinit(allocator);
            return err;
        };
    }

    return .{
        .value = .{ .document = mergeResultValue },
        .metadata = .{
            // Use Math.min because the root timestamp is a default for fields without explicit timestamps.
            // Using Math.min ensures fields without explicit timestamps don't appear newer than they should be.
            .timestamp = @min(value1.metadata.timestamp, value2.metadata.timestamp),
            .fields = mergeResultFields,
            .fields_owned = true,
        },
    };
}

//
// Merges two values recursively based on their metadata timestamps.
// If both sides have a timestamp, the one with the newer timestamp wins.
// If one side has a timestamp and the other does not, the one with the timestamp side wins.
// Equal timestamps go to the value whose JSON sorts higher, so the result does not depend on the order of the arguments.
//
pub fn mergeValues(allocator: std.mem.Allocator, value1: MergeValue, value2: MergeValue) anyerror!MergeValue {

    const timestamp1 = value1.metadata.timestamp;
    const timestamp2 = value2.metadata.timestamp;

    if (isPrimitive(value1.value) or isPrimitive(value2.value)) {
        if (value1.value == .undefined) {
            // There is nothing for value 1, so value 2 wins.
            return value2;
        }
        else if (value2.value == .undefined) {
            // There is nothing for value 2, so value 1 wins.
            return value1;
        }

        // Value 1 or value 2 is a primitive, other side can be anything.
        // The one with the newer timestamp wins.
        if (timestamp1 != timestamp2) {
            return if (timestamp1 > timestamp2) value1 else value2;
        }

        // Two edits made in the same millisecond, on two copies of the database. Each sync merges the incoming
        // record as value 1 into the copy it already has as value 2, so letting either side win by its position
        // would leave every copy keeping its own edit forever. The winner is the value whose JSON sorts higher,
        // which every copy chooses the same way whichever way the sync runs.
        const json1 = try js_value.jsonStringifyIndented(allocator, value1.value);
        defer allocator.free(json1);
        const json2 = try js_value.jsonStringifyIndented(allocator, value2.value);
        defer allocator.free(json2);
        return if (std.mem.order(u8, json1, json2) == .gt) value1 else value2;
    }
    else {
        // Both sides are objects. So merge them recursively.
        return mergeFields(allocator, value1, value2);
    }
}

//
// Cleans up empty fields in metadata recursively.
// Returns a new metadata object with empty fields removed.
//
pub fn cleanupMetadata(allocator: std.mem.Allocator, metadata: Metadata, timestamp: f64) anyerror!?Metadata {

    var cleanedMetadata: Metadata = .empty;
    // On an error the timestamp value may still be borrowed, so free only this document's own field list.
    errdefer cleanedMetadata.deinitFields(allocator);
    try cleanedMetadata.put(allocator, "timestamp", metadata.get("timestamp") orelse .undefined);
    var cleanedFields: ?BsonDocument = null;
    // The cleaned fields are newly built documents this function owns, so they can be freed in full.
    errdefer if (cleanedFields) |*fields| {
        fields.deinit(allocator);
    };

    if (try optionalMetadata(metadata.get("fields"))) |metadataFields| {
        for (metadataFields.fields.items) |field| {
            const fieldMetadataInput = try optionalMetadata(field.value) orelse {
                return errors.throwError("Metadata of field {s} that is missing is not ported", .{field.key});
            };
            const fieldMetadata = try cleanupMetadata(allocator, fieldMetadataInput, (try truthyNumber(metadata.get("timestamp"))) orelse timestamp);
            if (fieldMetadata) |cleanedField| {
                const fieldTimestamp = try truthyNumber(cleanedField.get("timestamp"));
                const nestedFields = try optionalMetadata(cleanedField.get("fields"));
                if (fieldTimestamp != null and fieldTimestamp.? > timestamp) {
                    if (cleanedFields == null) {
                        cleanedFields = .empty;
                    }
                    try cleanedFields.?.put(allocator, field.key, .{ .document = cleanedField });
                }
                else if (nestedFields != null and nestedFields.?.count() > 0) {
                    if (cleanedFields == null) {
                        cleanedFields = .empty;
                    }
                    try cleanedFields.?.put(allocator, field.key, .{ .document = cleanedField });
                }
                else {
                    // The cleaned field is kept nowhere, so free it.
                    var droppedField = cleanedField;
                    droppedField.deinit(allocator);
                }
            }
        }
    }

    if (cleanedFields) |fields| {
        try cleanedMetadata.put(allocator, "fields", .{ .document = fields });
    }

    const cleanedTimestamp = try truthyNumber(cleanedMetadata.get("timestamp"));
    if (cleanedFields != null and cleanedFields.?.count() > 0) {
        return cleanedMetadata;
    }
    else if (cleanedTimestamp == null or cleanedTimestamp.? <= timestamp) {
        // Nothing survives, so free the cleaned document and the fields this call built for it.
        cleanedMetadata.deinitFields(allocator);
        if (cleanedFields) |*fields| {
            fields.deinit(allocator);
        }
        return null;
    }
    else {
        return cleanedMetadata;
    }
}

//
// Merges two database records, combining their fields based on timestamp.
// Fields with the greater timestamp win. Both records must have the same _id.
// Returns a new IInternalRecord with merged fields and metadata.
//
pub fn mergeRecords(allocator: std.mem.Allocator, record1: IInternalRecord, record2: IInternalRecord) !IInternalRecord {
    if (!std.mem.eql(u8, record1._id, record2._id)) {
        return errors.throwError("Cannot merge records with different IDs: {s} vs {s}", .{ record1._id, record2._id });
    }

    const value1: MergeValue = .{
        .value = .{ .document = record1.fields },
        .metadata = .{
            .timestamp = (try truthyNumber(record1.metadata.get("timestamp"))) orelse 0,
            .fields = try optionalMetadata(record1.metadata.get("fields")),
        },
    };
    const value2: MergeValue = .{
        .value = .{ .document = record2.fields },
        .metadata = .{
            .timestamp = (try truthyNumber(record2.metadata.get("timestamp"))) orelse 0,
            .fields = try optionalMetadata(record2.metadata.get("fields")),
        },
    };

    // Merge fields recursively.
    const result = try mergeFields(allocator, value1, value2);
    // The merged value tree is this function's own until the record below takes it, so free it on an error.
    errdefer {
        var fields = result.value.document;
        fields.deinit(allocator);
    }

    // Clean up empty fields in metadata.
    var metadataDocument = metadataToDocument(allocator, result.metadata) catch |err| {
        // The merged metadata tree is this function's own, so free it when the wrapper cannot be built.
        if (result.metadata.fields) |mergedFields| {
            var fields = mergedFields;
            fields.deinit(allocator);
        }
        return err;
    };
    defer {
        // Every document in the merged metadata tree was built or copied by mergeFields, so free the whole tree. Its
        // field names are borrowed. The wrapper's own field list is separate from the tree it embeds.
        if (result.metadata.fields) |mergedFields| {
            var fields = mergedFields;
            fields.deinit(allocator);
        }
        metadataDocument.deinitFields(allocator);
    }
    const cleanedMetadata = try cleanupMetadata(allocator, metadataDocument, 0);

    const merged: IInternalRecord = .{
        ._id = record1._id,
        .fields = result.value.document,
        .metadata = cleanedMetadata orelse .empty,
        // The cleaned metadata is a document tree this function built, so the record that stores it owns the whole
        // tree and frees it with deinit. The field names stay borrowed.
        .ownsMetadataTree = true,
        // mergeFields built or copied every value in the fields tree, so the record owns the whole tree and frees it
        // with deinit. The field names stay borrowed.
        .ownsFieldsTree = true,
    };

    return merged;
}
