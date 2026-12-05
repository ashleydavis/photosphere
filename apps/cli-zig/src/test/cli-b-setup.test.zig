//
// Tests of the setup side of the CLI: the console output, the file logger, the directory picker, the MCP input
// schema and helpers, and the pieces of clack those drive. They cover the branches the other test files do not
// reach: a write that fails, a path that cannot be written to, a prompt the user refuses, an input that does not
// validate, and a malformed MCP message.
//
const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const serialization_zig = @import("serialization-zig");
const media_tools = @import("media-tools-zig");
const helpers = @import("test-helpers.zig");
const console_output = cli.console_output;
const FileLogger = cli.file_logger.FileLogger;
const input_schema = cli.mcp_input_schema;
const mcp_protocol = cli.mcp_protocol;
const mcp_result = cli.mcp_result;
const mcp_types = cli.mcp_types;
const prompts = cli.prompts;
const common = prompts.common;
const clack_core = cli.clack_core;
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const jsonParse = serialization_zig.json_parse.jsonParse;
const io = std.testing.io;

//
// What a test wrote to stdout and stderr, captured from the process console (the test runner talks to the build
// over stdout, so the console has to be captured rather than written to).
//
const ICapture = struct {
    // What was written to stdout.
    stdout: std.Io.Writer.Allocating,

    // What was written to stderr.
    stderr: std.Io.Writer.Allocating,
};

//
// Starts capturing the console into the given capture. It fills the capture in place rather than returning it,
// because a writer finds the writer it belongs to from the address of its own fields, so it must not be moved after
// it has been given to the console. The caller restores the console with stopCapture.
//
fn startCapture(capture: *ICapture, allocator: std.mem.Allocator) void {
    capture.* = .{
        .stdout = .init(allocator),
        .stderr = .init(allocator),
    };
    utils.console.setCapture(&capture.stdout.writer, &capture.stderr.writer);
}

//
// Stops capturing the console.
//
fn stopCapture() void {
    utils.console.setCapture(null, null);
}

//
// A file logger writing under a temporary directory of its own, with the console captured. The environment map, the
// console and the termination callbacks are all process-wide, so every test that touches them puts them back.
//
const ILogEnvironment = struct {
    // Owns the test's memory.

    // The environment map the logger resolves its log directory from.
    environ_map: std.process.Environ.Map,

    // The temporary directory the logs go in.
    tmp_dir: []const u8,

    // What the logger wrote to the console itself.
    capture: ICapture,

    // The logger under test.
    logger: *FileLogger,

    // The memory log the logger passes every line on to in place of the console, kept here to read and free.
    memory_log: *utils.memory_log.MemoryLog,

    // The ImageMagick and FFmpeg built into the program, whose versions the logger's headers give. The environment does
    // not move once made, so their runner stays valid.
    mediaTools: media_tools.MediaTools,

    //
    // Creates the environment and its logger.
    //
    fn init(self: *ILogEnvironment, log: ILog, name: []const u8) !void {
        const allocator = std.testing.allocator;
        self.tmp_dir = try helpers.makeTempDir(allocator, name);
        self.environ_map = std.process.Environ.Map.init(allocator);
        // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows.
        try self.environ_map.put("TMPDIR", self.tmp_dir);
        try self.environ_map.put("TEMP", self.tmp_dir);
        node_utils.process_env.setEnvironMap(&self.environ_map);
        self.capture = undefined;
        startCapture(&self.capture, allocator);
        cli.process_argv.setArgv(&.{ "psi", "verify", "--db", "x" });
        self.memory_log = try utils.memory_log.MemoryLog.init(allocator, .{
            .verbose = false,
            .debug = false,
            .tools = false,
        });
        self.mediaTools = try media_tools.MediaTools.init();
        self.logger = try FileLogger.create(allocator, io, log, self.mediaTools.runner(), self.memory_log.log, "verify --db x");
    }

    //
    // Puts the process state back and deletes the temporary directory.
    //
    fn deinit(self: *ILogEnvironment) void {
        const allocator = std.testing.allocator;
        node_utils.termination.clearTerminationCallbacks();
        stopCapture();
        node_utils.process_env.setEnvironMap(null);
        std.Io.Dir.cwd().deleteTree(io, self.tmp_dir) catch {};
        allocator.free(self.tmp_dir);
        self.capture.stdout.deinit();
        self.capture.stderr.deinit();
        self.logger.close();
        self.logger.destroy();
        self.environ_map.deinit();
        self.mediaTools.deinit();
        self.memory_log.deinit();
    }

    //
    // Reads one of the logger's files.
    //
    fn readFile(_: *ILogEnvironment, file_path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, file_path, std.testing.allocator, .unlimited);
    }
};

//
// Runs `psi summary --cwd <current directory>`: a command that needs an existing database, started from a directory
// that is not one, so it shows the directory picker ("Select an existing media database directory:") with the choices
// subdirectory, full path and cancel, typing the keys of the prompts it shows.
//
fn runPickerOnSummary(allocator: std.mem.Allocator, current_directory: []const u8, promptKeys: []const helpers.IPromptKeys) !helpers.CliResult {
    return helpers.runPsiWithPromptsIn(allocator, .inherit, &.{ "summary", "--cwd", current_directory }, promptKeys);
}

//
// Runs `psi init` from a directory that is not empty, so it shows the directory picker ("Select an empty directory for
// new media database:") with the choices subdirectory, full path and cancel, typing the keys of the prompts it shows.
//
fn runPickerOnInit(allocator: std.mem.Allocator, working_directory: []const u8, promptKeys: []const helpers.IPromptKeys) !helpers.CliResult {
    return helpers.runPsiWithPromptsIn(allocator, .{ .path = working_directory }, &.{"init"}, promptKeys);
}

//
// The directory exists and has no .db in it.
//
fn makePlainDir(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return helpers.makeTempDir(allocator, name);
}

test "writeOutputLine writes to stdout and writeErrorLine to stderr, each as one whole line" {
    var capture: ICapture = undefined;
    startCapture(&capture, std.testing.allocator);
    defer stopCapture();
    defer capture.stdout.deinit();
    defer capture.stderr.deinit();

    console_output.writeOutputLine("first line");
    console_output.writeErrorLine("a problem");
    console_output.writeOutputLine("");

    try std.testing.expectEqualStrings("first line\n\n", capture.stdout.written());
    try std.testing.expectEqualStrings("a problem\n", capture.stderr.written());
}

test "writeOutputLine writes a message with newlines and characters of several bytes whole" {
    var capture: ICapture = undefined;
    startCapture(&capture, std.testing.allocator);
    defer stopCapture();
    defer capture.stdout.deinit();
    defer capture.stderr.deinit();

    // A message far longer than the console's own buffer is written in pieces; every byte of it must still
    // arrive, in order, with exactly one newline of its own at the end.
    const long_line = "x" ** 20000;
    console_output.writeOutputLine(long_line);
    console_output.writeOutputLine("caf\u{00E9} \u{1F4C1}");
    console_output.writeOutputLine("first\nsecond");

    const written = capture.stdout.written();
    try std.testing.expectEqual(long_line.len + 1 + "caf\u{00E9} \u{1F4C1}\n".len + "first\nsecond\n".len, written.len);
    try std.testing.expect(std.mem.startsWith(u8, written, long_line ++ "\n"));
    try std.testing.expect(std.mem.indexOf(u8, written, "caf\u{00E9} \u{1F4C1}\nfirst\nsecond\n") != null);
}

test "the log header is everything up to the marker, and without a marker the first fifty lines" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-header");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    // With the marker: everything up to and including the marker line, and no entry.
    const details = try environment.logger.getLogDetails(allocator, io);
    defer allocator.free(details.logHeader);
    try std.testing.expectEqualStrings(environment.logger.getLogFilePath(), details.logFilePath.?);
    try std.testing.expect(std.mem.endsWith(u8, details.logHeader, "--- Log Start ---"));
    try std.testing.expect(std.mem.indexOf(u8, details.logHeader, "] [INFO]") == null);

    // The marker is gone: split('\n').slice(0, 50).join('\n') keeps the first fifty lines and drops the newline
    // that ends the fiftieth, because the join puts the separator back between lines but not after the last one.
    var sixty_lines: std.Io.Writer.Allocating = .init(allocator);
    defer sixty_lines.deinit();
    for (1..61) |line_number| {
        try sixty_lines.writer.print("line {d}\n", .{line_number});
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = environment.logger.getLogFilePath(), .data = sixty_lines.written() });

    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    for (1..51) |line_number| {
        if (line_number > 1) {
            try expected.writer.writeAll("\n");
        }
        try expected.writer.print("line {d}", .{line_number});
    }
    const truncated = try environment.logger.getLogDetails(allocator, io);
    defer allocator.free(truncated.logHeader);
    try std.testing.expectEqualStrings(expected.written(), truncated.logHeader);
    try std.testing.expect(std.mem.indexOf(u8, truncated.logHeader, "line 51") == null);
}

test "a log shorter than fifty lines is returned whole when it has no marker" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-header-short");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = environment.logger.getLogFilePath(), .data = "a\nb\nc\n" });
    const details = try environment.logger.getLogDetails(allocator, io);
    defer allocator.free(details.logHeader);
    try std.testing.expectEqualStrings("a\nb\nc\n", details.logHeader);
}

test "getLogDetails reports the error when the log file is not there" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-details-missing");
    defer environment.deinit();
    const allocator = std.testing.allocator;

    try std.Io.Dir.cwd().deleteFile(io, environment.logger.getLogFilePath());
    // fs.readFile reports the failure as Node does, naming the file it could not open.
    try std.testing.expectError(error.Thrown, environment.logger.getLogDetails(allocator, io));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "ENOENT: no such file or directory, open") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), environment.logger.getLogFilePath()) != null);
}

test "a log file that cannot be written to drops the entries rather than failing" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-write-fails");
    defer environment.deinit();

    // Every append opens the file, so a log file that is gone fails on every message and on the footer. Logging
    // must not break the app: nothing is thrown, and the console still gets every message.
    try std.Io.Dir.cwd().deleteFile(io, environment.logger.getLogFilePath());
    environment.logger.info("dropped info");
    environment.logger.warn("dropped warning");
    environment.logger.close();

    try std.testing.expect(environment.logger.hasLoggedErrors());
    try std.testing.expect(std.mem.indexOf(u8, environment.memory_log.stdout(), "dropped info\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, environment.memory_log.stderr(), "dropped warning\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, environment.capture.stdout.written(), "Errors, warnings") != null);
}

test "close writes the footer once however many times it is called" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-close-twice");
    defer environment.deinit();

    environment.logger.info("something");
    environment.logger.close();
    environment.logger.close();
    environment.logger.close();

    const content = try environment.readFile(environment.logger.getLogFilePath());
    defer std.testing.allocator.free(content);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, content, "--- Log End ---"));
    try std.testing.expect(std.mem.endsWith(u8, content, "s)\n" ++ "=" ** 80 ++ "\n"));
}

test "nothing after close reaches the log files, and an error after close is not counted as one" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-after-close");
    defer environment.deinit();

    environment.logger.close();
    const afterCloseContent = try environment.readFile(environment.logger.getLogFilePath());
    defer std.testing.allocator.free(afterCloseContent);
    const afterCloseLength = afterCloseContent.len;
    environment.logger.info("late info");
    environment.logger.warn("late warning");
    environment.logger.err("late error");
    try std.testing.expect(!environment.logger.hasLoggedErrors());

    const content = try environment.readFile(environment.logger.getLogFilePath());
    defer std.testing.allocator.free(content);
    try std.testing.expectEqual(afterCloseLength, content.len);
    try std.testing.expect(std.mem.indexOf(u8, content, "late") == null);
    const errorContent = try environment.readFile(environment.logger.getErrorLogFilePath());
    defer std.testing.allocator.free(errorContent);
    try std.testing.expect(std.mem.indexOf(u8, errorContent, "late") == null);
    try std.testing.expect(std.mem.indexOf(u8, errorContent, "--- Error Log End ---") == null);
}

test "tool output is written under the tool's name, and empty output is left out" {
    const log = utils.mute_log.MuteLog.init();
    var environment: ILogEnvironment = undefined;
    try environment.init(log, "file-logger-tool");
    defer environment.deinit();

    environment.logger.tool("identify", .{
        .stdout = "Image: photo.jpg\n",
        .stderr = "",
    });
    environment.logger.tool("ffprobe", .{
        .stdout = "",
        .stderr = "a warning",
    });
    environment.logger.close();

    const content = try environment.readFile(environment.logger.getLogFilePath());
    defer std.testing.allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "] [TOOL] == identify stdout ==\nImage: photo.jpg\n") != null);
    // An empty stderr is not written at all.
    try std.testing.expect(std.mem.indexOf(u8, content, "== identify stderr ==") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "] [TOOL] == ffprobe stderr ==\na warning") != null);
    // Nor is the other one, which had no stdout to write.
    try std.testing.expect(std.mem.indexOf(u8, content, "== ffprobe stdout ==") == null);
    // Neither tool had one of the two, so exactly two blocks are written.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, content, "] [TOOL] "));
}

test "a full path that does not exist yet is created by pickDirectory" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-create-full");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const new_dir = try std.fs.path.join(allocator, &.{ parent, "made", "up" });
    defer allocator.free(new_dir);

    // `psi init` only shows the picker when its directory is not empty.
    const occupied = try std.fs.path.join(allocator, &.{ parent, "occupied" });
    defer allocator.free(occupied);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = occupied, .data = "x" });

    // Answer with the full path option (subdirectory, full path, cancel), then decline encryption.
    const full_path_keys = try std.mem.concat(allocator, u8, &.{ new_dir, "\r" });
    defer allocator.free(full_path_keys);
    const result = try runPickerOnInit(allocator, parent, &.{
        .{ .waitFor = "Select an empty directory for new media database:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = full_path_keys },
        .{ .waitFor = "Would you like to encrypt your database?", .keys = "n" },
    });
    defer result.deinit(allocator);

    // The directory was created and the database is in it, at the path that was typed.
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    const filesDat = try std.fs.path.join(allocator, &.{ new_dir, ".db", "files.dat" });
    defer allocator.free(filesDat);
    try std.testing.expect(node_utils.fs.pathExists(io, filesDat));
    const created = try std.fmt.allocPrint(allocator, "Created new media file database in {s}", .{new_dir});
    defer allocator.free(created);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, created) != null);
}

test "pickDirectory returns nothing when the Cancel option is chosen" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-cancel-option");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};

    // Subdirectory, full path, cancel: two downs is Cancel.
    const result = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\x1b[B\x1b[B\r" },
    });
    defer result.deinit(allocator);
    // Cancel picks no directory, which ends the command.
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "No directory selected") != null);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
}

test "pickDirectory says why the validator refused a full path, and a subdirectory it created" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-validator-refuses");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const not_a_database = try std.fs.path.join(allocator, &.{ parent, "not-a-database" });
    defer allocator.free(not_a_database);

    // validateExistingDatabase: a directory with no .db in it is not a database. The current directory is not one
    // either, so the options are subdirectory, full path, cancel.
    const full_path_keys = try std.mem.concat(allocator, u8, &.{ not_a_database, "\r" });
    defer allocator.free(full_path_keys);
    const full_path = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = full_path_keys },
    });
    defer full_path.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, full_path.stdout, "Directory is not a valid Photosphere media database") != null);

    // The subdirectory is the first of the three options and is created before the validator is asked about it.
    const subdirectory = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\r" },
        .{ .waitFor = "Enter name for subdirectory:", .keys = "fresh\r" },
    });
    defer subdirectory.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, subdirectory.stdout, "Directory is not a valid Photosphere media database") != null);
    const fresh = try std.fs.path.join(allocator, &.{ parent, "fresh" });
    defer allocator.free(fresh);
    try std.testing.expect(node_utils.fs.pathExists(io, fresh));
}

test "a path that is a file is not empty, so the init validator refuses it" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-file-not-empty");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const existing_file = try std.fs.path.join(allocator, &.{ parent, "a-file" });
    defer allocator.free(existing_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = existing_file, .data = "x" });

    const full_path_keys = try std.mem.concat(allocator, u8, &.{ existing_file, "\r" });
    defer allocator.free(full_path_keys);
    const result = try runPickerOnInit(allocator, parent, &.{
        .{ .waitFor = "Select an empty directory for new media database:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = full_path_keys },
    });
    defer result.deinit(allocator);

    // Reading a file as a directory fails, so isEmptyOrNonExistent says it is not empty and the validator refuses.
    // A refused pick exits 1; had the file been taken for an empty directory, it would have been returned.
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "can't use this directory because it's not empty") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "No directory selected") != null);
    try std.testing.expect(result.exitCode != 0);
}

test "a directory with a child in it is not empty either" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-not-empty");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const full_dir = try std.fs.path.join(allocator, &.{ parent, "full" });
    defer allocator.free(full_dir);
    try std.Io.Dir.cwd().createDirPath(io, full_dir);
    const child = try std.fs.path.join(allocator, &.{ full_dir, "child" });
    defer allocator.free(child);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = child, .data = "x" });

    const full_path_keys = try std.mem.concat(allocator, u8, &.{ full_dir, "\r" });
    defer allocator.free(full_path_keys);
    const result = try runPickerOnInit(allocator, parent, &.{
        .{ .waitFor = "Select an empty directory for new media database:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = full_path_keys },
    });
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "can't use this directory because it's not empty") != null);
    try std.testing.expect(result.exitCode != 0);
}

test "a subdirectory name that is blank or has a forbidden character is refused, then a valid one is taken" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-blank-name");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};

    // \x15 is readline's kill-line, which clears the refused value so a valid one can be typed after it. The subdirectory
    // is the first of the choices (subdirectory, full path, cancel).
    const blank = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\r" },
        .{ .waitFor = "Enter name for subdirectory:", .keys = "   \r\x15photos\r" },
    });
    defer blank.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, blank.stdout, "Directory name is required") != null);
    const photos = try std.fs.path.join(allocator, &.{ parent, "photos" });
    defer allocator.free(photos);
    try std.testing.expect(node_utils.fs.pathExists(io, photos));

    const forbidden = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\r" },
        .{ .waitFor = "Enter name for subdirectory:", .keys = "a|b\r\x15pictures\r" },
    });
    defer forbidden.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, forbidden.stdout, "Directory name contains invalid characters") != null);
    const pictures = try std.fs.path.join(allocator, &.{ parent, "pictures" });
    defer allocator.free(pictures);
    try std.testing.expect(node_utils.fs.pathExists(io, pictures));
}

test "a subdirectory name that is already a directory is refused" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-taken-name");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const taken = try std.fs.path.join(allocator, &.{ parent, "taken" });
    defer allocator.free(taken);
    try std.Io.Dir.cwd().createDirPath(io, taken);

    const result = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\r" },
        .{ .waitFor = "Enter name for subdirectory:", .keys = "taken\r\x15free\r" },
    });
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Directory already exists") != null);
    const free_dir = try std.fs.path.join(allocator, &.{ parent, "free" });
    defer allocator.free(free_dir);
    try std.testing.expect(node_utils.fs.pathExists(io, free_dir));
}

test "a full path of only whitespace is refused as a path that was not given" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-blank-path");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const wanted = try std.fs.path.join(allocator, &.{ parent, "wanted" });
    defer allocator.free(wanted);

    const full_path_keys = try std.mem.concat(allocator, u8, &.{ "  \r\x15", wanted, "\r" });
    defer allocator.free(full_path_keys);
    const result = try runPickerOnSummary(allocator, parent, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter full directory path:", .keys = full_path_keys },
    });
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Path is required") != null);
    try std.testing.expect(node_utils.fs.pathExists(io, wanted));
}

//
// A subdirectory under a path whose ancestor is a file: the name passes validation and the mkdir is what fails,
// which is the same failure as a directory that cannot be written to but does not depend on permissions.
//
test "a subdirectory under a path that is a file fails to be created" {
    const allocator = std.testing.allocator;
    const parent = try makePlainDir(allocator, "picker-under-a-file");
    defer allocator.free(parent);
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const file_path = try std.fs.path.join(allocator, &.{ parent, "afile" });
    defer allocator.free(file_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = "x" });
    const under_the_file = try std.fs.path.join(allocator, &.{ file_path, "photos" });
    defer allocator.free(under_the_file);

    const result = try runPickerOnSummary(allocator, under_the_file, &.{
        .{ .waitFor = "Select an existing media database directory:", .keys = "\r" },
        .{ .waitFor = "Enter name for subdirectory:", .keys = "photos\r" },
    });
    defer result.deinit(allocator);

    const created = try std.fs.path.join(allocator, &.{ under_the_file, "photos" });
    defer allocator.free(created);
    const expected = try std.fmt.allocPrint(allocator, "Failed to create directory: ENOTDIR: not a directory, mkdir '{s}'", .{created});
    defer allocator.free(expected);
    if (std.mem.indexOf(u8, result.stdout, expected) == null) {
        std.debug.print("expected {s} in:\n{s}\n", .{ expected, result.stdout });
        return error.TestUnexpectedResult;
    }
}

//
// The shape to check arguments against: one field of every kind the psi tools use.
//
const every_kind_of_field = [_]input_schema.IField{
    .{
        .name = "name",
        .fieldType = .string,
        .presence = .required,
    },
    .{
        .name = "flag",
        .fieldType = .boolean,
        .presence = .optional,
    },
    .{
        .name = "count",
        .fieldType = .{ .integer = .{ .minimum = 1, .maximum = 3 } },
        .presence = .{ .default = .{ .number = 2 } },
    },
    .{
        .name = "names",
        .fieldType = .stringArray,
        .presence = .{ .default = .{ .array = &.{} } },
    },
    .{
        .name = "kind",
        .fieldType = .{ .enumeration = &.{ "one", "two" } },
        .presence = .{ .default = .{ .string = "one" } },
    },
};

test "parseArguments fills in every default and leaves out the optional fields that were not given" {
    const allocator = std.testing.allocator;

    var arguments_value = try jsonParse(allocator, "{\"name\":\"given\"}");
    defer arguments_value.deinit(allocator);
    const arguments = arguments_value.document;
    var parsed = try input_schema.parseArguments(allocator, &every_kind_of_field, arguments);
    defer parsed.deinit(allocator);
    try std.testing.expect(parsed == .success);
    const with_defaults =
        \\{"name":"given","count":2,"names":[],"kind":"one"}
    ;
    const defaults_json = try mcp_protocol.stringifyCompact(allocator, .{ .document = parsed.success });
    defer allocator.free(defaults_json);
    try std.testing.expectEqualStrings(with_defaults, defaults_json);

    // An unknown field is dropped, and an optional field given as null is still checked: .optional() means it may be
    // left out, not that null is allowed for it.
    var extra_value = try jsonParse(allocator, "{\"name\":\"a\",\"flag\":null,\"extra\":1}");
    defer extra_value.deinit(allocator);
    const with_extra = extra_value.document;
    var dropped = try input_schema.parseArguments(allocator, &every_kind_of_field, with_extra);
    defer dropped.deinit(allocator);
    try std.testing.expect(dropped == .failure);
    const expected =
        \\[
        \\  {
        \\    "code": "invalid_type",
        \\    "expected": "boolean",
        \\    "received": "null",
        \\    "path": [
        \\      "flag"
        \\    ],
        \\    "message": "Expected boolean, received null"
        \\  }
        \\]
    ;
    const issues = try input_schema.formatIssues(allocator, dropped.failure);
    defer allocator.free(issues);
    try std.testing.expectEqualStrings(expected, issues);
}

test "parseArguments with no arguments at all reports the input itself missing" {
    const allocator = std.testing.allocator;

    // A shape with fields is a zod 3 object: the issue says Required at the root.
    var with_fields = try input_schema.parseArguments(allocator, &every_kind_of_field, null);
    defer with_fields.deinit(allocator);
    try std.testing.expect(with_fields == .failure);
    const required_object =
        \\[
        \\  {
        \\    "code": "invalid_type",
        \\    "expected": "object",
        \\    "received": "undefined",
        \\    "path": [],
        \\    "message": "Required"
        \\  }
        \\]
    ;
    const required_issues = try input_schema.formatIssues(allocator, with_fields.failure);
    defer allocator.free(required_issues);
    try std.testing.expectEqualStrings(required_object, required_issues);

    // A shape without fields is the SDK's zod 4 object schema, whose issue is worded the zod 4 way.
    var without_fields = try input_schema.parseArguments(allocator, &.{}, null);
    defer without_fields.deinit(allocator);
    try std.testing.expect(without_fields == .failure);
    const invalid_object =
        \\[
        \\  {
        \\    "expected": "object",
        \\    "code": "invalid_type",
        \\    "path": [],
        \\    "message": "Invalid input: expected object, received undefined"
        \\  }
        \\]
    ;
    const invalid_issues = try input_schema.formatIssues(allocator, without_fields.failure);
    defer allocator.free(invalid_issues);
    try std.testing.expectEqualStrings(invalid_object, invalid_issues);
}

test "parseArguments reports a missing required field as Required and one out of range by its bound" {
    const allocator = std.testing.allocator;

    var missing_value = try jsonParse(allocator, "{}");
    defer missing_value.deinit(allocator);
    const missing = missing_value.document;
    var result = try input_schema.parseArguments(allocator, &every_kind_of_field, missing);
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    const required_name =
        \\[
        \\  {
        \\    "code": "invalid_type",
        \\    "expected": "string",
        \\    "received": "undefined",
        \\    "path": [
        \\      "name"
        \\    ],
        \\    "message": "Required"
        \\  }
        \\]
    ;
    const required_issues = try input_schema.formatIssues(allocator, result.failure);
    defer allocator.free(required_issues);
    try std.testing.expectEqualStrings(required_name, required_issues);

    // An integer past the maximum gets that one check; the minimum is not reported as well.
    var out_of_range_value = try jsonParse(allocator, "{\"name\":\"a\",\"count\":9}");
    defer out_of_range_value.deinit(allocator);
    const out_of_range = out_of_range_value.document;
    var ranged = try input_schema.parseArguments(allocator, &every_kind_of_field, out_of_range);
    defer ranged.deinit(allocator);
    try std.testing.expect(ranged == .failure);
    const too_big =
        \\[
        \\  {
        \\    "code": "too_big",
        \\    "maximum": 3,
        \\    "type": "number",
        \\    "inclusive": true,
        \\    "exact": false,
        \\    "message": "Number must be less than or equal to 3",
        \\    "path": [
        \\      "count"
        \\    ]
        \\  }
        \\]
    ;
    const too_big_issues = try input_schema.formatIssues(allocator, ranged.failure);
    defer allocator.free(too_big_issues);
    try std.testing.expectEqualStrings(too_big, too_big_issues);

    // A boolean and an array of the wrong type are both named by what they received.
    var wrong_types_value = try jsonParse(allocator, "{\"name\":\"a\",\"flag\":\"no\",\"names\":\"x\"}");
    defer wrong_types_value.deinit(allocator);
    const wrong_types = wrong_types_value.document;
    var named = try input_schema.parseArguments(allocator, &every_kind_of_field, wrong_types);
    defer named.deinit(allocator);
    try std.testing.expect(named == .failure);
    const wrong_types_expected =
        \\[
        \\  {
        \\    "code": "invalid_type",
        \\    "expected": "boolean",
        \\    "received": "string",
        \\    "path": [
        \\      "flag"
        \\    ],
        \\    "message": "Expected boolean, received string"
        \\  },
        \\  {
        \\    "code": "invalid_type",
        \\    "expected": "array",
        \\    "received": "string",
        \\    "path": [
        \\      "names"
        \\    ],
        \\    "message": "Expected array, received string"
        \\  }
        \\]
    ;
    const named_issues = try input_schema.formatIssues(allocator, named.failure);
    defer allocator.free(named_issues);
    try std.testing.expectEqualStrings(wrong_types_expected, named_issues);
}

test "toJsonSchema writes a schema for every kind of field a tool declares" {
    const allocator = std.testing.allocator;

    const expected =
        \\{"type":"object","properties":{"name":{"type":"string"},"flag":{"type":"boolean"},"count":{"type":"integer","minimum":1,"maximum":3,"default":2},"names":{"type":"array","items":{"type":"string"},"default":[]},"kind":{"type":"string","enum":["one","two"],"default":"one"}},"required":["name"],"additionalProperties":false,"$schema":"http://json-schema.org/draft-07/schema#"}
    ;
    var schema = try input_schema.toJsonSchema(allocator, &every_kind_of_field);
    defer schema.deinit(allocator);
    const schema_json = try mcp_protocol.stringifyCompact(allocator, schema);
    defer allocator.free(schema_json);
    try std.testing.expectEqualStrings(expected, schema_json);
}

test "stringifyCompact writes a number JSON cannot write as null, and leaves an undefined field out" {
    const allocator = std.testing.allocator;

    var not_numbers: [2]BsonValue = .{
        .{ .number = std.math.nan(f64) },
        .{ .number = std.math.inf(f64) },
    };
    const not_numbers_json = try mcp_protocol.stringifyCompact(allocator, .{ .array = &not_numbers });
    defer allocator.free(not_numbers_json);
    try std.testing.expectEqualStrings(
        "[null,null]"
    , not_numbers_json);

    // A value JSON has no form for at all (a date) is null.
    var a_date: [1]BsonValue = .{.{ .date = 0 }};
    const a_date_json = try mcp_protocol.stringifyCompact(allocator, .{ .array = &a_date });
    defer allocator.free(a_date_json);
    try std.testing.expectEqualStrings(
        "[null]"
    , a_date_json);

    // An undefined field of an object is left out entirely, as JSON.stringify leaves it out.
    var document: BsonDocument = .empty;
    defer document.deinitFields(allocator);
    try document.put(allocator, "kept", .{ .string = "yes" });
    try document.put(allocator, "gone", .undefined);
    try document.put(allocator, "alsoGone", .undefined);
    const kept_only =
        \\{"kept":"yes"}
    ;
    const kept_only_json = try mcp_protocol.stringifyCompact(allocator, .{ .document = document });
    defer allocator.free(kept_only_json);
    try std.testing.expectEqualStrings(kept_only, kept_only_json);
}

test "requireDatabase answers with the no-database result when nothing is open" {
    const console_log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;

    var tool_context: mcp_types.IMcpToolContext = .{
        .uuidGenerator = undefined,
        .timestampProvider = undefined,
        .log = console_log,
        .sessionId = "session",
        .options = .{},
        .allocator = allocator,
    };
    try std.testing.expect(tool_context.getDatabase() == null);

    const guard = try mcp_result.requireDatabase(allocator, &tool_context);
    defer {
        allocator.free(guard.result.content[0].text);
        allocator.free(@constCast(guard.result.content));
    }
    try std.testing.expect(guard == .result);
    try std.testing.expectEqual(@as(usize, 1), guard.result.content.len);
    try std.testing.expectEqualStrings("text", guard.result.content[0].type);
    try std.testing.expectEqualStrings(mcp_result.NO_DATABASE_MESSAGE, guard.result.content[0].text);
    // The guard is an ordinary result, not an error of the tool: isError is left out.
    try std.testing.expect(guard.result.isError == null);
}

//
// Frees the arrays and documents toJsValue allocated. Its strings are the caller's, so they are not freed.
//
fn freeJsValue(allocator: std.mem.Allocator, value: BsonValue) void {
    switch (value) {
        .document => |document| {
            for (document.fields.items) |field| {
                freeJsValue(allocator, field.value);
            }
            var fields = document;
            fields.deinitFields(allocator);
        },
        .array => |elements| {
            const mutable: []BsonValue = @constCast(elements);
            for (mutable) |element| {
                freeJsValue(allocator, element);
            }
            allocator.free(mutable);
        },
        else => {},
    }
}

test "toJsValue converts the shapes a tool hands it, and leaves an absent optional out" {
    const allocator = std.testing.allocator;

    // A struct becomes an object with its fields in order, an enum its name, a slice an array, and an optional that
    // is absent becomes undefined, which JSON.stringify leaves out.
    const Sample = struct {
        text: []const u8,
        count: u32,
        ratio: f64,
        flag: bool,
        missing: ?[]const u8,
        present: ?u32,
        kind: enum { original, display },
        items: []const []const u8,
    };
    const sample: Sample = .{
        .text = "hi",
        .count = 3,
        .ratio = 0.5,
        .flag = false,
        .missing = null,
        .present = 7,
        .kind = .display,
        .items = &.{ "a", "b" },
    };
    const as_an_object =
        \\{"text":"hi","count":3,"ratio":0.5,"flag":false,"present":7,"kind":"display","items":["a","b"]}
    ;
    const sample_value = try mcp_result.toJsValue(allocator, sample);
    defer freeJsValue(allocator, sample_value);
    const sample_json = try mcp_protocol.stringifyCompact(allocator, sample_value);
    defer allocator.free(sample_json);
    try std.testing.expectEqualStrings(as_an_object, sample_json);

    // A whole optional that is absent becomes undefined, which an array writes as null.
    const absent: ?u32 = null;
    var one_element: [1]BsonValue = .{try mcp_result.toJsValue(allocator, absent)};
    const one_element_json = try mcp_protocol.stringifyCompact(allocator, .{ .array = &one_element });
    defer allocator.free(one_element_json);
    try std.testing.expectEqualStrings(
        "[null]"
    , one_element_json);
}

test "intro, cancel and outro write the line clack writes" {
    const allocator = std.testing.allocator;
    cli.picocolors.setColorSupportOverride(false);
    defer cli.picocolors.setColorSupportOverride(null);
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    const options: prompts.CommonOptions = .{ .output = &output.writer };

    try prompts.intro(io, "Photosphere", options);
    try prompts.outro(io, "all done", options);
    try prompts.cancel(allocator, io, "stopped", options);

    // The bar end is a space in this copy of clack, and cancel writes it, then two spaces, then the message and a
    // blank line.
    try std.testing.expectEqualStrings("\nPhotosphere\n\nall done\n   stopped\n\n", output.written());
}

test "limitOptions clamps a maxItems below five and hides nothing when everything fits" {
    const allocator = std.testing.allocator;
    cli.picocolors.setColorSupportOverride(false);
    defer cli.picocolors.setColorSupportOverride(null);
    const Style = struct {
        fn style(style_allocator: std.mem.Allocator, context: *anyopaque, option: []const u8, active: bool) anyerror![]const u8 {
            _ = context;
            return std.mem.concat(style_allocator, u8, &.{ if (active) ">" else " ", option });
        }
    };
    var context: u8 = 0;
    const options = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" };

    // maxItems is raised to the floor of 5, so ten options still show a bottom ellipsis with the cursor at the top.
    const clamped = try prompts.limitOptions([]const u8, allocator, .{
        .options = &options,
        .maxItems = 1,
        .cursor = 0,
        .rows = 10,
        .style = Style.style,
        .styleContext = &context,
    });
    defer prompts.limit_options.deinitLimitOptions(allocator, clamped);
    try std.testing.expectEqual(@as(usize, 5), clamped.len);
    try std.testing.expectEqualStrings(">0", clamped[0]);
    try std.testing.expectEqualStrings("...", clamped[4]);

    // Three options and six rows: everything fits, so no ellipsis at all.
    const few = [_][]const u8{ "a", "b", "c" };
    const all = try prompts.limitOptions([]const u8, allocator, .{
        .options = &few,
        .maxItems = null,
        .cursor = 2,
        .rows = 10,
        .style = Style.style,
        .styleContext = &context,
    });
    defer prompts.limit_options.deinitLimitOptions(allocator, all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings(" a", all[0]);
    try std.testing.expectEqualStrings(">c", all[2]);

    // The cursor at the bottom: the window has moved up, so the ellipsis is at the top and not at the bottom.
    const at_the_bottom = try prompts.limitOptions([]const u8, allocator, .{
        .options = &options,
        .maxItems = null,
        .cursor = 9,
        .rows = 10,
        .style = Style.style,
        .styleContext = &context,
    });
    defer prompts.limit_options.deinitLimitOptions(allocator, at_the_bottom);
    try std.testing.expectEqual(@as(usize, 6), at_the_bottom.len);
    try std.testing.expectEqualStrings("...", at_the_bottom[0]);
    try std.testing.expectEqualStrings(" 5", at_the_bottom[1]);
    try std.testing.expectEqualStrings(">9", at_the_bottom[5]);

    // A terminal with fewer than four rows leaves no room for options at all (rows - 4 clamps to 0).
    const no_room = try prompts.limitOptions([]const u8, allocator, .{
        .options = &options,
        .maxItems = null,
        .cursor = 9,
        .rows = 2,
        .style = Style.style,
        .styleContext = &context,
    });
    defer prompts.limit_options.deinitLimitOptions(allocator, no_room);
    try std.testing.expectEqual(@as(usize, 0), no_room.len);
}

test "symbol gives each prompt state its own colour and symbol" {
    const allocator = std.testing.allocator;
    cli.picocolors.setColorSupportOverride(true);
    defer cli.picocolors.setColorSupportOverride(null);

    // A terminal without unicode support gets the ASCII fallbacks. The build runner's TERM decides it, so the symbols are read from
    // the same `unicodeOr` the library uses rather than hardcoded to the Unicode ones.
    const stepActive = common.unicodeOr("\u{25C6}", "*");
    const stepCancel = common.unicodeOr("\u{25A0}", "x");
    const stepError = common.unicodeOr("\u{25B2}", "x");
    const stepSubmit = common.unicodeOr("\u{25C7}", "o");

    const initial_expected = try std.fmt.allocPrint(allocator, "\x1b[36m{s}\x1b[39m", .{stepActive});
    defer allocator.free(initial_expected);
    const initial_actual = try common.symbol(allocator, .initial);
    defer allocator.free(initial_actual);
    try std.testing.expectEqualStrings(initial_expected, initial_actual);

    const active_expected = try std.fmt.allocPrint(allocator, "\x1b[36m{s}\x1b[39m", .{stepActive});
    defer allocator.free(active_expected);
    const active_actual = try common.symbol(allocator, .active);
    defer allocator.free(active_actual);
    try std.testing.expectEqualStrings(active_expected, active_actual);

    const cancel_expected = try std.fmt.allocPrint(allocator, "\x1b[31m{s}\x1b[39m", .{stepCancel});
    defer allocator.free(cancel_expected);
    const cancel_actual = try common.symbol(allocator, .cancel);
    defer allocator.free(cancel_actual);
    try std.testing.expectEqualStrings(cancel_expected, cancel_actual);

    const error_expected = try std.fmt.allocPrint(allocator, "\x1b[33m{s}\x1b[39m", .{stepError});
    defer allocator.free(error_expected);
    const error_actual = try common.symbol(allocator, .@"error");
    defer allocator.free(error_actual);
    try std.testing.expectEqualStrings(error_expected, error_actual);

    const submit_expected = try std.fmt.allocPrint(allocator, "\x1b[32m{s}\x1b[39m", .{stepSubmit});
    defer allocator.free(submit_expected);
    const submit_actual = try common.symbol(allocator, .submit);
    defer allocator.free(submit_actual);
    try std.testing.expectEqualStrings(submit_expected, submit_actual);
}

test "getColumns is 80 when stdout is not a terminal, and stdoutColumns is then null" {
    // The build runner gives the tests a pipe for stdout.
    try std.testing.expect(cli.tty.columns(cli.tty.stdout_fd) == null);
    try std.testing.expect(clack_core.utils.stdoutColumns() == null);
    try std.testing.expectEqual(@as(usize, 80), clack_core.utils.getColumns());
    try std.testing.expect(prompts.limit_options.stdoutRows() == null);
}

test "isCI is true only for CI=true" {
    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);

    try std.testing.expect(!common.isCI());
    try environ_map.put("CI", "1");
    try std.testing.expect(!common.isCI());
    try environ_map.put("CI", "true");
    try std.testing.expect(common.isCI());
}

test "parseWatchInterval refuses an interval that is empty, infinite or not a number" {
    // Number('') is 0 and Number('Infinity') is not finite, so both are refused the way a mistyped interval is.
    for ([_][]const u8{ "", "   ", "Infinity", "-Infinity", "hourly", "1e999" }) |refused| {
        try std.testing.expectError(error.Thrown, cli.sync_watch.parseWatchInterval(refused));
        try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "positive number of seconds") != null);
    }

    // A fraction and a value past the integer range are both taken as given.
    try std.testing.expectEqual(@as(f64, 0.5), try cli.sync_watch.parseWatchInterval("0.5"));
    try std.testing.expectEqual(@as(f64, 1e21), try cli.sync_watch.parseWatchInterval("1e21"));
}

//
// Points the environment at a news feed of the given YAML and a config directory of its own.
//
fn useNewsFeed(allocator: std.mem.Allocator, environ_map: *std.process.Environ.Map, root: []const u8, feed: []const u8) !void {
    const config_dir = try std.fs.path.join(allocator, &.{ root, "config" });
    defer allocator.free(config_dir);
    try std.Io.Dir.cwd().createDirPath(io, config_dir);
    try environ_map.put("PHOTOSPHERE_CONFIG_DIR", config_dir);
    try environ_map.put("PHOTOSPHERE_STATE_DIR", config_dir);
    const feed_path = try std.fs.path.join(allocator, &.{ root, "news.yaml" });
    defer allocator.free(feed_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = feed_path, .data = feed });
    const feed_url = try helpers.fileUrl(allocator, feed_path);
    defer allocator.free(feed_url);
    try environ_map.put("PHOTOSPHERE_NEWS_URL", feed_url);
}

//
// A feed of three items, none of which has a link or an action.
//
const three_plain_items =
    \\items:
    \\  - id: one
    \\    message: First
    \\  - id: two
    \\    message: Second
    \\  - id: three
    \\    message: Third
    \\
;

test "checkForNews returns the oldest unseen item, marks it shown, then the next one" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-order");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try useNewsFeed(allocator, &environ_map, root, three_plain_items);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);

    // The oldest unseen item first, one per call, and nothing once they have all been shown.
    const first = cli.check_for_news.checkForNews(allocator, io, log).?;
    defer cli.check_for_news.deinitNewsItem(allocator, first);
    try std.testing.expectEqualStrings("one", first.id);
    const second = cli.check_for_news.checkForNews(allocator, io, log).?;
    defer cli.check_for_news.deinitNewsItem(allocator, second);
    try std.testing.expectEqualStrings("two", second.id);
    const third = cli.check_for_news.checkForNews(allocator, io, log).?;
    defer cli.check_for_news.deinitNewsItem(allocator, third);
    try std.testing.expectEqualStrings("three", third.id);
    try std.testing.expect(cli.check_for_news.checkForNews(allocator, io, log) == null);
}

test "getAllNews marks only the items already shown, and is empty when the feed cannot be read" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "all-news-seen");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try useNewsFeed(allocator, &environ_map, root, three_plain_items);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);

    // Nothing shown yet.
    const all = cli.check_for_news.getAllNews(allocator, io, log);
    defer cli.check_for_news.deinitAllNews(allocator, all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expect(!all[0].seen);
    try std.testing.expect(!all[1].seen);

    // After one item has been shown, only that one is marked.
    const shown = cli.check_for_news.checkForNews(allocator, io, log).?;
    defer cli.check_for_news.deinitNewsItem(allocator, shown);
    const partly = cli.check_for_news.getAllNews(allocator, io, log);
    defer cli.check_for_news.deinitAllNews(allocator, partly);
    try std.testing.expectEqual(@as(usize, 3), partly.len);
    try std.testing.expect(partly[0].seen);
    try std.testing.expect(!partly[1].seen);
    try std.testing.expect(!partly[2].seen);

    // markNewsAsShown with no ids records nothing, so the marks do not change.
    cli.check_for_news.markNewsAsShown(allocator, io, &.{});
    const unchanged = cli.check_for_news.getAllNews(allocator, io, log);
    defer cli.check_for_news.deinitAllNews(allocator, unchanged);
    try std.testing.expect(unchanged[0].seen);
    try std.testing.expect(!unchanged[1].seen);

    // A feed that cannot be read gives an empty feed and no item, rather than an error.
    const missing_feed_path = try std.fs.path.join(allocator, &.{ root, "no-such-feed.yaml" });
    defer allocator.free(missing_feed_path);
    const missing_feed_url = try helpers.fileUrl(allocator, missing_feed_path);
    defer allocator.free(missing_feed_url);
    try environ_map.put("PHOTOSPHERE_NEWS_URL", missing_feed_url);
    const empty = cli.check_for_news.getAllNews(allocator, io, log);
    defer cli.check_for_news.deinitAllNews(allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expect(cli.check_for_news.checkForNews(allocator, io, log) == null);
}

test "process_argv hands back the user arguments, and nothing when only the executable is set" {
    const previous = cli.process_argv.getArgv();
    defer cli.process_argv.setArgv(previous);

    cli.process_argv.setArgv(&.{});
    try std.testing.expectEqual(@as(usize, 0), cli.process_argv.getArgv().len);
    try std.testing.expectEqual(@as(usize, 0), cli.process_argv.userArgs().len);

    cli.process_argv.setArgv(&.{"psi"});
    try std.testing.expectEqual(@as(usize, 1), cli.process_argv.getArgv().len);
    try std.testing.expectEqual(@as(usize, 0), cli.process_argv.userArgs().len);

    // The user arguments start past argv[0].
    cli.process_argv.setArgv(&.{ "psi", "verify", "--db", "x" });
    try std.testing.expectEqual(@as(usize, 3), cli.process_argv.userArgs().len);
    try std.testing.expectEqualStrings("verify", cli.process_argv.userArgs()[0]);
    try std.testing.expectEqualStrings("--db", cli.process_argv.userArgs()[1]);
    try std.testing.expectEqualStrings("x", cli.process_argv.userArgs()[2]);
}
