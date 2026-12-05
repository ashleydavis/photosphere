const std = @import("std");
const test_timers = @import("test-timers.zig");
const task_queue_zig = @import("ziggy").task_queue;
const lan_share_network = @import("lan-share-network-zig");
const node_api = @import("node-api-zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const node_utils = @import("node-utils-zig");
const utils = @import("utils-zig");
const thread_messages = @import("../../../utils-zig/src/test/thread-messages.zig");
const receiveShareHandler = node_api.lan_share_worker.receiveShareHandler;
const findReceiverHandler = node_api.lan_share_worker.findReceiverHandler;
const sendPayloadHandler = node_api.lan_share_worker.sendPayloadHandler;
const LanShareReceiver = lan_share_network.lan_share_receiver.LanShareReceiver;
const LanShareSender = lan_share_network.lan_share_sender.LanShareSender;
const IReceiverEndpoint = lan_share_network.lan_share_types.IReceiverEndpoint;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const TaskHandler = @import("ziggy").task_runner.TaskHandler;
const MessageQueue = thread_messages.MessageQueue;
const ThreadAllocator = thread_messages.ThreadAllocator;

//
// Tests of the LAN share handlers. These
// run the real receiver and sender over the loopback interface: a test that needs the other side of a share (a sender for the receiver
// under test, a receiver for the sender under test) starts a real one, and a cancelled task is cancelled through its context.
//
// A test shares nothing with a thread it starts: the thread makes its own allocator, Io, receiver or task context, from copies of
// what it needs given as JSON on its queue of orders, and posts what it found to the test's queue of events.
//

//
// A sample secret payload.
//
fn sampleSecretPayload(allocator: std.mem.Allocator) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "type", .{ .string = "secret" });
    try object.put(allocator, "name", .{ .string = "aws" });
    try object.put(allocator, "secretType", .{ .string = "s3-credentials" });
    try object.put(allocator, "value", .{ .string = "{}" });
    return .{ .object = object };
}

//
// Builds task data holding the pairing code.
//
fn codeData(allocator: std.mem.Allocator, code: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "code", .{ .string = code });
    return .{ .object = object };
}

//
// Builds the send-payload task data.
//
fn sendData(allocator: std.mem.Allocator, payload: std.json.Value, code: []const u8, endpoint: IReceiverEndpoint) !std.json.Value {
    var endpointObject: std.json.ObjectMap = .empty;
    try endpointObject.put(allocator, "address", .{ .string = endpoint.address });
    try endpointObject.put(allocator, "port", .{ .integer = endpoint.port });
    try endpointObject.put(allocator, "certFingerprint", .{ .string = endpoint.certFingerprint });
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "payload", payload);
    try object.put(allocator, "code", .{ .string = code });
    try object.put(allocator, "endpoint", .{ .object = endpointObject });
    return .{ .object = object };
}

//
// The cancel a test posts to a thread it started, which the task that thread runs reads from its queue.
//
const ICancel = struct {
    // The type of message a task reads to find a cancel.
    type: []const u8 = "cancel-tasks",
    // The source of the task to cancel.
    source: []const u8 = "test-source",
};

//
// The handlers a HandlerRun runs.
//
const IHandlerKind = enum {
    receive_share,
    find_receiver,
};

//
// One variable of an environment, as a thread is given it.
//
const IVariable = struct {
    name: []const u8,
    value: []const u8,
};

//
// What a handler's thread is given: the handler, its task data and a copy of the test's environment, which the thread makes its own,
// as a worker is given one: the environment is the calling thread's, and it names the discovery port of the test.
//
const IHandlerOrder = struct {
    handler: IHandlerKind,
    data: std.json.Value,
    environment: []const IVariable,
};

//
// What a handler's thread tells the test once the handler has returned: what it returned, or the name of its error.
//
const IHandlerOutcome = struct {
    result: ?std.json.Value,
    failure: ?[]const u8,
};

//
// Runs a handler on a thread of its own, because the handlers wait for the other side of a share.
//
const HandlerRun = struct {
    // The thread, until the test has waited for it.
    thread: ?std.Thread,

    // The thread's orders: the IHandlerOrder, then the test's cancel, if the test cancels.
    orders: MessageQueue,

    // What the thread tells the test.
    outcomes: MessageQueue,

    //
    // Starts the handler. The run must not move afterwards.
    //
    fn start(self: *HandlerRun, io: std.Io, allocator: std.mem.Allocator, handler: IHandlerKind, data: std.json.Value) !void {
        self.* = .{
            .thread = null,
            .orders = MessageQueue.init(),
            .outcomes = MessageQueue.init(),
        };
        var environment: std.ArrayList(IVariable) = .empty;
        defer environment.deinit(allocator);
        var variables = test_environment.getEnvironment().iterator();
        while (variables.next()) |entry| {
            try environment.append(allocator, .{
                .name = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            });
        }
        try thread_messages.post(&self.orders, io, allocator, IHandlerOrder{
            .handler = handler,
            .data = data,
            .environment = environment.items,
        });
        self.thread = try std.Thread.spawn(.{}, run, .{ &self.orders, &self.outcomes });
    }

    //
    // The thread: makes its own allocator, Io and task context, takes its order, runs the handler and tells the test what it
    // returned.
    //
    fn run(orders: *MessageQueue, outcomes: *MessageQueue) void {
        const console_log = utils.mute_log.MuteLog.init();
        var thread_allocator: ThreadAllocator = .init;
        defer thread_allocator.deinit();
        const allocator = std.testing.allocator;
        var threaded: std.Io.Threaded = .init(thread_allocator.allocator(), .{});
        defer threaded.deinit();
        const io = threaded.io();
        const parsed_order = thread_messages.take(IHandlerOrder, orders, io, allocator) catch |err| {
            std.debug.panic("The handler's thread got no order: {s}", .{@errorName(err)});
        };
        defer parsed_order.deinit();
        const order = parsed_order.value;
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        for (order.environment) |variable| {
            environment.put(variable.name, variable.value) catch @panic("out of memory making the environment");
        }
        node_utils.process_env.setEnvironMap(&environment);
        defer node_utils.process_env.setEnvironMap(null);
        var recording: RecordingTaskContext = undefined;
        recording.init(allocator, null, null) catch @panic("out of memory making the task the handler runs as");
        defer recording.deinit();
        recording.useCancelQueue(orders);
        const handler: TaskHandler = switch (order.handler) {
            .receive_share => receiveShareHandler,
            .find_receiver => findReceiverHandler,
        };
        var outcome: IHandlerOutcome = .{
            .result = null,
            .failure = null,
        };
        var parsed_result: ?std.json.Parsed(std.json.Value) = null;
        defer {
            if (parsed_result) |parsed| {
                parsed.deinit();
            }
        }
        if (handler(recording.services(console_log), test_timers.timers(), io, allocator, recording.context(), order.data)) |result| {
            if (result) |text| {
                defer allocator.free(text);
                parsed_result = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch @panic("the handler's result was not valid JSON");
                outcome.result = parsed_result.?.value;
            }
        }
        else |err| {
            outcome.failure = @errorName(err);
        }
        thread_messages.post(outcomes, io, allocator, outcome) catch @panic("out of memory telling the test what the handler returned");
    }

    //
    // Waits for the handler and returns what it returned. The caller owns the result and must deinit it.
    //
    fn finish(self: *HandlerRun, io: std.Io, allocator: std.mem.Allocator) !std.json.Parsed(IHandlerOutcome) {
        self.thread.?.join();
        self.thread = null;
        const outcome = try thread_messages.take(IHandlerOutcome, &self.outcomes, io, allocator);
        if (outcome.value.failure) |failure| {
            defer outcome.deinit();
            return utils.errors.throwError("The handler failed: {s}", .{failure});
        }
        return outcome;
    }

    //
    // Ends the run.
    //
    fn deinit(self: *HandlerRun, io: std.Io, allocator: std.mem.Allocator) void {
        // A test that fails before it has waited for the handler must not end the run under it: the task is cancelled, which ends a
        // handler waiting for the other side of a share, and the thread is waited for.
        if (self.thread) |thread| {
            thread_messages.post(&self.orders, io, allocator, ICancel{

            }) catch @panic("out of memory cancelling the handler");
            thread.join();
            self.thread = null;
        }
        self.orders.deinit();
        self.outcomes.deinit();
    }
};

//
// What a receiver's thread is given: the discovery port it announces itself to and the pairing code it is started with.
//
const IReceiverOrder = struct {
    discoveryPort: u16,
    code: []const u8,
};

//
// What a receiver's thread tells the test once it has started: the port of its HTTPS server, or the name of the error that stopped
// it starting.
//
const IReceiverStarted = struct {
    httpsPort: u16,
    failure: ?[]const u8,
};

//
// What a receiver's thread tells the test once its receive has ended: the payload it received, or null.
//
const IReceiverFinished = struct {
    payload: ?std.json.Value,
};

//
// A real receiver on a thread of its own, which makes the receiver and runs its receive: the receiver serves connections, and
// announces itself every second, only while it receives. The test cancels it by posting an ICancel, which the thread looks for
// between the receive's slices.
//
const ReceiverRun = struct {
    // The thread, until the test has waited for it.
    thread: ?std.Thread,

    // The thread's orders: the IReceiverOrder, then the test's cancel, if the test cancels.
    orders: MessageQueue,

    // What the thread tells the test.
    events: MessageQueue,

    // The port of the receiver's HTTPS server, as the thread told the test.
    httpsPort: u16,

    //
    // Starts the receiver with the code on its thread and waits for it to have started. The run must not move afterwards.
    //
    fn start(self: *ReceiverRun, io: std.Io, allocator: std.mem.Allocator, code: []const u8) !void {
        self.* = .{
            .thread = null,
            .orders = MessageQueue.init(),
            .events = MessageQueue.init(),
            .httpsPort = 0,
        };
        try thread_messages.post(&self.orders, io, allocator, IReceiverOrder{
            .discoveryPort = try lan_share_network.lan_share_types.discoveryPort(),
            .code = code,
        });
        self.thread = try std.Thread.spawn(.{}, run, .{ &self.orders, &self.events });
        const started = try thread_messages.take(IReceiverStarted, &self.events, io, allocator);
        defer started.deinit();
        if (started.value.failure) |failure| {
            self.thread.?.join();
            self.thread = null;
            return utils.errors.throwError("The receiver did not start: {s}", .{failure});
        }
        self.httpsPort = started.value.httpsPort;
    }

    //
    // The thread: makes its own allocator, Io and receiver, starts it, tells the test its port, receives until a payload, the
    // timeout or the test's cancel, and tells the test what it received.
    //
    fn run(orders: *MessageQueue, events: *MessageQueue) void {
        // The thread's own log, which writes to the console.
        const log = utils.mute_log.MuteLog.init();
        var thread_allocator: ThreadAllocator = .init;
        defer thread_allocator.deinit();
        const allocator = std.testing.allocator;
        var threaded: std.Io.Threaded = .init(thread_allocator.allocator(), .{});
        defer threaded.deinit();
        const io = threaded.io();
        const parsed_order = thread_messages.take(IReceiverOrder, orders, io, allocator) catch |err| {
            std.debug.panic("The receiver's thread got no order: {s}", .{@errorName(err)});
        };
        defer parsed_order.deinit();
        const order = parsed_order.value;
        var receiver = LanShareReceiver.init(order.discoveryPort, io, 60000);
        defer receiver.deinit(thread_allocator.allocator());
        receiver.start(thread_allocator.allocator(), order.code) catch |err| {
            thread_messages.post(events, io, allocator, IReceiverStarted{
                .httpsPort = 0,
                .failure = @errorName(err),
            }) catch @panic("out of memory telling the test the receiver did not start");
            return;
        };
        thread_messages.post(events, io, allocator, IReceiverStarted{
            .httpsPort = receiver.httpsPort,
            .failure = null,
        }) catch @panic("out of memory telling the test the receiver started");
        while (receiver.receiveStep(thread_allocator.allocator(), log)) {
            if (orders.tryTake(io, allocator)) |message| {
                allocator.free(message.text);
                receiver.cancel();
            }
        }
        thread_messages.post(events, io, allocator, IReceiverFinished{
            .payload = receiver.finishReceive(),
        }) catch @panic("out of memory telling the test what the receiver received");
    }

    //
    // Waits for the receive to end and returns what it received. The caller owns the result and must deinit it.
    //
    fn finish(self: *ReceiverRun, io: std.Io, allocator: std.mem.Allocator) !std.json.Parsed(IReceiverFinished) {
        self.thread.?.join();
        self.thread = null;
        return try thread_messages.take(IReceiverFinished, &self.events, io, allocator);
    }

    //
    // Cancels the receive and waits for it, if the test has not already, and ends the run.
    //
    fn stop(self: *ReceiverRun, io: std.Io, allocator: std.mem.Allocator) void {
        if (self.thread) |thread| {
            thread_messages.post(&self.orders, io, allocator, ICancel{

            }) catch @panic("out of memory cancelling the receiver");
            thread.join();
            self.thread = null;
        }
        self.orders.deinit();
        self.events.deinit();
    }
};

//
// What a sender's wait for a receiver returned.
//
const IWaitOutcome = struct {
    // The endpoint the wait returned.
    endpoint: ?IReceiverEndpoint = null,

    // The error the wait returned, if any.
    failure: ?anyerror = null,
};

//
// Finds a receiver that a ReceiverRun has started with a sender that holds the receiver's code. The receiver announces itself every
// second while it receives, so the sender hears it whenever it starts listening.
//
fn freeEndpoint(endpoint: IReceiverEndpoint) void {
    std.testing.allocator.free(endpoint.address);
    std.testing.allocator.free(endpoint.certFingerprint);
}

fn discover(sender: *LanShareSender, io: std.Io) !IReceiverEndpoint {
    var outcome: IWaitOutcome = .{};
    outcome.endpoint = sender.waitForReceiver(io, 60000) catch |err| failed: {
        outcome.failure = err;
        break :failed null;
    };
    try std.testing.expect(outcome.failure == null);
    try std.testing.expect(outcome.endpoint != null);
    return outcome.endpoint.?;
}

//
// The JSON text of a value.
//
fn jsonText(allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

test "receiveShareHandler calls receiver.start with the supplied code and returns the delivered payload" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var payload = try sampleSecretPayload(allocator);
    defer test_environment.freeBuiltContainers(allocator, &payload);
    var run: HandlerRun = undefined;
    var data = try codeData(allocator, "4242");
    defer test_environment.freeBuiltContainers(allocator, &data);
    try run.start(io, allocator, .receive_share, data);
    defer run.deinit(io, allocator);

    // A sender holding the code finds the receiver the handler started and delivers the payload to it. A receiver started
    // with any other code would not be found, so this shows the handler started the receiver with the code it was given.
    var sender = try LanShareSender.init(try lan_share_network.lan_share_types.discoveryPort(), allocator, io, payload, "4242");
    const endpoint = (try sender.waitForReceiver(io, 60000)) orelse {
        return error.ReceiverNotFound;
    };
    defer freeEndpoint(endpoint);
    try std.testing.expect(try sender.send(endpoint));
    const result_parsed = try run.finish(io, allocator);
    defer result_parsed.deinit();
    const result = result_parsed.value.result.?;

    const sentText = try jsonText(allocator, payload);
    defer allocator.free(sentText);
    const receivedText = try jsonText(allocator, result.object.get("payload").?);
    defer allocator.free(receivedText);
    try std.testing.expectEqualStrings(sentText, receivedText);
    try std.testing.expectEqual(false, result.object.get("sawMismatchedSender").?.bool);
    try std.testing.expectEqual(@as(u32, 2), result.object.count());
}

test "receiveShareHandler returns { payload: null } when no payload arrives before the timeout" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    // The clock moves when the receiver waits, so the sixty second timeout takes no real time.
    var virtualTime: virtual_time_io.VirtualTimeIo = undefined;
    virtualTime.init(std.testing.allocator);
    defer virtualTime.deinit();
    const io = virtualTime.io();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    var data = try codeData(allocator, "1111");
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try receiveShareHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.object.get("payload").? == .null);
}

test "receiveShareHandler cancels the receiver when the context reports cancellation and stops watching afterwards" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    // The clock moves when the receiver waits, so the sixty second timeout takes no real time.
    var virtualTime: virtual_time_io.VirtualTimeIo = undefined;
    virtualTime.init(std.testing.allocator);
    defer virtualTime.deinit();
    const io = virtualTime.io();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, 0, null);
    defer context.deinit();

    const started: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    var data = try codeData(allocator, "2222");
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try receiveShareHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;
    const stopped: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);

    try std.testing.expect(result.object.get("payload").? == .null);
    // The handler stopped because it saw the cancellation, well before the sixty second timeout, and nothing looks at the task
    // once it has returned.
    try std.testing.expect(stopped - started < 5 * std.time.ms_per_s);
    try io.sleep(.fromMilliseconds(600), .awake);
    const after_sleep: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    try std.testing.expectEqual(@as(i64, 600 * std.time.ns_per_ms), after_sleep - stopped);
}

test "findReceiverHandler constructs the sender with the code and returns the discovered endpoint" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var run: HandlerRun = undefined;
    var data = try codeData(allocator, "3333");
    defer test_environment.freeBuiltContainers(allocator, &data);
    try run.start(io, allocator, .find_receiver, data);
    defer run.deinit(io, allocator);
    var receiving: ReceiverRun = undefined;

    // The handler's sender hears the receiver's announcement only when it holds the receiver's code.
    try receiving.start(io, allocator, "3333");
    defer receiving.stop(io, allocator);
    const result_parsed = try run.finish(io, allocator);
    defer result_parsed.deinit();
    const result = result_parsed.value.result.?;

    const endpoint = result.object.get("endpoint").?.object;
    try std.testing.expectEqual(@as(i64, receiving.httpsPort), endpoint.get("port").?.integer);
    try std.testing.expect(endpoint.get("address").?.string.len > 0);
    try std.testing.expectEqual(@as(usize, 64), endpoint.get("certFingerprint").?.string.len);
    try std.testing.expectEqual(@as(u32, 3), endpoint.count());
}

test "findReceiverHandler returns { endpoint: null } on timeout" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    // The clock moves when the sender waits, so the sixty second timeout takes no real time.
    var virtualTime: virtual_time_io.VirtualTimeIo = undefined;
    virtualTime.init(std.testing.allocator);
    defer virtualTime.deinit();
    const io = virtualTime.io();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    // No receiver holds this code, so the wait ends only by timing out.
    var data = try codeData(allocator, "4444");
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try findReceiverHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.object.get("endpoint").? == .null);
}

test "findReceiverHandler cancels the sender when the context reports cancellation" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    // The clock moves when the sender waits, so the sixty second timeout takes no real time.
    var virtualTime: virtual_time_io.VirtualTimeIo = undefined;
    virtualTime.init(std.testing.allocator);
    defer virtualTime.deinit();
    const io = virtualTime.io();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, 0, null);
    defer context.deinit();

    // No receiver holds this code, so only the cancellation can end the wait.
    const started: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    var data = try codeData(allocator, "5555");
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try findReceiverHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;
    const stopped: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);

    try std.testing.expect(result.object.get("endpoint").? == .null);
    // The handler stopped because it saw the cancellation, well before the sixty second timeout.
    try std.testing.expect(stopped - started < 5 * std.time.ms_per_s);
}

test "sendPayloadHandler constructs the sender with payload/code, sends to the endpoint, and returns success true" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const payload = try sampleSecretPayload(allocator);
    var receiving: ReceiverRun = undefined;
    try receiving.start(io, allocator, "6666");
    defer receiving.stop(io, allocator);
    var finder = try LanShareSender.init(try lan_share_network.lan_share_types.discoveryPort(), allocator, io, .null, "6666");
    const endpoint = try discover(&finder, io);
    defer freeEndpoint(endpoint);

    var data = try sendData(allocator, payload, "6666", endpoint);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try sendPayloadHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.object.get("success").?.bool);
    // The receiver was given the payload.
    const delivered_parsed = try receiving.finish(io, allocator);
    defer delivered_parsed.deinit();
    const delivered = delivered_parsed.value.payload.?;
    const sentText = try jsonText(allocator, payload);
    defer allocator.free(sentText);
    const deliveredText = try jsonText(allocator, delivered);
    defer allocator.free(deliveredText);
    try std.testing.expectEqualStrings(sentText, deliveredText);
}

test "sendPayloadHandler returns success false when the receiver rejects the payload" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const payload = try sampleSecretPayload(allocator);
    var receiving: ReceiverRun = undefined;
    try receiving.start(io, allocator, "6666");
    defer receiving.stop(io, allocator);
    var finder = try LanShareSender.init(try lan_share_network.lan_share_types.discoveryPort(), allocator, io, .null, "6666");
    const endpoint = try discover(&finder, io);
    defer freeEndpoint(endpoint);

    // The receiver holds 6666 and the task is given 7777, so the receiver's pairing code hash does not match.
    var data = try sendData(allocator, payload, "7777", endpoint);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try sendPayloadHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(!result.object.get("success").?.bool);
}
