//
// The `psi examples` command.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const pc = @import("../lib/picocolors.zig");
const examples = @import("../examples.zig");
const COMMAND_EXAMPLES = examples.COMMAND_EXAMPLES;
const formatExamplesForHelp = examples.formatExamplesForHelp;

//
// A category of commands in the examples listing.
//
const IExampleCategory = struct {
    // The name of the category.
    categoryName: []const u8,

    // The names of the commands in the category.
    commands: []const []const u8,
};

//
// Group commands by category for better organization
//
const categories = [_]IExampleCategory{
    .{
        .categoryName = "Database Management",
        .commands = &.{ "init", "add", "check", "summary", "verify", "find-orphans", "remove-orphans" },
    },
    .{
        .categoryName = "Backup and syncrhonization",
        .commands = &.{ "replicate", "compare" },
    },
    .{
        .categoryName = "Configuration",
        .commands = &.{ "config", "tools" },
    },
    .{
        .categoryName = "File Analysis",
        .commands = &.{"info"},
    },
    .{
        .categoryName = "Help and Support",
        .commands = &.{ "examples", "bug" },
    },
};

//
// Finds the examples of a command (`COMMAND_EXAMPLES[commandName]`), or null when it has none.
//
fn findExamples(commandName: []const u8) ?[]const examples.ICommandExample {
    for (COMMAND_EXAMPLES) |entry| {
        if (std.mem.eql(u8, entry.commandName, commandName)) {
            return entry.examples;
        }
    }
    return null;
}

//
// Command to display all examples categorized by command
//
pub fn examplesCommand(log: ILog, allocator: std.mem.Allocator) !void {
    const message_66_1 = try pc.blue(allocator, "📖 Photosphere CLI Examples");
    defer allocator.free(message_66_1);
    const message_66_2 = try pc.bold(allocator, message_66_1);
    defer allocator.free(message_66_2);
    log.info(message_66_2);
    log.info("");
    log.info("Below are usage examples for all available commands:");
    log.info("");

    for (categories) |category| {
        const message_72_1 = try std.fmt.allocPrint(allocator, "{s}:", .{category.categoryName});
        defer allocator.free(message_72_1);
        const message_72_2 = try pc.cyan(allocator, message_72_1);
        defer allocator.free(message_72_2);
        const message_72_3 = try pc.bold(allocator, message_72_2);
        defer allocator.free(message_72_3);
        log.info(message_72_3);
        log.info("");

        for (category.commands) |commandName| {
            const commandExamples = findExamples(commandName);
            if (commandExamples != null and commandExamples.?.len > 0) {
                const message_78_1 = try std.fmt.allocPrint(allocator, "  {s}:", .{commandName});
                defer allocator.free(message_78_1);
                const message_78_2 = try pc.bold(allocator, message_78_1);
                defer allocator.free(message_78_2);
                log.info(message_78_2);
                const formattedExamples = try formatExamplesForHelp(allocator, commandExamples.?);
                defer allocator.free(formattedExamples);
                // Indent each line by 4 spaces
                var indentedLines: std.ArrayList([]const u8) = .empty;
                defer {
                    for (indentedLines.items) |indentedLine| {
                        allocator.free(indentedLine);
                    }
                    indentedLines.deinit(allocator);
                }
                var lines = std.mem.splitScalar(u8, formattedExamples, '\n');
                while (lines.next()) |line| {
                    const indentedLine = try std.fmt.allocPrint(allocator, "  {s}", .{line});
                    errdefer allocator.free(indentedLine);
                    try indentedLines.append(allocator, indentedLine);
                }
                const indentedExamples = try std.mem.join(allocator, "\n", indentedLines.items);
                defer allocator.free(indentedExamples);
                log.info(indentedExamples);
                log.info("");
            }
        }
    }

    log.info("💡 Tip: Use \"psi <command> --help\" to see detailed help for any specific command.");
    log.info("");
}
