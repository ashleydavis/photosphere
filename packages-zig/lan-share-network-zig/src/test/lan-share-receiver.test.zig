const std = @import("std");
const utils = @import("utils-zig");
const lan_share = @import("lan-share-network-zig");
const pairing_code = @import("pairing-code.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");

const LanShareReceiver = lan_share.lan_share_receiver.LanShareReceiver;
const https = lan_share.https;
const socket = lan_share.socket;
const sha256Hex = lan_share.lan_share_sender.sha256Hex;
const ReceiveThread = @import("receive-thread.zig").ReceiveThread;

//
// Makes one HTTPS request to the receiver on this machine, without verifying its certificate.
//
fn requestReceiver(allocator: std.mem.Allocator, receiver: *const LanShareReceiver, method: []const u8, path: []const u8, body: ?[]const u8) !https.IResponse {
    const connection = try https.Connection.connect(allocator, .{ .address = .{ 127, 0, 0, 1 }, .port = receiver.httpsPort });
    defer connection.close();
    return https.request(allocator, connection, "127.0.0.1", method, path, body);
}


test "cancel resolves receive with null" {
    const log = utils.mute_log.MuteLog.init();
    const discoveryPort = try lan_share.socket.freeUdpPort();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 60000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, try pairing_code.pairingCode());

    const startedAt = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    receiver.cancel();

    const result = try receiver.receive(std.testing.allocator, log);
    try std.testing.expect(result == null);

    // A cancel ends the receive at once. Failing here means cancel did not end the receive and it waited out its
    // 60 second timeout instead.
    try std.testing.expect(std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - startedAt < 5000);
}

test "receive times out and returns null" {
    const log = utils.mute_log.MuteLog.init();
    const discoveryPort = try lan_share.socket.freeUdpPort();
    // The receiver's wait for its timeout is a wait on the Io it is given, so a virtual clock ends it at once.
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.init(std.testing.allocator);
    defer virtual_time.deinit();
    const io = virtual_time.io();

    var receiver = LanShareReceiver.init(discoveryPort, io, 500); // 500ms timeout
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, try pairing_code.pairingCode());

    const startedAt = std.Io.Clock.awake.now(io).toMilliseconds();
    const result = try receiver.receive(std.testing.allocator, log);
    try std.testing.expect(result == null);

    // The 10 second limit for the receive to end.
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - startedAt < 10000);

    // The receiver waited out its timeout: the virtual clock moved at least that far.
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - startedAt >= 500);
}

test "GET /pairing-code-hash returns hash of the provided code" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const response = try requestReceiver(allocator, &receiver, "GET", "/pairing-code-hash", null);
    defer allocator.free(response.body);

    const expected = sha256Hex(code);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&expected, parsed.value.object.get("codeHash").?.string);

    _ = try receiving.cancelAndFinish();
}

test "accepts payload with correct code hash" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const codeHash = sha256Hex(code);
    const body = try utils.json.stringify(allocator, .{
        .codeHash = &codeHash,
        .payload = .{
            .message = "hello",
        },
    });
    defer allocator.free(body);

    const response = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
    defer allocator.free(response.body);
    try std.testing.expectEqual(@as(u16, 200), response.statusCode);
    try std.testing.expectEqualStrings("{\"success\":true}", response.body);

    const result = try receiving.finish();
    try std.testing.expectEqualStrings("hello", result.?.object.get("message").?.string);
    try std.testing.expectEqual(@as(usize, 1), result.?.object.count());
}

test "rejects payload with wrong code hash" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, try pairing_code.pairingCode());
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const wrongCodeHash = sha256Hex("0000");
    const body = try utils.json.stringify(allocator, .{
        .codeHash = &wrongCodeHash,
        .payload = .{
            .message = "bad",
        },
    });
    defer allocator.free(body);

    const response = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
    defer allocator.free(response.body);
    try std.testing.expectEqual(@as(u16, 403), response.statusCode);

    const result = try receiving.cancelAndFinish();
    try std.testing.expect(result == null);
}

test "aborts and returns 429 after exceeding the request budget" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, try pairing_code.pairingCode());
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const wrongCodeHash = sha256Hex("0000");
    // An empty struct literal would serialise as an array, so the empty payload object is given as text.
    const body = try utils.json.stringify(allocator, .{
        .codeHash = &wrongCodeHash,
        .payload = utils.json.Raw{ .text = "{}" },
    });
    defer allocator.free(body);

    // Send MAX_REQUESTS+1 (6) requests: the 6th triggers the abort (count > 5).
    var lastResponse: https.IResponse = undefined;
    var lastBody: ?[]const u8 = null;
    defer {
        if (lastBody) |receivedBody| {
            allocator.free(receivedBody);
        }
    }
    for (0..6) |_| {
        lastResponse = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
        if (lastBody) |receivedBody| {
            allocator.free(receivedBody);
        }
        lastBody = lastResponse.body;
    }

    // The 6th request should have triggered a 429 and abort.
    try std.testing.expectEqual(@as(u16, 429), lastResponse.statusCode);
    try std.testing.expectEqualStrings("{\"error\":\"Too many requests\"}", lastResponse.body);

    const result = try receiving.finish();
    try std.testing.expect(result == null);
}

test "does not abort when request count stays within budget" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    // GET /pairing-code-hash (request 1)
    const hashResponse = try requestReceiver(allocator, &receiver, "GET", "/pairing-code-hash", null);
    defer allocator.free(hashResponse.body);
    try std.testing.expectEqual(@as(u16, 200), hashResponse.statusCode);

    // POST /share-payload with correct hash (request 2)
    const codeHash = sha256Hex(code);
    const body = try utils.json.stringify(allocator, .{
        .codeHash = &codeHash,
        .payload = .{
            .message = "ok",
        },
    });
    defer allocator.free(body);
    const payloadResponse = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
    defer allocator.free(payloadResponse.body);
    try std.testing.expectEqual(@as(u16, 200), payloadResponse.statusCode);

    const result = try receiving.finish();
    try std.testing.expectEqualStrings("ok", result.?.object.get("message").?.string);
}

//
// The certificate tests below cover the ASN.1 builder directly, where the round trip only has the certificate
// checked by the TLS stack.
//

test "encodeAsn1Oid encodes sha256WithRSAEncryption" {
    const encoded = try lan_share.lan_share_receiver.encodeAsn1Oid(std.testing.allocator, &.{ 1, 2, 840, 113549, 1, 1, 11 });
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b }, encoded);
}

test "encodeAsn1Length uses the long form from 128 bytes" {
    const allocator = std.testing.allocator;
    const short = try lan_share.lan_share_receiver.encodeAsn1Length(allocator, 127);
    defer allocator.free(short);
    try std.testing.expectEqualSlices(u8, &.{0x7f}, short);
    const medium = try lan_share.lan_share_receiver.encodeAsn1Length(allocator, 128);
    defer allocator.free(medium);
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x80 }, medium);
    const long = try lan_share.lan_share_receiver.encodeAsn1Length(allocator, 300);
    defer allocator.free(long);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x01, 0x2c }, long);
}

test "encodeAsn1Integer adds a leading zero when the high bit is set" {
    const allocator = std.testing.allocator;
    const small = try lan_share.lan_share_receiver.encodeAsn1Integer(allocator, &.{2});
    defer allocator.free(small);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x01, 0x02 }, small);
    const highBit = try lan_share.lan_share_receiver.encodeAsn1Integer(allocator, &.{0x80});
    defer allocator.free(highBit);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x02, 0x00, 0x80 }, highBit);
}

test "encodeAsn1UtcTime writes YYMMDDHHMMSSZ in UTC" {
    // 2026-09-28T04:05:06Z
    const encoded = try lan_share.lan_share_receiver.encodeAsn1UtcTime(std.testing.allocator, 1790568306);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0x17, 0x0d }, encoded[0..2]);
    try std.testing.expectEqualStrings("260928040506Z", encoded[2..]);
}

test "generateSelfSignedCert makes a certificate the HTTPS server loads, with the SHA-256 of its DER as fingerprint" {
    const allocator = std.testing.allocator;
    const selfSigned = try lan_share.lan_share_receiver.generateSelfSignedCert(allocator, std.testing.io);
    defer allocator.free(selfSigned.cert);
    defer allocator.free(selfSigned.key);
    defer allocator.free(selfSigned.fingerprint);

    try std.testing.expect(std.mem.startsWith(u8, selfSigned.cert, "-----BEGIN CERTIFICATE-----\n"));
    try std.testing.expect(std.mem.endsWith(u8, selfSigned.cert, "\n-----END CERTIFICATE-----\n"));
    const der = try lan_share.lan_share_receiver.extractDerFromPem(allocator, selfSigned.cert);
    defer allocator.free(der);
    const fingerprint = sha256Hex(der);
    try std.testing.expectEqualStrings(&fingerprint, selfSigned.fingerprint);

    var context = try https.ServerContext.init(selfSigned.cert, selfSigned.key);
    context.deinit();
}

test "a payload with a repeated key is read with its last value" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const codeHash = sha256Hex(code);
    // Hand-written because the point of the test is the duplicate keys, which a serialiser cannot produce.
    const body = try std.mem.concat(allocator, u8, &.{ "{\"codeHash\":\"wrong\",\"codeHash\":\"", &codeHash, "\",\"payload\":{\"message\":\"first\",\"message\":\"second\"}}" });
    defer allocator.free(body);

    const response = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
    defer allocator.free(response.body);
    try std.testing.expectEqual(@as(u16, 200), response.statusCode);

    const result = try receiving.finish();
    try std.testing.expectEqualStrings("second", result.?.object.get("message").?.string);
}

test "answers a body that is not JSON with 400 and a path it does not serve with 404, and keeps waiting" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const invalid = try requestReceiver(allocator, &receiver, "POST", "/share-payload", "{not json");
    defer allocator.free(invalid.body);
    try std.testing.expectEqual(@as(u16, 400), invalid.statusCode);
    try std.testing.expectEqualStrings("{\"error\":\"Invalid JSON\"}", invalid.body);
    const missing = try requestReceiver(allocator, &receiver, "GET", "/elsewhere", null);
    defer allocator.free(missing.body);
    try std.testing.expectEqual(@as(u16, 404), missing.statusCode);
    try std.testing.expectEqualStrings("{\"error\":\"Not found\"}", missing.body);

    // The receiver still takes the payload that follows.
    const codeHash = sha256Hex(code);
    const body = try utils.json.stringify(allocator, .{
        .codeHash = &codeHash,
        .payload = "after",
    });
    defer allocator.free(body);
    const afterResponse = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
    defer allocator.free(afterResponse.body);
    try std.testing.expectEqual(@as(u16, 200), afterResponse.statusCode);
    try std.testing.expectEqualStrings("after", (try receiving.finish()).?.string);
}

//
// Posts a payload written as JSON text with the right code hash, and returns what the receiver received.
//
fn receivePayloadText(discoveryPort: u16, allocator: std.mem.Allocator, payloadText: []const u8) !?std.json.Parsed(std.json.Value) {
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 10000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();
    const codeHash = sha256Hex(code);
    // The payload text goes in verbatim (numbers written as fractions or too long for an integer must not be re-serialised).
    const body = try utils.json.stringify(allocator, .{
        .codeHash = &codeHash,
        .payload = utils.json.Raw{ .text = payloadText },
    });
    defer allocator.free(body);
    const response = try requestReceiver(allocator, &receiver, "POST", "/share-payload", body);
    defer allocator.free(response.body);
    try std.testing.expectEqual(@as(u16, 200), response.statusCode);
    // The payload belongs to the receiver, which is freed on the way out, so the caller is given a copy in its allocator.
    const received = (try receiving.finish()) orelse return null;
    const text = try std.json.Stringify.valueAlloc(allocator, received, .{});
    defer allocator.free(text);
    return try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

test "a payload that is zero written as a fraction is falsy, and a number too long for an integer is not" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const zero = try receivePayloadText(discoveryPort, allocator, "0.0");
    defer {
        if (zero) |parsed| {
            parsed.deinit();
        }
    }
    try std.testing.expect(zero == null);
    const fraction = try receivePayloadText(discoveryPort, allocator, "1.5");
    defer {
        if (fraction) |parsed| {
            parsed.deinit();
        }
    }
    try std.testing.expectEqual(@as(f64, 1.5), fraction.?.value.float);
    const long = try receivePayloadText(discoveryPort, allocator, "123456789012345678901234567890");
    defer {
        if (long) |parsed| {
            parsed.deinit();
        }
    }
    try std.testing.expectEqualStrings("123456789012345678901234567890", long.?.value.number_string);
}

test "a connection kept alive is served request after request, those sent together too, until it sits idle" {
    const discoveryPort = try lan_share.socket.freeUdpPort();
    const allocator = std.testing.allocator;
    const code = try pairing_code.pairingCode();
    var receiver = LanShareReceiver.init(discoveryPort, std.testing.io, 30000);
    defer receiver.deinit(std.testing.allocator);
    try receiver.start(std.testing.allocator, code);
    var receiving: ReceiveThread = .{ .receiver = &receiver };
    try receiving.start();
    defer receiving.stop();

    const connection = try https.Connection.connect(allocator, .{ .address = .{ 127, 0, 0, 1 }, .port = receiver.httpsPort });
    defer connection.close();

    // Two requests in one write: the second is already read when the first has been answered.
    try connection.writer.writeAll("GET /pairing-code-hash HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\nGET /pairing-code-hash HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try connection.writer.flush();
    const expected = sha256Hex(code);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(allocator);
    while (std.mem.count(u8, received.items, &expected) < 2) {
        try connection.reader.fillMore();
        try received.appendSlice(allocator, connection.reader.buffered());
        connection.reader.tossBuffered();
    }
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, received.items, "HTTP/1.1 200 OK"));

    // Left idle, the connection is closed by the receiver after five seconds.
    const idleSince = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try std.testing.expectError(error.EndOfStream, connection.reader.fillMore());
    try std.testing.expect(std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - idleSince >= 4000);

    _ = try receiving.cancelAndFinish();
}
