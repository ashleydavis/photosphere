const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const s3_client = @import("s3-client.zig");
const s3_range_readable_stream = @import("s3-range-readable-stream.zig");
const s3_path = @import("s3-path.zig");
const storage_factory = @import("storage-factory.zig");

const errors = utils.errors;
const IFileInfo = @import("storage.zig").IFileInfo;
const IListInfoResult = @import("storage.zig").IListInfoResult;
const IListResult = @import("storage.zig").IListResult;
const IListedFile = @import("storage.zig").IListedFile;
const IStorage = @import("storage.zig").IStorage;
const IReadStream = @import("storage.zig").IReadStream;
const S3Client = s3_client.S3Client;
const Upload = s3_client.Upload;
const ListObjectsV2Output = s3_client.ListObjectsV2Output;
const S3RangeReadableStream = s3_range_readable_stream.S3RangeReadableStream;
const parseS3ListPath = s3_path.parseS3ListPath;
const IWriteLockInfo = @import("storage.zig").IWriteLockInfo;
const LockFileContent = @import("storage.zig").LockFileContent;
const parseLockContent = @import("storage.zig").parseLockContent;
const Date = utils.timestamp_provider.Date;

// Write lock timeout in milliseconds (10 seconds)
const WRITE_LOCK_TIMEOUT_MS = 10000;

//
// How much of an upload goes in one part.
//
// The uploader holds a whole part in memory before it sends any of it, so the part size is how much
// memory an upload costs and how long it is silent before bytes start moving. At 100MB, which this
// was, a 100MB video on a Pixel 6 sat at full CPU for twenty minutes with nothing reaching the
// server while the engine assembled the part.
//
// Five megabytes, which is the smallest S3 allows: anything under it is refused outright with
// "EntityTooSmall: Your proposed upload part size is smaller than the minimum allowed size". It
// still allows a 2GB file, which is 400 parts against the 10,000 S3 permits.
//
// The smallest is what is wanted here, because a part is held in memory before it is sent and is one
// request against the server's own object lock. A mobile pushes about seven megabytes a minute, so
// eight megabyte parts took over a minute each and MinIO refused the one after with "A timeout
// occurred while trying to lock a resource, please reduce your request rate", over and over on the
// same video.
//
const UPLOAD_PART_BYTES = 5 * 1024 * 1024;

//
// The largest body writeStreamHashed sends as a single PutObject carrying the whole object's hash.
//
// Above this the multipart uploader still runs, so a file too large for one request has a path, and
// S3's own limit on a single PUT is five gigabytes.
//
const SINGLE_PART_MAX_BYTES = 1024 * 1024 * 1024;

//
// S3 credentials.
//
pub const IS3Credentials = struct {
    // The access key id.
    accessKeyId: []const u8,

    // The secret access key.
    secretAccessKey: []const u8,

    // The region (optional).
    region: ?[]const u8,

    // A custom endpoint such as "https://nyc3.digitaloceanspaces.com" (optional).
    endpoint: ?[]const u8,
};

//
// A path split into the bucket and the key.
//
pub const IParsedPath = struct {
    // The bucket.
    bucket: []const u8,

    // The key.
    key: []const u8,
};

//
// Records a runtime (non-thrown) Zig error as the most recent error so that it can be the cause of a WrappedError,
// then returns its message, copied so it can be formatted into the new message.
//
fn causeMessage(allocator: std.mem.Allocator, err: anyerror) ![]const u8 {
    if (err != error.Thrown and err != error.FatalError) {
        errors.recordError(@errorName(err), "{s}", .{@errorName(err)});
    }
    return allocator.dupe(u8, errors.errorMessage(err));
}

//
// Writes one verbose log line, formatting it into memory that is freed straight afterwards.
//
fn logVerbose(log: ILog, allocator: std.mem.Allocator, comptime format: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(allocator, format, args) catch return;
    defer allocator.free(message);
    log.verbose(message);
}

//
// Returns true when the most recent error is S3's "not found" (the error is named "NotFound" or has HTTP status 404).
//
fn isNotFound(err: anyerror) bool {
    if (err != error.Thrown) {
        return false;
    }
    return std.mem.eql(u8, errors.lastErrorName(), "NotFound") or s3_client.lastHttpStatusCode() == 404;
}

//
// Returns true when the most recent error is S3's "NoSuchKey".
//
fn isNoSuchKey(err: anyerror) bool {
    return err == error.Thrown and std.mem.eql(u8, errors.lastErrorName(), "NoSuchKey");
}

//
// Gets the last part of a "/" separated name.
//
fn lastPathPart(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '/')) |slashIndex| {
        return name[slashIndex + 1 ..];
    }
    return name;
}

//
// Decodes base64 like the runtime's `Buffer.from(text, "base64")`, which never fails: characters outside the
// standard and URL-safe alphabets are skipped, decoding stops at the first "=", and a trailing group of two or three
// characters gives one or two bytes (a lone trailing character gives none).
//
pub fn bufferFromBase64(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(allocator);
    var group: u32 = 0;
    var groupLength: u32 = 0;
    for (text) |character| {
        if (character == '=') {
            break;
        }
        const value: u32 = switch (character) {
            'A'...'Z' => character - 'A',
            'a'...'z' => character - 'a' + 26,
            '0'...'9' => character - '0' + 52,
            '+', '-' => 62,
            '/', '_' => 63,
            else => continue,
        };
        group = (group << 6) | value;
        groupLength += 1;
        if (groupLength == 4) {
            try decoded.append(allocator, @truncate(group >> 16));
            try decoded.append(allocator, @truncate(group >> 8));
            try decoded.append(allocator, @truncate(group));
            group = 0;
            groupLength = 0;
        }
    }
    if (groupLength == 2) {
        try decoded.append(allocator, @truncate(group >> 4));
    }
    else if (groupLength == 3) {
        try decoded.append(allocator, @truncate(group >> 10));
        try decoded.append(allocator, @truncate(group >> 2));
    }
    return decoded.toOwnedSlice(allocator);
}

//
// AWS S3:
// - https://docs.aws.amazon.com/sdkref/latest/guide/environment-variables.html
// - https://docs.aws.amazon.com/AWSJavaScriptSDK/v3/latest/clients/client-s3/index.html
//
// Digital Ocean Spaces:
// - https://docs.digitalocean.com/reference/api/spaces-api/
// - https://docs.digitalocean.com/products/spaces/reference/s3-sdk-examples/
//
pub const CloudStorage = struct {
    //
    // Gets the location of the storage.
    //
    location: []const u8,

    //
    // AWS S3 client.
    // Held by value, so a CloudStorage must not be moved once it has been used.
    //
    s3: S3Client,

    //
    // Creates cloud storage.
    //
    pub fn init(location: []const u8, credentials: ?IS3Credentials) CloudStorage {
        var endpoint: ?[]const u8 = null;
        if (credentials) |credentialsValue| {
            if (credentialsValue.endpoint) |credentialsEndpoint| {
                if (credentialsEndpoint.len > 0) {
                    endpoint = credentialsEndpoint;
                }
            }
        }
        if (endpoint == null) {
            if (node_utils.process_env.getEnv("AWS_ENDPOINT_URL")) |environmentEndpoint| {
                if (environmentEndpoint.len > 0) {
                    endpoint = environmentEndpoint;
                }
            }
        }

        return .{
            .location = location,
            .s3 = buildClient(endpoint, credentials),
        };
    }

    //
    // Shuts down the S3 client's threads, connections and file descriptors, which belong to the
    // client and not to the allocator this storage was allocated with, so freeing that allocator's
    // memory never releases them. The owner of the storage calls it once, when it is finished with
    // the storage, and the storage is not used afterwards.
    //
    pub fn deinit(self: *CloudStorage) void {
        self.s3.deinit();
    }

    //
    // Builds the S3 client, and tells the signer not to hash request bodies.
    //
    // Signature version 4 normally covers the body: the signer reads the whole request payload and
    // puts its SHA-256 in x-amz-content-sha256. The SDK skips that of its own accord over HTTPS,
    // where it sends UNSIGNED-PAYLOAD instead, and does not over plain HTTP, which is what an S3
    // server on a local network is reached over.
    //
    // On a mobile that hash is the single most expensive thing a sync does. It runs in the embedded
    // engine's pure JavaScript SHA-256 at well under a megabyte a second: measured on a Pixel 6, a
    // 100MB video held one upload for over twenty minutes at full CPU without a byte reaching the
    // server. Nothing is given up by not signing the body, because every file this writes carries a
    // SHA-256 the server checks it against (see writeStreamHashed), which the signature never did.
    //
    // The S3 client (the binding to aws-c-s3 in s3-client.zig) is configured with a single attempt and
    // a connection timeout; aws-c-s3 has no whole-request timeout, so there is no
    // request timeout. The client signs every request that has a body with "UNSIGNED-PAYLOAD".
    //
    fn buildClient(endpoint: ?[]const u8, credentials: ?IS3Credentials) S3Client {
        var config: s3_client.IS3ClientConfig = .{
            .endpoint = endpoint,
            .region = null,
            .credentials = null,
        };
        if (credentials) |credentialsValue| {
            config.credentials = .{
                .accessKeyId = credentialsValue.accessKeyId,
                .secretAccessKey = credentialsValue.secretAccessKey,
                .sessionToken = null,
            };
            config.region = credentialsValue.region;
        }

        return S3Client.init(config);
    }

    //
    // Gets the IStorage interface of this storage.
    //
    pub fn storage(self: *CloudStorage) IStorage {
        return .{ .ptr = self, .vtable = @import("storage.zig").implement(CloudStorage), .location = self.location };
    }

    //
    // Parse the path and extract the bucket and key.
    //
    pub fn parsePath(self: *CloudStorage, path: []const u8) !IParsedPath {
        _ = self;
        const slashIndex = std.mem.indexOfScalar(u8, path, '/') orelse {
            return errors.throwError("Invalid path: {s}. Expected <bucket-name>/<path>", .{path});
        };

        const bucket = path[0..slashIndex];
        const key = path[slashIndex + 1 ..];
        if (bucket.len == 0 or key.len == 0) {
            return errors.throwError("Invalid path: {s}. Expected <bucket-name>/<path>", .{path});
        }

        return .{
            .bucket = bucket,
            .key = key,
        };
    }

    //
    // Returns true if the specified directory is empty.
    //
    pub fn isEmpty(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        const files = try self.listFiles(allocator, io, path, 1, null);
        defer files.deinit(allocator);
        if (files.names.len > 0) {
            return false;
        }

        const dirs = try self.listDirs(allocator, io, path, 1, null);
        defer dirs.deinit(allocator);
        if (dirs.names.len > 0) {
            return false;
        }

        return true;
    }

    //
    // List files in storage.
    //
    pub fn listFiles(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        const parsed = try parseS3ListPath(path);
        const bucket = parsed.bucket;
        var key = parsed.key;
        var allocatedKey: ?[]const u8 = null;
        defer if (allocatedKey) |allocated| allocator.free(allocated);

        if (key.len == 0) {
            // Empty path is ok.
        }
        else if (std.mem.eql(u8, key, "/")) {
            key = ""; // The root directory is empty.
        }
        else {
            if (std.mem.startsWith(u8, key, "/")) {
                key = key[1..]; // Remove leading slash.
            }

            if (!std.mem.endsWith(u8, key, "/")) {
                key = try std.mem.concat(allocator, u8, &.{ key, "/" }); // Ensure the path ends with a slash.
                allocatedKey = key;
            }
        }

        const response = self.s3.listObjectsV2(allocator, io, .{
            .Bucket = bucket,
            .Prefix = key,
            .Delimiter = "/",
            .MaxKeys = max,
            .ContinuationToken = next,
        }) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to list files in {s}: {s}", .{ path, message });
        };
        // The parser allocated the response's keys and token; they are copied out below. A client whose send is
        // replaced answers with memory the test owns, which is not freed here.
        defer if (self.s3.send == null) response.deinit(allocator);

        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| {
                allocator.free(name);
            }
            names.deinit(allocator);
        }
        if (response.Contents) |contents| {
            for (contents) |item| {
                const name = lastPathPart(item.Key); // The last part is the file name or asset ID.
                if (name.len > 0) {
                    // Remove empty names.
                    const ownedName = try allocator.dupe(u8, name);
                    errdefer allocator.free(ownedName);
                    try names.append(allocator, ownedName);
                }
            }
        }

        const ownedNext = if (response.NextContinuationToken) |token| try allocator.dupe(u8, token) else null;
        errdefer if (ownedNext) |token| allocator.free(token);
        return .{
            .names = try names.toOwnedSlice(allocator),
            .next = ownedNext,
            .ownsNames = true,
            .ownsNext = true,
        };
    }

    //
    // List directories in storage.
    //
    pub fn listDirs(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        const parsed = try parseS3ListPath(path);
        const bucket = parsed.bucket;
        var key = parsed.key;
        var allocatedKey: ?[]const u8 = null;
        defer if (allocatedKey) |allocated| allocator.free(allocated);

        if (key.len == 0) {
            // Empty path is ok.
        }
        else if (std.mem.eql(u8, key, "/")) {
            key = ""; // The root directory is empty.
        }
        else {
            if (!std.mem.endsWith(u8, key, "/")) {
                key = try std.mem.concat(allocator, u8, &.{ key, "/" }); // Ensure the path ends with a slash.
                allocatedKey = key;
            }

            if (std.mem.startsWith(u8, key, "/")) {
                key = key[1..]; // Remove leading slash.
            }
        }

        const response = self.s3.listObjectsV2(allocator, io, .{
            .Bucket = bucket,
            .Prefix = key,
            .Delimiter = "/",
            .MaxKeys = max,
            .ContinuationToken = next,
        }) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to list directories in {s}: {s}", .{ path, message });
        };
        // The parser allocated the response's prefixes and token; they are copied out below. A client whose send is
        // replaced answers with memory the test owns, which is not freed here.
        defer if (self.s3.send == null) response.deinit(allocator);

        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| {
                allocator.free(name);
            }
            names.deinit(allocator);
        }
        if (response.CommonPrefixes) |commonPrefixes| {
            for (commonPrefixes) |item| {
                var prefix = item.Prefix;
                if (prefix.len > 0) {
                    prefix = prefix[0 .. prefix.len - 1]; // Trims trailing slash.
                }
                const name = lastPathPart(prefix); // The last part is the file name or asset ID.
                if (name.len > 0) {
                    // Remove empty names.
                    const ownedName = try allocator.dupe(u8, name);
                    errdefer allocator.free(ownedName);
                    try names.append(allocator, ownedName);
                }
            }
        }

        const ownedNext = if (response.NextContinuationToken) |token| try allocator.dupe(u8, token) else null;
        errdefer if (ownedNext) |token| allocator.free(token);
        return .{
            .names = try names.toOwnedSlice(allocator),
            .next = ownedNext,
            .ownsNames = true,
            .ownsNext = true,
        };
    }

    //
    // Lists every file at or below path with the length and modified time info reports for it.
    //
    pub fn listInfo(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        const parsed = try parseS3ListPath(path);
        const bucket = parsed.bucket;
        var key = parsed.key;
        var allocatedKey: ?[]const u8 = null;
        defer if (allocatedKey) |allocated| allocator.free(allocated);

        if (key.len == 0) {
            // Empty path is ok.
        }
        else if (std.mem.eql(u8, key, "/")) {
            key = ""; // The root directory is empty.
        }
        else {
            if (std.mem.startsWith(u8, key, "/")) {
                key = key[1..]; // Remove leading slash.
            }

            if (!std.mem.endsWith(u8, key, "/")) {
                key = try std.mem.concat(allocator, u8, &.{ key, "/" }); // Ensure the path ends with a slash.
                allocatedKey = key;
            }
        }

        const response = self.s3.listObjectsV2(allocator, io, .{
            .Bucket = bucket,
            .Prefix = key,
            .Delimiter = null,
            .MaxKeys = max,
            .ContinuationToken = next,
        }) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to list files in {s}: {s}", .{ path, message });
        };
        // The parser allocated the response's keys and token; they are copied out below. A client whose send is
        // replaced answers with memory the test owns, which is not freed here.
        defer if (self.s3.send == null) response.deinit(allocator);

        var files: std.ArrayList(IListedFile) = .empty;
        errdefer {
            for (files.items) |file| {
                allocator.free(file.path);
            }
            files.deinit(allocator);
        }
        if (response.Contents) |contents| {
            for (contents) |item| {
                const relativePath = if (key.len > 0 and std.mem.startsWith(u8, item.Key, key)) item.Key[key.len..] else item.Key;
                if (relativePath.len == 0) {
                    continue; // Remove empty paths.
                }
                const length = item.Size orelse {
                    return errors.throwError("Listing {s} returned an object without a size.", .{item.Key});
                };
                const modifiedTime = item.LastModified orelse {
                    return errors.throwError("Listing {s} returned an object without a modified time.", .{item.Key});
                };
                const ownedPath = try allocator.dupe(u8, relativePath);
                errdefer allocator.free(ownedPath);
                try files.append(allocator, .{
                    .path = ownedPath,
                    .length = length,
                    // HEAD reports Last-Modified at second precision, and the tree's times came from it.
                    .lastModified = @divFloor(modifiedTime, 1000) * 1000,
                });
            }
        }

        const ownedNext = if (response.NextContinuationToken) |token| try allocator.dupe(u8, token) else null;
        errdefer if (ownedNext) |token| allocator.free(token);
        return .{
            .files = try files.toOwnedSlice(allocator),
            .next = ownedNext,
            .ownsFiles = true,
            .ownsNext = true,
        };
    }

    //
    // Returns true if the specified file exists.
    //
    pub fn fileExists(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const headResult = self.s3.headObject(allocator, io, parsed.bucket, key, null) catch |err| {
            if (isNotFound(err)) {
                return false;
            }
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to check if file exists: {s}", .{message});
        };
        // The client allocated the header values for the caller. A client whose send is replaced answers with
        // memory the test owns, which is not freed here.
        defer if (self.s3.send == null) {
            if (headResult.ContentType) |contentType| {
                allocator.free(contentType);
            }
            if (headResult.ChecksumSHA256) |checksum| {
                allocator.free(checksum);
            }
        };
        return true;
    }

    //
    // Returns true if the specified directory exists (has at least one object with the prefix).
    //
    pub fn dirExists(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !bool {
        const parsed = try self.parsePath(dirPath);
        var key = parsed.key;
        var allocatedKey: ?[]const u8 = null;
        defer if (allocatedKey) |allocated| allocator.free(allocated);

        // parsePath throws for an empty key, so this branch can never run.
        if (key.len == 0) {
            // Empty path is ok, bucket always exists if we've gotten this far
            return true;
        }
        else if (std.mem.eql(u8, key, "/")) {
            key = ""; // The root directory is empty.
        }
        else {
            if (std.mem.startsWith(u8, key, "/")) {
                key = key[1..]; // Remove leading slash.
            }

            if (!std.mem.endsWith(u8, key, "/")) {
                key = try std.mem.concat(allocator, u8, &.{ key, "/" }); // Ensure the path ends with a slash for directory check
                allocatedKey = key;
            }
        }

        const response = self.s3.listObjectsV2(allocator, io, .{
            .Bucket = parsed.bucket,
            .Prefix = key,
            .Delimiter = null,
            .MaxKeys = 1, // We only need to find one object to confirm directory exists
            .ContinuationToken = null,
        }) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to check if directory exists: {s}", .{message});
        };
        defer if (self.s3.send == null) response.deinit(allocator);
        return response.Contents != null and response.Contents.?.len > 0;
    }

    //
    // What an object hands out is what it holds, so the length in the info is the answer.
    //
    pub fn readableLength(self: *CloudStorage, fileInfo: IFileInfo) ?u64 {
        _ = self;
        return fileInfo.length;
    }

    //
    // The SHA-256 S3 kept of the object when it was written, read with a HEAD request.
    //
    // Undefined when the object was written without one (by an older version of this code, or by
    // anything else), when it is not there, or when the checksum is a composite of a multipart
    // upload's parts, which is a hash of hashes rather than a hash of the file and so cannot be
    // compared against one. The caller falls back to reading the file and hashing it.
    //
    pub fn storedHash(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const headResult = self.s3.headObject(allocator, io, parsed.bucket, key, "ENABLED") catch |err| {
            if (isNotFound(err)) {
                return null;
            }
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to get the stored hash of {s}: {s}", .{ filePath, message });
        };
        // The client allocated the header values for the caller. A client whose send is replaced answers with
        // memory the test owns, which is not freed here.
        defer if (self.s3.send == null) {
            if (headResult.ContentType) |contentType| {
                allocator.free(contentType);
            }
        };

        const checksum = headResult.ChecksumSHA256 orelse {
            return null;
        };
        defer if (self.s3.send == null) allocator.free(checksum);
        if (checksum.len == 0 or std.mem.indexOfScalar(u8, checksum, '-') != null) {
            return null;
        }

        return try bufferFromBase64(allocator, checksum);
    }

    //
    // Writes a stream whose SHA-256 the caller already knows, handing the hash to S3 with it.
    //
    // S3 checks the body against the hash and refuses the write if they differ, so the upload
    // verifies itself, and it keeps the hash for storedHash to answer with afterwards. Nothing here
    // or in the SDK computes it: given the value, the SDK sends it rather than hashing the body,
    // which is the whole point. Hashing in the embedded engine is pure JavaScript at well under a
    // megabyte a second, and it held a 100MB video for over a quarter of an hour on a Pixel 6
    // without a byte reaching the server.
    //
    // The hash is sent only for a body that fits in one part. A multipart upload's checksum is a hash
    // of its parts' hashes rather than a hash of the object, so the two cannot be compared, and a
    // file bigger than the part size below is written exactly as writeStream writes it.
    //
    // The upload goes through the same uploader as the other writes rather than a bare PutObject. It
    // is what knows how to send a stream: handing the stream straight to PutObject uploaded nothing
    // at all, and the sync found the file missing at the far end and reported it as a failed copy.
    //
    pub fn writeStreamHashed(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const knownLength = contentLength orelse {
            // A body whose length the caller could not find out cannot have a length declared for it,
            // and declaring one anyway is what this whole path exists to stop: a request that says it
            // carries more than it sends leaves S3 waiting thirty seconds for the rest and then
            // refusing the write. So the uploader is handed the stream and reads it to find out how
            // long it is, which is what it does for any stream of unknown length.
            try self.writeStream(allocator, io, filePath, contentType, inputStream, null);
            return false;
        };

        const fitsInOnePart = knownLength <= SINGLE_PART_MAX_BYTES;

        if (fitsInOnePart) {
            // One request, with the stream handed to the SDK as it is.
            //
            // The multipart uploader would read the stream into a buffer first, and on a mobile that
            // is the expensive half of the work: the mobile shims recognise a file-backed stream
            // piped into a request and have the file sent from disk to the socket natively, which
            // only happens if the stream reaches the request unread.
            // aws-c-s3 reads the body of a single PutObject into one buffer before it sends it, so the stream is
            // read into memory here and handed over as that buffer. It is page allocated so it does not grow the
            // caller's arena.
            const body = inputStream.allocRemaining(std.heap.page_allocator, .unlimited) catch |err| {
                const message = try causeMessage(allocator, err);
                defer allocator.free(message);
                return errors.throwWrappedError("Failed to write stream to {s}: {s}", .{ filePath, message });
            };
            defer std.heap.page_allocator.free(body);
            const checksum = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(sha256.len));
            defer allocator.free(checksum);
            _ = std.base64.standard.Encoder.encode(checksum, sha256);
            self.s3.putObject(allocator, io, parsed.bucket, key, body, contentType, null, knownLength, checksum) catch |err| {
                const message = try causeMessage(allocator, err);
                defer allocator.free(message);
                return errors.throwWrappedError("Failed to write stream to {s}: {s}", .{ filePath, message });
            };

            // The server checked the body against the hash and would have refused it otherwise,
            // so the caller needs no HEAD afterwards to know the copy is right.
            return true;
        }

        var upload = Upload.init(.{
            .client = &self.s3,
            .params = .{
                .Bucket = parsed.bucket,
                .Key = key,
                .Body = .{ .stream = inputStream },
                .ContentType = contentType,
                .ContentLength = knownLength,
            },
            // Only a body too large to send whole reaches here, so it goes up in parts, which
            // cannot carry a whole-object checksum: a multipart checksum is a hash of the parts'
            // hashes rather than of the object.
            .partSize = UPLOAD_PART_BYTES,
            .queueSize = 1,
        });
        upload.done(allocator, io) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to write stream to {s}: {s}", .{ filePath, message });
        };

        // Each part carried its own checksum, but the object as a whole did not, so nothing here
        // has compared what landed against the hash the caller holds.
        return false;
    }

    //
    // Gets info about an asset.
    //
    pub fn info(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IFileInfo {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const headResult = self.s3.headObject(allocator, io, parsed.bucket, key, null) catch |err| {
            if (isNotFound(err)) {
                return null;
            }
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to get info for {s}: {s}", .{ filePath, message });
        };
        // The client allocated the checksum for the caller too, and only the content type goes
        // into the IFileInfo below, which its caller frees, so the checksum is freed here.
        defer if (self.s3.send == null) {
            if (headResult.ChecksumSHA256) |checksum| {
                allocator.free(checksum);
            }
        };
        const lastModified = headResult.LastModified orelse {
            // The client allocated the content type for the caller, and it is not returned here.
            if (self.s3.send == null) {
                if (headResult.ContentType) |contentType| {
                    allocator.free(contentType);
                }
            }
            errors.recordError("Error", "LastModified is undefined for {s}", .{filePath});
            const message = try causeMessage(allocator, error.Thrown);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to get info for {s}: {s}", .{ filePath, message });
        };
        return .{
            .contentType = headResult.ContentType,
            .length = headResult.ContentLength,
            .lastModified = lastModified,
        };
    }

    //
    // Reads a file from storage.
    // Returns undefined if the file doesn't exist.
    //
    pub fn read(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        _ = log;
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const response = self.s3.getObject(allocator, io, parsed.bucket, key, null) catch |err| {
            if (isNoSuchKey(err)) {
                return null;
            }
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to read {s}: {s}", .{ filePath, message });
        };
        // The S3 client returns no Body for an empty object, so an empty buffer is returned.
        return response.Body orelse try allocator.alloc(u8, 0);
    }

    //
    // Writes a file to storage.
    //
    pub fn write(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        //
        // NOTE: These values have been tuned to allow uploading of 2GB+ files.
        //
        var upload = Upload.init(.{
            .client = &self.s3,
            .params = .{
                .Bucket = parsed.bucket,
                .Key = key,
                .Body = .{ .buffer = data },
                .ContentType = contentType,
                .ContentLength = data.len,
            },
            .partSize = UPLOAD_PART_BYTES,
            .queueSize = 1,
        });
        upload.done(allocator, io) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to write to {s}: {s}", .{ filePath, message });
        };
    }

    //
    // Streams a file from storage.
    //
    pub fn readStream(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const stream = try S3RangeReadableStream.init(allocator, io, log, &self.s3, parsed.bucket, key);
        return stream.readStream();
    }

    //
    // Writes an input stream to storage.
    //
    pub fn writeStream(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        //
        // NOTE: These values have been tuned to allow uploading of 2GB+ files.
        //
        var upload = Upload.init(.{
            .client = &self.s3,
            .params = .{
                .Bucket = parsed.bucket,
                .Key = key,
                .Body = .{ .stream = inputStream },
                .ContentType = contentType,
                .ContentLength = contentLength,
            },
            .partSize = UPLOAD_PART_BYTES,
            .queueSize = 1,
        });
        upload.done(allocator, io) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to write stream to {s}: {s}", .{ filePath, message });
        };
    }

    //
    // Deletes a file from storage.
    //
    pub fn deleteFile(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !void {
        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        self.s3.deleteObject(allocator, io, parsed.bucket, key) catch {
            // Ignore errors if the file doesn't exist
        };
    }

    //
    // Deletes a directory and all its contents from storage.
    //
    pub fn deleteDir(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        const parsed = try self.parsePath(dirPath);
        var key = parsed.key;
        var allocatedKey: ?[]const u8 = null;
        defer if (allocatedKey) |allocated| allocator.free(allocated);
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        // Make sure the key ends with a slash to indicate a directory
        if (!std.mem.endsWith(u8, key, "/")) {
            key = try std.mem.concat(allocator, u8, &.{ key, "/" });
            allocatedKey = key;
        }

        // Every failure while listing and deleting returns without raising an error.
        var isTruncated = true;
        var continuationToken: ?[]const u8 = null;
        defer if (continuationToken) |token| allocator.free(token);

        while (isTruncated) {
            const listResult: ListObjectsV2Output = self.s3.listObjectsV2(allocator, io, .{
                .Bucket = parsed.bucket,
                .Prefix = key,
                .Delimiter = null,
                .MaxKeys = null,
                .ContinuationToken = continuationToken,
            }) catch {
                // Ignore errors if the directory doesn't exist
                return;
            };
            defer if (self.s3.send == null) listResult.deinit(allocator);

            if (listResult.Contents) |contents| {
                if (contents.len > 0) {
                    // Batch delete objects (up to 1000 at a time)
                    const keys = try allocator.alloc([]const u8, contents.len);
                    defer allocator.free(keys);
                    for (contents, 0..) |object, index| {
                        keys[index] = object.Key;
                    }
                    self.s3.deleteObjects(allocator, io, parsed.bucket, keys) catch {
                        // Ignore errors if the directory doesn't exist
                        return;
                    };
                }
            }

            const nextToken = if (listResult.NextContinuationToken) |token| try allocator.dupe(u8, token) else null;
            if (continuationToken) |token| {
                allocator.free(token);
            }
            continuationToken = nextToken;
            isTruncated = listResult.IsTruncated;
        }
    }

    //
    // Copies a file from one location to another.
    // srcPath can include the src bucket name.
    //
    pub fn copyTo(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        const source = try self.parsePath(srcPath);
        var srcKey = source.key;
        if (std.mem.startsWith(u8, srcKey, "/")) {
            srcKey = srcKey[1..]; // Remove leading slash.
        }

        const destination = try self.parsePath(destPath);
        var destKey = destination.key;
        if (std.mem.startsWith(u8, destKey, "/")) {
            destKey = destKey[1..]; // Remove leading slash.
        }

        const copySource = try storage_factory.pathJoin(allocator, &.{ source.bucket, srcKey });
        defer allocator.free(copySource);
        self.s3.copyObject(allocator, io, destination.bucket, copySource, destKey) catch |err| {
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to copy from {s} to {s}: {s}", .{ srcPath, destPath, message });
        };
    }

    //
    // TODO: a lock file whose JSON has fields of other types (no owner, a string timestamp, an acquiredAt that is not
    // toISOString output) is unreadable here.
    //
    // Checks if a write lock is acquired for the specified file.
    // Returns the lock information if it exists, undefined otherwise.
    //
    pub fn checkWriteLock(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IWriteLockInfo {

        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        const response = self.s3.getObject(allocator, io, parsed.bucket, key, null) catch |err| {
            if (isNoSuchKey(err)) {
                return null;
            }
            const message = try causeMessage(allocator, err);
            defer allocator.free(message);
            return errors.throwWrappedError("Failed to check write lock for {s}: {s}", .{ filePath, message });
        };
        // The client allocated the body for the caller; the lock it holds is copied out below. A client whose
        // send is replaced answers with memory the test owns, which is not freed here.
        defer if (self.s3.send == null) {
            if (response.Body) |body| {
                allocator.free(body);
            }
        };
        // The S3 client returns no Body for an empty object, which reads as the empty string.
        const lockContent = response.Body orelse "";
        if (lockContent.len > 0) {
            return parseLockContent(allocator, lockContent) catch |err| {
                const message = try causeMessage(allocator, err);
                defer allocator.free(message);
                return errors.throwWrappedError("Failed to check write lock for {s}: {s}", .{ filePath, message });
            };
        }
        return null;
    }

    //
    // Attempts to acquire a write lock for the specified file.
    // Returns true if the lock was acquired, false if it already exists.
    //
    pub fn acquireWriteLock(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !bool {

        const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
        const processId = @import("storage.zig").processId();

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_ATTEMPT,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }

        const parsed = try self.parsePath(filePath);
        const bucket = parsed.bucket;
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        // Create lock information with owner and timestamp
        const acquiredAt = try (Date{ .epochMilliseconds = std.Io.Clock.real.now(io).toMilliseconds() }).toISOString(allocator);
        defer allocator.free(acquiredAt);
        const lockInfo: LockFileContent = .{
            .owner = owner,
            .acquiredAt = acquiredAt,
            .timestamp = timestamp,
        };
        const lockContent = try std.json.Stringify.valueAlloc(allocator, lockInfo, .{});
        defer allocator.free(lockContent);
        const lockBody = lockContent;

        // Use conditional write to ensure atomic "create if not exists"
        self.s3.putObject(allocator, io, bucket, key, lockBody, "application/json", "*", null, null) catch |putErr| {
            // If the condition failed (object already exists), check if it's timed out
            if (putErr == error.Thrown and (s3_client.lastHttpStatusCode() == 412 or std.mem.eql(u8, errors.lastErrorName(), "PreconditionFailed") or std.mem.eql(u8, errors.lastErrorName(), "ConditionalRequestConflict"))) {
                // Check if existing lock has timed out (10 seconds = 10000ms)
                const existingLock = try self.checkWriteLock(allocator, io, filePath);
                if (existingLock) |lock| {
                    defer lock.deinit(allocator);
                    const lockAge = timestamp - lock.timestamp;
                    if (lockAge > WRITE_LOCK_TIMEOUT_MS) {
                        // Lock has timed out, delete it and try to acquire new lock
                        if (log.verboseEnabled()) {
                            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_TIMEOUT_BREAK,{d},{s},{s},age:{d}ms,oldOwner:{s}", .{ timestamp, processId, owner, filePath, lockAge, lock.owner });
                        }

                        retryAfterTimeout: {
                            // Delete the expired lock
                            self.s3.deleteObject(allocator, io, bucket, key) catch {
                                break :retryAfterTimeout;
                            };

                            // Try to acquire the lock again (without conditional header this time)
                            self.s3.putObject(allocator, io, bucket, key, lockBody, "application/json", null, null, null) catch {
                                break :retryAfterTimeout;
                            };

                            if (log.verboseEnabled()) {
                                logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_SUCCESS_AFTER_TIMEOUT,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                            }
                            return true;
                        }

                        // Another process might have acquired the lock in the meantime
                        if (log.verboseEnabled()) {
                            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_RETRY,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                        }
                        return false;
                    }
                    else {
                        // Lock is still valid
                        if (log.verboseEnabled()) {
                            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_EXISTS,{d},{s},{s},age:{d}ms,owner:{s}", .{ timestamp, processId, owner, filePath, lockAge, lock.owner });
                        }
                        return false;
                    }
                }
                else {
                    // The write above was refused because the lock is there, but reading it back
                    // returned nothing. This used to assume the lock was corrupt, delete it and take
                    // it. It is not corrupt: the read simply raced its owner, who is still in the
                    // critical section. Deleting it here let three processes write one database at
                    // once and one of them lost its records (S3-LOCK-BROKEN-WHILE-HELD in
                    // Refuse instead and let the caller retry.
                    if (log.verboseEnabled()) {
                        logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_UNREADABLE,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                    }
                    return false;
                }
            }

            const message = try causeMessage(allocator, putErr);
            defer allocator.free(message);
            if (log.verboseEnabled()) {
                logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_ERROR,{d},{s},{s},error:{s}", .{ timestamp, processId, owner, filePath, message });
            }

            return errors.throwWrappedError("Failed to acquire write lock for {s}: {s}", .{ filePath, message });
        };

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_SUCCESS,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }
        return true;
    }

    //
    // Releases a write lock for the specified file.
    //
    pub fn releaseWriteLock(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !void {

        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        self.s3.deleteObject(allocator, io, parsed.bucket, key) catch |err| {
            // Ignore errors if the lock file doesn't exist
            if (log.verboseEnabled()) {
                logVerbose(log, allocator, "[LOCK] {d},RELEASE_FAILED,{d},unknown,{s},error:{s}", .{ std.Io.Clock.real.now(io).toMilliseconds(), @import("storage.zig").processId(), filePath, errors.errorMessage(err) });
            }
            return;
        };
        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},RELEASE_SUCCESS,{d},unknown,{s}", .{ std.Io.Clock.real.now(io).toMilliseconds(), @import("storage.zig").processId(), filePath });
        }
    }

    //
    // Refreshes a write lock for the specified file, updating its timestamp.
    // Throws an error if the lock is no longer owned by the specified owner.
    // The body is a function, refreshWriteLockUnlogged, so that its failure can be logged and rethrown.
    //
    pub fn refreshWriteLock(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !void {

        const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
        const processId = @import("storage.zig").processId();

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},REFRESH_ATTEMPT,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }

        const parsed = try self.parsePath(filePath);
        var key = parsed.key;
        if (std.mem.startsWith(u8, key, "/")) {
            key = key[1..]; // Remove leading slash.
        }

        self.refreshWriteLockUnlogged(allocator, io, filePath, owner, timestamp, parsed.bucket, key) catch |err| {
            if (log.verboseEnabled()) {
                logVerbose(log, allocator, "[LOCK] {d},REFRESH_FAILED,{d},{s},{s},error:{s}", .{ timestamp, processId, owner, filePath, errors.errorMessage(err) });
            }
            return err;
        };

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},REFRESH_SUCCESS,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }
    }

    //
    // The body of refreshWriteLock, see refreshWriteLock.
    //
    fn refreshWriteLockUnlogged(self: *CloudStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, owner: []const u8, timestamp: i64, bucket: []const u8, key: []const u8) !void {
        // Check if lock exists and we own it
        const existingLock = try self.checkWriteLock(allocator, io, filePath) orelse {
            return errors.throwError("Cannot refresh write lock: lock does not exist for {s}", .{filePath});
        };
        defer existingLock.deinit(allocator);

        if (!std.mem.eql(u8, existingLock.owner, owner)) {
            return errors.throwError("Cannot refresh write lock: lock is owned by {s}, not {s} for {s}", .{ existingLock.owner, owner, filePath });
        }

        // Update the lock with new timestamp
        const acquiredAt = try (Date{ .epochMilliseconds = std.Io.Clock.real.now(io).toMilliseconds() }).toISOString(allocator);
        defer allocator.free(acquiredAt);
        const lockInfo: LockFileContent = .{
            .owner = owner,
            .acquiredAt = acquiredAt,
            .timestamp = timestamp,
        };
        const lockBody = try std.json.Stringify.valueAlloc(allocator, lockInfo, .{});
        defer allocator.free(lockBody);

        try self.s3.putObject(allocator, io, bucket, key, lockBody, "application/json", null, null, null);
    }
};
