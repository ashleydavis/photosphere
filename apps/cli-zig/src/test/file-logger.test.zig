const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const media_tools = @import("media-tools-zig");
const helpers = @import("test-helpers.zig");
const FileLogger = cli.file_logger.FileLogger;

//
// Runs toFixed2, frees the text and compares it with the expected text.
//
fn expectFixed2(allocator: std.mem.Allocator, expected: []const u8, seconds: f64) !void {
    const text = try cli.file_logger.toFixed2(allocator, seconds);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "toFixed2 matches toFixed(2)" {
    const allocator = std.testing.allocator;
    const fixture = try helpers.loadFixture(allocator, "to-fixed.json");
    defer fixture.deinit();
    for (fixture.value.array.items) |fixedCase| {
        const milliseconds: f64 = @floatFromInt(helpers.intField(fixedCase, "milliseconds"));
        try expectFixed2(allocator, helpers.stringField(fixedCase, "output"), milliseconds / 1000);
    }
}

test "the file logger writes the headers, entries and footers" {
    const allocator = std.testing.allocator;
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "file-logger");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows.
    try environ_map.put("TMPDIR", tmpDir);
    try environ_map.put("TEMP", tmpDir);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);
    cli.process_argv.setArgv(&.{ "psi", "verify", "--db", "x" });

    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stderr_capture.writer);
    defer utils.console.setCapture(null, null);

    var mediaTools = try media_tools.MediaTools.init();
    defer mediaTools.deinit();
    const consoleLog = memory.log;
    const logger = try FileLogger.create(allocator, io, memory.log, mediaTools.runner(), consoleLog, "verify --db x");
    defer node_utils.termination.clearTerminationCallbacks();
    defer logger.destroy();

    const logFile = logger.getLogFilePath();
    const logsPrefix = try std.fs.path.join(allocator, &.{ tmpDir, "photosphere", "logs", "psi-" });
    defer allocator.free(logsPrefix);
    try std.testing.expect(std.mem.startsWith(u8, logFile, logsPrefix));
    try std.testing.expect(std.mem.endsWith(u8, logFile, ".log"));
    try std.testing.expect(std.mem.endsWith(u8, logger.getErrorLogFilePath(), "-errors.log"));
    const baseName = std.fs.path.basename(logFile);
    // psi-YYYY-MM-DDTHH-mm-ss.log
    try std.testing.expectEqual(@as(usize, "psi-".len + 19 + ".log".len), baseName.len);
    try std.testing.expectEqual(@as(u8, 'T'), baseName[14]);

    logger.info("hello info");
    logger.err("bad thing");
    logger.verbose("hidden verbose");
    try std.testing.expect(logger.hasLoggedErrors());
    logger.close();
    logger.info("after close");

    const logContent = try std.Io.Dir.cwd().readFileAlloc(io, logFile, allocator, .unlimited);
    defer allocator.free(logContent);
    try std.testing.expect(std.mem.startsWith(u8, logContent, "=" ** 80 ++ "\nPhotosphere CLI Log\nStarted: "));
    try std.testing.expect(std.mem.indexOf(u8, logContent, "\nCommand: verify --db x\n") != null);
    const platform = switch (builtin.os.tag) {
        .windows => "win32",
        .macos => "darwin",
        else => "linux",
    };
    try std.testing.expect(std.mem.indexOf(u8, logContent, "\n--- System Information ---\nPlatform: " ++ platform ++ "\n") != null);
    const expectedVersionHeader = try std.fmt.allocPrint(allocator, "\n--- Photosphere Version ---\ndev\nBuild Commit: {s}\nBuild Date: {s}\nNightly Build: {}\n", .{
        cli.config.buildMetadata.commitHash,
        cli.config.buildMetadata.buildDate,
        cli.config.buildMetadata.isNightly,
    });
    defer allocator.free(expectedVersionHeader);
    try std.testing.expect(std.mem.indexOf(u8, logContent, expectedVersionHeader) != null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "\n--- Tool Versions ---\nImageMagick: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "\n--- Command ---\npsi verify --db x\n--- Log Start ---\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "] [INFO] hello info\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "] [ERROR] bad thing\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "] [VERBOSE] hidden verbose\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "after close") == null);
    try std.testing.expect(std.mem.indexOf(u8, logContent, "\n--- Log End ---\nCompleted: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, logContent, "s)\n" ++ "=" ** 80 ++ "\n"));

    const errorContent = try std.Io.Dir.cwd().readFileAlloc(io, logger.getErrorLogFilePath(), allocator, .unlimited);
    defer allocator.free(errorContent);
    try std.testing.expect(std.mem.startsWith(u8, errorContent, "=" ** 80 ++ "\nPhotosphere CLI Error Log\n"));
    try std.testing.expect(std.mem.indexOf(u8, errorContent, "If this file contains nothing below, it means there were no errors.\n\n--- Error Log Start ---\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, errorContent, "] [ERROR] bad thing\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, errorContent, "hello info") == null);
    try std.testing.expect(std.mem.indexOf(u8, errorContent, "\n--- Error Log End ---\n") != null);

    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), "hello info\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), "hidden verbose") == null);
    const errorsNotice = try std.fmt.allocPrint(allocator, "\nErrors, warnings, and exceptions were logged to: {s}\n", .{logger.getErrorLogFilePath()});
    defer allocator.free(errorsNotice);
    try std.testing.expect(std.mem.indexOf(u8, stdout_capture.written(), errorsNotice) != null);
    try std.testing.expectEqualStrings("bad thing\n", memory.stderr());

    const details = try logger.getLogDetails(allocator, io);
    defer allocator.free(details.logHeader);
    try std.testing.expectEqualStrings(logFile, details.logFilePath.?);
    try std.testing.expect(std.mem.endsWith(u8, details.logHeader, "--- Log Start ---"));
}

test "the error log footer is only written when errors were logged" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "file-logger-clean");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows.
    try environ_map.put("TMPDIR", tmpDir);
    try environ_map.put("TEMP", tmpDir);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);

    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stdout_capture.writer);
    defer utils.console.setCapture(null, null);

    var mediaTools = try media_tools.MediaTools.init();
    defer mediaTools.deinit();
    // A memory log rather than a mute one, because the logger's verboseEnabled reads it and a mute log has verbose off.
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = true,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const consoleLog = memory.log;
    const logger = try FileLogger.create(allocator, io, log, mediaTools.runner(), consoleLog, "unknown");
    defer node_utils.termination.clearTerminationCallbacks();
    defer logger.destroy();
    try std.testing.expect(logger.verboseEnabled());
    logger.close();
    const errorContent = try std.Io.Dir.cwd().readFileAlloc(io, logger.getErrorLogFilePath(), allocator, .unlimited);
    defer allocator.free(errorContent);
    try std.testing.expect(std.mem.endsWith(u8, errorContent, "--- Error Log Start ---\n"));
    try std.testing.expect(std.mem.indexOf(u8, stdout_capture.written(), "Errors, warnings") == null);
}

test "the log files go under the process temporary directory when PHOTOSPHERE_TMP_DIR is set" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "file-logger-process-tmp");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    const osTmp = try std.fs.path.join(allocator, &.{ tmpDir, "os" });
    defer allocator.free(osTmp);
    try environ_map.put("TMPDIR", osTmp);
    try environ_map.put("TEMP", osTmp);
    try environ_map.put("PHOTOSPHERE_TMP_DIR", tmpDir);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);
    cli.process_argv.setArgv(&.{ "psi", "verify" });

    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stdout_capture.writer);
    defer utils.console.setCapture(null, null);

    var mediaTools = try media_tools.MediaTools.init();
    defer mediaTools.deinit();
    const consoleLog = utils.mute_log.MuteLog.init();
    const logger = try FileLogger.create(allocator, io, log, mediaTools.runner(), consoleLog, "verify");
    defer node_utils.termination.clearTerminationCallbacks();
    defer logger.destroy();
    defer logger.close();

    // getProcessTmpDir is PHOTOSPHERE_TMP_DIR/tmp.
    const logsPrefix = try std.fs.path.join(allocator, &.{ tmpDir, "tmp", "photosphere", "logs", "psi-" });
    defer allocator.free(logsPrefix);
    try std.testing.expect(std.mem.startsWith(u8, logger.getLogFilePath(), logsPrefix));
}

test "the log directory is joined as path.join joins it, and a long exception is logged whole" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "file-logger-join");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    const subDir = try std.fs.path.join(allocator, &.{ tmpDir, "sub" });
    defer allocator.free(subDir);
    try std.Io.Dir.cwd().createDirPath(io, subDir);
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    const unnormalized = try std.mem.concat(allocator, u8, &.{ tmpDir, std.fs.path.sep_str, "sub", std.fs.path.sep_str, ".." });
    defer allocator.free(unnormalized);
    try environ_map.put("TMPDIR", unnormalized);
    try environ_map.put("TEMP", unnormalized);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);
    cli.process_argv.setArgv(&.{ "psi", "verify" });

    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stdout_capture.writer);
    defer utils.console.setCapture(null, null);

    var mediaTools = try media_tools.MediaTools.init();
    defer mediaTools.deinit();
    const consoleLog = utils.mute_log.MuteLog.init();
    const logger = try FileLogger.create(allocator, io, log, mediaTools.runner(), consoleLog, "verify");
    defer node_utils.termination.clearTerminationCallbacks();
    defer logger.destroy();
    const logsPrefix = try std.fs.path.join(allocator, &.{ tmpDir, "photosphere", "logs", "psi-" });
    defer allocator.free(logsPrefix);
    try std.testing.expect(std.mem.startsWith(u8, logger.getLogFilePath(), logsPrefix));

    const longMessage = try allocator.alloc(u8, 20000);
    defer allocator.free(longMessage);
    @memset(longMessage, 'm');
    logger.exception(longMessage, error.OutOfMemory);
    logger.close();
    const errorContent = try std.Io.Dir.cwd().readFileAlloc(io, logger.getErrorLogFilePath(), allocator, .unlimited);
    defer allocator.free(errorContent);
    const expectedStack = try std.mem.concat(allocator, u8, &.{ longMessage, "\nStack trace: " });
    defer allocator.free(expectedStack);
    try std.testing.expect(std.mem.indexOf(u8, errorContent, expectedStack) != null);
}

//
// The rest of the header line that starts with the prefix, up to the end of the line. Fails the test when there is no
// such line.
//
fn headerLineValue(content: []const u8, prefix: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, content, prefix) orelse {
        std.debug.print("The log header has no line starting \"{s}\":\n{s}\n", .{ prefix[1..], content });
        return error.TestExpectedHeaderLine;
    }) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse content.len;
    return content[start..end];
}

test "the log header names the versions of the ImageMagick and FFmpeg built into the program" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "file-logger-tool-versions");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows.
    try environ_map.put("TMPDIR", tmpDir);
    try environ_map.put("TEMP", tmpDir);
    node_utils.process_env.setEnvironMap(&environ_map);
    defer node_utils.process_env.setEnvironMap(null);
    cli.process_argv.setArgv(&.{ "psi", "verify" });

    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stdout_capture.writer);
    defer utils.console.setCapture(null, null);

    var mediaTools = try media_tools.MediaTools.init();
    defer mediaTools.deinit();
    const consoleLog = utils.mute_log.MuteLog.init();
    const logger = try FileLogger.create(allocator, io, log, mediaTools.runner(), consoleLog, "verify");
    defer node_utils.termination.clearTerminationCallbacks();
    defer logger.destroy();
    logger.close();
    const logContent = try std.Io.Dir.cwd().readFileAlloc(io, logger.getLogFilePath(), allocator, .unlimited);
    defer allocator.free(logContent);

    // The versions are the ones the built-in libraries report, read here from the libraries themselves.
    const imageMagickVersion = try headerLineValue(logContent, "\nImageMagick: ");
    const magickVersionText = (try media_tools.ImageMagick.runMagick(std.testing.io, log, allocator, &.{"-version"})).output;
    defer allocator.free(magickVersionText);
    const imageMagickExpected = try std.fmt.allocPrint(allocator, "Version: ImageMagick {s} ", .{imageMagickVersion});
    defer allocator.free(imageMagickExpected);
    try std.testing.expect(std.mem.indexOf(u8, magickVersionText, imageMagickExpected) != null);
    const ffmpegVersion = try headerLineValue(logContent, "\nFFmpeg: ");
    const ffmpegOutput = (try media_tools.ffmpeg.versionOutput(allocator, "ffmpeg")).output;
    defer allocator.free(ffmpegOutput);
    const ffmpegExpected = try std.fmt.allocPrint(allocator, "ffmpeg version {s}\n", .{ffmpegVersion});
    defer allocator.free(ffmpegExpected);
    try std.testing.expect(std.mem.startsWith(u8, ffmpegOutput, ffmpegExpected));
    const ffprobeVersion = try headerLineValue(logContent, "\nFFprobe: ");
    const ffprobeOutput = (try media_tools.ffmpeg.versionOutput(allocator, "ffprobe")).output;
    defer allocator.free(ffprobeOutput);
    const ffprobeExpected = try std.fmt.allocPrint(allocator, "ffprobe version {s}\n", .{ffprobeVersion});
    defer allocator.free(ffprobeExpected);
    try std.testing.expect(std.mem.startsWith(u8, ffprobeOutput, ffprobeExpected));
}

test "toFixed2 writes a negative duration as toFixed(2) does" {
    const allocator = std.testing.allocator;
    try expectFixed2(allocator, "-1.23", -1.234);
    try expectFixed2(allocator, "-0.00", -0.001);
    try expectFixed2(allocator, "0.00", -0.0);
}
