//
// The failure paths of the replicate, sync, verify and add commands (apps/cli-zig/src/cmd/replicate.zig,
// sync.zig, verify.zig and add.zig).
//
// The reports the tests expect are written out here: the "✗ Path does not exist" of addCommand, the
// "No database found" of loadDatabase, the "✗ Encryption key ... not found" of replicateCommand and syncCommand,
// the "Removed files:" and "Invalid database files:" sections of verifyCommand and the "Source files deleted: "
// line addCommand writes under --cleanup, which has no count behind it.
//

const std = @import("std");
const helpers = @import("test-helpers.zig");
const cli = @import("cli-zig");
const storage_zig = @import("storage-zig");

//
// Gets the absolute path of the built Zig CLI.
//
fn zigCliPath(allocator: std.mem.Allocator) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, helpers.psi_path, allocator);
}

//
// Runs the Zig CLI with the arguments.
//
fn runZig(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8) !helpers.CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    return helpers.runCli(allocator, argv.items, environment);
}

//
// Runs the Zig CLI with the arguments, writing the input to its stdin and then closing it, as
// `printf '...' | psi ...` does. The input is what a person typing the keys would send.
//
fn runZigWithInput(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8, input: []const u8) !helpers.CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    return helpers.runCliWithInput(allocator, argv.items, input, environment);
}

//
// Runs the Zig CLI with the arguments, typing the keys of each prompt on its stdin once that prompt has
// appeared on its stdout. A person answers one prompt at a time, and a prompt drops the rest of what it
// reads when it finishes, so the keys of the second prompt cannot be written with those of the first.
//
fn runZigWithPrompts(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, args: []const []const u8, prompts: []const helpers.IPromptKeys) !helpers.CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const program = try zigCliPath(allocator);
    defer allocator.free(program);
    try argv.append(allocator, program);
    try argv.appendSlice(allocator, args);
    return helpers.runWithPrompts(allocator, argv.items, prompts, environment);
}

//
// Expects the count of copied files the report of replicateCommand writes, printing the report when it is a
// different count.
//
fn expectFilesCopied(stdout: []const u8, expected: []const u8) !void {
    const copied = filesCopiedLine(stdout);
    if (!std.mem.eql(u8, copied, expected)) {
        std.debug.print("expected {s} files copied, the report says {s}, in:\n{s}\n", .{ expected, copied, stdout });
        return error.TestExpectedEqual;
    }
}

//
// Expects the CLI to exit with the code and write the output, and frees the captured output.
//
fn expectResult(allocator: std.mem.Allocator, result: helpers.CliResult, expectedStdout: []const u8, expectedStderr: []const u8, expectedExitCode: u8) !void {
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings(expectedStdout, result.stdout);
    try std.testing.expectEqualStrings(expectedStderr, result.stderr);
    try std.testing.expectEqual(expectedExitCode, result.exitCode);
}

//
// Replaces the session directory of the "Temporary files retained for inspection: <dir>" line, which ends with
// the random session id.
//
fn maskRetainedSessionDir(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const label = "Temporary files retained for inspection: ";
    const start = std.mem.indexOf(u8, text, label) orelse {
        return allocator.dupe(u8, text);
    };
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    return std.mem.concat(allocator, u8, &.{ text[0 .. start + label.len], "<session dir>", text[end..] });
}

//
// Replaces every occurrence of a path in the output. The caller frees the returned result, and the input result
// is freed here.
//
fn normalize(allocator: std.mem.Allocator, result: helpers.CliResult, path: []const u8, placeholder: []const u8) !helpers.CliResult {
    const stdout = try std.mem.replaceOwned(u8, allocator, result.stdout, path, placeholder);
    errdefer allocator.free(stdout);
    const stderr = try std.mem.replaceOwned(u8, allocator, result.stderr, path, placeholder);
    allocator.free(result.stdout);
    allocator.free(result.stderr);
    return .{
        .exitCode = result.exitCode,
        .stdout = stdout,
        .stderr = stderr,
    };
}

//
// True when there is a file at the path (what a command under test did or did not do to the disk).
//
fn fileExists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(std.testing.io, path, .{}) catch {
        return false;
    };
    return true;
}

//
// Creates a test root with a copy of test/dbs/v6 in <root>/db, the name of the asset of that database.
//
fn setup(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const root = try helpers.makeTempDir(allocator, name);
    const dbDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(dbDir);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dbDir);
    return root;
}

//
// The one asset of test/dbs/v6, whose files are the asset, display and thumb file of that id.
//
const asset_id = "89171cd9-a652-4047-b869-1154bf2c95a1";

//
// The keys of a prompt: the down arrow and enter (pick the second option of a select prompt).
//
const down_and_enter = "\x1b[B\r";

//
// The keys of a prompt: enter (submit whatever is selected, which is the first option of a select prompt and the
// initial value of a confirm prompt).
//
const enter = "\r";

//
// The keys of a prompt: y (answer yes to a confirm prompt).
//
const yes = "y";

//
// The keys of a prompt: n (answer no to a confirm prompt).
//
const no = "n";

//
// The number of files each mode of replicate copied, read from the "Total files copied" line of the report of
// replicateCommand, for a destination whose one asset was removed before the run:
// a full replication copies the asset, display and thumb file back (3), a partial one copies no file and
// fetches the asset and display files from the origin on demand instead (0).
//
fn filesCopiedLine(stdout: []const u8) []const u8 {
    const label = "Total files copied:        ";
    const start = std.mem.indexOf(u8, stdout, label) orelse {
        return "no line";
    };
    const end = std.mem.indexOfScalarPos(u8, stdout, start, '\n') orelse stdout.len;
    return stdout[start + label.len .. end];
}

//
// Expects there to be a file at the path, printing the files of its directory when there is not (a run that copied
// the files of a database and one that did not leave the same directory behind).
//
fn expectFileExists(path: []const u8) !void {
    if (fileExists(path)) {
        return;
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(std.testing.allocator);
    var directory = std.Io.Dir.cwd().openDir(std.testing.io, std.fs.path.dirname(path).?, .{ .iterate = true }) catch |err| {
        std.debug.print("expected the file {s} to exist, and its directory could not be read: {t}\n", .{ path, err });
        return error.TestUnexpectedResult;
    };
    defer directory.close(std.testing.io);
    var walker = try directory.walk(std.testing.allocator);
    defer walker.deinit();
    while (try walker.next(std.testing.io)) |entry| {
        try names.append(std.testing.allocator, entry.path);
    }
    std.debug.print("expected the file {s} to exist, its directory holds:\n", .{path});
    for (names.items) |name| {
        std.debug.print("  {s}\n", .{name});
    }
    return error.TestUnexpectedResult;
}

//
// Expects the text to hold the needle. An expect that reports nothing but the fact that it failed says nothing
// about which of the thirty lines of a report it was looking at, so this one prints the text it was given.
//
fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedEqual;
    }
}

//
// Expects the text not to hold the needle, printing the text when it does.
//
fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("expected not to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedEqual;
    }
}

//
// Expects the text to start with the prefix, printing the text when it does not.
//
fn expectStartsWith(haystack: []const u8, prefix: []const u8) !void {
    if (!std.mem.startsWith(u8, haystack, prefix)) {
        std.debug.print("expected to start with:\n{s}\nin:\n{s}\n", .{ prefix, haystack });
        return error.TestExpectedEqual;
    }
}

//
// The prompt the mode select is: replicateCommand asks which mode to use when
// neither --partial nor --full was given and --yes was not either.
//
const mode_prompt_text = "How would you like to replicate the database?";

//
// The prompt the overwrite of an existing destination is asked at.
//
const overwrite_prompt_text = "Do you want to proceed with replication?";

//
// The mode select and the overwrite confirmation, answered with the keys each prompt is given.
//
fn replicatePrompts(modeKeys: []const u8, confirmKeys: []const u8) [2]helpers.IPromptKeys {
    return .{
        .{
            .waitFor = mode_prompt_text,
            .keys = modeKeys,
        },
        .{
            .waitFor = overwrite_prompt_text,
            .keys = confirmKeys,
        },
    };
}

//
// The overwrite confirmation alone, answered with the keys it is given.
//
fn overwritePrompt(confirmKeys: []const u8) [1]helpers.IPromptKeys {
    return .{
        .{
            .waitFor = overwrite_prompt_text,
            .keys = confirmKeys,
        },
    };
}

//
// The report replicateCommand prints for a full replication of the asset removed from the destination, and the
// files the destination holds afterwards, proving that the full mode was the one that ran.
//
test "replicate copies the files back when the full mode is chosen at the prompt" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-replicate-full");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    const removed = try runZig(allocator, environment, &.{ "remove", "--db", dest, asset_id, "--yes" });
    const removedReport = try std.fmt.allocPrint(allocator, "\u{2713} Successfully removed asset {s} from database\n", .{asset_id});
    defer allocator.free(removedReport);
    try expectResult(allocator, removed, removedReport, "", 0);

    const result = try runZigWithPrompts(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest }, &replicatePrompts(enter, yes));
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try expectFilesCopied(result.stdout, "3");
    try expectContains(result.stdout, "Total records copied:      1");
    try expectContains(result.stdout, "\u{2705} Replication completed successfully");
    // The full mode copied the asset file back, which the partial mode leaves for the origin to serve.
    const assetPath = try std.fs.path.join(allocator, &.{ dest, "asset", asset_id });
    defer allocator.free(assetPath);
    try expectFileExists(assetPath);
}

//
// The same run answering the mode select with the down arrow and enter, which is the partial mode: the report
// copies no file and the destination is left without the asset, display and thumb files. This is the branch
// replicateCommand reads the mode out of the select result for (apps/cli-zig/src/cmd/replicate.zig).
//
test "replicate leaves the files for the origin when the partial mode is chosen at the prompt" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-replicate-partial");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    const removed = try runZig(allocator, environment, &.{ "remove", "--db", dest, asset_id, "--yes" });
    defer removed.deinit(allocator);

    const result = try runZigWithPrompts(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest }, &replicatePrompts(down_and_enter, yes));
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try expectFilesCopied(result.stdout, "0");
    const assetPath = try std.fs.path.join(allocator, &.{ dest, "asset", asset_id });
    defer allocator.free(assetPath);
    try std.testing.expect(!fileExists(assetPath));
}

//
// The confirmation before an existing destination is overwritten, answered no: replicateCommand writes
// "Replication cancelled." and ends without copying anything (apps/cli-zig/src/cmd/replicate.zig).
//
test "replicate asks before overwriting a destination and cancels when the answer is no" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-replicate-no");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    const removed = try runZig(allocator, environment, &.{ "remove", "--db", dest, asset_id, "--yes" });
    const removedReport = try std.fmt.allocPrint(allocator, "\u{2713} Successfully removed asset {s} from database\n", .{asset_id});
    defer allocator.free(removedReport);
    try expectResult(allocator, removed, removedReport, "", 0);
    const destHashBefore = try runZig(allocator, environment, &.{ "root-hash", "--db", dest, "--yes" });
    defer destHashBefore.deinit(allocator);

    const result = try runZigWithPrompts(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest, "--full" }, &overwritePrompt(no));
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    // The two warnings of the overwrite are the only thing on stderr, and they name the destination.
    const warning = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  The destination database already exists at {s}.\n    Replication will overwrite any changes made to the destination database.\n", .{dest});
    defer allocator.free(warning);
    try expectContains(result.stderr, warning);
    try expectContains(result.stdout, "Replication cancelled.");
    try expectNotContains(result.stdout, "Replication completed successfully");
    const assetPath = try std.fs.path.join(allocator, &.{ dest, "asset", asset_id });
    defer allocator.free(assetPath);
    try std.testing.expect(!fileExists(assetPath));
    const destHashAfter = try runZig(allocator, environment, &.{ "root-hash", "--db", dest, "--yes" });
    defer destHashAfter.deinit(allocator);
    try std.testing.expectEqualStrings(destHashBefore.stdout, destHashAfter.stdout);
}

//
// The same confirmation answered yes: the replication runs, which is the branch where the confirm result is a
// submitted value rather than a cancel and rather than a no.
//
test "replicate overwrites the destination when the confirmation is answered yes" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-replicate-yes");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    const removed = try runZig(allocator, environment, &.{ "remove", "--db", dest, asset_id, "--yes" });
    defer removed.deinit(allocator);

    const result = try runZigWithPrompts(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest, "--full" }, &overwritePrompt(yes));
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try expectNotContains(result.stdout, "Replication cancelled.");
    try expectContains(result.stdout, "\u{2705} Replication completed successfully");
    try expectFilesCopied(result.stdout, "3");
    const assetPath = try std.fs.path.join(allocator, &.{ dest, "asset", asset_id });
    defer allocator.free(assetPath);
    try expectFileExists(assetPath);
}

//
// What replicateCommand prints when the destination is an encrypted database and the key it was given is not in
// the vault.
//
const replicate_missing_key_error =
    \\✗ Encryption key "nosuchkey" not found. Use "psi secrets list" to see available keys.
    \\
;

//
// The "Did you mean" list is empty here because the vault holds no key at all, which findSimilarKeyNames reads.
//
test "replicate refuses an encrypted destination whose key is not in the vault" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-replicate-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const dest = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    // The encryption marker is what says a database is encrypted.
    const encryptionPub = try std.fs.path.join(allocator, &.{ dest, ".db", "encryption.pub" });
    defer allocator.free(encryptionPub);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = encryptionPub, .data = "a public key\n" });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "replicate", "--db", db, "--dest", dest, "--dest-key", "nosuchkey", "--yes" }), root, "<root>");
    defer result.deinit(allocator);
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(replicate_missing_key_error, result.stderr);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "\nErrors, warnings and exceptions were logged to: "));
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

//
// What syncCommand prints when the destination is an encrypted database and the key it was given is not in the
// vault.
//
test "sync refuses an encrypted destination whose key is not in the vault" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-sync-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.mem.concat(allocator, u8, &.{ root, "/db" });
    defer allocator.free(db);
    const dest = try std.mem.concat(allocator, u8, &.{ root, "/dest" });
    defer allocator.free(dest);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dest);
    const encryptionPub = try std.fs.path.join(allocator, &.{ dest, ".db", "encryption.pub" });
    defer allocator.free(encryptionPub);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = encryptionPub, .data = "a public key\n" });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "sync", "--db", db, "--dest", dest, "--dest-key", "nosuchkey", "--yes" }), root, "<root>");
    defer result.deinit(allocator);
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try expectStartsWith(result.stdout,
        \\Starting database sync operation...
        \\  Source:    <root>/db
        \\  Target:    <root>/dest
        \\
        \\
    );
    try std.testing.expectEqualStrings(replicate_missing_key_error, result.stderr);
}

//
// configOrigin (apps/cli-zig/src/cmd/sync.zig) reads `config?.origin` the way syncCommand
// needs it: a missing config, a config that is not an object, an object with no origin and
// an origin that is not a string all give no destination, and only a string gives one.
//
test "configOrigin reads a string origin and nothing else" {
    const allocator = std.testing.allocator;
    try std.testing.expect(cli.sync.configOrigin(null) == null);

    var number = try std.json.parseFromSlice(std.json.Value, allocator, "42", .{});
    defer number.deinit();
    try std.testing.expect(cli.sync.configOrigin(number.value) == null);

    var text = try std.json.parseFromSlice(std.json.Value, allocator, "\"origin\"", .{});
    defer text.deinit();
    try std.testing.expect(cli.sync.configOrigin(text.value) == null);

    var empty = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    defer empty.deinit();
    try std.testing.expect(cli.sync.configOrigin(empty.value) == null);

    var non_string = try std.json.parseFromSlice(std.json.Value, allocator, "{\"origin\":42}", .{});
    defer non_string.deinit();
    try std.testing.expect(cli.sync.configOrigin(non_string.value) == null);

    var null_origin = try std.json.parseFromSlice(std.json.Value, allocator, "{\"origin\":null}", .{});
    defer null_origin.deinit();
    try std.testing.expect(cli.sync.configOrigin(null_origin.value) == null);

    var with_origin = try std.json.parseFromSlice(std.json.Value, allocator, "{\"mode\":\"full\",\"origin\":\"/photos/backup\"}", .{});
    defer with_origin.deinit();
    try std.testing.expect(cli.sync.configOrigin(with_origin.value) != null);
    try std.testing.expectEqualStrings("/photos/backup", cli.sync.configOrigin(with_origin.value).?);
}

//
// What verifyCommand prints for test/dbs/v6 with its thumb file deleted: the file is in the tree of the database
// and no longer on disk, so it is reported as removed and the command ends non-zero.
//
const verify_removed_report_tail =
    \\Removed:           1
    \\Failures:          0
    \\Record mismatches: 0
    \\
    \\Removed files:
    \\  - thumb/
;

//
// verifyFoundProblems (apps/cli-zig/src/cmd/verify.zig) counts a removed file as a problem, which is what makes
// the exit code 1.
//
test "verify reports a file that is in the database but no longer on disk" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-verify-removed");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const thumbPath = try std.fs.path.join(allocator, &.{ db, "thumb", asset_id });
    defer allocator.free(thumbPath);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, thumbPath);

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--yes", "--full" }), db, "<db>");
    defer result.deinit(allocator);
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try expectContains(result.stdout, verify_removed_report_tail);
    const removedThumb = try std.fmt.allocPrint(allocator, "  - thumb/{s}", .{asset_id});
    defer allocator.free(removedThumb);
    try expectContains(result.stdout, removedThumb);
    try expectContains(result.stdout, "\u{26A0}\u{FE0F} Asset file verification found issues - see details above");
    // A database with a problem is told to repair itself, not to back itself up.
    try expectContains(result.stdout, "psi repair --source <backup-db-path> --commit");
    try expectNotContains(result.stdout, "psi replicate --db <db> --dest <other-db-path>");
}

//
// The shard of test/dbs/v6 written over with seven bytes, which the v6 format cannot read, so verifyDatabaseFiles
// reports it as an invalid database file and verifyCommand ends non-zero.
//
const verify_invalid_database_file_report_tail =
    \\Database files:
    \\  Total files:    8
    \\  Total size:     354 KiB
    \\  Valid files:    7
    \\  Invalid files:  1
    \\
    \\Invalid database files:
    \\  ● .db/bson/collections/metadata/shards/96.dat
    \\    File too small for v6 format (7 bytes, minimum 40)
    \\
    \\❌ Database file verification failed - 1 file(s) have issues
    \\
;

//
test "verify reports a database file it cannot read" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-verify-corrupt");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const corruptShard = try std.fs.path.join(allocator, &.{ db, ".db", "bson", "collections", "metadata", "shards", "96.dat" });
    defer allocator.free(corruptShard);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = corruptShard,
        .data = "corrupt",
    });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", db, "--yes" }), db, "<db>");
    defer result.deinit(allocator);
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try expectContains(result.stdout, verify_invalid_database_file_report_tail);
    try expectContains(result.stdout, "psi repair --source <backup-db-path> --commit");
}

//
// What loadDatabase prints for a path that is a file rather than a database
// directory: there is no .db folder in it, so there is no database there either.
//
const verify_plain_file_report =
    \\
    \\✗ No database found at: <plain>
    \\  The database directory must contain a ".db" folder with files.dat or tree.dat.
    \\
    \\To create a new database at this directory, use:
    \\  psi init --db <plain>
    \\Temporary files retained for inspection: <session dir>
    \\
;

//
test "verify reports a path that is a file rather than a database" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "cli-d-verify-plain");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const plain = try std.fs.path.join(allocator, &.{ root, "plain.txt" });
    defer allocator.free(plain);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = plain, .data = "not a database\n" });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "verify", "--db", plain, "--yes" }), plain, "<plain>");
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try expectResult(allocator, result, verify_plain_file_report, "", 1);
}

//
// What addCommand prints for a path that is not there (it checks every path it was given
// before it loads the database, so nothing else is printed and nothing is imported).
//
const add_missing_path_error =
    \\
    \\✗ Path does not exist: <missing>
    \\  Please verify the path is correct and try again.
    \\
    \\
;

//
test "add refuses a path that does not exist" {
    const allocator = std.testing.allocator;
    const root = try setup(allocator, "cli-d-add-missing");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const missing = try std.fs.path.join(allocator, &.{ root, "photos" });
    defer allocator.free(missing);

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "add", "--db", db, "--yes", missing }), missing, "<missing>");
    defer result.deinit(allocator);
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expectEqualStrings(add_missing_path_error, result.stderr);
    try std.testing.expect(std.mem.endsWith(u8, result.stdout, "-errors.log\nTemporary files retained for inspection: <session dir>\n"));
}

//
// The one file of the source folder addCommand is given under --cleanup, the asset file of test/dbs/v6, and the
// folder it sits in. It is a real JPEG, so importing it does what importing any photo does.
//
const source_photo_name = "photo.jpg";

//
// Puts a copy of the asset file of test/dbs/v6 in <root>/photos, as the folder addCommand is given.
//
fn writeSourcePhoto(allocator: std.mem.Allocator, root: []const u8) ![]const u8 {
    const photosDir = try std.fs.path.join(allocator, &.{ root, "photos" });
    defer allocator.free(photosDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, photosDir);
    const sourcePath = try std.fs.path.join(allocator, &.{ "../../test/dbs/v6/asset", asset_id });
    defer allocator.free(sourcePath);
    const photosDirHandle = try std.Io.Dir.cwd().openDir(std.testing.io, photosDir, .{});
    defer photosDirHandle.close(std.testing.io);
    try std.Io.Dir.cwd().copyFile(sourcePath, photosDirHandle, source_photo_name, std.testing.io, .{});
    return try std.fs.path.join(allocator, &.{ photosDir, source_photo_name });
}

//
// The summary addCommand prints after importing the one photo of <root>/photos into test/dbs/no-assets: the file
// is added, and the report says so.
//
const add_imported_summary =
    \\Added 1 files to the media database.
    \\
    \\Summary:
    \\Files considered: 1
    \\Files added:      1
    \\Files ignored:    0
    \\Files failed:     0
    \\Already added:    0
    \\
;

//
// Creates a test root with a copy of test/dbs/no-assets (a database with no asset in it) in <root>/db, and the
// photo to import in <root>/photos.
//
fn setupAdd(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const root = try helpers.makeTempDir(allocator, name);
    errdefer allocator.free(root);
    const dbDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(dbDir);
    try helpers.copyDirectory(allocator, "../../test/dbs/no-assets", dbDir);
    const photo = try writeSourcePhoto(allocator, root);
    allocator.free(photo);
    return root;
}

//
// addCommand under --cleanup deletes the source files the database holds, which is what cleanUpImportedSources
// (apps/cli-zig/src/cmd/add.zig) does: the second run finds the photo already imported, deletes it from the disk
// and writes the line with no count behind it.
//
test "add deletes the source file the database already holds under --cleanup" {
    const allocator = std.testing.allocator;
    const root = try setupAdd(allocator, "cli-d-add-cleanup");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const photosDir = try std.fs.path.join(allocator, &.{ root, "photos" });
    defer allocator.free(photosDir);
    const photo = try std.fs.path.join(allocator, &.{ photosDir, source_photo_name });
    defer allocator.free(photo);

    const firstRun = try normalize(allocator, try runZig(allocator, environment, &.{ "add", "--db", db, "--yes", photosDir }), root, "<root>");
    defer firstRun.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), firstRun.exitCode);
    try expectContains(firstRun.stdout, add_imported_summary);
    try expectFileExists(photo);

    const secondRun = try normalize(allocator, try runZig(allocator, environment, &.{ "add", "--db", db, "--yes", "--cleanup", photosDir }), root, "<root>");
    defer secondRun.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), secondRun.exitCode);
    try expectContains(secondRun.stdout, "Looking for source files the database already holds...");
    // The line is written with no count behind it.
    try expectContains(secondRun.stdout, "Source files deleted: \n");
    try expectContains(secondRun.stdout, "Files added:      0\nFiles ignored:    0\nFiles failed:     0\nAlready added:    1\n");
    // The source file is gone from the disk, which is what the run was for.
    try std.testing.expect(!fileExists(photo));
}

//
// The same run against a database that says it is encrypted while the key it was given is not in the vault, which
// is what a missing or emptied vault looks like: loadDatabase stops addCommand
// before it imports anything, so the photo the run was given is left where it was.
//
const add_missing_key_report =
    \\
    \\✗ Encryption key "nosuchkey" not found.
    \\  Use "psi secrets list" to see available keys.
    \\Temporary files retained for inspection: <session dir>
    \\
;

//
test "add refuses a database whose key is not in the vault" {
    const allocator = std.testing.allocator;
    const root = try setupAdd(allocator, "cli-d-add-key");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try helpers.cliEnvironment(allocator, root);
    defer helpers.freeEnvironment(allocator, environment);
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    const photosDir = try std.fs.path.join(allocator, &.{ root, "photos" });
    defer allocator.free(photosDir);
    const photo = try std.fs.path.join(allocator, &.{ photosDir, source_photo_name });
    defer allocator.free(photo);
    // The encryption marker is what says a database is encrypted.
    const encryptionPub = try std.fs.path.join(allocator, &.{ db, ".db", "encryption.pub" });
    defer allocator.free(encryptionPub);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = encryptionPub,
        .data = "a public key\n",
    });

    var result = try normalize(allocator, try runZig(allocator, environment, &.{ "add", "--db", db, "--key", "nosuchkey", "--yes", photosDir }), db, "<db>");
    const masked = try maskRetainedSessionDir(allocator, result.stdout);
    allocator.free(result.stdout);
    result.stdout = masked;

    try expectResult(allocator, result, add_missing_key_report, "", 1);
    // Nothing was imported and nothing was deleted.
    try expectFileExists(photo);
}