const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const log_setup = @import("../lib/log.zig");
const file_logger = @import("../lib/file-logger.zig");
const pc = @import("../lib/picocolors.zig");
const prompts = @import("../lib/clack/prompts.zig");
const commander = @import("../lib/commander.zig");
const config = @import("../lib/config.zig");
const exit = node_utils.termination.exit;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const text = prompts.text;
const isCancel = prompts.isCancel;
const intro = prompts.intro;
const outro = prompts.outro;
const ValidateFn = prompts.ValidateFn;
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const getBuiltInToolVersions = @import("tools.zig").getBuiltInToolVersions;
const version = config.version;
const open = @import("../lib/third-party/open.zig").open;
const jsLength = commander.jsLength;

//
// Options of the bug command.
//
pub const IBugReportCommandOptions = struct {
    //
    // Enables verbose logging.
    //
    verbose: ?bool = null,

    //
    // Enables tool output logging.
    //
    tools: ?bool = null,

    //
    // Non-interactive mode - use defaults and command line arguments.
    //
    yes: ?bool = null,

    //
    // Whether to open the bug report in the browser. `--no-browser` makes it false, and then the
    // report's URL is printed instead.
    //
    browser: ?bool = null,
};

//
// The details of the bug that go into the report.
//
pub const IBugInfo = struct {
    // The title of the GitHub issue.
    title: []const u8,

    // What happened.
    description: []const u8,

    // The numbered steps to reproduce the bug, one per line.
    stepsToReproduce: []const u8,

    // What was expected to happen.
    expectedBehavior: []const u8,

    // What actually happened.
    actualBehavior: []const u8,
};

//
// The system the bug happened on.
//
pub const ISystemInfo = struct {
    // `os.platform()`.
    platform: []const u8,

    // `os.arch()`.
    arch: []const u8,

    // `os.release()`.
    release: []const u8,

    // `process.version`.
    nodeVersion: []const u8,

    // `process.cwd()`.
    workingDirectory: [:0]const u8,

    //
    // Frees the values getSystemInfo allocated.
    //
    pub fn deinit(self: ISystemInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.release);
        allocator.free(self.workingDirectory);
    }
};

//
// The versions of the media tools.
//
pub const IToolVersions = struct {
    // The ImageMagick version line.
    imagemagick: []const u8,

    // The ffmpeg version line.
    ffmpeg: []const u8,

    // The ffprobe version line.
    ffprobe: []const u8,

    //
    // Frees the three version lines.
    //
    pub fn deinit(self: IToolVersions, allocator: std.mem.Allocator) void {
        allocator.free(self.imagemagick);
        allocator.free(self.ffmpeg);
        allocator.free(self.ffprobe);
    }
};


//
// Validates the bug title.
//
fn validateTitle(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value == null or utils.js_string.trim(value.?).len == 0) {
        return "Please provide a title for the bug report";
    }
    if (jsLength(utils.js_string.trim(value.?)) > 100) {
        return "Title should be under 100 characters";
    }
    return null;
}

//
// Validates the bug description.
//
fn validateDescription(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value == null or utils.js_string.trim(value.?).len == 0) {
        return "Please provide a description of the bug";
    }
    return null;
}

//
// Validates a step to reproduce: the first one is required (the context is the current step number).
//
fn validateStep(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    const stepNumber: *const usize = @ptrCast(@alignCast(context.?));
    if (stepNumber.* == 1 and (value == null or utils.js_string.trim(value.?).len == 0)) {
        return "Please provide at least one step";
    }
    return null;
}

//
// Validates the expected behavior.
//
fn validateExpectedBehavior(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value == null or utils.js_string.trim(value.?).len == 0) {
        return "Please describe what you expected to happen";
    }
    return null;
}

//
// Validates the actual behavior.
//
fn validateActualBehavior(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value == null or utils.js_string.trim(value.?).len == 0) {
        return "Please describe what actually happened";
    }
    return null;
}

//
// Ends the bug report when a prompt was cancelled.
//
fn cancelled(io: std.Io, allocator: std.mem.Allocator, log: ILog) noreturn {
    outro(io, "Bug report cancelled.", .{}) catch {};
    exit(io, allocator, log, 0);
}

//
// Command that generates a bug report for GitHub
// toolRunner runs the ImageMagick and FFmpeg built into the program, whose versions the report gives.
//
pub fn bugReportCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, options: *const IBugReportCommandOptions) !void {

    try intro(io, try pc.blue(allocator, "\u{1F41B} Photosphere Bug Report\n"), .{});

    // Get system information
    const systemInfo = try getSystemInfo(allocator, io);
    defer systemInfo.deinit(allocator);
    const toolVersions = try getToolVersions(allocator, io, log, toolRunner);
    defer toolVersions.deinit(allocator);

    // Get latest log file and header
    const latestLogFile = getLatestLogFile(allocator, io);
    defer {
        if (latestLogFile) |logFile| {
            allocator.free(logFile);
        }
    }
    const logHeader = try getLogHeader(allocator, io, latestLogFile);
    defer allocator.free(logHeader);

    var bugInfo: IBugInfo = undefined;
    var stepsToReproduceOwned: ?[]const u8 = null;
    defer {
        if (stepsToReproduceOwned) |stepsText| {
            allocator.free(stepsText);
        }
    }

    if (!(options.yes orelse false)) {
        // Prompt user for bug report details

        const title = try text(allocator, io, .{
            .message = "Bug title (short summary):",
            .placeholder = "e.g., 'CLI crashes when adding large video files'",
            .validate = .{ .context = null, .function = validateTitle },
        });

        if (isCancel(title)) {
            cancelled(io, allocator, log);
        }

        const description = try text(allocator, io, .{
            .message = "Bug description (detailed explanation):",
            .placeholder = "Describe what happened in detail...",
            .validate = .{ .context = null, .function = validateDescription },
        });

        if (isCancel(description)) {
            cancelled(io, allocator, log);
        }

        // Steps to reproduce

        var steps: std.ArrayList([]const u8) = .empty;
        defer {
            for (steps.items) |stepText| {
                allocator.free(stepText);
            }
            steps.deinit(allocator);
        }
        var stepNumber: usize = 1;

        while (true) {
            const stepMessage = try std.fmt.allocPrint(allocator, "Step {d}:", .{stepNumber});
            defer allocator.free(stepMessage);
            const step = try text(allocator, io, .{
                .message = stepMessage,
                .placeholder = if (stepNumber == 1) "e.g., Run command 'psi add /path/to/photos'" else "Next step, or press Enter to finish",
                .validate = .{ .context = @ptrCast(&stepNumber), .function = validateStep },
            });

            if (isCancel(step)) {
                cancelled(io, allocator, log);
            }

            const stepText = utils.js_string.trim(step.value);
            if (stepText.len == 0 and stepNumber > 1) {
                break; // User finished entering steps
            }

            if (stepText.len > 0) {
                try steps.append(allocator, try std.fmt.allocPrint(allocator, "{d}. {s}", .{ stepNumber, stepText }));
                stepNumber += 1;
            }
        }

        const stepsToReproduce = try std.mem.join(allocator, "\n", steps.items);
        stepsToReproduceOwned = stepsToReproduce;

        const expectedBehavior = try text(allocator, io, .{
            .message = "Expected behavior:",
            .placeholder = "What did you expect to happen?",
            .validate = .{ .context = null, .function = validateExpectedBehavior },
        });

        if (isCancel(expectedBehavior)) {
            cancelled(io, allocator, log);
        }

        const actualBehavior = try text(allocator, io, .{
            .message = "Actual behavior:",
            .placeholder = "What actually happened?",
            .validate = .{ .context = null, .function = validateActualBehavior },
        });

        if (isCancel(actualBehavior)) {
            cancelled(io, allocator, log);
        }

        bugInfo = .{
            .title = title.value,
            .description = description.value,
            .stepsToReproduce = stepsToReproduce,
            .expectedBehavior = expectedBehavior.value,
            .actualBehavior = actualBehavior.value,
        };
    }
    else {
        // Non-interactive mode - use generic template
        bugInfo = .{
            .title = "Bug Report",
            .description = "<!-- Please describe the bug you encountered -->",
            .stepsToReproduce = "1. \n2. \n3. ",
            .expectedBehavior = "<!-- What did you expect to happen? -->",
            .actualBehavior = "<!-- What actually happened? -->",
        };
    }

    // Generate bug report template (with log header)
    const bugReportTemplate = try generateBugReportTemplate(allocator, io, systemInfo, toolVersions, version, bugInfo, logHeader);
    defer allocator.free(bugReportTemplate);

    // Create GitHub issue URL
    const githubUrl = try createGitHubIssueUrl(allocator, bugInfo.title, bugReportTemplate);
    defer allocator.free(githubUrl);

    // Prepare summary information
    const summaryInfo = try std.fmt.allocPrint(allocator, "Title: {s}\nPhotosphere Version: {s}\nSystem: {s} {s} ({s})\nTools: {s}, {s}, {s}\nLog File: {s}", .{
        bugInfo.title,
        version,
        systemInfo.platform,
        systemInfo.arch,
        systemInfo.release,
        toolVersions.imagemagick,
        toolVersions.ffmpeg,
        toolVersions.ffprobe,
        latestLogFile orelse "None available",
    });
    defer allocator.free(summaryInfo);

    const logInfo = if (latestLogFile != null) blk: {
        const logTitle = try pc.blue(allocator, "\u{1F4CE} Log File Information:");
        defer allocator.free(logTitle);
        const logNote = try pc.dim(allocator, "The log file path is included in the bug report template.\nYou can attach it to the GitHub issue by dragging and dropping the file.");
        defer allocator.free(logNote);
        break :blk try std.fmt.allocPrint(allocator, "\n\n{s}\n{s}", .{ logTitle, logNote });
    } else "";
    defer {
        if (latestLogFile != null) {
            allocator.free(logInfo);
        }
    }

    if (options.browser orelse true) {
        if (open(allocator, io, log, githubUrl)) {
            try outro(io, try std.fmt.allocPrint(allocator, "{s}\n\n{s}{s}", .{ try pc.green(allocator, "\u{2713} Bug report opened in browser!"), summaryInfo, logInfo }), .{});
        }
        else |_| {
            try outro(io, try std.fmt.allocPrint(allocator, "{s}\n\n{s}{s}\n\n{s}\n{s}\n\n{s}", .{
                try pc.green(allocator, "\u{2713} Bug report generated successfully!"),
                summaryInfo,
                logInfo,
                try pc.red(allocator, "Failed to open browser. Here's the URL:"),
                githubUrl,
                try pc.yellow(allocator, "Please copy the URL above to submit the bug report."),
            }), .{});
        }
    }
    else {
        try outro(io, try std.fmt.allocPrint(allocator, "{s}\n\n{s}{s}\n\n{s}\n{s}\n\n{s}", .{
            try pc.green(allocator, "\u{2713} Bug report generated successfully!"),
            summaryInfo,
            logInfo,
            try pc.yellow(allocator, "GitHub Issue URL:"),
            githubUrl,
            try pc.dim(allocator, "Copy and paste the URL above into your browser to create the issue."),
        }), .{});
    }

    exit(io, allocator, log, 0);
}

//
// Gets the system the bug happened on.
//
pub fn getSystemInfo(allocator: std.mem.Allocator, io: std.Io) !ISystemInfo {
    return .{
        .platform = file_logger.osPlatform(),
        .arch = file_logger.osArch(),
        .release = try file_logger.osRelease(allocator),
        .nodeVersion = file_logger.processVersion(),
        .workingDirectory = try file_logger.processCwd(allocator, io),
    };
}

//
// Gets the versions of the ImageMagick and FFmpeg built into the program, run through toolRunner. Throws with the
// tool's error when one of them does not run.
//
pub fn getToolVersions(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner) !IToolVersions {
    const versions = try getBuiltInToolVersions(allocator, io, log, toolRunner);
    defer versions.deinit(allocator);
    return .{
        .imagemagick = try std.fmt.allocPrint(allocator, "ImageMagick v{s}", .{versions.magick}),
        .ffmpeg = try std.fmt.allocPrint(allocator, "ffmpeg v{s}", .{versions.ffmpeg}),
        .ffprobe = try std.fmt.allocPrint(allocator, "ffprobe v{s}", .{versions.ffprobe}),
    };
}

//
// A log file with its modification time.
//
const ILogFileEntry = struct {
    // The path of the log file.
    path: []const u8,

    // When the log file was last modified, in milliseconds (`mtime.getTime()`).
    mtime: i64,
};

//
// Orders log files newest first.
//
fn newerFirst(context: void, left: ILogFileEntry, right: ILogFileEntry) bool {
    _ = context;
    return left.mtime > right.mtime;
}

//
// Orders log files by the bytes of their paths, as strcmp orders the names (they share the directory).
//
fn nameOrder(context: void, left: ILogFileEntry, right: ILogFileEntry) bool {
    _ = context;
    return std.mem.order(u8, left.path, right.path) == .lt;
}

//
// The body of getLatestLogFile inside its try block (errors become null).
//
fn getLatestLogFileUnsafe(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const processTempDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTempDir);
    const logsDir = try node_utils.path.join(allocator, &.{ processTempDir, "photosphere", "logs" });
    defer allocator.free(logsDir);
    if (!node_utils.fs.pathExists(io, logsDir)) {
        return null;
    }

    var directory = try std.Io.Dir.cwd().openDir(io, logsDir, .{ .iterate = true });
    defer directory.close(io);
    var logFiles: std.ArrayList(ILogFileEntry) = .empty;
    defer {
        for (logFiles.items) |logFile| {
            allocator.free(logFile.path);
        }
        logFiles.deinit(allocator);
    }
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "psi-") and std.mem.endsWith(u8, entry.name, ".log")) {
            const filePath = try node_utils.path.join(allocator, &.{ logsDir, entry.name });
            const stat = try std.Io.Dir.cwd().statFile(io, filePath, .{});
            try logFiles.append(allocator, .{ .path = filePath, .mtime = stat.mtime.toMilliseconds() });
        }
    }
    // readdirSync lists the names sorted (libuv's scandir sorts them with strcmp), except on Windows, where it lists
    // them in the file system's order, as the iterator does. The stable sort by time keeps that order among files
    // modified at the same time.
    if (builtin.os.tag != .windows) {
        std.sort.block(ILogFileEntry, logFiles.items, {}, nameOrder);
    }
    std.sort.block(ILogFileEntry, logFiles.items, {}, newerFirst);

    if (logFiles.items.len > 0) {
        return try allocator.dupe(u8, logFiles.items[0].path);
    }
    return null;
}

//
// Gets the path of the newest psi-*.log file in the log directory, or null when there is none.
//
pub fn getLatestLogFile(allocator: std.mem.Allocator, io: std.Io) ?[]const u8 {
    return getLatestLogFileUnsafe(allocator, io) catch null;
}

//
// The marker at the end of the header of a log file.
//
const log_start_marker = "--- Log Start ---";

//
// Gets the header of the log file: everything up to and including the "--- Log Start ---" line, or its first
// 50 lines when it has no such line.
//
pub fn getLogHeader(allocator: std.mem.Allocator, io: std.Io, logFilePath: ?[]const u8) ![]const u8 {
    if (logFilePath == null or !node_utils.fs.pathExists(io, logFilePath.?)) {
        return allocator.dupe(u8, "No log file available");
    }

    const logContent = node_utils.node_fs.readFile(allocator, io, logFilePath.?) catch |err| {
        return std.fmt.allocPrint(allocator, "Error reading log file: {s}", .{utils.errors.errorMessage(err)});
    };
    defer allocator.free(logContent);
    const logStartIndex = std.mem.indexOf(u8, logContent, log_start_marker) orelse {
        // If no "--- Log Start ---" marker found, return first 50 lines
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(allocator);
        var iterator = std.mem.splitScalar(u8, logContent, '\n');
        while (iterator.next()) |line| {
            if (lines.items.len == 50) {
                break;
            }
            try lines.append(allocator, line);
        }
        return std.mem.join(allocator, "\n", lines.items);
    };

    // Return everything up to (and including) the "--- Log Start ---" line
    return allocator.dupe(u8, logContent[0 .. logStartIndex + log_start_marker.len]);
}

//
// Generates the body of the GitHub issue.
//
pub fn generateBugReportTemplate(allocator: std.mem.Allocator, io: std.Io, systemInfo: ISystemInfo, toolVersions: IToolVersions, photosphereVersion: []const u8, bugInfo: IBugInfo, logHeader: []const u8) ![]const u8 {
    const latestLogFileResult = getLatestLogFile(allocator, io);
    defer if (latestLogFileResult) |path| {
        allocator.free(path);
    };
    const latestLogFile = latestLogFileResult orelse "No log file available";
    return std.fmt.allocPrint(allocator,
        \\## Bug Description
        \\{s}
        \\
        \\## Steps to Reproduce
        \\{s}
        \\
        \\## Expected Behavior
        \\{s}
        \\
        \\## Actual Behavior
        \\{s}
        \\
        \\## System Information
        \\- Photosphere Version: {s}
        \\- Platform: {s} {s}
        \\- OS Release: {s}
        \\- Node.js Version: {s}
        \\
        \\## Tool Versions
        \\- ImageMagick: {s}
        \\- FFmpeg: {s}
        \\- FFprobe: {s}
        \\
        \\## Log Header
        \\```
        \\{s}
        \\```
        \\
        \\## Log File
        \\Please attach the full log file located at:
        \\`{s}`
        \\
        \\You can drag and drop the log file into this issue, or copy and paste its contents into a code block.
        \\
        \\## Additional Context
        \\<!-- Add any other context about the problem here -->
        \\
        \\
    , .{
        bugInfo.description,
        bugInfo.stepsToReproduce,
        bugInfo.expectedBehavior,
        bugInfo.actualBehavior,
        photosphereVersion,
        systemInfo.platform,
        systemInfo.arch,
        systemInfo.release,
        systemInfo.nodeVersion,
        toolVersions.imagemagick,
        toolVersions.ffmpeg,
        toolVersions.ffprobe,
        logHeader,
        latestLogFile,
    });
}

//
// Appends a name or value in the application/x-www-form-urlencoded form `URLSearchParams.toString()` gives it:
// ASCII letters, digits and `*-._` as they are, a space as `+` and every other byte as `%XX`.
//
fn appendFormEncoded(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: []const u8) !void {
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '*' or byte == '-' or byte == '.' or byte == '_') {
            try output.append(allocator, byte);
        }
        else if (byte == ' ') {
            try output.append(allocator, '+');
        }
        else {
            try output.print(allocator, "%{X:0>2}", .{byte});
        }
    }
}

//
// Creates the URL that opens a new GitHub issue with the title, the body and the bug label.
//
pub fn createGitHubIssueUrl(allocator: std.mem.Allocator, title: []const u8, body: []const u8) ![]const u8 {
    const baseUrl = "https://github.com/ashleydavis/photosphere/issues/new";
    var params: std.ArrayList(u8) = .empty;
    defer params.deinit(allocator);
    try params.appendSlice(allocator, "title=");
    try appendFormEncoded(allocator, &params, title);
    try params.appendSlice(allocator, "&body=");
    try appendFormEncoded(allocator, &params, body);
    try params.appendSlice(allocator, "&labels=bug");

    return std.mem.concat(allocator, u8, &.{ baseUrl, "?", params.items });
}
