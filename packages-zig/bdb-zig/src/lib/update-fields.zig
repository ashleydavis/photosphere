const std = @import("std");
const serialization_zig = @import("serialization-zig");
const js_value = @import("js-value.zig");
const bson = serialization_zig.bson;
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;

//
// Recursively updates fields by merging updates into existing fields.
// Treats input data as immutable and returns a new object with updated fields.
// Handles nested objects recursively, and deletions (undefined values).
// (The fields and the updates are JavaScript values, so that null, undefined and the non-plain objects a record
// holds behave as such values do: a date updated with another date keeps the old one.)
//
pub fn updateFields(allocator: std.mem.Allocator, oldFields: BsonValue, updates: BsonValue) !BsonValue {
    var currentFields = oldFields;

    // If oldFields is undefined/null, start with empty object.
    if (!js_value.isObject(currentFields)) {
        currentFields = .{ .document = .empty };
    }

    // If no updates, return the original fields.
    if (updates == .null or updates == .undefined) {
        return currentFields;
    }
    const updateKeys = try js_value.objectKeys(allocator, updates);
    defer allocator.free(updateKeys);
    if (updateKeys.len == 0) {
        return currentFields;
    }

    // Copy every existing field with its value, so the result owns its whole document tree and can be freed with
    // deinit. The field names stay borrowed, as they are in the document it copies.
    var updatedFields: BsonDocument = try js_value.cloneDocument(allocator, currentFields.document);
    errdefer updatedFields.deinit(allocator);

    for (updateKeys) |key| {
        if (try js_value.getProperty(updates, key) == .undefined) {
            // Field is being deleted, so free the copied value the new document would otherwise own.
            if (updatedFields.getPtr(key)) |removed| {
                removed.deinit(allocator);
            }
            _ = updatedFields.remove(key);
        }
        else {
            const newValue = try js_value.getProperty(updates, key);
            const oldValue = updatedFields.get(key) orelse .undefined;

            // Check if both old and new values are nested objects (not arrays)
            const isNewObject = js_value.isObject(newValue);
            const isOldObject = js_value.isObject(oldValue);
            var replacement: BsonValue = undefined;
            if (isNewObject and isOldObject) {
                // Both are nested objects - recurse
                replacement = try updateFields(allocator, oldValue, newValue);
            }
            else {
                // Replace the field value (including when converting to/from object)
                replacement = try js_value.cloneValue(allocator, newValue);
            }
            errdefer replacement.deinit(allocator);
            if (updatedFields.getPtr(key)) |replaced| {
                replaced.deinit(allocator);
            }
            try updatedFields.put(allocator, key, replacement);
        }
    }

    return .{ .document = updatedFields };
}
