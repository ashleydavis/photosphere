const std = @import("std");
const utils = @import("utils-zig");
const builtin = @import("builtin");
const helpers = @import("test-helpers.zig");

//
// The directories `psi check` is run on: a database made by `psi init`, an empty directory to search for files in, and
// the environment variables that keep psi's configuration and temporary files in a directory of the test's own.
//
const ICheckSetup = struct {
    // The directory that holds everything, deleted by the test.
    root: []const u8,

    // The arguments of `psi check` on the database and the empty directory.
    arguments: []const []const u8,

    // The environment variables psi runs with, freed by the caller.
    environment: *std.process.Environ.Map,

    // The absolute path of psi.
    psiPath: [:0]const u8,

    // The database directory `psi init` made.
    database: []const u8,

    // The empty directory `psi check` searches.
    searched: []const u8,

    //
    // Frees everything the setup made and deletes its directory.
    //
    pub fn deinit(self: *ICheckSetup, allocator: std.mem.Allocator) void {
        helpers.freeEnvironment(allocator, self.environment);
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.root) catch {};
        allocator.free(self.root);
        allocator.free(self.arguments);
        allocator.free(self.psiPath);
        allocator.free(self.database);
        allocator.free(self.searched);
    }
};

//
// Makes a database and an empty directory for `psi check`. The first thing `psi check` writes is the progress message
// "Searching for files...", and with nothing in the directory it writes no other until it clears the line.
//
fn setUpCheck(allocator: std.mem.Allocator, verbose: bool) !ICheckSetup {
    const io = std.testing.io;
    const root = try helpers.makeTempDir(allocator, "terminal-utils");
    // The caller frees the environment, because the setup is returned with it and both the spawn and the run
    // below read it.
    const environment = try helpers.cliEnvironment(allocator, root);
    const psiPath = try helpers.absolutePsiPath(allocator);
    const database = try std.fs.path.join(allocator, &.{ root, "db" });
    const searched = try std.fs.path.join(allocator, &.{ root, "empty" });
    try std.Io.Dir.cwd().createDirPath(io, searched);
    const created = try helpers.runCli(allocator, &.{ psiPath, "init", "--db", database, "--yes" }, environment);
    defer created.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), created.exitCode);
    var arguments: std.ArrayList([]const u8) = .empty;
    try arguments.appendSlice(allocator, &.{ "check", "--db", database, searched, "--yes" });
    if (verbose) {
        try arguments.append(allocator, "--verbose");
    }
    return .{
        .root = root,
        .arguments = try arguments.toOwnedSlice(allocator),
        .environment = environment,
        .psiPath = psiPath,
        .database = database,
        .searched = searched,
    };
}

//
// Runs `psi check` (see setUpCheck) with a pseudo-terminal as stdout, and returns what reached the terminal.
//
fn checkOnTerminal(allocator: std.mem.Allocator, verbose: bool) ![]const u8 {
    const io = std.testing.io;
    const terminal = try helpers.openPseudoTerminal(allocator);
    defer terminal.master.close(io);
    var setup = try setUpCheck(allocator, verbose);
    defer setup.deinit(allocator);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, setup.psiPath);
    try argv.appendSlice(allocator, setup.arguments);
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = setup.environment,
        .stdin = .ignore,
        .stdout = .{ .file = terminal.slave },
        .stderr = .inherit,
    }) catch |err| {
        terminal.slave.close(io);
        return err;
    };

    // The slave stays open here until the master has been read: macOS discards what is waiting on the master
    // once the last slave descriptor is closed (Linux keeps it).
    defer terminal.slave.close(io);

    // The master is read while the child runs, because a macOS terminal holds only about a kilobyte and a child
    // that writes more blocks until it is read. A thread waits for the child and then closes the write end of a
    // pipe, so the reading stops once the child is gone and nothing more is waiting on the master.
    const exitPipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const exitRead: std.Io.File = .{ .handle = exitPipe[0], .flags = .{ .nonblocking = false } };
    defer exitRead.close(io);
    const exitWrite: std.Io.File = .{ .handle = exitPipe[1], .flags = .{ .nonblocking = false } };
    var term: std.process.Child.WaitError!std.process.Child.Term = undefined;
    const waiter = try std.Thread.spawn(.{}, waitForChild, .{ io, &child, &term, exitWrite });
    errdefer waiter.join();

    var output: std.ArrayList(u8) = .empty;
    var buffer: [4096]u8 = undefined;
    while (true) {
        var pollFds = [2]std.posix.pollfd{
            .{
                .fd = terminal.master.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = exitRead.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };
        _ = try std.posix.poll(&pollFds, -1);
        if (pollFds[0].revents == 0) {
            break;
        }
        const count = try terminal.master.readStreaming(io, &.{&buffer});
        if (count == 0) {
            break;
        }
        try output.appendSlice(allocator, buffer[0..count]);
    }
    waiter.join();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try term);
    return output.toOwnedSlice(allocator);
}

//
// Waits for the child, keeps how it ended, and closes the write end of the pipe so the reader of the terminal sees
// that the child has gone.
//
fn waitForChild(io: std.Io, child: *std.process.Child, term: *std.process.Child.WaitError!std.process.Child.Term, exited: std.Io.File) void {
    term.* = child.wait(io);
    exited.close(io);
}

test "writeProgress clears the line and writes the message on a TTY" {
    if (builtin.os.tag == .windows) {
        // A Windows console cannot be given to a child and read back by a test.
        return error.SkipZigTest;
    }

    const output = try checkOnTerminal(std.testing.allocator, false);
    defer std.testing.allocator.free(output);

    // The line is cleared, the message written, and the line cleared again.
    try std.testing.expect(std.mem.indexOf(u8, output, "\x1b[2K\x1b[1GSearching for files...\x1b[2K\x1b[1G") != null);
}

test "writeProgress writes nothing when stdout is not a TTY" {
    const allocator = std.testing.allocator;
    var setup = try setUpCheck(allocator, false);
    defer setup.deinit(allocator);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, setup.psiPath);
    try argv.appendSlice(allocator, setup.arguments);

    const result = try helpers.runCli(allocator, argv.items, setup.environment);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Searching for files...") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\x1b[2K") == null);
}

test "writeProgress writes nothing when verbose logging is enabled" {
    if (builtin.os.tag == .windows) {
        // A Windows console cannot be given to a child and read back by a test.
        return error.SkipZigTest;
    }

    const output = try checkOnTerminal(std.testing.allocator, true);
    defer std.testing.allocator.free(output);

    try std.testing.expect(std.mem.indexOf(u8, output, "Searching for files...") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\x1b[2K") == null);
}
