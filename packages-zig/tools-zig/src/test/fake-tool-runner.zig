const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const node_utils = @import("node-utils-zig");

const in_process_tools = node_utils.in_process_tools;

//
// A tool the fake runner answers for, and what it prints.
//
pub const IFakeTool = struct {
    // The tool's name: `magick`, `ffmpeg` or `ffprobe`.
    name: []const u8,

    // What the tool prints, whatever it is asked.
    output: []const u8,
};

//
// A runner that stands in for the tools built into the program, for the tests that need a tool to print a given text or to
// fail. It answers for every tool runTool calls it for: a tool it was given prints its output and ends with exit code 0, and any
// other tool ends with exit code 1 and prints nothing, as a tool that does not run does. It records the arguments of the last call to each tool.
//
pub const FakeToolRunner = struct {
    // Owns the recorded arguments. Must outlive the runner.
    allocator: std.mem.Allocator,

    // The tools that run, and what each prints.
    tools: []const IFakeTool,

    // The arguments of the last call to each tool, joined with a space, by the tool's name.
    lastArguments: std.StringArrayHashMapUnmanaged([]const u8),

    // The arguments of every call, in the order they were made, each joined with a space and led by the tool's name.
    calls: std.ArrayListUnmanaged([]const u8),

    //
    // Makes a runner for the tools. A tool not in the list fails.
    //
    pub fn init(allocator: std.mem.Allocator, tools: []const IFakeTool) FakeToolRunner {
        return .{
            .allocator = allocator,
            .tools = tools,
            .lastArguments = .empty,
            .calls = .empty,
        };
    }

    //
    // The runner runTool calls. It points at this, so this must not move while the runner is used.
    //
    pub fn runner(self: *FakeToolRunner) in_process_tools.InProcessRunner {
        return .{
            .context = self,
            .run = run,
        };
    }

    //
    // Frees the recorded calls and arguments.
    //
    pub fn deinit(self: *FakeToolRunner) void {
        var entryIterator = self.lastArguments.iterator();
        while (entryIterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.lastArguments.deinit(self.allocator);
        for (self.calls.items) |call| {
            self.allocator.free(call);
        }
        self.calls.deinit(self.allocator);
    }

    //
    // The arguments of the last call to the tool, joined with a space. Fails the test when the tool was never called.
    //
    pub fn argumentsOf(self: *FakeToolRunner, tool: []const u8) ![]const u8 {
        return self.lastArguments.get(tool) orelse {
            std.debug.print("The fake {s} was never called.\n", .{tool});
            return error.TestUnexpectedResult;
        };
    }

    //
    // Records the arguments and prints the tool's output, or fails for a tool the runner was not given.
    //
    fn run(context: ?*anyopaque, _: std.Io, _: ILog, allocator: std.mem.Allocator, tool: []const u8, arguments: []const []const u8) anyerror!in_process_tools.ToolOutput {
        const self: *FakeToolRunner = @ptrCast(@alignCast(context.?));
        const joined = try std.mem.join(self.allocator, " ", arguments);
        const ownedTool = try self.allocator.dupe(u8, tool);
        const entry = try self.lastArguments.getOrPut(self.allocator, ownedTool);
        if (entry.found_existing) {
            self.allocator.free(ownedTool);
            self.allocator.free(entry.value_ptr.*);
        }
        else {
            entry.key_ptr.* = ownedTool;
        }
        entry.value_ptr.* = joined;
        try self.calls.append(self.allocator, try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ tool, joined }));
        for (self.tools) |fakeTool| {
            if (std.mem.eql(u8, fakeTool.name, tool)) {
                return .{
                    .exit_code = 0,
                    .output = try allocator.dupe(u8, fakeTool.output),
                };
            }
        }
        return .{
            .exit_code = 1,
            .output = "",
        };
    }
};
