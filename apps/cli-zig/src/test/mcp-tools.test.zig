const std = @import("std");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const media_tools = @import("media-tools-zig");
const ziggy = @import("ziggy");
const task_queue = ziggy.task_queue;
const helpers = @import("test-helpers.zig");
const init_cmd = cli.init_cmd;
const McpServer = cli.mcp_protocol.McpServer;
const IMcpToolContext = cli.mcp_types.IMcpToolContext;
const io = std.testing.io;

//
// The tests of the tools of `psi mcp`, called through the server the command creates,
// against a copy of test/dbs/v6. The expected texts are the ones the tools return for test/dbs/v6.
//

//
// The ID of the one asset of test/dbs/v6.
//
const v6_asset_id = "89171cd9-a652-4047-b869-1154bf2c95a1";

//
// The environment of a test: a copy of test/dbs/v6, a config of its own, the emptied shared vault (see
// emptySharedVaultDir), the command context of `psi mcp` (with its worker pool) and the server with every
// tool registered.
//
const IToolsTestEnvironment = struct {
    // Owns the test's memory.

    // The environment variables of the test.
    environ_map: std.process.Environ.Map,

    // The test's directory: the database is in <root>/db and the config in <root>/config.
    root: []const u8,

    // What the tools write to stdout (nothing, unless something goes wrong).
    stdout_capture: std.Io.Writer.Allocating,

    // The command's log, which initContext configures.
    log: utils.log.ILog,

    // The state of the tools.
    toolContext: *IMcpToolContext,

    // The server the tools are called through.
    server: *McpServer,

    // The ImageMagick and FFmpeg built into the program, which the tools run. The environment does not move once made,
    // so their runner stays valid.
    mediaTools: media_tools.MediaTools,

    // The command context `psi mcp` starts with, whose memory the environment frees.
    context: init_cmd.ICommandContext,

    //
    // Sets up the environment, the command context and the server.
    //
    fn init(self: *IToolsTestEnvironment, name: []const u8) !void {
        const console_log = utils.mute_log.MuteLog.init();
        const allocator = std.testing.allocator;
        self.mediaTools = try media_tools.MediaTools.init();
        self.root = try helpers.makeTempDir(allocator, name);
        const dbDir = try std.fs.path.join(allocator, &.{ self.root, "db" });
        defer allocator.free(dbDir);
        try helpers.copyDirectory(allocator, "../../test/dbs/v6", dbDir);
        const configDir = try std.fs.path.join(allocator, &.{ self.root, "config" });
        defer allocator.free(configDir);
        try std.Io.Dir.cwd().createDirPath(io, configDir);
        const tmpDir = try std.fs.path.join(allocator, &.{ self.root, "tmp" });
        defer allocator.free(tmpDir);
        try std.Io.Dir.cwd().createDirPath(io, tmpDir);

        self.environ_map = std.process.Environ.Map.init(allocator);
        // The PATH of the process running the tests is kept.
        var parent = try std.testing.environ.createMap(allocator);
        defer parent.deinit();
        if (parent.get("PATH")) |searchPath| {
            try self.environ_map.put("PATH", searchPath);
        }
        try self.environ_map.put("PHOTOSPHERE_CONFIG_DIR", configDir);
        try self.environ_map.put("PHOTOSPHERE_STATE_DIR", configDir);
        const cacheDir = try std.fs.path.join(allocator, &.{ self.root, "cache" });
        defer allocator.free(cacheDir);
        try self.environ_map.put("PHOTOSPHERE_CACHE_DIR", cacheDir);
        try self.environ_map.put("PHOTOSPHERE_VAULT_TYPE", "plaintext");
        try self.environ_map.put("PHOTOSPHERE_VAULT_DIR", try helpers.emptySharedVaultDir(allocator));
        // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows.
        try self.environ_map.put("TMPDIR", tmpDir);
        try self.environ_map.put("TEMP", tmpDir);
        node_utils.process_env.setEnvironMap(&self.environ_map);

        self.stdout_capture = std.Io.Writer.Allocating.init(allocator);
        utils.console.setCapture(&self.stdout_capture.writer, &self.stdout_capture.writer);
        self.log = console_log;

        const context = try init_cmd.initContext(allocator, io, self.log, &self.mediaTools, .{ .yes = true, .workers = "2" });
        self.context = context;
        self.toolContext = try allocator.create(IMcpToolContext);
        self.toolContext.* = .{
            .uuidGenerator = context.uuidGenerator,
            .timestampProvider = context.timestampProvider,
            .log = self.log,
            .sessionId = context.sessionId,
            .options = .{ .yes = true },
            .allocator = allocator,
        };
        self.server = try cli.mcp.createMcpServer(allocator, self.toolContext);
    }

    //
    // Shuts the worker pool down, restores the process state and deletes the test's directory.
    //
    fn deinit(self: *IToolsTestEnvironment) void {
        const allocator = std.testing.allocator;
        node_utils.termination.invokeTerminationCallbacks(io, allocator, self.log, 0) catch |err| {
            std.debug.print("The termination callbacks failed: {t}\n", .{err});
        };
        node_utils.termination.clearTerminationCallbacks();
        task_queue.queue_backend.setQueueBackend(null);
        utils.console.setCapture(null, null);
        node_utils.process_env.setEnvironMap(null);
        std.Io.Dir.cwd().deleteTree(io, self.root) catch {};
        allocator.free(self.root);
        self.environ_map.deinit();
        self.stdout_capture.deinit();
        self.server.deinit(allocator);
        allocator.destroy(self.server);
        if (self.toolContext.getDatabase()) |database| {
            var current = database;
            current.initResult.deinit(allocator);
            allocator.free(database.databasePath);
        }
        allocator.destroy(self.toolContext);

        // The command context, which initContext allocates for the life of the process.
        const pool: *ziggy.worker_pool.WorkerPool = @ptrCast(@alignCast(self.context.workerPool.ptr));
        const logHandler = pool.options.on_log;
        const configPath = pool.options.worker_options.configPath;
        const statePath = pool.options.worker_options.statePath;
        var timers = ziggy.timers.TimerList.init();
        pool.destroy(io, allocator, timers.interface(), self.log);
        if (logHandler) |handler| {
            cli.worker_log.freeLogHandler(allocator, handler);
        }
        allocator.free(configPath);
        allocator.free(statePath);
        allocator.free(self.context.sessionId);
        allocator.free(self.context.sessionTempDir);
        const generator: *utils.random_uuid_generator.RandomUuidGenerator = @ptrCast(@alignCast(self.context.uuidGenerator.ptr));
        allocator.destroy(generator);
        const provider: *utils.timestamp_provider.TimestampProvider = @ptrCast(@alignCast(self.context.timestampProvider.ptr));
        allocator.destroy(provider);

        self.mediaTools.deinit();
    }

    //
    // Registers the test's database in databases.toml under a name.
    //
    fn registerDatabase(self: *IToolsTestEnvironment, name: []const u8, description: []const u8) !void {
        const allocator = std.testing.allocator;
        const configPath = try std.fs.path.join(allocator, &.{ self.root, "config", "databases.toml" });
        defer allocator.free(configPath);
        const dbPath = try std.fs.path.join(allocator, &.{ self.root, "db" });
        defer allocator.free(dbPath);
        const toml = try helpers.databasesToml(allocator, name, description, dbPath);
        defer allocator.free(toml);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = configPath,
            .data = toml,
        });
    }

    //
    // The path of the test's database, as a tool reports it.
    //
    fn databasePath(self: *IToolsTestEnvironment) ![]const u8 {
        return std.fs.path.join(std.testing.allocator, &.{ self.root, "db" });
    }

    //
    // Calls a tool with the JSON of its arguments and returns the text of its result.
    //
    fn call(self: *IToolsTestEnvironment, toolName: []const u8, argumentsJson: []const u8) !IToolText {
        const allocator = std.testing.allocator;
        const request = try utils.json.stringify(allocator, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "tools/call",
            .params = .{
                .name = toolName,
                .arguments = utils.json.Raw{ .text = argumentsJson },
            },
        });
        defer allocator.free(request);
        const answer = (try self.server.handleMessage(allocator, io, request)).?;
        defer allocator.free(answer);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        const content = result.get("content").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), content.len);
        try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
        return .{
            .text = try allocator.dupe(u8, content[0].object.get("text").?.string),
            .isError = if (result.get("isError")) |isError| isError.bool else false,
        };
    }

    //
    // Calls a tool and expects the text of a result that is not an error.
    //
    fn expectText(self: *IToolsTestEnvironment, toolName: []const u8, argumentsJson: []const u8, expected: []const u8) !void {
        const result = try self.call(toolName, argumentsJson);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(expected, result.text);
        try std.testing.expect(!result.isError);
    }

    //
    // Opens the test's database with open_database.
    //
    fn openDatabase(self: *IToolsTestEnvironment) !void {
        const allocator = std.testing.allocator;
        const dbPath = try self.databasePath();
        defer allocator.free(dbPath);
        const arguments: IOpenDatabaseArguments = .{
            .path = dbPath,
        };
        const argumentsJson = try std.json.Stringify.valueAlloc(allocator, arguments, .{ .emit_null_optional_fields = false });
        defer allocator.free(argumentsJson);
        const expected = try std.fmt.allocPrint(allocator, "Opened database at {s}", .{dbPath});
        defer allocator.free(expected);
        try self.expectText(
            "open_database",
            argumentsJson,
            expected,
        );
    }
};

//
// The arguments of the open_database tool.
//
const IOpenDatabaseArguments = struct {
    // The path of the database to open.
    path: []const u8,
};

//
// The arguments of the save_media_file tool.
//
const ISaveMediaFileArguments = struct {
    // The id of the asset whose file is written.
    assetId: []const u8,

    // The path the file is written to.
    outputPath: []const u8,

    // Which file of the asset is written (original, display or thumb), or null for the tool's default.
    type: ?[]const u8,
};

//
// The text of a tool's result.
//
const IToolText = struct {
    // The text.
    text: []const u8,

    // True when the result is an error.
    isError: bool,

    //
    // Frees the text, which belongs to the test's allocator.
    //
    fn deinit(self: *const IToolText, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

test "list_databases lists the databases of databases.toml, or says that there are none" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-list-databases");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    try environment.expectText("list_databases", "{}", "No databases are configured. Use `psi dbs add <path>` to register one, or `psi init` to create a new one.");

    try environment.registerDatabase("photos", "My photos");
    const photosPath = try environment.databasePath();
    defer allocator.free(photosPath);
    const listed = try std.fmt.allocPrint(allocator, "Configured databases:\n- photos ({s})\n  My photos", .{photosPath});
    defer allocator.free(listed);
    try environment.expectText("list_databases", "{}", listed);

    // A database without a description is listed on one line.
    try environment.registerDatabase("photos", "");
    const listedPlain = try std.fmt.allocPrint(allocator, "Configured databases:\n- photos ({s})", .{photosPath});
    defer allocator.free(listedPlain);
    try environment.expectText("list_databases", "{}", listedPlain);
}

test "open_database opens a database by path or by name, and close_database closes it" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-open-database");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    try environment.expectText("close_database", "{}", "No database is currently open.");

    try environment.openDatabase();
    const openedPath = try environment.databasePath();
    defer allocator.free(openedPath);
    try std.testing.expectEqualStrings(openedPath, environment.toolContext.getDatabase().?.databasePath);
    const closedText = try std.fmt.allocPrint(allocator, "Closed database at {s}", .{openedPath});
    defer allocator.free(closedText);
    try environment.expectText("close_database", "{}", closedText);
    try std.testing.expect(environment.toolContext.getDatabase() == null);
    try environment.expectText("close_database", "{}", "No database is currently open.");

    try environment.registerDatabase("MyPhotos", "");
    const reopenedText = try std.fmt.allocPrint(allocator, "Opened database at {s}", .{openedPath});
    defer allocator.free(reopenedText);
    try environment.expectText("open_database", "{\"path\":\"myphotos\"}", reopenedText);
    try std.testing.expectEqualStrings(openedPath, environment.toolContext.getDatabase().?.databasePath);
    try std.testing.expect(environment.toolContext.getDatabase().?.encryptionKey == null);
}

test "the tools that work on a database say that none is open" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-no-database");
    defer environment.deinit();

    const noDatabase = "No database is currently open. Use list_databases / open_database first.";
    try environment.expectText("get_database_summary", "{}", noDatabase);
    try environment.expectText("list_media_files", "{}", noDatabase);
    try environment.expectText("get_media_file_info", "{\"assetId\":\"" ++ v6_asset_id ++ "\"}", noDatabase);
    try environment.expectText("search_media_files", "{}", noDatabase);
    try environment.expectText("save_media_file", "{\"assetId\":\"" ++ v6_asset_id ++ "\",\"outputPath\":\"x\"}", noDatabase);
    try environment.expectText("import_media_files", "{\"paths\":[]}", noDatabase);
    try environment.expectText("verify_database", "{}", noDatabase);
}

test "get_database_summary returns the summary of the open database" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-summary");
    defer environment.deinit();

    try environment.openDatabase();
    try environment.expectText("get_database_summary", "{}",
        \\{
        \\  "mode": "full",
        \\  "totalImports": 1,
        \\  "totalFiles": 4,
        \\  "totalSize": 2877318,
        \\  "totalNodes": 7,
        \\  "fullHash": "c18854777b06e1b0d499230db43f74b32bf937cd892c974b673621b979f40590",
        \\  "filesHash": "a9b73642fdb4367f37ad07a11351aabbc5ef7e9dfe334f0c554171fe84feb9bc",
        \\  "databaseHash": "291f9fdb6581bae7e0414c85bc280de52de1a0d0bc2dbc2e72f8f31df293e224",
        \\  "databaseVersion": 6
        \\}
    );
}

test "list_media_files returns a page of summaries of the media files, newest first" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-list-media-files");
    defer environment.deinit();

    try environment.openDatabase();
    try environment.expectText("list_media_files", "{}",
        \\{
        \\  "mediaFiles": [
        \\    {
        \\      "_id": "89171cd9-a652-4047-b869-1154bf2c95a1",
        \\      "origFileName": "test.jpg",
        \\      "contentType": "image/jpeg",
        \\      "photoDate": "2025-05-27T09:54:16.000Z",
        \\      "width": 2560,
        \\      "height": 1920,
        \\      "coordinates": {
        \\        "lat": -29.019044444444443,
        \\        "lng": 152.18946666666668
        \\      }
        \\    }
        \\  ]
        \\}
    );

    // A page that does not exist is empty.
    try environment.expectText("list_media_files", "{\"limit\":1,\"pageId\":\"no-such-page\"}",
        \\{
        \\  "mediaFiles": []
        \\}
    );
}

test "get_media_file_info returns the record of a media file, or says that it is not found" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-media-file-info");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    try environment.openDatabase();
    const result = try environment.call("get_media_file_info", "{\"assetId\":\"" ++ v6_asset_id ++ "\"}");
    defer result.deinit(allocator);
    try std.testing.expect(!result.isError);

    // The whole record, written as JSON indented by 2 spaces: the same as the recorded answer in the
    // session of mcp-session-expected.jsonl (id 9).
    const expected = try std.Io.Dir.cwd().readFileAlloc(io, "src/test/fixtures/mcp-session-expected.jsonl", allocator, .unlimited);
    defer allocator.free(expected);
    var lines = std.mem.splitScalar(u8, expected, '\n');
    var expectedTextOwned: ?[]const u8 = null;
    defer if (expectedTextOwned) |text| {
        allocator.free(text);
    };
    while (lines.next()) |line| {
        if (std.mem.endsWith(u8, line, "\"id\":9}")) {
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            expectedTextOwned = try allocator.dupe(u8, parsed.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string);
        }
    }
    const expectedText = expectedTextOwned.?;
    try std.testing.expectEqualStrings(expectedText, result.text);
    try std.testing.expect(std.mem.startsWith(u8, result.text, "{\n  \"_id\": \"" ++ v6_asset_id ++ "\",\n  \"width\": 2560,"));

    try environment.expectText("get_media_file_info", "{\"assetId\":\"00000000-0000-4000-8000-000000000000\"}", "Media file 00000000-0000-4000-8000-000000000000 not found.");
}

test "search_media_files filters the media files by name, content type and date" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-search-media-files");
    defer environment.deinit();

    try environment.openDatabase();
    const found =
        \\[
        \\  {
        \\    "_id": "89171cd9-a652-4047-b869-1154bf2c95a1",
        \\    "origFileName": "test.jpg",
        \\    "contentType": "image/jpeg",
        \\    "photoDate": "2025-05-27T09:54:16.000Z",
        \\    "width": 2560,
        \\    "height": 1920,
        \\    "coordinates": {
        \\      "lat": -29.019044444444443,
        \\      "lng": 152.18946666666668
        \\    }
        \\  }
        \\]
    ;
    try environment.expectText("search_media_files", "{}", found);
    try environment.expectText("search_media_files", "{\"query\":\"TEST\",\"contentType\":\"IMAGE/\",\"dateFrom\":\"2025-05-27\",\"dateTo\":\"2025-05-28\"}", found);
    try environment.expectText("search_media_files", "{\"query\":\"nothing-matches\"}", "[]");
    try environment.expectText("search_media_files", "{\"contentType\":\"video/\"}", "[]");
    try environment.expectText("search_media_files", "{\"dateFrom\":\"2025-05-28\"}", "[]");
}

test "save_media_file writes the original, display or thumbnail file of a media file" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-save-media-file");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    try environment.openDatabase();
    const kinds = [_][]const u8{ "original", "display", "thumb" };
    const storagePrefixes = [_][]const u8{ "asset", "display", "thumb" };
    const sizes = [_]usize{ 2049800, 696014, 130591 };
    for (kinds, storagePrefixes, sizes) |kind, storagePrefix, size| {
        const outputPath = try std.mem.concat(allocator, u8, &.{ environment.root, "/out/", kind, "/file.bin" });
        defer allocator.free(outputPath);
        const argumentsJson = try ziggy.json.stringify(allocator, ISaveMediaFileArguments{
            .assetId = v6_asset_id,
            .outputPath = outputPath,
            .type = kind,
        });
        defer allocator.free(argumentsJson);
        const expected = try std.fmt.allocPrint(allocator, "Wrote {d} bytes to {s}", .{ size, outputPath });
        defer allocator.free(expected);
        try environment.expectText(
            "save_media_file",
            argumentsJson,
            expected,
        );
        const written = try std.Io.Dir.cwd().readFileAlloc(io, outputPath, allocator, .unlimited);
        defer allocator.free(written);
        const storedPath = try std.fs.path.join(allocator, &.{ environment.root, "db", storagePrefix, v6_asset_id });
        defer allocator.free(storedPath);
        const stored = try std.Io.Dir.cwd().readFileAlloc(io, storedPath, allocator, .unlimited);
        defer allocator.free(stored);
        try std.testing.expectEqualSlices(u8, stored, written);
    }

    // The type defaults to the original.
    const defaultPath = try std.mem.concat(allocator, u8, &.{ environment.root, "/default.bin" });
    defer allocator.free(defaultPath);
    const defaultArguments = try ziggy.json.stringify(allocator, ISaveMediaFileArguments{
        .assetId = v6_asset_id,
        .outputPath = defaultPath,
        .type = null,
    });
    defer allocator.free(defaultArguments);
    const defaultExpected = try std.fmt.allocPrint(allocator, "Wrote 2049800 bytes to {s}/default.bin", .{environment.root});
    defer allocator.free(defaultExpected);
    try environment.expectText(
        "save_media_file",
        defaultArguments,
        defaultExpected,
    );

    // A media file that is not stored fails the tool.
    const missingPath = try std.fs.path.join(allocator, &.{ environment.root, "missing.bin" });
    defer allocator.free(missingPath);
    const missingArguments = try utils.json.stringify(allocator, .{
        .assetId = "missing",
        .outputPath = missingPath,
    });
    defer allocator.free(missingArguments);
    const missing = try environment.call("save_media_file", missingArguments);
    defer missing.deinit(allocator);
    try std.testing.expect(missing.isError);
}

test "verify_database verifies the files of the open database" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-verify-database");
    defer environment.deinit();

    try environment.openDatabase();
    try environment.expectText("verify_database", "{}",
        \\{
        \\  "databaseFiles": {
        \\    "totalFiles": 8,
        \\    "totalSize": 363161,
        \\    "validFiles": 8,
        \\    "invalidFiles": [],
        \\    "errors": []
        \\  },
        \\  "assets": {
        \\    "totalImports": 1,
        \\    "totalFiles": 4,
        \\    "totalSize": 2877318,
        \\    "numUnmodified": 4,
        \\    "numFailures": 0,
        \\    "modified": [],
        \\    "new": [],
        \\    "removed": [],
        \\    "filesProcessed": 4,
        \\    "nodesProcessed": 7,
        \\    "recordMismatches": []
        \\  }
        \\}
    );
}

test "import_media_files imports files into the open database, or previews the import" {
    var environment: IToolsTestEnvironment = undefined;
    try environment.init("mcp-import-media-files");
    defer environment.deinit();

    try environment.openDatabase();
    const added =
        \\{
        \\  "filesAdded": 1,
        \\  "filesAlreadyAdded": 0,
        \\  "filesIgnored": 0,
        \\  "filesFailed": 0,
        \\  "filesProcessed": 1,
        \\  "totalSize": 1317,
        \\  "averageSize": 1317
        \\}
    ;
    try environment.expectText("import_media_files", "{\"paths\":[\"../../test/test.png\"],\"dryRun\":true}", added);
    try std.testing.expectEqual(@as(usize, 1), try countMediaFiles(&environment));

    try environment.expectText("import_media_files", "{\"paths\":[\"../../test/test.png\"]}", added);

    // The import is written by the worker pool, so the database is opened again to read what it wrote.
    try environment.openDatabase();
    try std.testing.expectEqual(@as(usize, 2), try countMediaFiles(&environment));

    try environment.expectText("import_media_files", "{\"paths\":[\"../../test/test.png\"]}",
        \\{
        \\  "filesAdded": 0,
        \\  "filesAlreadyAdded": 1,
        \\  "filesIgnored": 0,
        \\  "filesFailed": 0,
        \\  "filesProcessed": 1,
        \\  "totalSize": 0,
        \\  "averageSize": 0
        \\}
    );
}

//
// The number of media files list_media_files lists.
//
fn countMediaFiles(environment: *IToolsTestEnvironment) !usize {
    const allocator = std.testing.allocator;
    const result = try environment.call("list_media_files", "{\"limit\":200}");
    defer result.deinit(allocator);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.text, .{});
    defer parsed.deinit();
    return parsed.value.object.get("mediaFiles").?.array.items.len;
}
