//
// What an import run reports back to whoever asked for it.
//
// These live here rather than beside the import task itself because media import reads them on
// both sides of the divide: from a worker on the CLI and the desktop, and from the WebView on
// mobile, where the import runs in the embedded engine and the loop that drives it does not.
//

const serialization_zig = @import("serialization-zig");
const BsonDocument = serialization_zig.bson.BsonDocument;


//
// One asset the import added to the database.
//
pub const IImportedAsset = struct {
    // The id the asset was given in the database.
    assetId: []const u8,

    // The path the asset was imported from.
    logicalPath: []const u8,

    // The asset record that was written, so a caller can show the asset without reloading.
    // (Zig: an asset record is the BSON document stored in the database.)
    asset: BsonDocument,
};

//
// One file the import found was already in the database.
//
pub const ISkippedImport = struct {
    // The path the file was read from.
    logicalPath: []const u8,

    // The content hash of the file, lower-case hex. Carried so a caller can confirm the file really
    // is the one the database holds, rather than taking "skipped" on trust.
    contentHash: []const u8,
};

//
// What an import run did.
//
// This is returned as well as sent as messages because a task running in a worker can see a child
// task's result but not its messages: the worker pool broadcasts completions back to the workers and
// keeps messages for the main process. An orchestrator such as media-import therefore has to read the
// outcome from here.
//
pub const IImportAssetsResult = struct {
    // The assets that were added to the database.
    imported: []const IImportedAsset,

    // The files that were already in the database.
    skipped: []const ISkippedImport,

    // How many files could not be imported.
    failedCount: u64,
};

