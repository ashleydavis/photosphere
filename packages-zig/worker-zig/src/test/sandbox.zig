//
// A temporary working directory standing in for the app's storage sandbox, with the task context the handlers take.
//
// The handlers reach storage through FileStorage, which resolves relative paths against the process working directory on a
// host and against the app's sandbox root on a device, so the tests run from a temporary directory.
//

const std = @import("std");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const task_queue_zig = @import("ziggy").task_queue;
const temp_dirs = @import("../../../node-api-zig/src/test/temp-dirs.zig");
const ILog = utils.log.ILog;
const test_environment = @import("../../../node-api-zig/src/test/test-environment.zig");
const TaskContext = task_queue_zig.task_context.TaskContext;
const ITaskContext = task_queue_zig.types.ITaskContext;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;

//
// A uuid generator that always gives the same uuid.
//
pub const FixedUuidGenerator = struct {
    // The uuid every call gives.
    uuid: []const u8,

    //
    // Gets the IUuidGenerator interface for this generator.
    //
    pub fn uuidGenerator(self: *FixedUuidGenerator) IUuidGenerator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The functions of the generator.
    //
    const vtable: IUuidGenerator.VTable = .{
        .generate = generate,
    };

    //
    // Gives the uuid.
    //
    fn generate(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror![]const u8 {
        _ = io;
        const self: *FixedUuidGenerator = @ptrCast(@alignCast(ptr));
        return allocator.dupe(u8, self.uuid);
    }
};

//
// Drops a message: the handlers under test send none.
//
fn ignoreMessage(context: ?*anyopaque, _: std.Io, _: std.mem.Allocator, message: std.json.Value) void {
    _ = context;
    _ = message;
}

//
// An allocator that hands out memory from the test's allocator and remembers every block, so the sandbox can give them all back
// when the test ends. A block the test frees itself is forgotten as it is freed, so nothing is freed twice.
//
pub const SandboxAllocator = struct {
    // The allocator the blocks are taken from and given back to.
    child: std.mem.Allocator,

    // Every block handed out and not yet freed.
    blocks: std.ArrayList(Block) = .empty,

    // One block handed out, kept so it can be given back with the size and alignment it was taken with.
    const Block = struct {
        ptr: [*]u8,
        len: usize,
        alignment: std.mem.Alignment,
    };

    //
    // The std allocator interface of this allocator.
    //
    fn allocator(self: *SandboxAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The functions of the allocator.
    //
    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    //
    // Takes a block from the test's allocator and remembers it.
    //
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SandboxAllocator = @ptrCast(@alignCast(ptr));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse {
            return null;
        };
        self.blocks.append(self.child, .{
            .ptr = memory,
            .len = len,
            .alignment = alignment,
        }) catch {
            self.child.rawFree(memory[0..len], alignment, ret_addr);
            return null;
        };
        return memory;
    }

    //
    // Never grows a block in place, so the allocator falls back to taking a new one and freeing the old.
    //
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    //
    // Never moves a block in place, for the same reason as resize.
    //
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    //
    // Gives a block back to the test's allocator and forgets it.
    //
    fn free(ptr: *anyopaque, memory: []u8, _: std.mem.Alignment, ret_addr: usize) void {
        const self: *SandboxAllocator = @ptrCast(@alignCast(ptr));
        for (self.blocks.items, 0..) |block, index| {
            if (block.ptr == memory.ptr) {
                _ = self.blocks.swapRemove(index);
                self.child.rawFree(memory, block.alignment, ret_addr);
                return;
            }
        }
        @panic("The sandbox was asked to free a block it did not hand out.");
    }

    //
    // Gives back every block still handed out, then the list that remembered them.
    //
    fn deinit(self: *SandboxAllocator) void {
        for (self.blocks.items) |block| {
            self.child.rawFree(block.ptr[0..block.len], block.alignment, @returnAddress());
        }
        self.blocks.deinit(self.child);
    }
};

//
// The temporary sandbox. Declare it, call init on it in place, and call deinit when the test is done.
//
pub const Sandbox = struct {
    // Everything the test allocates through the sandbox is given back when the sandbox is deinited.
    tracked: SandboxAllocator,

    // The io the handlers use.
    io: std.Io,

    // The absolute path of the temporary directory.
    tempDir: []const u8,

    // The test's environment, freed when the sandbox is.
    environment: *test_environment.TestEnvironment,

    // The working directory before the test changed it.
    previousCwd: []const u8,

    // The uuid generator of the task context.
    fixedUuidGenerator: FixedUuidGenerator,

    // Deterministic time.
    timestampProvider: TestTimestampProvider,

    // The task context the handlers take.
    taskContext: TaskContext,

    //
    // Makes the temporary directory and changes into it.
    //
    pub fn init(self: *Sandbox) !void {
        self.tracked = .{
            .child = std.testing.allocator,
        };
        self.io = std.testing.io;
        // The environment the storage layer reads its config directory, vault and credentials from.
        self.environment = try test_environment.setupEnvironment(self.io);
        const allocator = self.tracked.allocator();
        self.previousCwd = try std.process.currentPathAlloc(self.io, allocator);
        self.tempDir = try temp_dirs.makeTempDir(allocator, self.io, "worker");
        try std.process.setCurrentPath(self.io, self.tempDir);
        // The config file the handlers read is in the config directory, which is the sandbox for the length of the test.
        try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", self.tempDir);
        self.fixedUuidGenerator = .{
            .uuid = "test-session-id",
        };
        self.timestampProvider = .{};
        self.taskContext = TaskContext.init(self.fixedUuidGenerator.uuidGenerator(), self.timestampProvider.timestampProvider(), "test-session", "test-task", .{
            .context = null,
            .function = ignoreMessage,
        }, 10, try std.fs.path.join(allocator, &.{ self.tempDir, "config.toml" }), try std.fs.path.join(allocator, &.{ self.tempDir, "state.json" }));
    }

    //
    // Changes back to the directory the test started in and removes the temporary one.
    //
    pub fn deinit(self: *Sandbox, log: ILog) void {
        self.environment.deinit(log);
        std.process.setCurrentPath(self.io, self.previousCwd) catch {
            @panic("The working directory could not be put back after a test.");
        };
        temp_dirs.removeTempDir(self.io, self.tempDir);
        // The paths above are among the blocks the sandbox gave out, so they are given back here with everything else.
        self.tracked.deinit();
    }

    //
    // Gets the allocator of the test. It gives back everything allocated through it when the sandbox is deinited.
    //
    pub fn arenaAllocator(self: *Sandbox) std.mem.Allocator {
        return self.tracked.allocator();
    }

    //
    // Gets the ITaskContext of the test.
    //
    pub fn context(self: *Sandbox) ITaskContext {
        return self.taskContext.taskContext();
    }

    //
    // Parses JSON text into a value.
    //
    pub fn json(self: *Sandbox, text: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arenaAllocator(), text, .{});
    }

    //
    // Writes the file at the path, relative to the sandbox, making its directory.
    //
    pub fn writeFile(self: *Sandbox, path: []const u8, text: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |directory| {
            try cwd.createDirPath(self.io, directory);
        }
        try cwd.writeFile(self.io, .{
            .sub_path = path,
            .data = text,
        });
    }
};

//
// Gets the value at the dotted path of an object, or null when any step of it is missing.
//
pub fn at(value: std.json.Value, path: []const u8) ?std.json.Value {
    var current = value;
    var steps = std.mem.splitScalar(u8, path, '.');
    while (steps.next()) |step| {
        if (current != .object) {
            return null;
        }
        current = current.object.get(step) orelse {
            return null;
        };
    }
    return current;
}

//
// Expects the value at the path to be this boolean.
//
pub fn expectBool(expected: bool, value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(expected, found.bool);
}

//
// Expects the value at the path to be this integer.
//
pub fn expectInteger(expected: i64, value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    const actual: i64 = switch (found) {
        .integer => |number| number,
        // A plan keeps a number as the text it was parsed from, which is what the page receives.
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch {
            std.debug.print("Not a whole number at {s}: {s}\n", .{ path, text });
            return error.TestExpectedEqual;
        },
        else => {
            std.debug.print("Not a number at {s}\n", .{path});
            return error.TestExpectedEqual;
        },
    };
    try std.testing.expectEqual(expected, actual);
}

//
// Expects the value at the path to be this string.
//
pub fn expectString(expected: []const u8, value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqualStrings(expected, found.string);
}

//
// Expects the value at the path to be an empty array.
//
pub fn expectEmptyArray(value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(@as(usize, 0), found.array.items.len);
}

//
// Expects the value at the path to be an array of strings holding exactly these.
//
pub fn expectStrings(expected: []const []const u8, value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(expected.len, found.array.items.len);
    for (expected, 0..) |text, index| {
        try std.testing.expectEqualStrings(text, found.array.items[index].string);
    }
}

//
// Expects the values at the key of each object of the array at the path to be exactly these strings (the `type` of each step).
//
pub fn expectKeyStrings(expected: []const []const u8, key: []const u8, value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(expected.len, found.array.items.len);
    for (expected, 0..) |text, index| {
        try std.testing.expectEqualStrings(text, found.array.items[index].object.get(key).?.string);
    }
}

//
// Expects the value at the path to contain the text.
//
pub fn expectContains(needle: []const u8, value: std.json.Value, path: []const u8) !void {
    const found = at(value, path) orelse {
        std.debug.print("Nothing at {s}\n", .{path});
        return error.TestExpectedEqual;
    };
    if (std.mem.indexOf(u8, found.string, needle) == null) {
        std.debug.print("\"{s}\" does not contain \"{s}\"\n", .{ found.string, needle });
        return error.TestExpectedEqual;
    }
}

//
// Expects nothing to be at the path.
//
pub fn expectMissing(value: std.json.Value, path: []const u8) !void {
    try std.testing.expect(at(value, path) == null);
}

//
// Finds the step with the type, so a test can assert on what a task is queued with.
//
pub fn stepData(steps: std.json.Value, stepType: []const u8) ?std.json.Value {
    for (steps.array.items) |step| {
        if (std.mem.eql(u8, step.object.get("type").?.string, stepType)) {
            return step.object.get("data").?;
        }
    }
    return null;
}
