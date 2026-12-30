const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const api = @import("api-zig");
const lan_share_network = @import("lan-share-network-zig");
const LanShareReceiver = lan_share_network.lan_share_receiver.LanShareReceiver;
const LanShareSender = lan_share_network.lan_share_sender.LanShareSender;
const IReceiverEndpoint = lan_share_network.lan_share_types.IReceiverEndpoint;
const IReceiveShareTaskData = api.lan_share.IReceiveShareTaskData;
const IReceiveShareTaskResult = api.lan_share.IReceiveShareTaskResult;
const IFindReceiverTaskData = api.lan_share.IFindReceiverTaskData;
const IFindReceiverTaskResult = api.lan_share.IFindReceiverTaskResult;
const ISendPayloadTaskData = api.lan_share.ISendPayloadTaskData;
const ISendPayloadTaskResult = api.lan_share.ISendPayloadTaskResult;

//
// How long a receiver or sender waits (in milliseconds) before giving up.
//
const SHARE_TIMEOUT_MS = 60000;

//
// How often (in milliseconds) the sender's wait looks at the task context for cancellation. The share runs on the task's own thread,
// in slices, and the task looks between them.
//
const CANCEL_POLL_INTERVAL_MS = 250;

//
// "receive-share" background-task handler. Hosts a LAN receiver advertising the
// supplied pairing code and waits for a sender to deliver a payload.
// Returns the delivered payload, or null on timeout or cancellation.
// (Zig: the task data and output are JSON values holding IReceiveShareTaskData and IReceiveShareTaskResult. The
// receiver is deinitialised when the handler returns, which frees the payload it holds, so the payload is copied
// with the task's allocator first.)
//
pub fn receiveShareHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const log = services.log;
    const parsed = try std.json.parseFromValue(IReceiveShareTaskData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    var receiver = LanShareReceiver.init(try lan_share_network.lan_share_types.discoveryPort(), io, SHARE_TIMEOUT_MS);
    defer receiver.deinit(allocator);
    try receiver.start(allocator, data.code);

    // A task cancelled before it began must not wait at all, so the cancel is looked for before the first slice as well as between
    // them.
    services.handleMessages(io, allocator, null);
    if (services.isCancelled()) {
        receiver.cancel();
    }
    // The receive runs in slices, each waiting a short time for a connection (see receiveStep), with a look for cancellation between
    // them. A connection being served is served to its end first.
    while (receiver.receiveStep(allocator, log)) {
        services.handleMessages(io, allocator, null);
        if (services.isCancelled()) {
            receiver.cancel();
        }
    }
    const delivered = receiver.finishReceive();
    var payload: ?std.json.Value = null;
    var payload_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (payload_parsed) |received| received.deinit();
    if (delivered) |value| {
        const text = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(text);
        payload_parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        payload = payload_parsed.?.value;
    }
    const result: IReceiveShareTaskResult = .{
        .payload = payload,
        .sawMismatchedSender = receiver.sawMismatchedSender,
    };
    // The payload is null rather than absent when nothing arrived, which is what the caller reads.
    return try std.json.Stringify.valueAlloc(allocator, result, .{});
}

//
// "find-receiver" background-task handler. Listens for a receiver's UDP broadcast
// for the given share session and returns the discovered endpoint, or null on
// timeout or cancellation.
// (Zig: the task data and output are JSON values holding IFindReceiverTaskData and IFindReceiverTaskResult. The
// sender has no payload to send, which is JSON null.)
//
pub fn findReceiverHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const parsed = try std.json.parseFromValue(IFindReceiverTaskData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    var sender = try LanShareSender.init(try lan_share_network.lan_share_types.discoveryPort(), allocator, io, .null, data.code);

    // The wait runs in slices of CANCEL_POLL_INTERVAL_MS, with a look for cancellation between them. A receiver announces itself
    // every second, so one that announced between two slices is heard at its next announcement.
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + SHARE_TIMEOUT_MS;
    var endpoint: ?IReceiverEndpoint = null;
    defer if (endpoint) |found| {
        allocator.free(found.address);
        allocator.free(found.certFingerprint);
    };
    services.handleMessages(io, allocator, null);
    while (endpoint == null and !services.isCancelled()) {
        const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (remaining <= 0) {
            break;
        }
        endpoint = try sender.waitForReceiver(io, @min(remaining, CANCEL_POLL_INTERVAL_MS));
        services.handleMessages(io, allocator, null);
    }
    const result: IFindReceiverTaskResult = .{
        .endpoint = if (endpoint) |found| .{
            .address = found.address,
            .port = found.port,
            .certFingerprint = found.certFingerprint,
        } else null,
        .sawMismatchedReceiver = sender.sawMismatchedReceiver,
    };
    // The endpoint is null rather than absent when none was found, which is what the caller reads.
    return try std.json.Stringify.valueAlloc(allocator, result, .{});
}

//
// "send-payload" background-task handler. Delivers the given payload to a
// previously discovered receiver over HTTPS and reports whether it was accepted.
// (Zig: the task data and output are JSON values holding ISendPayloadTaskData and ISendPayloadTaskResult. The
// handler is given the context every handler is given, and does not use it.)
//
pub fn sendPayloadHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = services;
    _ = context;
    const parsed = try std.json.parseFromValue(ISendPayloadTaskData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    var sender = try LanShareSender.init(try lan_share_network.lan_share_types.discoveryPort(), allocator, io, data.payload, data.code);
    const endpoint: IReceiverEndpoint = .{
        .address = data.endpoint.address,
        .port = data.endpoint.port,
        .certFingerprint = data.endpoint.certFingerprint,
    };
    const success = try sender.send(endpoint);
    const result: ISendPayloadTaskResult = .{
        .success = success,
    };
    return try std.json.Stringify.valueAlloc(allocator, result, .{ .emit_null_optional_fields = false });
}
