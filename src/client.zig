//! Flo Client
//!
//! TCP connection management and request/response handling.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const wire = @import("wire.zig");
const retry = @import("retry.zig");

const Allocator = std.mem.Allocator;
const FloError = types.FloError;
const OpCode = types.OpCode;
const StatusCode = types.StatusCode;

/// Client configuration options
pub const ClientOptions = struct {
    /// Default namespace for operations (can be overridden per-operation)
    namespace: []const u8 = "default",
    /// The longest a request may go without the socket accepting or
    /// delivering any bytes, in milliseconds, plus its block_ms / wait_ms for
    /// blocking requests.
    /// It bounds silence, not the whole request. On expiry the call returns
    /// error.Timeout and the client disconnects. It bounds a connect too.
    /// 0 = no timeout. Not applied on Windows.
    timeout_ms: u32 = 5_000,
    /// Enable debug logging
    debug: bool = false,
    /// How a request the server refused without running it is sent again.
    /// `.{ .max_attempts = 1 }` turns retrying off.
    retry: retry.RetryPolicy = .{},
    /// The key to present on connecting; FLO_API_KEY, if set, when null.
    /// The client copies it, and `connect` fails with error.InvalidApiKey
    /// when it isn't a key. The connection isn't encrypted, so a key goes
    /// only to a loopback address unless `trusted_network`.
    api_key: ?[]const u8 = null,
    /// Only trusted hosts can reach the network between the client and the
    /// server, so a key may cross it unencrypted.
    /// FLO_PLAINTEXT_CLIENTS=trusted-network says the same.
    trusted_network: bool = false,
};

/// Flo client for communicating with the server
pub const Client = struct {
    allocator: Allocator,
    endpoint: []const u8,
    namespace: []const u8,
    stream: ?std.net.Stream = null,
    request_id: u64 = 1,
    timeout_ms: u32 = 5_000,
    debug: bool = false,
    last_error_code: u8 = 0,
    last_error_reason: types.Reason = .unclassified,
    last_error_ran: types.Ran = .no,
    last_error_len: usize = 0,
    last_error_buf: [512]u8 = undefined,
    foreign_server: ?ForeignServer = null,
    retry: retry.RetryPolicy = .{},
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),
    api_key: ApiKey = .none,
    trusted_network: bool = false,

    const Self = @This();

    /// A server built from another protocol version or op table, as its
    /// answer's header named it (`FloError.TableMismatch`).
    pub const ForeignServer = struct {
        version: u8,
        table_hash: u64,

        /// What to tell a person: both builds, and what to do.
        pub fn format(self: ForeignServer, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.version != types.VERSION) {
                try w.print("server protocol {d}, client protocol {d}: upgrade the client", .{ self.version, types.VERSION });
            } else {
                try w.print("server table 0x{x:0>16}, client table 0x{x:0>16}: upgrade the client", .{ self.table_hash, types.TABLE_HASH });
            }
        }
    };

    /// The last non-ok response: its numeric status, which names codes this
    /// SDK doesn't know, and the server's message from the body.
    pub const LastError = struct {
        code: u8,
        reason: types.Reason,
        /// Whether the request took effect.
        ran: types.Ran,
        message: []const u8,
    };

    /// Initialize a new client (does not connect)
    pub fn init(allocator: Allocator, endpoint: []const u8, options: ClientOptions) Self {
        return .{
            .allocator = allocator,
            .endpoint = endpoint,
            .namespace = options.namespace,
            .timeout_ms = options.timeout_ms,
            .debug = options.debug,
            .retry = options.retry.normalized(),
            .prng = retry.seededPrng(),
            .api_key = ApiKey.resolve(options.api_key),
            .trusted_network = options.trusted_network or environmentTrusts(),
        };
    }

    /// The key this client presents, for another client's options; valid
    /// while this one lives. Text that isn't a key comes back empty, which
    /// isn't one either.
    pub fn keyOption(self: *const Self) ?[]const u8 {
        return switch (self.api_key) {
            .none => null,
            .invalid => "",
            .key => |*k| k,
        };
    }

    /// Clean up resources
    pub fn deinit(self: *Self) void {
        self.disconnect();
        std.crypto.secureZero(u8, std.mem.asBytes(&self.api_key));
        self.api_key = .none;
    }

    /// Connect to the Flo server. With a key, this also waits until the
    /// server has judged it: a key the server refuses fails with
    /// error.Unauthorized, and one it can't judge within 5 seconds, or
    /// timeout_ms if shorter, with error.Unavailable, which may pass.
    pub fn connect(self: *Self) FloError!void {
        if (self.stream != null) return; // Already connected
        if (self.api_key == .invalid) return FloError.InvalidApiKey;

        // Parse endpoint
        var host: []const u8 = undefined;
        var port_str: []const u8 = undefined;

        if (self.endpoint.len > 0 and self.endpoint[0] == '[') {
            // IPv6 bracketed form: [::1]:port
            const close_idx = std.mem.indexOf(u8, self.endpoint, "]") orelse return FloError.InvalidEndpoint;
            host = self.endpoint[1..close_idx];
            if (close_idx + 1 >= self.endpoint.len or self.endpoint[close_idx + 1] != ':') {
                return FloError.InvalidEndpoint;
            }
            port_str = self.endpoint[close_idx + 2 ..];
        } else {
            // Standard form: host:port
            const colon_idx = std.mem.indexOf(u8, self.endpoint, ":") orelse return FloError.InvalidEndpoint;
            host = self.endpoint[0..colon_idx];
            port_str = self.endpoint[colon_idx + 1 ..];
        }

        const port = std.fmt.parseInt(u16, port_str, 10) catch return FloError.InvalidEndpoint;

        // Resolve address
        const address = resolveAddress(host, port) catch return FloError.ConnectionFailed;

        // Judged by the address dialled, never the name: a name can point
        // anywhere.
        if (self.api_key == .key and !self.trusted_network and !isLoopback(address)) {
            std.log.warn("[flo] the connection to {f} wouldn't be encrypted, so the key would cross the network in clear; if only trusted hosts can reach that network, set trusted_network or FLO_PLAINTEXT_CLIENTS=trusted-network", .{address});
            return FloError.KeyOffLoopback;
        }

        var timer = std.time.Timer.start() catch return FloError.ConnectionFailed;
        self.stream = connectTo(address, self.timeout_ms) catch return FloError.ConnectionFailed;
        if (self.api_key != .key) return;
        self.showKey(&timer) catch |err| {
            self.disconnect();
            return err;
        };
    }

    /// Present the key on a new connection, and return once the server
    /// accepts it. The server closes a connection that shows no key soon, so
    /// this doesn't wait for the first request. `timer` started with the
    /// connect, which timeout_ms bounds.
    fn showKey(self: *Self, timer: *std.time.Timer) FloError!void {
        var until = retry.elapsedMs(timer) + retry.passes_within_ms;
        if (self.timeout_ms != 0) until = @min(until, self.timeout_ms);
        const policy: retry.RetryPolicy = .{};
        var wait = retry.Backoff.init(policy.initial_backoff_ms, policy.max_backoff_ms);
        var with_key = true;
        while (true) : (with_key = false) {
            const left: u64 = if (self.timeout_ms == 0) 0 else @max(1, self.timeout_ms -| retry.elapsedMs(timer));
            // A timeout after the first question: what ran out is the wait for
            // the key.
            var resp = self.sendOnce(.system_auth, "", "", "", "", left, with_key) catch |err|
                return if (err == FloError.Timeout and !with_key) self.keyBehind() else err;
            defer resp.deinit();
            if (!resp.isOk()) return resp.status.toError();
            // The key's state comes first; then its principal, and whether a
            // key is needed.
            switch (if (resp.data.len > 0) resp.data[0] else 0) {
                1 => return,
                3 => return self.keyError(.unauthorized, .bad_key, "the server doesn't accept this key"),
                4 => {},
                else => return FloError.IncompleteResponse,
            }
            // No time to ask again after the wait.
            const ms = wait.next(self.prng.random());
            if (retry.elapsedMs(timer) + ms >= until) {
                return self.keyBehind();
            }
            std.Thread.sleep(retry.nsFromMs(ms));
        }
    }

    fn keyBehind(self: *Self) FloError {
        return self.keyError(.unavailable, .keys_behind, "the server doesn't know this key yet: try again, and check the key if that lasts");
    }

    fn keyError(self: *Self, status: StatusCode, reason: types.Reason, message: []const u8) FloError {
        self.last_error_code = @intFromEnum(status);
        self.last_error_reason = reason;
        self.last_error_ran = .no;
        self.last_error_len = message.len;
        @memcpy(self.last_error_buf[0..message.len], message);
        return status.toError();
    }

    /// Disconnect from the server
    pub fn disconnect(self: *Self) void {
        if (self.stream) |s| {
            s.close();
            self.stream = null;
        }
    }

    /// Forcibly close the TCP connection (unblocks any blocking operations).
    pub fn interrupt(self: *Self) void {
        self.disconnect();
    }

    /// Reconnect with exponential backoff.
    /// Retries up to ~5 minutes with delays: 1s, 2s, 4s, 8s, 16s, 30s (cap).
    /// error.InvalidApiKey, error.KeyOffLoopback and error.Unauthorized are
    /// returned at once.
    pub fn reconnect(self: *Self) FloError!void {
        const always = true;
        return self.reconnectLoop(&always, null, 5 * 60 * 1_000);
    }

    /// `reconnect`, giving up with `FloError.ConnectionFailed` once
    /// `running` turns false or `halt`, if given, turns true; a wait between
    /// tries ends within about 10 ms.
    pub fn reconnectWhile(self: *Self, running: *const bool, halt: ?*const bool) FloError!void {
        return self.reconnectLoop(running, halt, 5 * 60 * 1_000);
    }

    /// `reconnect`, giving up with `FloError.ConnectionFailed` after about
    /// `max_total_ms`.
    pub fn reconnectFor(self: *Self, max_total_ms: u64) FloError!void {
        const always = true;
        return self.reconnectLoop(&always, null, max_total_ms);
    }

    fn reconnectLoop(self: *Self, running: *const bool, halt: ?*const bool, max_total_ms: u64) FloError!void {
        self.disconnect();

        const max_delay_ms: u64 = 30_000;
        var delay_ms: u64 = 1_000;
        var total_ms: u64 = 0;

        while (total_ms < max_total_ms and types.goingOn(running, halt)) {
            self.connect() catch |err| {
                if (notForThisKey(err)) return err;
                const wait_ms = @min(delay_ms, max_total_ms - total_ms);
                if (self.debug) {
                    std.log.info("[flo] Reconnect failed, retrying in {d}ms...", .{wait_ms});
                }
                types.pauseUnlessHalted(running, halt, wait_ms);
                total_ms += wait_ms;
                delay_ms = @min(delay_ms * 2, max_delay_ms);
                continue;
            };
            if (self.debug) {
                std.log.info("[flo] Reconnected successfully", .{});
            }
            return;
        }

        return FloError.ConnectionFailed;
    }

    /// Check if connected
    pub fn isConnected(self: *const Self) bool {
        return self.stream != null;
    }

    /// The largest request frame (header included) the server takes; a
    /// bigger one is refused with `FloError.PayloadTooLarge` before any byte
    /// goes out.
    pub const max_request_size = 256 * 1024;

    /// The largest answer frame (header included) a server sends.
    pub const max_answer_size = 256 * 1024;

    /// Send a request and receive response (low-level). A request the server
    /// refuses without running it is sent again, as `retry` allows; after
    /// the last try its refusal is returned like any other. What passes in
    /// moments is waited out for up to 5 seconds, however many tries that
    /// takes.
    pub fn sendRequest(
        self: *Self,
        op_code: OpCode,
        namespace: []const u8,
        key: []const u8,
        value: []const u8,
        options: []const u8,
    ) FloError!wire.RawResponse {
        var wait = retry.Backoff.init(self.retry.initial_backoff_ms, self.retry.max_backoff_ms);
        const timeout_ms: u64 = if (self.timeout_ms == 0) 0 else @as(u64, self.timeout_ms) + blockingWaitMs(op_code, value, options);
        var attempt: u32 = 1;
        // Started by the first refusal that passes in moments.
        var passing: ?std.time.Timer = null;
        while (true) {
            var resp = try self.sendOnce(op_code, namespace, key, value, options, timeout_ms, false);
            // last_error_ran is set only when the refusal's body decoded.
            if (self.retry.max_attempts <= 1 or self.last_error_code != @intFromEnum(resp.status) or
                !retry.isRefusedUnrun(resp.status, self.last_error_ran, self.last_error_reason)) return resp;
            var ms = wait.next(self.prng.random());
            if (retry.passesSoon(self.last_error_reason)) {
                if (passing == null) passing = std.time.Timer.start() catch return resp;
                const within = if (self.timeout_ms == 0) retry.passes_within_ms else @min(retry.passes_within_ms, self.timeout_ms);
                const left = within -| retry.elapsedMs(&passing.?);
                if (left == 0) return resp;
                ms = @min(ms, left);
            } else {
                attempt += 1;
                if (attempt > self.retry.max_attempts) return resp;
            }
            resp.deinit();
            if (self.debug) std.log.info("[flo] status {d}, not run: retrying in {d}ms", .{ self.last_error_code, ms });
            std.Thread.sleep(retry.nsFromMs(ms));
        }
    }

    /// Whether err is a refusal of the last request that the server says it
    /// didn't run, of a kind worth trying again later.
    pub fn refusedUnrun(self: *const Self, err: anyerror) bool {
        if (err != FloError.Overloaded and err != FloError.Unavailable and err != FloError.Limit) return false;
        const last = self.lastError() orelse return false;
        return retry.isRefusedUnrun(@enumFromInt(last.code), last.ran, last.reason);
    }

    /// Whether err is a halted shard's refusal of a request it didn't run:
    /// unavailable, ran no, reason shard_halted. Not outcome_pending: that
    /// write committed, and resending it after a repair that skips it would
    /// halt the shard again.
    pub fn refusedHalted(self: *const Self, err: anyerror) bool {
        if (err != FloError.Unavailable) return false;
        const last = self.lastError() orelse return false;
        return last.code == @intFromEnum(StatusCode.unavailable) and last.ran == .no and last.reason == .shard_halted;
    }

    /// For a worker's own supervision calls (registration and
    /// polls), which wait out a halted shard where a caller's request would
    /// get the refusal back: whether err is a halted shard's refusal, and if
    /// so, a warning with the server's message and the next wait of
    /// `backoff`, cut short once `running` turns false or `halt` true.
    pub fn waitIfHalted(
        self: *Self,
        err: anyerror,
        backoff: *retry.Backoff,
        running: *const bool,
        halt: ?*const bool,
        comptime who: []const u8,
        what: []const u8,
    ) bool {
        if (!self.refusedHalted(err)) return false;
        const ms = backoff.next(self.prng.random());
        std.log.warn(who ++ " {s} refused, shard halted: {s}; retrying in {d}ms", .{ what, self.lastError().?.message, ms });
        types.pauseUnlessHalted(running, halt, ms);
        return true;
    }

    /// Send a request once, under a new request id, and receive its response.
    /// `timeout_ms` bounds the socket's silence (0 = no bound).
    fn sendOnce(
        self: *Self,
        op_code: OpCode,
        namespace: []const u8,
        key: []const u8,
        value: []const u8,
        options: []const u8,
        timeout_ms: u64,
        with_key: bool,
    ) FloError!wire.RawResponse {
        const stream = self.stream orelse return FloError.NotConnected;
        self.last_error_code = 0;

        // Serialize request: small ones on the stack, the rest on the heap.
        const plain_size = wire.requestSize(op_code, namespace, key, value, options);
        const size = if (with_key) plain_size + wire.API_KEY_LEN else plain_size;
        if (size > max_request_size) return FloError.PayloadTooLarge;
        var stack_buf: [8192]u8 = undefined;
        const heap_buf: ?[]u8 = if (size > stack_buf.len) try self.allocator.alloc(u8, size) else null;
        defer if (heap_buf) |b| self.allocator.free(b);
        const buf = heap_buf orelse &stack_buf;
        var serialized = try wire.serializeRequest(
            buf,
            self.request_id,
            op_code,
            namespace,
            key,
            value,
            options,
        );
        if (with_key) serialized = wire.appendKey(buf, serialized.len, &self.api_key.key);
        defer if (with_key) std.crypto.secureZero(u8, buf[plain_size..size]);
        const request_id = self.request_id;
        self.request_id += 1;

        setSocketTimeout(stream.handle, timeout_ms) catch {
            self.disconnect();
            return FloError.ConnectionFailed;
        };

        // Send
        stream.writeAll(serialized) catch |err| {
            // A server that closed on this client may have said why first.
            if (err != error.WouldBlock) {
                if (self.readAnswer(stream, request_id)) |answer| {
                    var resp = answer;
                    resp.deinit();
                } else |refused| if (self.lastError() != null) return refused;
            }
            return self.sendFailed(err);
        };
        return self.readAnswer(stream, request_id);
    }

    /// Read the answer to request `request_id`.
    fn readAnswer(self: *Self, stream: std.net.Stream, request_id: u64) FloError!wire.RawResponse {
        // Read response header
        var header_buf: [@sizeOf(wire.ResponseHeader)]u8 = undefined;
        readExact(stream, &header_buf) catch |err| return self.readFailed(err);

        const response_header = @as(*align(1) const wire.ResponseHeader, @ptrCast(&header_buf)).*;
        response_header.validate() catch |err| {
            // Another build's body can't be read: the connection is dropped
            // with it unread.
            if (err == FloError.TableMismatch) self.foreign_server = .{ .version = response_header.version, .table_hash = response_header.table_hash };
            self.disconnect();
            return err;
        };

        // Bounded before allocating: one flipped high bit in data_len would
        // otherwise ask for gigabytes before the checksum could refuse it.
        if (response_header.data_len > max_answer_size - @sizeOf(wire.ResponseHeader)) {
            self.disconnect();
            return FloError.IncompleteResponse;
        }

        // Read response data
        const data: []u8 = if (response_header.data_len > 0) blk: {
            const buf = self.allocator.alloc(u8, response_header.data_len) catch {
                self.disconnect();
                return FloError.ServerError;
            };
            errdefer self.allocator.free(buf);
            readExact(stream, buf) catch |err| return self.readFailed(err);
            break :blk buf;
        } else &[_]u8{};

        if (response_header.computeCRC32C(data) != response_header.crc32c) {
            // The header's own fields may be the damaged part, data_len
            // among them, so what follows on the stream can't be trusted.
            if (data.len > 0) self.allocator.free(data);
            self.disconnect();
            return FloError.InvalidChecksum;
        }
        // A flag this SDK doesn't know may change what the answer means.
        if (response_header.flags & ~wire.RESPONSE_STALE != 0) {
            if (data.len > 0) self.allocator.free(data);
            return FloError.IncompleteResponse;
        }

        if (response_header.status != 0) {
            // A refusal's body: [reason:u16][ran:u8][message].
            // A reason this SDK predates keeps its number; the status says
            // whether to retry it.
            const reason: ?types.Reason = if (data.len >= 3) @enumFromInt(std.mem.readInt(u16, data[0..2], .little)) else null;
            const ran: ?types.Ran = if (data.len >= 3) @enumFromInt(data[2]) else null;
            if (reason == null or ran == null) {
                // last_error_code was cleared when this request began, so
                // lastError names no earlier refusal.
                if (data.len > 0) self.allocator.free(data);
                return FloError.IncompleteResponse;
            }
            self.last_error_code = response_header.status;
            self.last_error_reason = reason.?;
            self.last_error_ran = ran.?;
            const message = data[3..];
            self.last_error_len = @min(message.len, self.last_error_buf.len);
            @memcpy(self.last_error_buf[0..self.last_error_len], message[0..self.last_error_len]);
        }
        if (response_header.request_id != request_id) {
            // The server answers a request it can't parse with id 0, as it
            // does a connection it won't take, and then closes: lastError
            // says why. Any other id is a stream out of step.
            if (data.len > 0) self.allocator.free(data);
            self.disconnect();
            if (response_header.request_id == 0 and response_header.status != 0) return response_header.getStatus().toError();
            self.last_error_code = 0;
            return FloError.IncompleteResponse;
        }

        return wire.RawResponse{
            .status = response_header.getStatus(),
            .stale = response_header.flags & wire.RESPONSE_STALE != 0,
            .data = data,
            .allocator = self.allocator,
        };
    }

    fn sendFailed(self: *Self, err: anyerror) FloError {
        // Part of the frame may be on the wire; the next request would be
        // read as its remainder.
        self.disconnect();
        return if (err == error.WouldBlock) FloError.Timeout else FloError.ConnectionFailed;
    }

    fn readFailed(self: *Self, err: anyerror) FloError {
        // Whatever is still unread (or still to arrive) would be read as the
        // start of the next request's reply.
        self.disconnect();
        return if (err == error.WouldBlock) FloError.Timeout else FloError.UnexpectedEof;
    }

    /// What the server said about the last request, if it wasn't ok. Zig
    /// errors carry no payload, so the reason lives here. The message is
    /// truncated to 512 bytes and valid until the next request. A call that
    /// turns a refusal into a value still leaves it here: kv.get returning
    /// null for a missing key leaves code 2 (not_found).
    pub fn lastError(self: *const Self) ?LastError {
        if (self.last_error_code == 0) return null;
        return .{ .code = self.last_error_code, .reason = self.last_error_reason, .ran = self.last_error_ran, .message = self.last_error_buf[0..self.last_error_len] };
    }

    /// Refuse a request before it is sent, as the server would: lastError
    /// then says why, instead of naming the previous request's refusal.
    pub fn refuse(self: *Self, message: []const u8) FloError {
        self.last_error_code = @intFromEnum(StatusCode.bad_request);
        self.last_error_reason = .unclassified;
        self.last_error_ran = .no;
        self.last_error_len = @min(message.len, self.last_error_buf.len);
        @memcpy(self.last_error_buf[0..self.last_error_len], message[0..self.last_error_len]);
        return FloError.BadRequest;
    }

    /// Get the next request ID
    pub fn nextRequestId(self: *Self) u64 {
        const id = self.request_id;
        self.request_id += 1;
        return id;
    }

    /// Get effective namespace (override or default)
    pub fn getNamespace(self: *const Self, override: ?[]const u8) []const u8 {
        return override orelse self.namespace;
    }
};

/// The key a client presents.
const ApiKey = union(enum) {
    none,
    /// Text was given and isn't a key; it isn't kept.
    invalid,
    key: [wire.API_KEY_LEN]u8,

    /// `option`, else FLO_API_KEY.
    fn resolve(option: ?[]const u8) ApiKey {
        if (option) |text| return parse(text);
        var env: Env = .{};
        defer env.wipe();
        const text = env.read("FLO_API_KEY") catch return .invalid;
        return if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) .none else parse(text);
    }

    fn parse(text: []const u8) ApiKey {
        const prefix = "flo_key_";
        const key = std.mem.trim(u8, text, &std.ascii.whitespace);
        if (key.len != wire.API_KEY_LEN or !std.mem.startsWith(u8, key, prefix)) return .invalid;
        for (key[prefix.len..]) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return .invalid,
        };
        return .{ .key = key[0..wire.API_KEY_LEN].* };
    }
};

/// Room for one short environment variable.
const Env = struct {
    buf: [1024]u8 = undefined,

    /// The variable's text, empty if it isn't set; an error if it can't be
    /// read or doesn't fit.
    fn read(self: *Env, name: []const u8) ![]const u8 {
        var fixed = std.heap.FixedBufferAllocator.init(&self.buf);
        return std.process.getEnvVarOwned(fixed.allocator(), name) catch |err| switch (err) {
            error.EnvironmentVariableNotFound => "",
            else => err,
        };
    }

    fn wipe(self: *Env) void {
        std.crypto.secureZero(u8, &self.buf);
    }
};

/// Whether FLO_PLAINTEXT_CLIENTS says the network is trusted.
fn environmentTrusts() bool {
    var env: Env = .{};
    const text = env.read("FLO_PLAINTEXT_CLIENTS") catch return false;
    return trusts(text);
}

fn trusts(text: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, text, &std.ascii.whitespace), "trusted-network");
}

/// Whether an address is this machine: 127.0.0.0/8, also as ::ffff:127.x, or
/// ::1.
fn isLoopback(address: std.net.Address) bool {
    switch (address.any.family) {
        std.posix.AF.INET => return std.mem.asBytes(&address.in.sa.addr)[0] == 127,
        std.posix.AF.INET6 => {
            const a = &address.in6.sa.addr;
            const mapped = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff };
            if (std.mem.startsWith(u8, a, &mapped)) return a[12] == 127;
            return std.mem.eql(u8, a, &([_]u8{0} ** 15 ++ [_]u8{1}));
        },
        else => return false,
    }
}

/// Whether err stays the same until someone changes the key, its grants, the
/// namespace or the client's options. A worker stops on one: asking again
/// gets the same answer.
pub fn notForThisKey(err: anyerror) bool {
    return err == FloError.Unauthorized or err == FloError.Forbidden or err == FloError.NoNamespace or
        err == FloError.InvalidApiKey or err == FloError.KeyOffLoopback;
}

/// Read exactly n bytes from stream
fn readExact(stream: std.net.Stream, buf: []u8) !void {
    var total: usize = 0;
    while (total < buf.len) {
        const bytes_read = try stream.read(buf[total..]);
        if (bytes_read == 0) return error.UnexpectedEof;
        total += bytes_read;
    }
}

/// Whether err leaves the connection unusable, so the caller has to
/// reconnect before its next request.
pub fn isConnectionError(err: anyerror) bool {
    return err == FloError.Timeout or err == FloError.NotConnected or
        err == FloError.UnexpectedEof or err == FloError.ConnectionFailed;
}

/// How long the server may hold a request on purpose: a kv.get's wait_ms,
/// an action await's or queue dequeue's block_ms, or the longest block_ms in
/// its options; 0 if none.
fn blockingWaitMs(op_code: OpCode, value: []const u8, options: []const u8) u64 {
    // kv.get's body opens with wait_ms: [present:u8][u64].
    if (op_code == .kv_get) return if (value.len >= 9 and value[0] == 1) std.mem.readInt(u64, value[1..9], .little) else 0;
    if (op_code == .action_await) return @import("actions.zig").awaitBodyBlockMs(value);
    if (op_code == .queue_dequeue) return @import("queue.zig").dequeueBodyBlockMs(value);
    if (op_code == .workflow_history or op_code == .action_history) return @import("run_history.zig").HOLD_MS;
    var longest: u64 = 0;
    var it = wire.OptionsIterator.init(options);
    while (it.next()) |opt| {
        if (opt.tag == .block_ms) longest = @max(longest, opt.asU32() orelse 0);
    }
    return longest;
}

/// Connect to `address`, giving up after `ms` (0: the OS's own timeout, also
/// on Windows). A host that drops packets would otherwise hold the caller
/// for the OS connect timeout, a minute or more.
fn connectTo(address: std.net.Address, ms: u32) !std.net.Stream {
    if (ms == 0 or builtin.os.tag == .windows) return std.net.tcpConnectToAddress(address);
    const posix = std.posix;
    const fd = try posix.socket(address.any.family, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    errdefer posix.close(fd);
    posix.connect(fd, &address.any, address.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock => {
            var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
            if (try posix.poll(&fds, @intCast(@min(ms, std.math.maxInt(i32)))) == 0) return error.ConnectionTimedOut;
            try posix.getsockoptError(fd);
        },
        else => return err,
    };
    const flags = try posix.fcntl(fd, posix.F.GETFL, 0);
    _ = try posix.fcntl(fd, posix.F.SETFL, flags & ~@as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK")));
    return .{ .handle = fd };
}

/// Set the socket's send and receive timeouts; 0 means none.
fn setSocketTimeout(handle: std.posix.socket_t, ms: u64) !void {
    const posix = std.posix;
    // Zig's Windows sockets read through ReadFile, where a receive timeout
    // isn't reported as error.WouldBlock, so it couldn't become error.Timeout.
    if (builtin.os.tag == .windows) return;
    const tv = posix.timeval{
        .sec = @intCast(ms / std.time.ms_per_s),
        .usec = @intCast((ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    // Not posix.setsockopt: it treats EINVAL as unreachable, and macOS
    // returns EINVAL for a socket the peer has reset.
    for ([_]u32{ posix.SO.RCVTIMEO, posix.SO.SNDTIMEO }) |opt| {
        const rc = posix.system.setsockopt(handle, posix.SOL.SOCKET, opt, std.mem.asBytes(&tv), @sizeOf(posix.timeval));
        if (posix.errno(rc) != .SUCCESS) return error.SetSockOptFailed;
    }
}

/// Resolve hostname or IP to address
fn resolveAddress(host: []const u8, port: u16) !std.net.Address {
    // Try parsing as IP first
    return std.net.Address.parseIp(host, port) catch {
        // Fall back to DNS resolution
        var addr_list = try std.net.getAddressList(std.heap.page_allocator, host, port);
        defer addr_list.deinit();

        if (addr_list.addrs.len == 0) return error.HostLacksNetworkAddresses;

        // Prefer IPv4
        for (addr_list.addrs) |addr| {
            if (addr.any.family == std.posix.AF.INET) {
                return addr;
            }
        }

        return addr_list.addrs[0];
    };
}

// =============================================================================
// Tests
// =============================================================================

test "Client init" {
    const allocator = std.testing.allocator;
    var client = Client.init(allocator, "localhost:9000", .{});
    defer client.deinit();

    try std.testing.expect(!client.isConnected());
    try std.testing.expectEqualStrings("default", client.namespace);
}

test "Client init with namespace" {
    const allocator = std.testing.allocator;
    var client = Client.init(allocator, "localhost:9000", .{ .namespace = "myapp" });
    defer client.deinit();

    try std.testing.expectEqualStrings("myapp", client.namespace);
    try std.testing.expectEqualStrings("myapp", client.getNamespace(null));
    try std.testing.expectEqualStrings("override", client.getNamespace("override"));
}

test "resolveAddress IPv4" {
    const addr = try resolveAddress("127.0.0.1", 9000);
    try std.testing.expectEqual(std.posix.AF.INET, addr.any.family);
}

test "resolveAddress IPv6" {
    const addr = try resolveAddress("::1", 9000);
    try std.testing.expectEqual(std.posix.AF.INET6, addr.any.family);
}

/// A listener that never accepts: connects succeed, requests go unanswered.
/// If the client never gives up, closing the listener after a few seconds
/// resets the connection, so the call fails with something other than
/// error.Timeout instead of hanging the test run.
const SilentServer = struct {
    server: std.net.Server,
    done: std.Thread.ResetEvent = .{},
    watchdog: std.Thread = undefined,
    endpoint_buf: [32]u8 = undefined,
    endpoint: []const u8 = "",
    closed: bool = false,

    fn start(self: *SilentServer) !void {
        const addr = try std.net.Address.parseIp("127.0.0.1", 0);
        self.server = try addr.listen(.{});
        self.endpoint = try std.fmt.bufPrint(&self.endpoint_buf, "127.0.0.1:{d}", .{self.server.listen_address.getPort()});
        self.watchdog = try std.Thread.spawn(.{}, watch, .{self});
    }

    fn watch(self: *SilentServer) void {
        self.done.timedWait(5 * std.time.ns_per_s) catch {
            self.server.deinit();
            self.closed = true;
        };
    }

    fn stop(self: *SilentServer) void {
        self.done.set();
        self.watchdog.join();
        if (!self.closed) self.server.deinit();
    }
};

test "a request to a server that never answers fails with Timeout after timeout_ms" {
    var srv: SilentServer = .{ .server = undefined };
    try srv.start();
    defer srv.stop();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .timeout_ms = 200 });
    defer client.deinit();
    try client.connect();

    var timer = try std.time.Timer.start();
    try std.testing.expectError(FloError.Timeout, client.sendRequest(.kv_get, "default", "k", "", ""));
    try std.testing.expect(timer.read() >= 150 * std.time.ns_per_ms);
    try std.testing.expect(!client.isConnected());
}

test "a blocking request waits timeout_ms plus its block_ms" {
    var srv: SilentServer = .{ .server = undefined };
    try srv.start();
    defer srv.stop();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .timeout_ms = 100 });
    defer client.deinit();
    try client.connect();

    var opts_buf: [8]u8 = undefined;
    var opts = wire.OptionsBuilder.init(&opts_buf);
    try opts.addU32(.block_ms, 600);

    var timer = try std.time.Timer.start();
    try std.testing.expectError(FloError.Timeout, client.sendRequest(.stream_read, "default", "k", "", opts.getOptions()));
    try std.testing.expect(timer.read() >= 650 * std.time.ns_per_ms);
}

test "an action await's and a kv.get's waits are read from their bodies" {
    // [actions: u8 count]([len:u16][name])* [block_ms: present, u64] [request_key: none]
    const await_body = "\x01\x03\x00job" ++ "\x01" ++ std.mem.toBytes(@as(u64, 30_000)) ++ "\x00";
    try std.testing.expectEqual(@as(u64, 30_000), blockingWaitMs(.action_await, await_body, ""));
    try std.testing.expectEqual(@as(u64, 0), blockingWaitMs(.action_await, "\x00\x01" ++ std.mem.toBytes(@as(u64, 0)) ++ "\x00", ""));
    try std.testing.expectEqual(@as(u64, 0), blockingWaitMs(.kv_get, "", ""));
    // kv.get's wait is its body's first field.
    var body: [9]u8 = undefined;
    body[0] = 1;
    std.mem.writeInt(u64, body[1..9], 5000, .little);
    try std.testing.expectEqual(@as(u64, 5000), blockingWaitMs(.kv_get, &body, ""));
}

test "a history read's deadline covers the server's hold" {
    try std.testing.expectEqual(@as(u64, 5000), blockingWaitMs(.workflow_history, "", ""));
    try std.testing.expectEqual(@as(u64, 5000), blockingWaitMs(.action_history, "", ""));
}

test "an answer from another op table is refused unread, naming both tables" {
    // Answers the first request with an ok header from another table and a
    // body that would read as a value, then waits for the client to hang up.
    const Foreign = struct {
        server: std.net.Server,

        fn serve(self: *@This()) void {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();
            var req: wire.RequestHeader = undefined;
            _ = conn.stream.readAtLeast(std.mem.asBytes(&req), @sizeOf(wire.RequestHeader)) catch return;
            const body = "\x07\x00\x00\x00\x00\x00\x00\x00v";
            var resp = std.mem.zeroes(wire.ResponseHeader);
            resp.magic = types.MAGIC;
            resp.version = types.VERSION;
            resp.table_hash = types.TABLE_HASH +% 1;
            resp.request_id = req.request_id;
            resp.data_len = body.len;
            resp.crc32c = resp.computeCRC32C(body);
            conn.stream.writeAll(std.mem.asBytes(&resp)) catch return;
            conn.stream.writeAll(body) catch return;
            var rest: [64]u8 = undefined;
            _ = conn.stream.read(&rest) catch {};
        }
    };
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var srv: Foreign = .{ .server = try addr.listen(.{}) };
    defer srv.server.deinit();
    const thread = try std.Thread.spawn(.{}, Foreign.serve, .{&srv});
    defer thread.join();

    var endpoint_buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "127.0.0.1:{d}", .{srv.server.listen_address.getPort()});
    var client = Client.init(std.testing.allocator, endpoint, .{ .timeout_ms = 1000 });
    defer client.deinit();
    try client.connect();

    try std.testing.expectError(FloError.TableMismatch, client.sendRequest(.kv_get, "default", "k", "", ""));
    try std.testing.expect(!client.isConnected());
    const foreign = client.foreign_server.?;
    try std.testing.expectEqual(types.TABLE_HASH +% 1, foreign.table_hash);
    var msg_buf: [128]u8 = undefined;
    const msg = try std.fmt.bufPrint(&msg_buf, "{f}", .{foreign});
    var want_buf: [128]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "server table 0x{x:0>16}, client table 0x{x:0>16}: upgrade the client", .{ types.TABLE_HASH +% 1, types.TABLE_HASH });
    try std.testing.expectEqualStrings(want, msg);
}

test "a response body that stalls partway fails with Timeout" {
    // Answers the first request with a header for 100 bytes of data, sends
    // 3 of them, then goes quiet until the test is done.
    const Stalling = struct {
        server: std.net.Server,
        done: std.Thread.ResetEvent = .{},

        fn serve(self: *@This()) void {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();
            var req: wire.RequestHeader = undefined;
            _ = conn.stream.readAtLeast(std.mem.asBytes(&req), @sizeOf(wire.RequestHeader)) catch return;
            var resp = std.mem.zeroes(wire.ResponseHeader);
            resp.magic = types.MAGIC;
            resp.version = types.VERSION;
            resp.table_hash = types.TABLE_HASH;
            resp.request_id = req.request_id;
            resp.data_len = 100;
            conn.stream.writeAll(std.mem.asBytes(&resp)) catch return;
            conn.stream.writeAll("abc") catch return;
            self.done.timedWait(5 * std.time.ns_per_s) catch {};
        }
    };
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var srv: Stalling = .{ .server = try addr.listen(.{}) };
    defer srv.server.deinit();
    const thread = try std.Thread.spawn(.{}, Stalling.serve, .{&srv});
    defer thread.join();
    defer srv.done.set();

    var endpoint_buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "127.0.0.1:{d}", .{srv.server.listen_address.getPort()});
    var client = Client.init(std.testing.allocator, endpoint, .{ .timeout_ms = 200 });
    defer client.deinit();
    try client.connect();

    try std.testing.expectError(FloError.Timeout, client.sendRequest(.kv_get, "default", "k", "", ""));
    try std.testing.expect(!client.isConnected());
}

/// Accepts one connection and never reads from it. Closes it when `release`
/// is set or after hold_ms, with zero linger if `reset` so the peer sees a
/// reset, then sets `closed`.
const HoldServer = struct {
    server: std.net.Server,
    hold_ms: u64 = 5_000,
    reset: bool = false,
    release: std.Thread.ResetEvent = .{},
    closed: std.Thread.ResetEvent = .{},
    thread: std.Thread = undefined,
    endpoint_buf: [32]u8 = undefined,
    endpoint: []const u8 = "",

    fn listen() !HoldServer {
        const addr = try std.net.Address.parseIp("127.0.0.1", 0);
        return .{ .server = try addr.listen(.{}) };
    }

    fn start(self: *HoldServer) !void {
        self.endpoint = try std.fmt.bufPrint(&self.endpoint_buf, "127.0.0.1:{d}", .{self.server.listen_address.getPort()});
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *HoldServer) void {
        const conn = self.server.accept() catch return;
        self.release.timedWait(self.hold_ms * std.time.ns_per_ms) catch {};
        if (self.reset) {
            const linger = extern struct { onoff: c_int, linger: c_int }{ .onoff = 1, .linger = 0 };
            std.posix.setsockopt(conn.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&linger)) catch {};
        }
        conn.stream.close();
        self.closed.set();
    }

    fn stop(self: *HoldServer) void {
        self.release.set();
        self.thread.join();
        self.server.deinit();
    }
};

test "isConnectionError: the errors after which a connection can't be reused" {
    for ([_]FloError{ FloError.Timeout, FloError.NotConnected, FloError.UnexpectedEof, FloError.ConnectionFailed }) |err| {
        try std.testing.expect(isConnectionError(err));
    }
    for ([_]FloError{ FloError.NotFound, FloError.BadRequest, FloError.ServerError }) |err| {
        try std.testing.expect(!isConnectionError(err));
    }
}

test "a request on a connection the server reset fails with ConnectionFailed and disconnects" {
    var srv = try HoldServer.listen();
    srv.reset = true;
    try srv.start();
    defer srv.stop();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .timeout_ms = 1_000 });
    defer client.deinit();
    try client.connect();
    srv.release.set();
    srv.closed.wait();
    std.Thread.sleep(50 * std.time.ns_per_ms);

    try std.testing.expectError(FloError.ConnectionFailed, client.sendRequest(.kv_get, "default", "k", "", ""));
    try std.testing.expect(!client.isConnected());
}

test "a failed send disconnects; a send that would block is a Timeout" {
    var srv = try HoldServer.listen();
    try srv.start();
    defer srv.stop();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{});
    defer client.deinit();

    try client.connect();
    try std.testing.expectEqual(FloError.ConnectionFailed, client.sendFailed(error.BrokenPipe));
    try std.testing.expect(!client.isConnected());

    try client.connect();
    try std.testing.expectEqual(FloError.Timeout, client.sendFailed(error.WouldBlock));
    try std.testing.expect(!client.isConnected());
}

test "a connection the server closes is dropped" {
    var srv = try HoldServer.listen();
    try srv.start();
    defer srv.stop();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .timeout_ms = 1_000 });
    defer client.deinit();
    try client.connect();
    srv.release.set();
    srv.closed.wait();

    if (client.sendRequest(.kv_get, "default", "k", "", "")) |resp| {
        var r = resp;
        r.deinit();
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == FloError.UnexpectedEof or err == FloError.ConnectionFailed);
    }
    try std.testing.expect(!client.isConnected());
}

test "timeout_ms 0 never times out, even with a block_ms" {
    var srv = try HoldServer.listen();
    srv.hold_ms = 600;
    try srv.start();
    defer srv.stop();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .timeout_ms = 0 });
    defer client.deinit();
    try client.connect();

    var opts_buf: [8]u8 = undefined;
    var opts = wire.OptionsBuilder.init(&opts_buf);
    try opts.addU32(.block_ms, 100);

    // The call ends only when the server hangs up.
    var timer = try std.time.Timer.start();
    try std.testing.expectError(FloError.UnexpectedEof, client.sendRequest(.stream_read, "default", "k", "", opts.getOptions()));
    try std.testing.expect(timer.read() >= 500 * std.time.ns_per_ms);
}

test "two requests on one connection each read their whole response" {
    var srv = try @import("test_server.zig").OkServer.listen();
    try srv.start();
    defer srv.deinit();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{});
    defer client.deinit();
    try client.connect();

    for (0..2) |_| {
        var resp = try client.sendRequest(.kv_get, "default", "k", "", "");
        defer resp.deinit();
        try std.testing.expectEqual(StatusCode.ok, resp.status);
        try std.testing.expectEqual(@as(usize, 0), resp.data.len);
    }
    try std.testing.expectEqual(@as(u32, 2), srv.requests.load(.monotonic));
}

const fast_retry: retry.RetryPolicy = .{ .max_attempts = 4, .initial_backoff_ms = 1, .max_backoff_ms = 2 };

/// Sends one kv.get to a started server; returns the response's status, or
/// the error.
fn getThrough(srv: *@import("test_server.zig").OkServer, policy: retry.RetryPolicy) !StatusCode {
    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = policy });
    defer client.deinit();
    try client.connect();
    var resp = try client.sendRequest(.kv_get, "default", "k", "", "");
    defer resp.deinit();
    if (resp.status != .ok) {
        const last = client.lastError().?;
        try std.testing.expectEqual(@intFromEnum(resp.status), last.code);
        try std.testing.expectEqualStrings("busy", last.message);
    }
    return resp.status;
}

test "a refusal the server didn't run is sent again as a new request" {
    for ([_]u8{ 10, 12 }) |status| {
        var srv = try @import("test_server.zig").OkServer.listen();
        srv.replies = &.{.{ .status = status, .body = "\x0c\x00\x00busy" }};
        try srv.start();
        defer srv.deinit();
        try std.testing.expectEqual(StatusCode.ok, try getThrough(&srv, fast_retry));
        try std.testing.expectEqual(@as(u32, 2), srv.requests.load(.acquire));
        try std.testing.expect(srv.ids[0] != srv.ids[1]);
    }
}

test "only refusals that didn't run are retried" {
    const Case = struct { reply: @import("test_server.zig").Reply, want: anyerror!StatusCode };
    const cases = [_]Case{
        .{ .reply = .{ .status = 10, .body = "\x0c\x00\x02busy" }, .want = .overloaded }, // may have run
        .{ .reply = .{ .status = 12, .body = "\x0c\x00\x01busy" }, .want = .unavailable }, // ran
        .{ .reply = .{ .status = 8, .body = "\x0c\x00\x00busy" }, .want = .conflict },
        .{ .reply = .{ .status = 10, .body = "\x0c\x00" }, .want = FloError.IncompleteResponse }, // no ran byte
    };
    for (cases) |c| {
        var srv = try @import("test_server.zig").OkServer.listen();
        srv.replies = &.{ c.reply, c.reply, c.reply, c.reply };
        try srv.start();
        defer srv.deinit();
        const got = getThrough(&srv, fast_retry);
        if (c.want) |want| {
            try std.testing.expectEqual(want, try got);
        } else |err| try std.testing.expectError(err, got);
        try std.testing.expectEqual(@as(u32, 1), srv.requests.load(.acquire));
    }
}

test "retries stop at max_attempts and return the last refusal" {
    for ([_]u32{ 4, 1 }) |attempts| {
        var srv = try @import("test_server.zig").OkServer.listen();
        const refused: @import("test_server.zig").Reply = .{ .status = 10, .body = "\x0c\x00\x00busy" };
        srv.replies = &.{ refused, refused, refused, refused, refused };
        try srv.start();
        defer srv.deinit();
        var policy = fast_retry;
        policy.max_attempts = attempts;
        const status = try getThrough(&srv, policy);
        try std.testing.expectEqual(FloError.Overloaded, status.toError());
        try std.testing.expectEqual(attempts, srv.requests.load(.acquire));
    }
}

test "of the limits, only the start rate is sent again, however many tries it takes" {
    const TestServer = @import("test_server.zig");
    const Case = struct { body: []const u8, refused: u32, sent: u32 };
    for ([_]Case{
        .{ .body = "\x29\x00\x00busy", .refused = 1, .sent = 2 },
        .{ .body = "\x29\x00\x00busy", .refused = 5, .sent = 6 }, // more than max_attempts
        .{ .body = "\x2a\x00\x00busy", .refused = 5, .sent = 1 }, // memory_share
    }) |c| {
        var srv = try TestServer.OkServer.listen();
        const refused: TestServer.Reply = .{ .status = 15, .body = c.body };
        const all = [_]TestServer.Reply{refused} ** 5;
        srv.replies = all[0..c.refused];
        try srv.start();
        defer srv.deinit();
        try std.testing.expectEqual(if (c.sent > c.refused) StatusCode.ok else StatusCode.limit, try getThrough(&srv, fast_retry));
        try std.testing.expectEqual(c.sent, srv.requests.load(.acquire));
    }
}

test "a refusal that passes in moments is returned when it doesn't pass in time, or at once with retries off" {
    defer retry.passes_within_ms = 5_000;
    for ([_]struct { u8, []const u8, StatusCode }{
        .{ 15, "\x29\x00\x00busy", .limit }, // start_rate
        .{ 15, "\x2e\x00\x00busy", .limit }, // starts_busy
        .{ 12, "\x32\x00\x00busy", .unavailable }, // keys_behind
    }) |c| for ([_]struct { within: u64, timeout_ms: u32, attempts: u32 }{
        .{ .within = 100, .timeout_ms = 60_000, .attempts = 4 },
        .{ .within = 60_000, .timeout_ms = 100, .attempts = 4 },
        .{ .within = 60_000, .timeout_ms = 60_000, .attempts = 1 },
    }) |by| {
        retry.passes_within_ms = by.within;
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .kv_get, .action = .{ .reply = .{ .status = c[0], .body = c[1] } } }};
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .timeout_ms = by.timeout_ms, .retry = .{ .max_attempts = by.attempts, .initial_backoff_ms = 5, .max_backoff_ms = 20 } });
        defer client.deinit();
        try client.connect();
        var timer = try std.time.Timer.start();
        var resp = try client.sendRequest(.kv_get, "default", "k", "", "");
        defer resp.deinit();
        const took = retry.elapsedMs(&timer);
        try std.testing.expectEqual(c[2], resp.status);
        try std.testing.expectEqualStrings("busy", client.lastError().?.message);
        if (by.attempts == 1) {
            try std.testing.expectEqual(1, srv.countOf(.kv_get));
        } else try std.testing.expect(took >= 90 and took < 20_000);
    };
}

test "a refusal with id 0 is the server's error and drops the connection; an answer to another request is refused" {
    const TestServer = @import("test_server.zig");
    const Case = struct { reply: TestServer.Reply, want: FloError, reason: ?types.Reason };
    for ([_]Case{
        .{ .reply = .{ .status = 15, .body = "\x2b\x00\x00busy", .id = 0 }, .want = FloError.Limit, .reason = .connections_per_address },
        // Not sent again: the server closes after it.
        .{ .reply = .{ .status = 10, .body = "\x0c\x00\x00busy", .id = 0 }, .want = FloError.Overloaded, .reason = .unclassified },
        .{ .reply = .{ .status = 0, .body = "v", .id = 999 }, .want = FloError.IncompleteResponse, .reason = null },
    }) |c| {
        var srv = try TestServer.OkServer.listen();
        srv.replies = &.{c.reply};
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = fast_retry });
        defer client.deinit();
        try client.connect();
        try std.testing.expectError(c.want, client.sendRequest(.kv_get, "default", "k", "", ""));
        try std.testing.expect(!client.isConnected());
        try std.testing.expectEqual(c.reason, if (client.lastError()) |last| last.reason else null);
        try std.testing.expectEqual(@as(u32, 1), srv.requests.load(.acquire));
    }
}

test "a client's retry policy is normalised: max below initial becomes initial" {
    var client = Client.init(std.testing.allocator, "localhost:9000", .{ .retry = .{ .initial_backoff_ms = 200, .max_backoff_ms = 5 } });
    defer client.deinit();
    try std.testing.expectEqual(@as(u64, 200), client.retry.max_backoff_ms);
}

test "an answer whose checksum doesn't match is refused" {
    var srv = try @import("test_server.zig").OkServer.listen();
    srv.replies = &.{.{ .status = 0, .body = "\x07\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00v\x00", .flip_body_byte = true }};
    try srv.start();
    defer srv.deinit();
    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = .{ .max_attempts = 1 } });
    defer client.deinit();
    try client.connect();
    try std.testing.expectError(FloError.InvalidChecksum, client.sendRequest(.kv_get, "default", "k", "", ""));
    try std.testing.expect(!client.isConnected());
}

test "a halted shard's refusals are never retried: outcome_pending, and unavailable with shard_halted" {
    const Reply = @import("test_server.zig").Reply;
    // [reason:u16][ran:u8][message]
    const pending: Reply = .{ .status = 13, .body = "\x1d\x00\x02committed at index 9, applies when the shard resumes" };
    const halted: Reply = .{ .status = 12, .body = "\x1d\x00\x00shard halted at index 8" };
    const leaderless: Reply = .{ .status = 12, .body = "\x05\x00\x00no leader" };
    for ([_]Reply{ pending, halted }) |refusal| {
        var srv = try @import("test_server.zig").OkServer.listen();
        srv.replies = &.{ refusal, refusal, refusal, refusal };
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = fast_retry });
        defer client.deinit();
        try client.connect();
        var resp = try client.sendRequest(.kv_put, "default", "k", "", "");
        defer resp.deinit();
        try std.testing.expectEqual(@as(u32, 1), srv.requests.load(.acquire));
        const last = client.lastError().?;
        try std.testing.expectEqual(types.Reason.shard_halted, last.reason);
        if (refusal.status == 13) {
            try std.testing.expectEqual(FloError.OutcomePending, resp.status.toError());
            try std.testing.expectEqual(types.Ran.unknown, last.ran);
            try std.testing.expectEqualStrings("committed at index 9, applies when the shard resumes", last.message);
        } else {
            try std.testing.expectEqual(FloError.Unavailable, resp.status.toError());
            try std.testing.expectEqual(types.Ran.no, last.ran);
        }
        // Only the refusal that didn't run is one a worker waits out.
        try std.testing.expectEqual(refusal.status == 12, client.refusedHalted(resp.status.toError()));
        try std.testing.expect(!client.refusedUnrun(resp.status.toError()));
    }
    // A leader change is still retried.
    var srv = try @import("test_server.zig").OkServer.listen();
    srv.replies = &.{leaderless};
    try srv.start();
    defer srv.deinit();
    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = fast_retry });
    defer client.deinit();
    try client.connect();
    var resp = try client.sendRequest(.kv_put, "default", "k", "", "");
    defer resp.deinit();
    try std.testing.expectEqual(StatusCode.ok, resp.status);
    try std.testing.expectEqual(@as(u32, 2), srv.requests.load(.acquire));
}

test "an answer claiming more data than an answer can hold is refused before it is read" {
    const Oversized = struct {
        server: std.net.Server,

        fn serve(self: *@This()) void {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();
            var req: wire.RequestHeader = undefined;
            _ = conn.stream.readAtLeast(std.mem.asBytes(&req), @sizeOf(wire.RequestHeader)) catch return;
            var resp = std.mem.zeroes(wire.ResponseHeader);
            resp.magic = types.MAGIC;
            resp.version = types.VERSION;
            resp.table_hash = types.TABLE_HASH;
            resp.request_id = req.request_id;
            // One byte past the bound; nothing follows.
            resp.data_len = Client.max_answer_size - @sizeOf(wire.ResponseHeader) + 1;
            conn.stream.writeAll(std.mem.asBytes(&resp)) catch return;
            var rest: [64]u8 = undefined;
            _ = conn.stream.read(&rest) catch {};
        }
    };
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var srv: Oversized = .{ .server = try addr.listen(.{}) };
    defer srv.server.deinit();
    const thread = try std.Thread.spawn(.{}, Oversized.serve, .{&srv});
    defer thread.join();

    var endpoint_buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "127.0.0.1:{d}", .{srv.server.listen_address.getPort()});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var client = Client.init(failing.allocator(), endpoint, .{ .timeout_ms = 1000, .retry = .{ .max_attempts = 1 } });
    defer client.deinit();
    try client.connect();
    // The failing allocator shows nothing was allocated for the claim.
    try std.testing.expectError(FloError.IncompleteResponse, client.sendRequest(.kv_get, "default", "k", "", ""));
    try std.testing.expect(!client.isConnected());
}

const ScriptServer = @import("test_server.zig").ScriptServer;
const test_key = "flo_key_" ++ "0123456789abcdef" ** 5;
const test_retry: retry.RetryPolicy = .{ .initial_backoff_ms = 1, .max_backoff_ms = 1 };

/// The key a logged request carries, null for none; its checksum must cover it.
fn keyOn(req: []const u8) !?[]const u8 {
    try std.testing.expect(req.len >= 32);
    try std.testing.expectEqual(req.len - 32, std.mem.readInt(u32, req[4..8], .little));
    var crc = std.hash.crc.Crc32Iscsi.init();
    crc.update(req[0..16]);
    crc.update(req[20..]);
    try std.testing.expectEqual(crc.final(), std.mem.readInt(u32, req[16..20], .little));
    if (req[23] == 0) return null;
    try std.testing.expectEqual(1, req[23]);
    return req[req.len - test_key.len ..];
}

fn expectKeyOn(want: ?[]const u8, req: []const u8) !void {
    const got = try keyOn(req);
    if (want) |w| return std.testing.expectEqualStrings(w, got orelse return error.NoKey);
    try std.testing.expect(got == null);
}

/// system.auth's answer: the key's state, no principal, and that a key is
/// needed.
fn keyState(comptime state: u8) @import("test_server.zig").Reply {
    return .{ .status = 0, .body = &.{ state, 0, 1 } };
}

test "the key is shown on connecting, before any request, and not again" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();

    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = " " ++ test_key ++ "\n" });
    defer client.deinit();
    for (0..2) |i| {
        if (i == 0) try client.connect() else try client.reconnect();
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), srv.countOf(.system_auth));
        const shown = srv.requestOf(.system_auth, @intCast(i));
        try expectKeyOn(test_key, shown);
        // An empty namespace, key and body, then the client's key.
        try std.testing.expectEqualStrings("\x00" ** 4 ++ test_key, shown[32..]);
        var r = try client.sendRequest(.kv_put, "ns", "k", "v", "");
        r.deinit();
        try expectKeyOn(null, srv.requestOf(.kv_put, @intCast(i)));
    }
}

test "without a key, connecting sends nothing" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();
    var client = Client.init(std.testing.allocator, srv.endpoint, .{});
    defer client.deinit();
    try client.connect();
    var r = try client.sendRequest(.kv_put, "ns", "k", "v", "");
    r.deinit();
    try std.testing.expectEqual(0, srv.countOf(.system_auth));
}

test "a bad key fails connecting at once, and says why" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .system_auth, .action = .{ .reply = keyState(3) } }};
    try srv.start();
    defer srv.deinit();
    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = test_key });
    defer client.deinit();
    for (0..2) |i| {
        try std.testing.expectError(FloError.Unauthorized, if (i == 0) client.connect() else client.reconnect());
        try std.testing.expect(!client.isConnected());
        try std.testing.expectEqual(types.Reason.bad_key, client.lastError().?.reason);
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), srv.countOf(.system_auth));
    }
}

test "a key the server can't judge yet is asked about again on the same connection, for a time" {
    {
        var srv = try ScriptServer.listen();
        srv.rules = &.{
            .{ .op = .system_auth, .nth = 0, .action = .{ .reply = keyState(4) } },
            .{ .op = .system_auth, .nth = 1, .action = .{ .reply = keyState(4) } },
        };
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = test_key });
        defer client.deinit();
        try client.connect();
        try std.testing.expectEqual(1, srv.connections.load(.monotonic));
        for ([_]?[]const u8{ test_key, null, null }, 0..) |want, i| try expectKeyOn(want, srv.requestOf(.system_auth, @intCast(i)));
    }
    defer retry.passes_within_ms = 5_000;
    for ([_]struct { u64, u32 }{ .{ 100, 60_000 }, .{ 60_000, 100 } }) |by| {
        retry.passes_within_ms = by[0];
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .system_auth, .action = .{ .reply = keyState(4) } }};
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = test_key, .timeout_ms = by[1] });
        defer client.deinit();
        var timer = try std.time.Timer.start();
        const err = if (client.connect()) |_| return error.Connected else |e| e;
        try std.testing.expect(retry.elapsedMs(&timer) < 20_000);
        try std.testing.expectEqual(FloError.Unavailable, err);
        try std.testing.expect(client.refusedUnrun(err) and !notForThisKey(err) and !client.isConnected());
    }
}

test "reconnect goes on until the server knows the key" {
    defer retry.passes_within_ms = 5_000;
    retry.passes_within_ms = 0;
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .system_auth, .nth = 0, .action = .{ .reply = keyState(4) } }};
    try srv.start();
    defer srv.deinit();
    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = test_key });
    defer client.deinit();
    try client.reconnect();
    try std.testing.expect(client.isConnected());
    try std.testing.expectEqual(2, srv.connections.load(.monotonic));
}

test "a timeout while the server is asked again about a key says that the key isn't known yet" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .system_auth, .nth = 0, .action = .{ .reply = keyState(4) } },
        .{ .op = .system_auth, .action = .stall },
    };
    try srv.start();
    defer srv.deinit();
    var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = test_key, .timeout_ms = 1000 });
    defer client.deinit();
    try std.testing.expectError(FloError.Unavailable, client.connect());
    try std.testing.expectEqual(types.Reason.keys_behind, client.lastError().?.reason);
    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.system_auth));
    try std.testing.expect(!client.isConnected());
}

test "connecting with a key needs an answer in time, and one that says the key's state" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]struct { ScriptServer.Action, FloError }{
        .{ .stall, FloError.Timeout },
        .{ .{ .reply = keyState(2) }, FloError.IncompleteResponse },
        .{ .{ .reply = keyState(9) }, FloError.IncompleteResponse },
    }) |c| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .system_auth, .action = c[0] }};
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = test_key, .timeout_ms = 100 });
        defer client.deinit();
        try std.testing.expectError(c[1], client.connect());
        try std.testing.expect(!client.isConnected());
    }
}

test "a client whose text is no key connects nowhere" {
    const secret = test_key[8..];
    for ([_][]const u8{ "", "flo_key_", test_key[0 .. test_key.len - 1], test_key ++ "0", "flo_key_" ++ "ABCDEF0123456789" ** 5, "flo_kez_" ++ secret, "flo_key_" ++ "g" ** 80 }) |bad| {
        var srv = try ScriptServer.listen();
        try srv.start();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .api_key = bad });
        try std.testing.expectError(FloError.InvalidApiKey, client.connect());
        // At once, not after the reconnect's five minutes.
        try std.testing.expectError(FloError.InvalidApiKey, client.reconnect());
        client.deinit();
        srv.deinit();
        try std.testing.expectEqual(0, srv.connections.load(.monotonic));
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "the key is the option's, else FLO_API_KEY's, and FLO_PLAINTEXT_CLIENTS trusts the network" {
    if (!builtin.link_libc or builtin.os.tag == .windows) return error.SkipZigTest;
    defer _ = unsetenv("FLO_API_KEY");
    defer _ = unsetenv("FLO_PLAINTEXT_CLIENTS");
    const other = "flo_key_" ++ "f" ** 80;

    _ = unsetenv("FLO_API_KEY");
    try std.testing.expect(ApiKey.resolve(null) == .none);
    _ = setenv("FLO_API_KEY", "", 1);
    try std.testing.expect(ApiKey.resolve(null) == .none);
    _ = setenv("FLO_API_KEY", other ++ "\n", 1);
    try std.testing.expectEqualStrings(other, &ApiKey.resolve(null).key);
    try std.testing.expectEqualStrings(test_key, &ApiKey.resolve(test_key).key);
    _ = setenv("FLO_API_KEY", "secret", 1);
    try std.testing.expect(ApiKey.resolve(null) == .invalid);
    // Longer than the room for it: refused, not read as unset.
    _ = setenv("FLO_API_KEY", "f" ** 2000, 1);
    try std.testing.expect(ApiKey.resolve(null) == .invalid);

    for ([_]struct { [*:0]const u8, bool }{ .{ "", false }, .{ "yes", false }, .{ " trusted-network\n", true } }) |c| {
        _ = setenv("FLO_PLAINTEXT_CLIENTS", c[0], 1);
        const client = Client.init(std.testing.allocator, "localhost:1", .{});
        try std.testing.expectEqual(c[1], client.trusted_network);
    }
}

test "a key leaves the machine only on a trusted network" {
    // 0.0.0.0 reaches this machine and isn't a loopback address, so it
    // stands in for another host.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();
    var buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buf, "0.0.0.0:{d}", .{srv.server.listen_address.getPort()});

    var refused = Client.init(std.testing.allocator, endpoint, .{ .api_key = test_key });
    defer refused.deinit();
    try std.testing.expectError(FloError.KeyOffLoopback, refused.connect());
    try std.testing.expectError(FloError.KeyOffLoopback, refused.reconnect());
    try std.testing.expect(!refused.isConnected());
    try std.testing.expectEqual(0, srv.connections.load(.monotonic));

    var keyless = Client.init(std.testing.allocator, endpoint, .{});
    try keyless.connect();
    keyless.deinit();

    var trusted = Client.init(std.testing.allocator, endpoint, .{ .api_key = test_key, .trusted_network = true });
    defer trusted.deinit();
    try trusted.connect();
    try expectKeyOn(test_key, srv.requestOf(.system_auth, 0));
}

test "only a loopback address is this machine" {
    for ([_]struct { []const u8, bool }{
        .{ "127.0.0.1", true },         .{ "127.8.9.1", true }, .{ "::1", true },
        .{ "::ffff:127.0.0.1", true },  .{ "10.0.0.7", false }, .{ "128.0.0.1", false },
        .{ "::ffff:10.0.0.7", false },  .{ "::", false },       .{ "0.0.0.0", false },
        .{ "2001:db8::7f00:1", false },
    }) |c| try std.testing.expectEqual(c[1], isLoopback(try std.net.Address.parseIp(c[0], 1)));
}

test "a key's refusal is returned and never sent again; one the node can't judge yet is" {
    const cases = [_]struct { u8, []const u8, FloError, types.Reason }{
        .{ 7, "\x2f\x00\x00says the server", FloError.Unauthorized, .no_key },
        .{ 7, "\x30\x00\x00says the server", FloError.Unauthorized, .bad_key },
        .{ 16, "\x33\x00\x00says the server", FloError.Forbidden, .role_too_low },
        .{ 14, "\x0d\x00\x00says the server", FloError.NoNamespace, .not_found },
    };
    for (cases) |c| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .kv_put, .action = .{ .reply = .{ .status = c[0], .body = c[1] } } }};
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = test_retry });
        defer client.deinit();
        try client.connect();
        var r = try client.sendRequest(.kv_put, "ns", "k", "v", "");
        defer r.deinit();
        try std.testing.expectEqual(@as(anyerror, c[2]), @as(anyerror, r.status.toError()));
        try std.testing.expect(notForThisKey(r.status.toError()));
        try std.testing.expectEqual(c[3], client.lastError().?.reason);
        try std.testing.expectEqualStrings("says the server", client.lastError().?.message);
        try std.testing.expectEqual(1, srv.countOf(.kv_put));
    }
    for ([_][]const u8{ "\x31\x00\x00later", "\x32\x00\x00later" }) |body| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .kv_put, .nth = 0, .action = .{ .reply = .{ .status = 12, .body = body } } }};
        try srv.start();
        defer srv.deinit();
        var client = Client.init(std.testing.allocator, srv.endpoint, .{ .retry = test_retry });
        defer client.deinit();
        try client.connect();
        var r = try client.sendRequest(.kv_put, "ns", "k", "v", "");
        defer r.deinit();
        try std.testing.expect(r.isOk());
        try std.testing.expectEqual(2, srv.countOf(.kv_put));
    }
}

test "deinit wipes the key" {
    var client = Client.init(std.testing.allocator, "localhost:1", .{ .api_key = test_key });
    client.deinit();
    try std.testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&client), test_key[8..24]) == null);
}
