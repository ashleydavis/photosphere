const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const encryption = @import("encryption-zig");
const lan_share_types = @import("lan-share-types.zig");
const lan_share_sender = @import("lan-share-sender.zig");
const socket = @import("socket.zig");
const https = @import("https.zig");
const json = @import("ziggy").json;

//
// Names used from other files.
//
const IPairingCodeHashResponse = lan_share_types.IPairingCodeHashResponse;
const IErrorResponse = lan_share_types.IErrorResponse;
const ISuccessResponse = lan_share_types.ISuccessResponse;
const generateKeyPairSync = encryption.node_crypto.generateKeyPairSync;
const createSign = encryption.node_crypto.createSign;
const sha256Hex = lan_share_sender.sha256Hex;
const errors = utils.errors;

//
// Maximum number of incoming requests before the receiver aborts (covers both endpoints).
// A legitimate share requires exactly one GET /pairing-code-hash and one POST /share-payload.
//
const MAX_REQUESTS = 5;

//
// Interval in milliseconds between UDP broadcast announcements.
//
const BROADCAST_INTERVAL_MS = 1000;

//
// How long the receiver waits at a time before checking whether the receive has finished.
//
const POLL_INTERVAL_MS: i32 = 100;

//
// How long a connection may sit idle between requests before it is closed.
//
const KEEP_ALIVE_TIMEOUT_MS: i64 = 5000;

//
// Generates a self-signed TLS certificate and private key at runtime.
// Returns the PEM-encoded certificate, private key, and SHA-256 fingerprint.
//
pub const ISelfSignedCert = struct {
    // PEM-encoded certificate.
    cert: []const u8,

    // PEM-encoded private key.
    key: []const u8,

    // SHA-256 fingerprint of the certificate in hex.
    fingerprint: []const u8,
};

//
// Creates a self-signed TLS certificate for the HTTPS server.
//
pub fn generateSelfSignedCert(allocator: std.mem.Allocator, io: std.Io) !ISelfSignedCert {
    const keyPair = try generateKeyPairSync(allocator, io, 2048);
    defer allocator.free(keyPair.publicKey);
    defer allocator.free(keyPair.privateKey);

    // The certificate is built with a small inline ASN.1 builder.
    const cert = try buildSelfSignedCert(allocator, io, keyPair.publicKey, keyPair.privateKey);
    defer allocator.free(cert);

    const der = try extractDerFromPem(allocator, cert);
    defer allocator.free(der);
    const fingerprint = sha256Hex(der);

    const owned_cert = try allocator.dupe(u8, cert);
    errdefer allocator.free(owned_cert);
    const owned_key = try allocator.dupe(u8, keyPair.privateKey);
    errdefer allocator.free(owned_key);

    return .{
        .cert = owned_cert,
        .key = owned_key,
        .fingerprint = try allocator.dupe(u8, &fingerprint),
    };
}

//
// Extracts the raw DER bytes from a PEM-encoded string.
//
pub fn extractDerFromPem(allocator: std.mem.Allocator, pem: []const u8) ![]u8 {
    var base64: std.ArrayList(u8) = .empty;
    defer base64.deinit(allocator);
    var lines = std.mem.splitScalar(u8, pem, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "-----BEGIN ") or std.mem.startsWith(u8, line, "-----END ")) {
            continue;
        }
        for (line) |character| {
            if (!std.ascii.isWhitespace(character)) {
                try base64.append(allocator, character);
            }
        }
    }
    const decoder = std.base64.standard.Decoder;
    const der = try allocator.alloc(u8, try decoder.calcSizeForSlice(base64.items));
    try decoder.decode(der, base64.items);
    return der;
}

//
// Builds a minimal self-signed X.509 v3 certificate.
// This avoids any external dependency for certificate generation.
//
pub fn buildSelfSignedCert(allocator: std.mem.Allocator, io: std.Io, publicKeyPem: []const u8, privateKeyPem: []const u8) ![]const u8 {
    const publicKeyDer = try extractDerFromPem(allocator, publicKeyPem);
    defer allocator.free(publicKeyDer);
    const nowSeconds = @divFloor(std.Io.Clock.real.now(io).toMilliseconds(), 1000);
    const notBefore = try encodeAsn1UtcTime(allocator, nowSeconds);
    defer allocator.free(notBefore);
    const notAfter = try encodeAsn1UtcTime(allocator, nowSeconds + 24 * 60 * 60); // 1 day validity
    defer allocator.free(notAfter);

    // Build TBSCertificate
    const serialNumber = try encodeAsn1Integer(allocator, &.{1});
    defer allocator.free(serialNumber);
    const signatureOid = try encodeAsn1Oid(allocator, &.{ 1, 2, 840, 113549, 1, 1, 11 }); // sha256WithRSAEncryption
    defer allocator.free(signatureOid);
    const signatureAlgorithm = try encodeAsn1Sequence(allocator, &.{ signatureOid, encodeAsn1Null() });
    defer allocator.free(signatureAlgorithm);

    const commonNameOid = try encodeAsn1Oid(allocator, &.{ 2, 5, 4, 3 });
    defer allocator.free(commonNameOid);
    const commonName = try encodeAsn1Utf8String(allocator, "Photosphere LAN Share");
    defer allocator.free(commonName);
    const commonNameAttribute = try encodeAsn1Sequence(allocator, &.{ commonNameOid, commonName });
    defer allocator.free(commonNameAttribute);
    const issuerSet = try encodeAsn1Set(allocator, &.{commonNameAttribute});
    defer allocator.free(issuerSet);
    const issuer = try encodeAsn1Sequence(allocator, &.{issuerSet});
    defer allocator.free(issuer);

    const validity = try encodeAsn1Sequence(allocator, &.{ notBefore, notAfter });
    defer allocator.free(validity);

    // version [0] EXPLICIT INTEGER 2 (v3)
    const versionInteger = try encodeAsn1Integer(allocator, &.{2});
    defer allocator.free(versionInteger);
    const version = try encodeAsn1Explicit(allocator, 0, versionInteger);
    defer allocator.free(version);

    const tbsCertificate = try encodeAsn1Sequence(allocator, &.{
        version,
        serialNumber,
        signatureAlgorithm,
        issuer,
        validity,
        issuer, // self-signed: subject = issuer
        publicKeyDer, // SubjectPublicKeyInfo (already a SEQUENCE)
    });
    defer allocator.free(tbsCertificate);

    // Sign the TBSCertificate
    var signer = try createSign(allocator, "SHA256");
    defer signer.data.deinit(allocator);
    try signer.update(tbsCertificate);
    const signature = try signer.sign(allocator, privateKeyPem);
    defer allocator.free(signature);

    // Build the full Certificate
    const signatureBitString = try encodeAsn1BitString(allocator, signature);
    defer allocator.free(signatureBitString);
    const certificate = try encodeAsn1Sequence(allocator, &.{
        tbsCertificate,
        signatureAlgorithm,
        signatureBitString,
    });
    defer allocator.free(certificate);

    // PEM-encode
    const encoder = std.base64.standard.Encoder;
    const base64Cert = try allocator.alloc(u8, encoder.calcSize(certificate.len));
    defer allocator.free(base64Cert);
    _ = encoder.encode(base64Cert, certificate);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var offset: usize = 0;
    while (offset < base64Cert.len) {
        try lines.append(allocator, base64Cert[offset..@min(offset + 64, base64Cert.len)]);
        offset += 64;
    }
    const joined = try std.mem.join(allocator, "\n", lines.items);
    defer allocator.free(joined);
    return std.fmt.allocPrint(allocator, "-----BEGIN CERTIFICATE-----\n{s}\n-----END CERTIFICATE-----\n", .{joined});
}

//
// ASN.1 DER encoding helpers.
//

//
// Encodes a DER length.
//
pub fn encodeAsn1Length(allocator: std.mem.Allocator, length: usize) ![]u8 {
    if (length < 0x80) {
        return allocator.dupe(u8, &.{@intCast(length)});
    }
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    var remaining = length;
    while (remaining > 0) {
        try bytes.insert(allocator, 0, @intCast(remaining & 0xff));
        remaining >>= 8;
    }
    try bytes.insert(allocator, 0, @intCast(0x80 | bytes.items.len));
    // (The caller frees what it is given, so it has to be an allocation whose length is exactly the bytes: a list's items are
    // usually a slice of a larger allocation, and freeing one of those is an invalid free.)
    return bytes.toOwnedSlice(allocator);
}

//
// Encodes a tag, its length and its content.
//
pub fn encodeAsn1Tag(allocator: std.mem.Allocator, tag: u8, content: []const u8) ![]u8 {
    const length = try encodeAsn1Length(allocator, content.len);
    defer allocator.free(length);
    return std.mem.concat(allocator, u8, &.{ &.{tag}, length, content });
}

//
// Encodes a SEQUENCE of already encoded items.
//
pub fn encodeAsn1Sequence(allocator: std.mem.Allocator, items: []const []const u8) ![]u8 {
    const content = try std.mem.concat(allocator, u8, items);
    defer allocator.free(content);
    return encodeAsn1Tag(allocator, 0x30, content);
}

//
// Encodes a SET of already encoded items.
//
pub fn encodeAsn1Set(allocator: std.mem.Allocator, items: []const []const u8) ![]u8 {
    const content = try std.mem.concat(allocator, u8, items);
    defer allocator.free(content);
    return encodeAsn1Tag(allocator, 0x31, content);
}

//
// Encodes an INTEGER from its big-endian bytes.
//
pub fn encodeAsn1Integer(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    // Ensure leading zero if high bit is set
    if (value[0] & 0x80 != 0) {
        const content = try std.mem.concat(allocator, u8, &.{ &.{0}, value });
        defer allocator.free(content);
        return encodeAsn1Tag(allocator, 0x02, content);
    }
    return encodeAsn1Tag(allocator, 0x02, value);
}

//
// Encodes a BIT STRING.
//
pub fn encodeAsn1BitString(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    // Prepend unused-bits byte (0)
    const content = try std.mem.concat(allocator, u8, &.{ &.{0}, data });
    defer allocator.free(content);
    return encodeAsn1Tag(allocator, 0x03, content);
}

//
// Encodes NULL.
//
pub fn encodeAsn1Null() []const u8 {
    return &.{ 0x05, 0x00 };
}

//
// Encodes an OBJECT IDENTIFIER from its components.
//
pub fn encodeAsn1Oid(allocator: std.mem.Allocator, components: []const u32) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    // First two components are encoded as 40 * c0 + c1
    try bytes.append(allocator, @intCast(40 * components[0] + components[1]));
    for (components[2..]) |component| {
        if (component < 128) {
            try bytes.append(allocator, @intCast(component));
        }
        else {
            var encodedBytes: std.ArrayList(u8) = .empty;
            defer encodedBytes.deinit(allocator);
            var remaining = component;
            try encodedBytes.insert(allocator, 0, @intCast(remaining & 0x7f));
            remaining >>= 7;
            while (remaining > 0) {
                try encodedBytes.insert(allocator, 0, @intCast((remaining & 0x7f) | 0x80));
                remaining >>= 7;
            }
            try bytes.appendSlice(allocator, encodedBytes.items);
        }
    }
    return encodeAsn1Tag(allocator, 0x06, bytes.items);
}

//
// Encodes a UTF8String.
//
pub fn encodeAsn1Utf8String(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    return encodeAsn1Tag(allocator, 0x0c, value);
}

//
// Encodes a UTCTime (YYMMDDHHMMSSZ) from seconds since the Unix epoch.
//
pub fn encodeAsn1UtcTime(allocator: std.mem.Allocator, epochSeconds: i64) ![]u8 {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(epochSeconds) };
    const yearAndDay = seconds.getEpochDay().calculateYearDay();
    const monthAndDay = yearAndDay.calculateMonthDay();
    const daySeconds = seconds.getDaySeconds();
    const timeStr = try std.fmt.allocPrint(allocator, "{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
        yearAndDay.year % 100,
        monthAndDay.month.numeric(),
        monthAndDay.day_index + 1,
        daySeconds.getHoursIntoDay(),
        daySeconds.getMinutesIntoHour(),
        daySeconds.getSecondsIntoMinute(),
    });
    defer allocator.free(timeStr);
    return encodeAsn1Tag(allocator, 0x17, timeStr);
}

//
// Encodes a context-specific EXPLICIT tag around already encoded content.
//
pub fn encodeAsn1Explicit(allocator: std.mem.Allocator, tagNumber: u8, content: []const u8) ![]u8 {
    const tag = 0xa0 | tagNumber;
    return encodeAsn1Tag(allocator, tag, content);
}

//
// Hosts an HTTPS server on the LAN and broadcasts availability via UDP.
// Accepts a single payload delivery from a sender after pairing code verification.
//
// Everything runs on the thread that calls receive, which serves one connection at a time. It waits for a connection with the broadcast
// interval as its timeout, and broadcasts each time the timeout passes. Call deinit once finished with the receiver.
//
pub const LanShareReceiver = struct {
    // The Io the receiver sleeps and waits with.
    io: std.Io,

    // Timeout in milliseconds before the receiver gives up waiting.
    timeoutMs: i64,

    // The pairing code (null until start).
    code: ?[]const u8,

    // SHA-256 hash of the pairing code, for comparison.
    codeHash: [64]u8,

    // The TLS settings of the HTTPS server (null until start).
    serverContext: ?https.ServerContext,

    // The HTTPS server's listening socket (null until start).
    httpsServer: ?socket.Handle,

    // The port the HTTPS server listens on (`httpsServer.address().port`).
    httpsPort: u16,

    // The UDP port the receiver announces itself to.
    discoveryPort: u16,

    // The UDP socket for broadcasting availability.
    udpSocket: ?socket.Handle,

    // The announcement the receiver broadcasts (null until start).
    announcement: ?[]const u8,

    // When the announcement is next broadcast, in milliseconds on the awake clock.
    nextBroadcastAt: i64,

    // When the receive gives up, in milliseconds on the awake clock (null until the receive begins).
    deadline: ?i64,

    // Total number of incoming requests so far (across all endpoints).
    requestCount: u32,

    // The delivered payload, with the parse that owns it, set before isDone.
    payload: ?std.json.Parsed(std.json.Value),

    // Whether a sender looking for a different pairing code heard this receiver. Read once the receive has ended, so that
    // a receive that ends with no payload can say the code was wrong rather than that nobody connected.
    sawMismatchedSender: bool,

    // Whether the receiver has been cancelled or completed.
    isDone: std.atomic.Value(bool),

    // Set by the first call of complete, which is the one that counts.
    isCompleting: std.atomic.Value(bool),

    // Whether the sockets have been shut down.
    isShutDown: bool,

    //
    // Creates the receiver (`new LanShareReceiver(timeoutMs)`).
    //
    pub fn init(discoveryPort: u16, io: std.Io, timeoutMs: i64) LanShareReceiver {
        return .{
            .discoveryPort = discoveryPort,
            .io = io,
            .timeoutMs = timeoutMs,
            .code = null,
            .codeHash = undefined,
            .serverContext = null,
            .httpsServer = null,
            .httpsPort = 0,
            .udpSocket = null,
            .announcement = null,
            .nextBroadcastAt = 0,
            .deadline = null,
            .requestCount = 0,
            .payload = null,
            .sawMismatchedSender = false,
            .isDone = .init(false),
            .isCompleting = .init(false),
            .isShutDown = false,
        };
    }

    //
    // Shuts the receiver down (if receive has not already) and frees what it allocated, including the payload.
    //
    pub fn deinit(self: *LanShareReceiver, allocator: std.mem.Allocator) void {
        self.complete(null);
        self.shutdown();
        if (self.code) |code| {
            allocator.free(code);
            self.code = null;
        }
        if (self.announcement) |announcement| {
            allocator.free(announcement);
            self.announcement = null;
        }
        if (self.payload) |payload| {
            payload.deinit();
            self.payload = null;
        }
    }

    //
    // The time on the awake clock, in milliseconds.
    //
    fn now(self: *LanShareReceiver) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    //
    // Starts the receiver: stores the caller-supplied pairing code, creates an HTTPS server,
    // and begins broadcasting availability via UDP.
    // The pairing code is provided by the caller (entered by the user after reading it off the sender).
    //
    pub fn start(self: *LanShareReceiver, allocator: std.mem.Allocator, code: []const u8) !void {
        self.code = try allocator.dupe(u8, code);
        errdefer allocator.free(self.code.?);
        self.codeHash = sha256Hex(code);

        const selfSigned = try generateSelfSignedCert(allocator, self.io);
        defer allocator.free(selfSigned.cert);
        defer allocator.free(selfSigned.key);
        defer allocator.free(selfSigned.fingerprint);

        // Create HTTPS server. It takes what it needs from the PEM text, so the certificate and key are freed with this call.
        self.serverContext = try https.ServerContext.init(selfSigned.cert, selfSigned.key);

        // Listen on a random port. Note: this server intentionally binds all network interfaces
        // (0.0.0.0) because its purpose is to serve paired devices over the LAN. This is
        // the sole deliberate exception to the loopback-only rule (binding 127.0.0.1) that every
        // other HTTP/REST server in the codebase follows.
        const httpsServer = try socket.createTcp();
        self.httpsServer = httpsServer;
        try socket.bind(httpsServer, .{ .address = .{ 0, 0, 0, 0 }, .port = 0 });
        try socket.listen(httpsServer);
        self.httpsPort = try socket.localPort(httpsServer);

        // Start UDP broadcast
        const udpSocket = try socket.createUdp(false, true);
        self.udpSocket = udpSocket;
        try socket.bind(udpSocket, .{ .address = .{ 0, 0, 0, 0 }, .port = 0 });

        // The pairing code's hash is part of the announcement so a sender can tell whose
        // receiver this is before committing to it. Without it the announcement carried no
        // session identity at all, a sender took the first receiver it heard on the whole
        // subnet, and a mismatched pairing code ended that share permanently. Two shares
        // running at once, in two worktrees or on two machines, would take each other's halves.
        //
        // The hash goes before the fingerprint because a fingerprint can contain colons, so
        // anything after it cannot be parsed back out.
        //
        // This publishes nothing that was not already public: it is the same unsalted
        // sha256(code) that any caller can fetch from this receiver at GET /pairing-code-hash,
        // on a receiver that is already broadcasting its port to the whole subnet.
        const message = try std.fmt.allocPrint(allocator, "PSIE_RECV:{d}:{s}:{s}", .{ self.httpsPort, &self.codeHash, selfSigned.fingerprint });
        self.announcement = message;
        // Send first broadcast immediately
        self.broadcast(message);
        self.nextBroadcastAt = self.now() + BROADCAST_INTERVAL_MS;
    }

    //
    // Sends the announcement to the broadcast address and to loopback.
    //
    fn broadcast(self: *LanShareReceiver, message: []const u8) void {
        const udpSocket = self.udpSocket.?;
        // Discovery is best-effort. A failed broadcast or loopback send (for example an
        // ECONNREFUSED surfaced from an ICMP port-unreachable when no sender is listening on
        // 127.0.0.1 yet) must not stop the receiver, which still serves the transfer over its
        // HTTPS server.
        socket.sendTo(udpSocket, message, .{ .address = .{ 255, 255, 255, 255 }, .port = self.discoveryPort }) catch {};
        // Also send to loopback so same-machine discovery works on macOS, where
        // 255.255.255.255 broadcasts are not reliably looped back between processes.
        socket.sendTo(udpSocket, message, .{ .address = .{ 127, 0, 0, 1 }, .port = self.discoveryPort }) catch {};
    }

    //
    // Sends the announcement when BROADCAST_INTERVAL_MS has passed since the last one.
    //
    fn broadcastIfDue(self: *LanShareReceiver) void {
        const current = self.now();
        if (current >= self.nextBroadcastAt) {
            self.broadcast(self.announcement.?);
            self.nextBroadcastAt = current + BROADCAST_INTERVAL_MS;
        }
    }

    //
    // Waits until a request arrives on an idle connection. Returns false when the receive finished or the
    // connection sat idle for KEEP_ALIVE_TIMEOUT_MS.
    //
    fn waitForRequest(self: *LanShareReceiver, connection: *https.Connection) bool {
        if (connection.hasBufferedInput()) {
            return true;
        }
        var waited: i64 = 0;
        while (!self.isDone.load(.acquire) and waited < KEEP_ALIVE_TIMEOUT_MS) {
            // The receiver goes on announcing itself while it serves a connection, so a sender can still find it.
            self.broadcastIfDue();
            const readable = socket.waitReadableOn(self.io, connection.handle, POLL_INTERVAL_MS) catch {
                return false;
            };
            if (readable) {
                return !self.isDone.load(.acquire);
            }
            waited += POLL_INTERVAL_MS;
        }
        return false;
    }

    //
    // Serves one connection: performs the TLS handshake and handles requests until the connection closes or the receive is done.
    //
    fn serveConnection(self: *LanShareReceiver, allocator: std.mem.Allocator, log: ILog, handle: socket.Handle) void {
        const connection = https.Connection.accept(std.heap.smp_allocator, &self.serverContext.?, handle) catch {
            // A failed handshake (a port scan, a client that went away) only loses that connection.
            return;
        };
        defer connection.close();
        var server = std.http.Server.init(&connection.reader, &connection.writer);
        while (self.waitForRequest(connection)) {
            var request = server.receiveHead() catch {
                return;
            };
            const keepServing = self.handleRequest(allocator, log, &request) catch {
                return;
            };
            if (!keepServing or !request.head.keep_alive) {
                return;
            }
        }
    }

    //
    // Waits for a valid payload to arrive from a sender, serving the connections that arrive one at a time and broadcasting the
    // announcement every BROADCAST_INTERVAL_MS meanwhile.
    // Returns the payload on success, or null on timeout or cancellation. The payload belongs to the receiver
    // and is freed by deinit.
    //
    pub fn receive(self: *LanShareReceiver, allocator: std.mem.Allocator, log: ILog) !?std.json.Value {
        while (self.receiveStep(allocator, log)) {}
        return self.finishReceive();
    }

    //
    // One slice of receive: waits for a connection no longer than POLL_INTERVAL_MS and serves the one that arrives. Returns false once
    // the receive has finished (a payload, a cancel or the timeout), and finishReceive then gives what it received. A caller that runs
    // the receive itself calls this until it returns false, and so can cancel the receiver between the slices on its own thread.
    //
    pub fn receiveStep(self: *LanShareReceiver, allocator: std.mem.Allocator, log: ILog) bool {
        if (self.isDone.load(.acquire)) {
            return false;
        }
        const current = self.now();
        const deadline = self.deadline orelse begun: {
            self.deadline = current + self.timeoutMs;
            break :begun self.deadline.?;
        };
        if (current >= deadline) {
            self.complete(null);
            return false;
        }
        self.broadcastIfDue();
        self.readMismatchNotices();
        // Waits for a connection no longer than until the next broadcast, the deadline or the next check of whether the receive
        // has finished.
        const wait_ms = @min(@min(self.nextBroadcastAt - current, deadline - current), POLL_INTERVAL_MS);
        const readable = socket.waitReadableOn(self.io, self.httpsServer.?, @intCast(@max(wait_ms, 0))) catch |err| {
            log.exception("The LAN share receiver stopped accepting connections.", err);
            self.complete(null);
            return false;
        };
        if (readable) {
            if (socket.accept(self.httpsServer.?)) |accepted| {
                self.serveConnection(allocator, log, accepted);
            }
            else |_| {}
        }
        return !self.isDone.load(.acquire);
    }

    //
    // Reads the datagrams waiting on the announcement socket without blocking, and records a sender's notice that it heard this
    // receiver with a different pairing code. Discovery is best-effort, so a socket error (an ECONNREFUSED surfaced from an ICMP
    // port-unreachable after a broadcast) only ends this read; the receiver still serves the transfer over its HTTPS server.
    //
    fn readMismatchNotices(self: *LanShareReceiver) void {
        const udpSocket = self.udpSocket.?;
        var buffer: [64]u8 = undefined;
        while (socket.waitReadable(udpSocket, 0) catch false) {
            const datagram = socket.receiveFrom(udpSocket, &buffer) catch {
                return;
            };
            if (std.mem.eql(u8, datagram.data, lan_share_types.CODE_MISMATCH_NOTICE)) {
                self.sawMismatchedSender = true;
            }
        }
    }

    //
    // Ends a receive run with receiveStep: closes the sockets and returns the payload, or null on timeout or cancellation. The payload
    // belongs to the receiver and is freed by deinit.
    //
    pub fn finishReceive(self: *LanShareReceiver) ?std.json.Value {
        self.shutdown();
        // The sender posts an envelope of its code hash and the payload, and only the payload is delivered.
        return if (self.payload) |payload| payload.value.object.get("payload") else null;
    }

    //
    // Cancels the receiver, cleaning up all resources.
    // The receive() call resolves with null. Safe to call from a signal handler or another thread: it only sets
    // flags, and receive() sees them.
    //
    pub fn cancel(self: *LanShareReceiver) void {
        self.complete(null);
    }

    //
    // Writes a JSON response.
    //
    fn respondJson(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
        try request.respond(body, .{
            .status = status,
            .extra_headers = &.{
                .{
                    .name = "Content-Type",
                    .value = "application/json",
                },
            },
        });
    }

    //
    // Handles an incoming HTTP request to the HTTPS server. Returns false when the connection should be closed.
    //
    fn handleRequest(self: *LanShareReceiver, allocator: std.mem.Allocator, log: ILog, request: *std.http.Server.Request) !bool {
        self.requestCount += 1;
        if (self.requestCount > MAX_REQUESTS) {
            try respondJson(request, .too_many_requests, comptime json.stringifyComptime(IErrorResponse{ .@"error" = "Too many requests" }));
            self.complete(null);
            return false;
        }

        if (request.head.method == .GET and std.mem.eql(u8, request.head.target, "/pairing-code-hash")) {
            const body: IPairingCodeHashResponse = .{ .codeHash = &self.codeHash };
            var bodyBuffer: [128]u8 = undefined;
            var bodyWriter = std.Io.Writer.fixed(&bodyBuffer);
            try std.json.Stringify.value(body, .{}, &bodyWriter);
            try respondJson(request, .ok, bodyWriter.buffered());
            return true;
        }

        if (request.head.method == .POST and std.mem.eql(u8, request.head.target, "/share-payload")) {
            var readBuffer: [4096]u8 = undefined;
            const bodyReader = try request.readerExpectContinue(&readBuffer);
            const rawBody = try bodyReader.allocRemaining(std.heap.smp_allocator, .unlimited);
            defer std.heap.smp_allocator.free(rawBody);

            // The last value of a repeated key wins. The parse owns every string it keeps, so the body can be freed with this request
            // and the payload still outlives it.
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, rawBody, .{
                .duplicate_field_behavior = .use_last,
                .allocate = .alloc_always,
            }) catch {
                try respondJson(request, .bad_request, comptime json.stringifyComptime(IErrorResponse{ .@"error" = "Invalid JSON" }));
                return true;
            };
            var parsed_owned = true;
            defer {
                if (parsed_owned) {
                    parsed.deinit();
                }
            }
            const shareRequest = parsed.value;

            // TODO: reading `codeHash` of a body of `null` ends the receiving process as an uncaught TypeError, so one
            // request from any device on the LAN stops `psi dbs receive`. It should be answered with an error instead.
            if (shareRequest == .null) {
                errors.recordError("TypeError", "null is not an object (evaluating 'parsed.codeHash')", .{});
                node_utils.termination.shutdownOnUncaughtException(self.io, log, error.Thrown);
            }

            // Any other value that is not an object has no codeHash.
            const codeHash: ?std.json.Value = if (shareRequest == .object) shareRequest.object.get("codeHash") else null;
            if (codeHash == null or codeHash.? != .string or !std.mem.eql(u8, codeHash.?.string, &self.codeHash)) {
                try respondJson(request, .forbidden, comptime json.stringifyComptime(IErrorResponse{ .@"error" = "Invalid pairing code" }));
                return true;
            }

            try respondJson(request, .ok, comptime json.stringifyComptime(ISuccessResponse{ .success = true }));
            self.complete(parsed);
            parsed_owned = false;
            return true;
        }

        try respondJson(request, .not_found, comptime json.stringifyComptime(IErrorResponse{ .@"error" = "Not found" }));
        return true;
    }

    //
    // Whether a JSON value is falsy: null, false, zero, NaN or an empty string.
    //
    fn isFalsy(value: std.json.Value) bool {
        return switch (value) {
            .null => true,
            .bool => |boolean| !boolean,
            .integer => |integer| integer == 0,
            .float => |float| float == 0 or std.math.isNan(float),
            .number_string => |text| (std.fmt.parseFloat(f64, text) catch 1) == 0,
            .string => |text| text.len == 0,
            .array, .object => false,
        };
    }

    //
    // Completes the receive operation: records the payload and tells receive() to finish. Only the first call counts.
    //
    fn complete(self: *LanShareReceiver, parsed: ?std.json.Parsed(std.json.Value)) void {
        if (self.isCompleting.swap(true, .acq_rel)) {
            if (parsed) |value| value.deinit();
            return;
        }
        // A falsy payload (null, false, 0 or "") is no payload, as the callers' `if (!rawPayload)` treats it.
        if (parsed) |value| {
            const payloadValue: ?std.json.Value = value.value.object.get("payload");
            if (payloadValue != null and !isFalsy(payloadValue.?)) {
                self.payload = value;
            }
            else {
                value.deinit();
            }
        }
        self.isDone.store(true, .release);
    }

    //
    // Closes the sockets and the TLS settings (the cleanup of complete()).
    //
    fn shutdown(self: *LanShareReceiver) void {
        if (self.isShutDown) {
            return;
        }
        self.isShutDown = true;

        if (self.udpSocket) |udpSocket| {
            socket.close(udpSocket);
            self.udpSocket = null;
        }

        if (self.httpsServer) |httpsServer| {
            socket.close(httpsServer);
            self.httpsServer = null;
        }

        if (self.serverContext) |*serverContext| {
            serverContext.deinit();
            self.serverContext = null;
        }
    }
};
