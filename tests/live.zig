//! Live tests against a real flo server: FLO_ENDPOINT names it (CI starts
//! the commit pinned in .github/flo-ref.env), and FLO_BINARY the binary,
//! for the version check. Without FLO_ENDPOINT they skip, except under
//! CI=1, where a missing server is a failure, not a skip.
//! FLO_FAST_EXPIRY_ENDPOINT names a second server, configured to remove a
//! worker silent for a second, for the re-registration test; it skips (or
//! fails under CI=1) the same way. FLO_OPS_JSON names the pinned flo's
//! ops.json, for the status and reason check, which skips (or fails) the
//! same way too.

const std = @import("std");
const flo = @import("flo");

const testing = std.testing;

fn env(name: []const u8) ?[]const u8 {
    return std.posix.getenv(name);
}

/// The endpoint, or a skip (a failure in CI) when none is set.
fn endpoint() ![]const u8 {
    if (env("FLO_ENDPOINT")) |e| return e;
    if (env("CI") != null) return error.NoServerInCI;
    return error.SkipZigTest;
}

/// The key both servers take, if they ask for one. Not FLO_API_KEY, which the
/// tests with a stand-in server would send too.
fn liveKey() ?[]const u8 {
    const key = env("FLO_LIVE_API_KEY") orelse return null;
    return if (key.len > 0) key else null;
}

/// How many of FLO_LIVE_NAMESPACES have been taken.
var namespaces_taken: usize = 0;

/// A namespace of its own, so tests on one server don't see each other's data.
/// The next of FLO_LIVE_NAMESPACES, comma-separated, which the server's operator
/// made for this run: a client with a key may make only 32 itself, fewer than
/// there are tests.
fn freshNamespace(buf: []u8) []const u8 {
    var made = std.mem.tokenizeScalar(u8, env("FLO_LIVE_NAMESPACES") orelse "", ',');
    for (0..namespaces_taken) |_| _ = made.next();
    if (made.next()) |name| {
        namespaces_taken += 1;
        return name;
    }
    return newNamespace(buf);
}

/// One that nobody has made.
fn newNamespace(buf: []u8) []const u8 {
    var bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    return std.fmt.bufPrint(buf, "live-{x}", .{std.mem.readInt(u32, &bytes, .little)}) catch unreachable;
}

const Live = struct {
    client: flo.Client,
    ns_buf: [32]u8 = undefined,
    namespace: []const u8 = "",

    fn init(self: *Live) !void {
        try self.initIn(freshNamespace(&self.ns_buf));
    }

    fn initIn(self: *Live, namespace: []const u8) !void {
        self.namespace = namespace;
        self.client = flo.Client.init(testing.allocator, try endpoint(), .{ .namespace = self.namespace, .timeout_ms = 10_000, .api_key = liveKey() });
        try self.client.connect();
    }

    fn deinit(self: *Live) void {
        self.client.deinit();
    }

    /// Creates the namespace with a write: a read in one never created is
    /// no_namespace, not not_found.
    fn createNamespace(self: *Live) !void {
        var kv = flo.KV.init(&self.client);
        _ = try kv.put("namespace-exists", "x", .{});
    }
};

test "live: the server speaks this SDK's protocol and table" {
    _ = try endpoint();
    const binary = env("FLO_BINARY") orelse {
        if (env("CI") != null) return error.NoBinaryInCI;
        return error.SkipZigTest;
    };
    var home_buf: [64]u8 = undefined;
    const home = try std.fmt.bufPrint(&home_buf, "/tmp/flo-zig-live-home-{d}", .{std.time.milliTimestamp()});
    try std.fs.cwd().makePath(home);
    defer std.fs.cwd().deleteTree(home) catch {};
    var env_map = try std.process.getEnvMap(testing.allocator);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    const run = try std.process.Child.run(.{ .allocator = testing.allocator, .argv = &.{ binary, "version", "--verbose" }, .env_map = &env_map });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    // "... (protocol 3, table 0x7eb599c24442118b; ..."
    const p = std.mem.indexOf(u8, run.stdout, "protocol ") orelse return error.NoProtocol;
    const t = std.mem.indexOf(u8, run.stdout, "table 0x") orelse return error.NoTable;
    const proto_end = std.mem.indexOfScalarPos(u8, run.stdout, p, ',') orelse return error.NoProtocol;
    try testing.expectEqual(flo.VERSION, try std.fmt.parseInt(u8, run.stdout[p + "protocol ".len .. proto_end], 10));
    const hash_start = t + "table 0x".len;
    const hash_end = std.mem.indexOfAnyPos(u8, run.stdout, hash_start, ";) \n") orelse return error.NoTable;
    try testing.expectEqual(flo.TABLE_HASH, try std.fmt.parseInt(u64, run.stdout[hash_start..hash_end], 16));
}

test "live: puts, gets and mgets keys" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var kv = flo.KV.init(&live.client);
    _ = try kv.put("a", "1", .{});
    _ = try kv.put("b", "2", .{});
    var a = (try kv.get("a", .{})).?;
    defer a.deinit(testing.allocator);
    var b = (try kv.get("b", .{})).?;
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("1", a.value);
    var got = try kv.mget(&.{ "a", "missing", "b" }, .{});
    defer got.deinit();
    try testing.expectEqual(@as(usize, 3), got.entries.len);
    try testing.expectEqualStrings("a", got.entries[0].key);
    try testing.expect(got.entries[0].found);
    try testing.expectEqualStrings("1", got.entries[0].value);
    try testing.expectEqual(a.version, got.entries[0].version);
    try testing.expectEqualStrings("missing", got.entries[1].key);
    try testing.expect(!got.entries[1].found);
    try testing.expectEqualStrings("", got.entries[1].value);
    try testing.expectEqual(@as(u64, 0), got.entries[1].version);
    try testing.expectEqualStrings("b", got.entries[2].key);
    try testing.expect(got.entries[2].found);
    try testing.expectEqualStrings("2", got.entries[2].value);
    try testing.expectEqual(b.version, got.entries[2].version);
}

test "live: a key set with a TTL reads back with its expiry" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var kv = flo.KV.init(&live.client);
    const ttl: i64 = 60_000;
    const before = std.time.milliTimestamp();
    _ = try kv.put("ttl", "v", .{ .ttl_ms = @intCast(ttl) });
    const after = std.time.milliTimestamp();
    var got = (try kv.get("ttl", .{})).?;
    defer got.deinit(testing.allocator);
    const expires = got.expires_at_ms orelse return error.NoExpiry;
    try testing.expect(expires >= before + ttl and expires <= after + ttl);

    _ = try kv.put("plain", "v", .{});
    var plain = (try kv.get("plain", .{})).?;
    defer plain.deinit(testing.allocator);
    try testing.expectEqual(@as(?i64, null), plain.expires_at_ms);
}

// A delete frees what the key held, so the version before it is gone.
test "live: a key's history marks the version a delete wrote" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var kv = flo.KV.init(&live.client);
    _ = try kv.put("k", "one", .{});
    try testing.expect(try kv.delete("k", .{}));
    _ = try kv.put("k", "two", .{});
    var history = try kv.history("k", .{});
    defer history.deinit();
    const versions = history.versions;
    try testing.expect(!history.more and !history.stale);
    try testing.expectEqual(@as(usize, 2), versions.len);
    try testing.expect(!versions[0].deleted);
    try testing.expectEqualStrings("two", versions[0].value);
    try testing.expect(versions[1].deleted);
}

test "live: worker info shows a worker's row, metadata and processes" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);
    try actions.register("info-w", null, .{
        .max_concurrency = 4,
        .processes = &.{ .{ .name = "send" }, .{ .name = "events/g", .kind = .stream_consumer } },
        .metadata = "\x00raw\xff",
        .machine_id = "info-host",
    });
    var info = try actions.workerInfo("info-w", .{});
    defer info.deinit();
    try testing.expectEqualStrings("info-w", info.worker.id);
    try testing.expectEqual(flo.WorkerType.action, info.worker.worker_type);
    try testing.expectEqual(@as(u32, 4), info.worker.max_concurrency);
    try testing.expectEqualStrings("info-host", info.worker.machine_id.?);
    try testing.expectEqualStrings("\x00raw\xff", info.metadata.?);
    try testing.expectEqual(@as(usize, 2), info.processes.len);
    try testing.expectEqualStrings("send", info.processes[0].name);
    try testing.expectEqual(flo.ProcessKind.action, info.processes[0].kind);
    try testing.expectEqualStrings("events/g", info.processes[1].name);
    try testing.expectEqual(flo.ProcessKind.stream_consumer, info.processes[1].kind);
    try testing.expectEqual(@as(u64, 0), info.processes[1].run_count);
}

test "live: worker info for a worker the server doesn't know is not found" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var actions = flo.Actions.init(&live.client);
    try testing.expectError(flo.FloError.NotFound, actions.workerInfo("no-such-worker", .{}));
    const last = live.client.lastError().?;
    try testing.expectEqual(@as(u8, 2), last.code);
    try testing.expectEqual(flo.Reason.not_found, last.reason);
}

test "live: the server refuses a registration of more than 1024 processes" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);
    var processes: [1025]flo.ProcessEntry = undefined;
    var names: [1025][8]u8 = undefined;
    for (&processes, &names, 0..) |*p, *n, i| p.* = .{ .name = std.fmt.bufPrint(n, "p{d}", .{i}) catch unreachable };
    try testing.expectError(flo.FloError.BadRequest, actions.register("many-w", null, .{ .processes = &processes }));
    const last = live.client.lastError().?;
    try testing.expectEqual(@as(u8, 3), last.code);
    try testing.expectEqual(flo.Reason.out_of_range, last.reason);
    try testing.expectEqual(flo.Ran.no, last.ran);
    try testing.expectEqualStrings("more than 1024 processes", last.message);
}

test "live: the server refuses a process name or machine id past its limit as too long" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);
    const long_name = [_]u8{'n'} ** 4097;
    try testing.expectError(flo.FloError.BadRequest, actions.register("long-name-w", null, .{ .processes = &.{.{ .name = &long_name }} }));
    var last = live.client.lastError().?;
    try testing.expectEqual(@as(u8, 3), last.code);
    try testing.expectEqual(flo.Reason.field_too_long, last.reason);
    try testing.expectEqual(flo.Ran.no, last.ran);
    try testing.expectEqualStrings("process name longer than 4096 bytes", last.message);

    const long_host = [_]u8{'h'} ** 256;
    try testing.expectError(flo.FloError.BadRequest, actions.register("long-host-w", &.{"job"}, .{ .machine_id = &long_host }));
    last = live.client.lastError().?;
    try testing.expectEqual(@as(u8, 3), last.code);
    try testing.expectEqual(flo.Reason.field_too_long, last.reason);
    try testing.expectEqual(flo.Ran.no, last.ran);
    try testing.expectEqualStrings("machine id longer than 255 bytes", last.message);
}

test "live: kv.history pages a key's versions, newest first, each once" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var kv = flo.KV.init(&live.client);
    var written: [5]u64 = undefined;
    for (&written, 0..) |*v, i| {
        var buf: [4]u8 = undefined;
        v.* = (try kv.put("paged", std.fmt.bufPrint(&buf, "v{d}", .{i}) catch unreachable, .{})).version;
    }

    var seen: [5]u64 = undefined;
    var n: usize = 0;
    var pages: usize = 0;
    var before: ?u64 = null;
    while (true) {
        var page = try kv.history("paged", .{ .limit = 2, .before_version = before });
        defer page.deinit();
        pages += 1;
        // A page can come back empty; stop rather than ask from nothing.
        if (page.versions.len == 0) break;
        for (page.versions) |v| {
            try testing.expect(n < seen.len);
            seen[n] = v.version;
            n += 1;
        }
        if (!page.more) break;
        before = page.versions[page.versions.len - 1].version;
    }
    try testing.expectEqual(@as(usize, 3), pages);
    try testing.expectEqual(@as(usize, 5), n);
    for (seen, 0..) |v, i| try testing.expectEqual(written[written.len - 1 - i], v);

    var past = try kv.history("paged", .{ .before_version = written[0] });
    defer past.deinit();
    try testing.expectEqual(@as(usize, 0), past.versions.len);
    try testing.expect(!past.more);
}

test "live: worker.list with an action lists only the workers that run it" {
    const ep = try endpoint();
    var ns_buf: [32]u8 = undefined;
    const namespace = freshNamespace(&ns_buf);
    var client = flo.Client.init(testing.allocator, ep, .{ .namespace = namespace, .timeout_ms = 10_000, .api_key = liveKey() });
    defer client.deinit();
    try client.connect();
    var actions = flo.Actions.init(&client);
    try actions.register("fw-1", &.{"send"}, .{});
    try actions.register("fw-2", &.{"bill"}, .{});
    try actions.register("fw-3", &.{ "bill", "send" }, .{});

    var send = try actions.listWorkers(.{ .action = "send" });
    defer send.deinit();
    try testing.expectEqual(@as(usize, 2), send.workers.len);
    try testing.expectEqualStrings("fw-1", send.workers[0].id);
    try testing.expectEqualStrings("fw-3", send.workers[1].id);
    var all = try actions.listWorkers(.{});
    defer all.deinit();
    try testing.expectEqual(@as(usize, 3), all.workers.len);
}

/// The `{code, name}` list `field` names in ops.json, as it holds it.
fn expectSameNames(comptime E: type, ops: std.json.Value, field: []const u8) !void {
    const list = (ops.object.get(field) orelse return error.NoSuchList).array.items;
    const fields = @typeInfo(E).@"enum".fields;
    try testing.expectEqual(list.len, fields.len);
    next: for (list) |entry| {
        const code = entry.object.get("code").?.integer;
        const name = entry.object.get("name").?.string;
        inline for (fields) |f| {
            if (f.value == code) {
                if (std.mem.eql(u8, f.name, name)) continue :next;
                break;
            }
        }
        std.debug.print("{s}: the server's {s} {d} is {s}; this SDK has no such value\n", .{ @typeName(E), field, code, name });
        return error.Drift;
    }
}

test "status codes and refusal reasons are the server's" {
    // FLO_OPS_JSON is flo's `zig build gen` output for the pinned commit.
    const path = env("FLO_OPS_JSON") orelse {
        if (env("CI") != null) return error.NoOpsJsonInCI;
        return error.SkipZigTest;
    };
    const text = try std.fs.cwd().readFileAlloc(testing.allocator, path, 16 * 1024 * 1024);
    defer testing.allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    try expectSameNames(flo.StatusCode, parsed.value, "statuses");
    try expectSameNames(flo.Reason, parsed.value, "reasons");

    // Every op the table codes is one this SDK names, under the same code,
    // and sends as a table op.
    for (parsed.value.object.get("ops").?.array.items) |op| {
        const code: u16 = @intCast(op.object.get("code").?.integer);
        const known = std.enums.tagName(flo.OpCode, @enumFromInt(code)) orelse {
            std.debug.print("{s} (0x{x}) is on the server's table; this SDK has no op code for it\n", .{ op.object.get("name").?.string, code });
            return error.Drift;
        };
        if (!flo.wire.isTableOp(@enumFromInt(code))) {
            std.debug.print("{s} (0x{x}) is a table op on the server; this SDK sends it as {s} with a value\n", .{ op.object.get("name").?.string, code, known });
            return error.Drift;
        }
    }
}

test "live: appends to a stream and reads it back in order, with headers" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    const ids = [_]flo.StreamID{
        (try stream.append("events", "one", .{})).id,
        (try stream.append("events", "two", .{ .headers = &.{.{ .key = "source", .value = "live" }} })).id,
        (try stream.append("events", "three", .{})).id,
    };
    var res = try stream.read("events", .{});
    defer res.deinit();
    try testing.expectEqual(@as(usize, 3), res.records.len);
    try testing.expectEqualStrings("one", res.records[0].payload);
    try testing.expectEqualStrings("two", res.records[1].payload);
    try testing.expectEqualStrings("three", res.records[2].payload);
    try testing.expectEqual(@as(usize, 1), res.records[1].headers.len);
    try testing.expectEqualStrings("source", res.records[1].headers[0].key);
    try testing.expectEqualStrings("live", res.records[1].headers[0].value);
    try testing.expectEqual(@as(usize, 0), res.records[0].headers.len);
    try testing.expectEqual(@as(usize, 0), res.records[2].headers.len);
    // Read back in append order, each with the id its append answered.
    for (res.records, ids) |r, id| try testing.expectEqual(id, r.id);
}

test "live: a dequeued message is leased until completed, and an expired lease is delivered again" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var queue = flo.Queue.init(&live.client);
    const seq = try queue.enqueue("jobs", "job-1", .{});
    var res = try queue.dequeue("jobs", 1, .{ .consumer = "c1" });
    defer res.deinit();
    try testing.expectEqual(@as(usize, 1), res.messages.len);
    try testing.expectEqualStrings("job-1", res.messages[0].payload);
    try testing.expectEqual(seq, res.messages[0].seq);
    try testing.expectEqual(@as(u32, 1), res.messages[0].deliveries);
    try testing.expect(res.expires_at_ms > std.time.milliTimestamp());

    // Leased: nothing is ready while it's held.
    var held = try queue.dequeue("jobs", 1, .{ .consumer = "c1" });
    defer held.deinit();
    try testing.expectEqual(@as(usize, 0), held.messages.len);

    var done = try queue.complete("jobs", res.lease, res.messages, .{ .consumer = "c1" });
    defer done.deinit();
    try testing.expectEqual(@as(u32, 1), done.applied);
    try testing.expectEqual(@as(usize, 0), done.refused.len);
    // A second complete: done already.
    var again_done = try queue.complete("jobs", res.lease, res.messages, .{ .consumer = "c1" });
    defer again_done.deinit();
    try testing.expectEqual(@as(u32, 0), again_done.applied);
    try testing.expectEqual(flo.QueueRefusalWhy.gone, again_done.refused[0].why);

    var after = try queue.dequeue("jobs", 1, .{ .consumer = "c1" });
    defer after.deinit();
    try testing.expectEqual(@as(usize, 0), after.messages.len);
    var none = try queue.peek("jobs", 10, .{});
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.messages.len);

    // The shortest lease runs out unreported: the message comes back.
    const lost = try queue.enqueue("jobs", "job-2", .{});
    var first = try queue.dequeue("jobs", 1, .{ .consumer = "c1", .lease_ms = 5000 });
    defer first.deinit();
    try testing.expectEqual(lost, first.messages[0].seq);
    var second = try queue.dequeue("jobs", 1, .{ .consumer = "c1", .block_ms = 15_000 });
    defer second.deinit();
    try testing.expectEqual(@as(usize, 1), second.messages.len);
    try testing.expectEqual(lost, second.messages[0].seq);
    try testing.expectEqual(@as(u32, 2), second.messages[0].deliveries);
    // The first delivery's report is refused; the second's applies.
    var stale = try queue.complete("jobs", first.lease, first.messages, .{ .consumer = "c1" });
    defer stale.deinit();
    try testing.expectEqual(@as(u32, 0), stale.applied);
    try testing.expectEqual(@as(usize, 1), stale.refused.len);
    try testing.expectEqual(flo.QueueRefusalWhy.delivered_again, stale.refused[0].why);
    var fresh = try queue.complete("jobs", second.lease, second.messages, .{ .consumer = "c1" });
    defer fresh.deinit();
    try testing.expectEqual(@as(u32, 1), fresh.applied);
}

test "live: enqueue's delay holds a message back, and purge removes what's left" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var queue = flo.Queue.init(&live.client);
    _ = try queue.enqueue("delayed", "later", .{ .delay_ms = 60_000 });
    var none = try queue.dequeue("delayed", 1, .{});
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.messages.len);
    try testing.expectEqual(@as(u32, 1), try queue.purge("delayed", .{}));
}

test "live: peek shows the next ready messages in dequeue order without taking them" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var queue = flo.Queue.init(&live.client);
    const low = try queue.enqueue("peeked", "later", .{ .priority = 9 });
    const high = try queue.enqueue("peeked", "first", .{ .priority = 1 });
    var seen = try queue.peek("peeked", 10, .{});
    defer seen.deinit();
    try testing.expectEqual(@as(usize, 2), seen.messages.len);
    try testing.expectEqual(high, seen.messages[0].seq);
    try testing.expectEqualStrings("first", seen.messages[0].payload);
    try testing.expectEqual(@as(u32, 1), seen.messages[0].priority);
    try testing.expectEqual(@as(u32, 5), seen.messages[0].size);
    try testing.expectEqual(low, seen.messages[1].seq);

    // Nothing was taken: a dequeue gets the first again.
    var taken = try queue.dequeue("peeked", 1, .{});
    defer taken.deinit();
    try testing.expectEqual(high, taken.messages[0].seq);
}

test "live: a queue's dead letters list by page, requeue with failures reset, and delete; one not dead is refused not_dead" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var queue = flo.Queue.init(&live.client);
    for ([_][]const u8{ "a", "b", "c" }) |p| _ = try queue.enqueue("deadq", p, .{ .priority = 3 });
    try testing.expectError(flo.FloError.NotFound, queue.dlqList("noqueue", .{}));
    var got = try queue.dequeue("deadq", 3, .{ .consumer = "c1" });
    defer got.deinit();
    try testing.expectEqual(@as(usize, 3), got.messages.len);

    var none = try queue.dlqList("deadq", .{});
    none.deinit();
    try testing.expectEqual(@as(usize, 0), none.letters.len);
    try testing.expectEqual(@as(?flo.DlqCursor, null), none.cursor);

    // a and b dead now, with an error; c still leased.
    var killed = try queue.fail("deadq", got.lease, got.messages[0..2], .{ .consumer = "c1", .dead = true, .error_message = "boom" });
    killed.deinit();
    try testing.expectEqual(@as(u32, 2), killed.applied);

    // Two pages of one, oldest dead first.
    var first = try queue.dlqList("deadq", .{ .limit = 1 });
    defer first.deinit();
    try testing.expectEqual(@as(usize, 1), first.letters.len);
    const d = first.letters[0];
    try testing.expectEqual(got.messages[0].seq, d.seq);
    try testing.expectEqualStrings("a", d.payload);
    try testing.expectEqual(@as(u32, 1), d.size);
    try testing.expectEqualStrings("boom", d.error_message);
    try testing.expectEqual(@as(u32, 3), d.priority);
    try testing.expectEqual(@as(u32, 1), d.deliveries);
    try testing.expectEqual(@as(u32, 1), d.failures);
    try testing.expect(d.dead_at_ms >= d.enqueued_at_ms and d.enqueued_at_ms > 0);
    try testing.expect(first.cursor != null);
    var second = try queue.dlqList("deadq", .{ .limit = 1, .after = first.cursor });
    defer second.deinit();
    try testing.expectEqual(@as(usize, 1), second.letters.len);
    try testing.expectEqual(got.messages[1].seq, second.letters[0].seq);
    try testing.expectEqual(@as(?flo.DlqCursor, null), second.cursor);

    // A dry-run delete of a and c: a would go, c isn't dead. Nothing goes.
    const seqs = [_]u64{ got.messages[0].seq, got.messages[2].seq };
    var dry = try queue.dlqDelete("deadq", &seqs, .{ .dry_run = true });
    defer dry.deinit();
    try testing.expectEqual(@as(u32, 1), dry.applied);
    try testing.expectEqual(@as(usize, 1), dry.refused.len);
    try testing.expectEqual(got.messages[2].seq, dry.refused[0].seq);
    try testing.expectEqual(flo.QueueRefusalWhy.not_dead, dry.refused[0].why);
    var still = try queue.dlqList("deadq", .{});
    defer still.deinit();
    try testing.expectEqual(@as(usize, 2), still.letters.len);

    // Requeue a and c: a is ready again; c is refused not_dead.
    var requeued = try queue.dlqRequeue("deadq", &seqs, .{});
    defer requeued.deinit();
    try testing.expectEqual(@as(u32, 1), requeued.applied);
    try testing.expectEqual(flo.QueueRefusalWhy.not_dead, requeued.refused[0].why);
    var back = try queue.dequeue("deadq", 3, .{ .consumer = "c2" });
    defer back.deinit();
    try testing.expectEqual(@as(usize, 1), back.messages.len);
    try testing.expectEqualStrings("a", back.messages[0].payload);
    try testing.expectEqual(@as(u32, 2), back.messages[0].deliveries);

    // Delete all, a batch of one at a time: b, then nothing more.
    var gone = try queue.dlqDelete("deadq", &.{}, .{ .all = true, .limit = 1 });
    defer gone.deinit();
    try testing.expectEqual(@as(u32, 1), gone.applied);
    try testing.expect(!gone.more);
    var empty = try queue.dlqList("deadq", .{});
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.letters.len);
    // A deleted one is gone.
    var twice = try queue.dlqDelete("deadq", &.{got.messages[1].seq}, .{});
    defer twice.deinit();
    try testing.expectEqual(@as(u32, 0), twice.applied);
    try testing.expectEqual(flo.QueueRefusalWhy.gone, twice.refused[0].why);
}

test "live: a group read leases records until acked; an expired lease is read again, a stale report applies nothing, and a nack past max_deliver is dead" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    try testing.expect(try stream.groupCreate("leased", "g", .{ .ack_timeout_ms = 5_000, .max_deliver = 2 }));
    try testing.expect(!try stream.groupCreate("leased", "g", .{ .ack_timeout_ms = 5_000, .max_deliver = 2 }));
    try testing.expectError(flo.FloError.Conflict, stream.groupCreate("leased", "g", .{}));
    _ = try stream.append("leased", "a", .{});
    _ = try stream.append("leased", "b", .{});

    var first = try stream.groupRead("leased", "g", "c1", .{ .count = 10 });
    defer first.deinit();
    try testing.expectEqual(@as(usize, 2), first.records.len);
    try testing.expectEqualStrings("a", first.records[0].payload);
    for (first.records) |r| try testing.expectEqual(@as(u32, 1), r.deliveries);
    var acked = try stream.groupAck("leased", "g", first.lease, first.records[0..1], .{ .consumer = "c1" });
    acked.deinit();
    try testing.expectEqual(@as(u32, 1), acked.applied);

    // c1 holds b; the list and members say so.
    var groups = try stream.groupList("leased", .{});
    defer groups.deinit();
    try testing.expectEqual(@as(usize, 1), groups.groups.len);
    try testing.expectEqual(@as(u32, 1), groups.groups[0].members);
    try testing.expectEqual(@as(u32, 5_000), groups.groups[0].ack_timeout_ms);
    try testing.expectEqual(@as(u8, 2), groups.groups[0].max_deliver);
    var members = try stream.groupMembers("leased", "g", .{});
    defer members.deinit();
    try testing.expectEqualStrings("c1", members.members[0].id);
    try testing.expectEqual(@as(u32, 1), members.members[0].pending);
    try testing.expectError(flo.FloError.NotFound, stream.groupMembers("leased", "nobody", .{}));

    // Nothing new while b is leased and a is acked.
    var none = try stream.groupRead("leased", "g", "c1", .{});
    none.deinit();
    try testing.expectEqual(@as(usize, 0), none.records.len);

    // b's lease runs out: it is read again, its second delivery.
    var again: flo.GroupReadResult = undefined;
    var waited: u32 = 0;
    while (true) : (waited += 250) {
        again = try stream.groupRead("leased", "g", "c2", .{ .block_ms = 250 });
        if (again.records.len > 0) break;
        again.deinit();
        if (waited > 15_000) return error.NeverRedelivered;
    }
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.records.len);
    try testing.expectEqualStrings("b", again.records[0].payload);
    try testing.expectEqual(@as(u32, 2), again.records[0].deliveries);

    // c1's ack of its first delivery is stale: it applies nothing.
    var stale = try stream.groupAck("leased", "g", first.lease, first.records[1..2], .{ .consumer = "c1" });
    defer stale.deinit();
    try testing.expectEqual(@as(u32, 0), stale.applied);
    try testing.expectEqual(@as(usize, 1), stale.refused.len);
    try testing.expectEqual(flo.GroupRefusalWhy.delivered_again, stale.refused[0].why);

    // A nack of the second delivery spends the group's 2 attempts: dead.
    var nacked = try stream.groupNack("leased", "g", again.lease, again.records, .{ .consumer = "c2", .error_message = "boom" });
    nacked.deinit();
    try testing.expectEqual(@as(u32, 1), nacked.applied);
    const info = try stream.groupInfo("leased", "g", .{});
    try testing.expectEqual(@as(u64, 1), info.dead);
    try testing.expectEqual(@as(u64, 0), info.pending);
    var after = try stream.groupRead("leased", "g", "c1", .{});
    after.deinit();
    try testing.expectEqual(@as(usize, 0), after.records.len);
    try testing.expectEqual(@as(u64, 1), try stream.groupDelete("leased", "g", .{}));
}

test "live: a transaction over keys sharing a {tag} commits together, and an untagged key in it is refused keys_not_colocated" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var kv = flo.KV.init(&live.client);

    var txn = try kv.begin("{t}a", .{});
    defer txn.deinit();
    _ = try txn.put("{t}a", "1", .{});
    _ = try txn.put("{t}b", "2", .{});
    const committed = try txn.commit();
    try testing.expectEqual(@as(u16, 2), committed.op_count);
    for ([_][2][]const u8{ .{ "{t}a", "1" }, .{ "{t}b", "2" } }) |kvp| {
        var got = (try kv.get(kvp[0], .{})).?;
        defer got.deinit(testing.allocator);
        try testing.expectEqualStrings(kvp[1], got.value);
    }

    var other = try kv.begin("{t}a", .{});
    defer other.deinit();
    try testing.expectError(flo.FloError.BadRequest, other.put("untagged", "x", .{}));
    const last = live.client.lastError().?;
    try testing.expectEqual(flo.Reason.keys_not_colocated, last.reason);
    try testing.expectEqual(flo.Ran.no, last.ran);
    try other.rollback();
    try testing.expect(try kv.get("untagged", .{}) == null);
}

test "live: the status of a run id the server never minted is not found" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var actions = flo.Actions.init(&live.client);
    try testing.expectError(flo.FloError.NotFound, actions.getStatus("act-0-0", .{}));
}

/// Awaits a task as `worker`, failing the test if none comes within 5 s.
fn awaitOne(actions: *flo.Actions, worker: []const u8, request_key: ?[]const u8) !flo.TaskAssignment {
    return (try actions.awaitTask(worker, &.{"echo"}, .{ .block_ms = 5000, .request_key = request_key })) orelse error.NoTask;
}

test "live: action round trip" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);

    try actions.registerAction("echo", .user, .{ .timeout_ms = 5000, .max_retries = 3 });
    var invoked = try actions.invoke("echo", "ping", .{});
    defer invoked.deinit();

    var task = try awaitOne(&actions, "w1", "rk-1");
    defer task.deinit();
    try testing.expectEqualStrings(invoked.run_id, task.run_id);
    try testing.expectEqualStrings(live.namespace, task.namespace);
    try testing.expectEqual(@as(u32, 1), task.deliveries);
    try testing.expectEqualStrings("echo", task.action);
    try testing.expectEqual(@as(u32, 1), task.attempt);
    try testing.expectEqual(@as(u64, 5000), task.lease_ms);
    try testing.expectEqualStrings("ping", task.payload);
    try testing.expect(task.created_at > 0);

    // The same request key gets the same delivery, not a second one.
    var again = try awaitOne(&actions, "w1", "rk-1");
    defer again.deinit();
    try testing.expectEqualStrings(task.run_id, again.run_id);
    try testing.expectEqual(task.deliveries, again.deliveries);
    try testing.expectEqual(task.term, again.term);
    try testing.expectEqual(task.index, again.index);

    // More than half the lease left: the expiry as it stands.
    const expires = try actions.touch("w1", task.delivery(), .{});
    try testing.expect(expires > std.time.milliTimestamp());
    try testing.expectEqual(expires, try actions.touch("w1", task.delivery(), .{}));

    var stale = task.delivery();
    stale.deliveries = 2;
    try testing.expectError(flo.FloError.StaleReport, actions.complete("w1", stale, "pong", .{}));
    var last = live.client.lastError().?;
    try testing.expectEqual(@as(u8, @intFromEnum(flo.StatusCode.conflict)), last.code);
    try testing.expectEqual(flo.Reason.stale_report, last.reason);
    try testing.expect(std.mem.startsWith(u8, last.message, "stale report:"));

    try actions.complete("w1", task.delivery(), "pong", .{});
    // A resend of a report that applied is ok.
    try actions.complete("w1", task.delivery(), "pong", .{});
    try testing.expectError(flo.FloError.StaleReport, actions.complete("w1", task.delivery(), "other", .{}));
    last = live.client.lastError().?;
    try testing.expectEqualStrings("stale report: the run was completed with another result", last.message);

    var st = try actions.getStatus(invoked.run_id, .{});
    defer st.deinit();
    try testing.expectEqual(flo.RunStatus.completed, st.status);
    try testing.expectEqualStrings("pong", st.output.?);
    try testing.expectEqual(@as(?[]const u8, null), st.outcome);

    // Fail path: a counted failure, then an abandoned delivery that isn't.
    var second = try actions.invoke("echo", "ping-2", .{});
    defer second.deinit();
    var first_try = try awaitOne(&actions, "w1", null);
    defer first_try.deinit();
    try testing.expectEqualStrings(second.run_id, first_try.run_id);
    try actions.fail("w1", first_try.delivery(), "boom", .{ .retry = true, .delay_ms = 0 });
    var retried = try awaitOne(&actions, "w1", null);
    defer retried.deinit();
    try testing.expectEqualStrings(second.run_id, retried.run_id);
    try testing.expectEqual(@as(u32, 2), retried.deliveries);
    try testing.expectEqual(@as(u32, 2), retried.attempt);
    try actions.fail("w1", retried.delivery(), "", .{ .abandoned = true });
    var handed_back = try awaitOne(&actions, "w1", null);
    defer handed_back.deinit();
    try testing.expectEqualStrings(second.run_id, handed_back.run_id);
    try testing.expectEqual(@as(u32, 3), handed_back.deliveries);
    try testing.expectEqual(@as(u32, 2), handed_back.attempt);
    try actions.complete("w1", handed_back.delivery(), "", .{ .outcome = "approved" });
    var named = try actions.getStatus(second.run_id, .{});
    defer named.deinit();
    try testing.expectEqualStrings("approved", named.outcome.?);

    var info = try actions.info("echo", .{});
    defer info.deinit();
    try testing.expectEqual(@as(u64, 5000), info.timeout_ms);
    try testing.expectEqual(@as(u32, 3), info.max_attempts);
    try testing.expectEqual(@as(u64, 0), info.pending);
    try testing.expectEqual(@as(u64, 0), info.running);
    try testing.expectEqual(@as(u64, 2), info.completed);
    try testing.expectEqual(@as(u64, 2), info.latency_count);
    try testing.expectError(flo.FloError.NotFound, actions.info("no-such-action", .{}));
}

test "live: listRuns pages an action's runs newest first, each once, and a run is deleted only once it ends" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);
    try actions.registerAction("echo", .user, .{});
    var ids: [5][]const u8 = undefined;
    var made: usize = 0;
    defer for (ids[0..made]) |id| testing.allocator.free(id);
    while (made < ids.len) : (made += 1) {
        var invoked = try actions.invoke("echo", "x", .{});
        ids[made] = try testing.allocator.dupe(u8, invoked.run_id);
        invoked.deinit();
    }
    var task = try awaitOne(&actions, "w1", null);
    defer task.deinit();
    try actions.complete("w1", task.delivery(), "done", .{});

    var seen: usize = 0;
    var listed = [_]bool{false} ** ids.len;
    var last_at: i64 = std.math.maxInt(i64);
    var after_buf: [64]u8 = undefined;
    var after: ?flo.ActionRunCursor = null;
    var pages: usize = 0;
    while (true) : (pages += 1) {
        try testing.expect(pages < 10);
        var page = try actions.listRuns("echo", .{ .limit = 2, .after = after });
        defer page.deinit();
        try testing.expect(page.runs.len <= 2);
        for (page.runs) |r| {
            try testing.expect(r.created_at_ms <= last_at);
            last_at = r.created_at_ms;
            const at = for (ids, 0..) |id, i| {
                if (std.mem.eql(u8, id, r.run_id)) break i;
            } else return error.TestUnexpectedResult;
            try testing.expect(!listed[at]);
            listed[at] = true;
            const done = std.mem.eql(u8, r.run_id, task.run_id);
            try testing.expectEqual(if (done) flo.RunStatus.completed else flo.RunStatus.pending, r.status);
            try testing.expectEqual(done, r.completed_at_ms != null);
            seen += 1;
        }
        const c = page.cursor orelse break;
        @memcpy(after_buf[0..c.run_id.len], c.run_id);
        after = .{ .created_at_ms = c.created_at_ms, .run_id = after_buf[0..c.run_id.len] };
    }
    try testing.expectEqual(ids.len, seen);

    const live_run = if (std.mem.eql(u8, ids[0], task.run_id)) ids[1] else ids[0];
    try testing.expectError(flo.FloError.BadRequest, actions.runDelete(live_run, .{}));
    try testing.expectEqual(flo.Reason.run_live, live.client.lastError().?.reason);
    try actions.runDelete(task.run_id, .{});
    try testing.expectError(flo.FloError.NotFound, actions.getStatus(task.run_id, .{}));
    try testing.expectError(flo.FloError.NotFound, actions.runDelete(task.run_id, .{}));
    var info = try actions.info("echo", .{});
    defer info.deinit();
    try testing.expectEqual(@as(u64, ids.len - 1), info.pending);
    try testing.expectEqual(@as(u64, 0), info.completed);
}

test "live: an action run's status holds a preview of a long result, and its history the whole, a page at a time" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);

    try actions.registerAction("echo", .user, .{ .timeout_ms = 5000 });
    var invoked = try actions.invoke("echo", "ping", .{});
    defer invoked.deinit();
    var task = try awaitOne(&actions, "w1", null);
    defer task.deinit();
    const result = "r" ** 300;
    try actions.complete("w1", task.delivery(), result, .{ .outcome = "approved" });

    var st = try actions.getStatus(invoked.run_id, .{});
    defer st.deinit();
    try testing.expectEqual(flo.RunStatus.completed, st.status);
    try testing.expectEqualStrings(result[0..256], st.output.?);
    try testing.expect(st.output_truncated and !st.error_truncated);

    var page = try actions.history(invoked.run_id, .{});
    defer page.deinit();
    try testing.expect(!page.has_more and page.cursor == null);
    const want = [_][]const u8{ "action_invoked", "action_delivered", "action_settled", "action_ended" };
    try testing.expectEqual(want.len, page.events.len);
    for (want, page.events) |w, e| try testing.expectEqualStrings(w, e.event_type);
    try testing.expectEqualStrings("ping", page.events[0].detail);
    try testing.expectEqualStrings(result, page.events[2].detail);
    try testing.expectEqualStrings("approved", page.events[2].extra);

    // One event a page: the same events, each once, then no cursor.
    var cursor: ?u64 = null;
    var seen: usize = 0;
    while (true) : (seen += 1) {
        try testing.expect(seen < want.len);
        var one = try actions.history(invoked.run_id, .{ .limit = 1, .cursor = cursor });
        defer one.deinit();
        try testing.expectEqual(@as(usize, 1), one.events.len);
        try testing.expectEqualStrings(want[seen], one.events[0].event_type);
        if (!one.has_more) break;
        cursor = one.cursor.?;
    }
    try testing.expectEqual(want.len - 1, seen);

    try testing.expectError(flo.FloError.NotFound, actions.history("act-0-0", .{}));
}

const Echo = struct {
    var input: [64]u8 = undefined;
    var input_len: usize = 0;

    fn handle(ctx: *flo.ActionContext) anyerror!flo.ActionHandlerResult {
        input_len = @min(ctx.payload.len, input.len);
        @memcpy(input[0..input_len], ctx.payload[0..input_len]);
        return .{ .bytes = try ctx.allocator.dupe(u8, "ok") };
    }
};

fn runWorker(worker: *flo.ActionWorker) void {
    worker.start() catch |err| std.log.err("live worker: {}", .{err});
}

test "live: a worker runs an invoked action, and the run's status then carries its output" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var worker = try flo.ActionWorker.init(std.heap.page_allocator, .{ .endpoint = try endpoint(), .namespace = live.namespace, .api_key = liveKey(), .block_ms = 1000 });
    defer worker.deinit();
    try worker.registerAction("echo", Echo.handle, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&worker});
    defer thread.join();
    defer worker.stop();
    std.Thread.sleep(200 * std.time.ns_per_ms);

    var actions = flo.Actions.init(&live.client);
    const invoked_at = std.time.milliTimestamp();
    var invoked = try actions.invoke("echo", "hi", .{});
    defer invoked.deinit();
    const deadline = std.time.milliTimestamp() + 15_000;
    while (true) {
        var st = try actions.getStatus(invoked.run_id, .{});
        defer st.deinit();
        if (st.status == .completed) {
            try testing.expectEqualStrings("ok", st.output.?);
            try testing.expectEqual(@as(u32, 1), st.attempt);
            try testing.expectEqualStrings(worker.worker_id, st.worker_id.?);
            // On this machine's clock, between the invoke and now.
            const completed = st.completed_at.?;
            try testing.expect(completed >= invoked_at - 1000 and completed <= std.time.milliTimestamp() + 1000);
            try testing.expect(st.started_at.? <= completed);
            break;
        }
        if (std.time.milliTimestamp() > deadline) return error.RunNeverCompleted;
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    try testing.expectEqualStrings("hi", Echo.input[0..Echo.input_len]);
}

const Slow = struct {
    var runs = std.atomic.Value(u32).init(0);

    fn handle(ctx: *flo.ActionContext) anyerror!flo.ActionHandlerResult {
        _ = runs.fetchAdd(1, .monotonic);
        std.Thread.sleep(6500 * std.time.ns_per_ms);
        return .{ .bytes = try ctx.allocator.dupe(u8, "ok") };
    }
};

// A handler past its action's 5 s lease, the shortest the server takes,
// runs once when its worker touches it: without auto_touch the server would take the run back and a
// second worker would run it again. (Two workers, because one runs its
// tasks one at a time and couldn't take the run back while busy with it.)
test "live: auto_touch keeps a long handler from running twice" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var workers: [2]flo.ActionWorker = undefined;
    for (&workers) |*w| {
        w.* = try flo.ActionWorker.init(std.heap.page_allocator, .{ .endpoint = try endpoint(), .namespace = live.namespace, .api_key = liveKey(), .block_ms = 500, .auto_touch = true });
        try w.registerAction("slow", Slow.handle, .{ .timeout_ms = 5000 });
    }
    defer for (&workers) |*w| w.deinit();
    var threads: [2]std.Thread = undefined;
    for (&workers, &threads) |*w, *t| t.* = try std.Thread.spawn(.{}, runWorker, .{w});
    defer for (threads) |t| t.join();
    defer for (&workers) |*w| w.stop();
    std.Thread.sleep(200 * std.time.ns_per_ms);

    var actions = flo.Actions.init(&live.client);
    var invoked = try actions.invoke("slow", "", .{});
    defer invoked.deinit();
    const deadline = std.time.milliTimestamp() + 15_000;
    while (true) {
        var st = try actions.getStatus(invoked.run_id, .{});
        defer st.deinit();
        if (st.status == .completed) break;
        if (std.time.milliTimestamp() > deadline) return error.RunNeverCompleted;
        std.Thread.sleep(50 * std.time.ns_per_ms);
    }
    // A re-run would have started by now.
    std.Thread.sleep(1500 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1), Slow.runs.load(.monotonic));
}

fn fastExpiryEndpoint() ![]const u8 {
    if (env("FLO_FAST_EXPIRY_ENDPOINT")) |e| return e;
    if (env("CI") != null) return error.NoFastExpiryServerInCI;
    return error.SkipZigTest;
}

/// What the re-registration test checks of a worker.list row.
const ListedWorker = struct {
    worker_type: u8,
    max_concurrency: u32,
    registered_at_ms: i64,
    machine_id_buf: [255]u8 = undefined,
    machine_id_len: ?usize = null,

    fn machineId(self: *const ListedWorker) ?[]const u8 {
        return if (self.machine_id_len) |n| self.machine_id_buf[0..n] else null;
    }
};

/// Worker `id` as worker.list shows it, or null, paging to the last page.
fn listedWorker(client: *flo.Client, id: []const u8) !?ListedWorker {
    var actions = flo.Actions.init(client);
    var cursor_buf: [4096]u8 = undefined;
    var cursor: ?[]const u8 = null;
    while (true) {
        var page = try actions.listWorkers(.{ .cursor = cursor });
        defer page.deinit();
        for (page.workers) |w| {
            if (!std.mem.eql(u8, w.id, id)) continue;
            var row: ListedWorker = .{
                .worker_type = @intFromEnum(w.worker_type),
                .max_concurrency = w.max_concurrency,
                .registered_at_ms = w.registered_at_ms,
            };
            if (w.machine_id) |m| {
                @memcpy(row.machine_id_buf[0..m.len], m);
                row.machine_id_len = m.len;
            }
            return row;
        }
        const next = page.cursor orelse return null;
        @memcpy(cursor_buf[0..next.len], next);
        cursor = cursor_buf[0..next.len];
    }
}

test "live: worker.list pages a namespace's workers in id order" {
    const ep = try endpoint();
    var ns_buf: [32]u8 = undefined;
    const namespace = freshNamespace(&ns_buf);
    var client = flo.Client.init(testing.allocator, ep, .{ .namespace = namespace, .timeout_ms = 10_000, .api_key = liveKey() });
    defer client.deinit();
    try client.connect();
    var actions = flo.Actions.init(&client);
    const ids = [_][]const u8{ "lw-1", "lw-2", "lw-3", "lw-4", "lw-5" };
    for (ids) |id| try actions.register(id, &.{"job"}, .{ .max_concurrency = 3, .machine_id = "page-host" });

    var seen: usize = 0;
    var pages: usize = 0;
    var cursor_buf: [4096]u8 = undefined;
    var cursor: ?[]const u8 = null;
    while (true) : (pages += 1) {
        try testing.expect(pages < ids.len); // each page moves the cursor on
        var page = try actions.listWorkers(.{ .limit = 2, .cursor = cursor });
        defer page.deinit();
        try testing.expect(page.workers.len <= 2);
        for (page.workers) |w| {
            try testing.expectEqualStrings(ids[seen], w.id);
            try testing.expectEqual(flo.WorkerType.action, w.worker_type);
            try testing.expectEqual(@as(u32, 3), w.max_concurrency);
            try testing.expectEqualStrings("page-host", w.machine_id.?);
            seen += 1;
        }
        const next = page.cursor orelse break;
        if (cursor) |c| try testing.expect(std.mem.order(u8, next, c) == .gt);
        @memcpy(cursor_buf[0..next.len], next);
        cursor = cursor_buf[0..next.len];
    }
    try testing.expectEqual(ids.len, seen);
    try testing.expectEqual(@as(usize, 2), pages); // pages 0, 1 and 2
}

// The server removes a worker silent past its removal time; the worker's
// next heartbeat is answered not found, and it registers again, as it first
// did, and carries on.
test "live: a worker the server removed registers again on its next heartbeat, and still runs actions" {
    const ep = try fastExpiryEndpoint();
    var ns_buf: [32]u8 = undefined;
    const namespace = freshNamespace(&ns_buf);
    var client = flo.Client.init(testing.allocator, ep, .{ .namespace = namespace, .timeout_ms = 10_000, .api_key = liveKey() });
    defer client.deinit();
    try client.connect();

    // Heartbeats 4 s apart; the server removes it after 1 s of silence.
    var worker = try flo.ActionWorker.init(std.heap.page_allocator, .{
        .endpoint = ep,
        .namespace = namespace,
        .api_key = liveKey(),
        .block_ms = 500,
        .concurrency = 2,
        .heartbeat_interval_ms = 4_000,
        .machine_id = "live-host",
    });
    defer worker.deinit();
    try worker.registerAction("echo", Echo.handle, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&worker});
    defer thread.join();
    defer worker.stop();

    var first: ?ListedWorker = null;
    var removed = false;
    var again: ?ListedWorker = null;
    const deadline = std.time.milliTimestamp() + 15_000;
    while (again == null) {
        if (std.time.milliTimestamp() > deadline) return error.NeverRegisteredAgain;
        const row = try listedWorker(&client, worker.worker_id);
        if (row) |r| {
            if (first == null) first = r else if (removed) again = r;
        } else if (first != null) removed = true;
        std.Thread.sleep(100 * std.time.ns_per_ms);
    }
    const a = first.?;
    const b = again.?;
    try testing.expect(b.registered_at_ms > a.registered_at_ms);
    try testing.expectEqual(@as(u8, 0), b.worker_type); // action
    try testing.expectEqual(@as(u32, 2), b.max_concurrency);
    try testing.expectEqualStrings("live-host", b.machineId().?);
    try testing.expectEqual(a.worker_type, b.worker_type);
    try testing.expectEqual(a.max_concurrency, b.max_concurrency);
    try testing.expectEqualStrings(a.machineId().?, b.machineId().?);

    var actions = flo.Actions.init(&client);
    var invoked = try actions.invoke("echo", "again", .{});
    defer invoked.deinit();
    const run_deadline = std.time.milliTimestamp() + 15_000;
    while (true) {
        var st = try actions.getStatus(invoked.run_id, .{});
        defer st.deinit();
        if (st.status == .completed) {
            try testing.expectEqualStrings("ok", st.output.?);
            try testing.expectEqualStrings(worker.worker_id, st.worker_id.?);
            break;
        }
        if (std.time.milliTimestamp() > run_deadline) return error.RunNeverCompleted;
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
}

/// Names collected across a list's pages, each with how often it came back.
const Seen = struct {
    counts: std.StringHashMap(u32),

    fn init() Seen {
        return .{ .counts = std.StringHashMap(u32).init(testing.allocator) };
    }

    fn deinit(self: *Seen) void {
        var it = self.counts.keyIterator();
        while (it.next()) |k| testing.allocator.free(k.*);
        self.counts.deinit();
    }

    fn add(self: *Seen, name: []const u8) !void {
        if (self.counts.getPtr(name)) |c| {
            c.* += 1;
            return;
        }
        try self.counts.put(try testing.allocator.dupe(u8, name), 1);
    }

    /// Exactly `prefix` 00..`n`-1, each once, and nothing else.
    fn expectExactly(self: *const Seen, comptime prefix: []const u8, n: usize) !void {
        var it = self.counts.iterator();
        while (it.next()) |e| if (e.value_ptr.* != 1 or !std.mem.startsWith(u8, e.key_ptr.*, prefix)) {
            std.debug.print("{s} came back {d} times\n", .{ e.key_ptr.*, e.value_ptr.* });
            return error.WrongNames;
        };
        for (0..n) |i| {
            var buf: [64]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, prefix ++ "{d:0>2}", .{i}) catch unreachable;
            if (!self.counts.contains(name)) {
                std.debug.print("{s} never came back\n", .{name});
                return error.WrongNames;
            }
        }
        try testing.expectEqual(n, self.counts.count());
    }
};

/// Holds the cursor a page returned past that page's deinit.
const Cursor = struct {
    buf: ?[]u8 = null,

    fn set(self: *Cursor, next: []const u8) !void {
        self.deinit();
        self.buf = try testing.allocator.dupe(u8, next);
    }

    fn get(self: *const Cursor) ?[]const u8 {
        return self.buf;
    }

    fn deinit(self: *Cursor) void {
        if (self.buf) |b| testing.allocator.free(b);
        self.buf = null;
    }
};

const PAGE = 3;

fn nameOf(buf: []u8, comptime prefix: []const u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, prefix ++ "{d:0>2}", .{i}) catch unreachable;
}

// On a server of many shards a page holds names from a few at a time, so a
// page can be short with more to come: each pager below stops on the
// cursor or has_more alone.
test "live: kv.scan pages every key back exactly once" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var kv = flo.KV.init(&live.client);
    const n = 40;
    for (0..n) |i| {
        var buf: [16]u8 = undefined;
        _ = try kv.put(nameOf(&buf, "scan-", i), "x", .{});
    }

    var seen = Seen.init();
    defer seen.deinit();
    var cursor: Cursor = .{};
    defer cursor.deinit();
    var pages: usize = 0;
    while (true) {
        pages += 1;
        try testing.expect(pages <= 2 * n); // the cursor moves on
        var page = try kv.scan("", .{ .limit = PAGE, .cursor = cursor.get() });
        defer page.deinit();
        try testing.expect(page.keys.len <= PAGE);
        for (page.keys) |k| try seen.add(k);
        try cursor.set(page.cursor orelse break);
    }
    try testing.expect(pages >= n / PAGE);
    try seen.expectExactly("scan-", n);
}

test "live: listActions pages every action back exactly once" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var actions = flo.Actions.init(&live.client);
    const n = 30;
    for (0..n) |i| {
        var buf: [16]u8 = undefined;
        try actions.registerAction(nameOf(&buf, "act-", i), .user, .{ .timeout_ms = 0 });
    }

    var seen = Seen.init();
    defer seen.deinit();
    var cursor: Cursor = .{};
    defer cursor.deinit();
    var pages: usize = 0;
    while (true) {
        pages += 1;
        try testing.expect(pages <= 2 * n);
        var page = try actions.listActions(.{ .limit = PAGE, .cursor = cursor.get() });
        defer page.deinit();
        try testing.expect(page.actions.len <= PAGE);
        for (page.actions) |a| {
            try testing.expectEqual(@as(u64, 300_000), a.timeout_ms); // 0 registers the default lease
            try seen.add(a.name);
        }
        if (!page.has_more) break;
        try cursor.set(page.cursor orelse return error.MoreWithoutCursor);
    }
    try testing.expect(pages >= n / PAGE);
    try seen.expectExactly("act-", n);
}

test "live: workflow listDefinitions pages every definition back exactly once" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var workflow = flo.Workflow.init(&live.client);
    const n = 30;
    for (0..n) |i| {
        var name_buf: [16]u8 = undefined;
        const name = nameOf(&name_buf, "wf-", i);
        var yaml_buf: [256]u8 = undefined;
        const yaml = try std.fmt.bufPrint(&yaml_buf,
            \\kind: Workflow
            \\name: {s}
            \\version: 1.0.0
            \\start:
            \\  run: "@actions/zig-runs-unserved"
            \\  transitions:
            \\    success: flo.Completed
            \\    failure: flo.Failed
            \\
        , .{name});
        try workflow.create(name, yaml, .{});
    }

    var seen = Seen.init();
    defer seen.deinit();
    var cursor: Cursor = .{};
    defer cursor.deinit();
    var pages: usize = 0;
    while (true) {
        pages += 1;
        try testing.expect(pages <= 2 * n);
        var page = try workflow.listDefinitions(testing.allocator, .{ .limit = PAGE, .cursor = cursor.get() });
        defer page.deinit();
        try testing.expect(page.definitions.len <= PAGE);
        for (page.definitions) |e| try seen.add(e.name);
        if (!page.has_more) break;
        try cursor.set(page.cursor orelse return error.MoreWithoutCursor);
    }
    try testing.expect(pages >= n / PAGE);
    try seen.expectExactly("wf-", n);
}

test "live: processing list pages every job back exactly once" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var processing = flo.Processing.init(&live.client);
    // A kv sink: outside the default namespace, a many-shard server refuses
    // a stream or queue sink that isn't on the job's shard.
    const n = 20;
    for (0..n) |i| {
        var name_buf: [16]u8 = undefined;
        const name = nameOf(&name_buf, "job-", i);
        var yaml_buf: [256]u8 = undefined;
        const yaml = try std.fmt.bufPrint(&yaml_buf,
            \\kind: Processing
            \\name: {s}
            \\sources:
            \\  - stream:
            \\      name: {s}-in
            \\sinks:
            \\  - kv:
            \\      key_prefix: {s}-out
            \\
        , .{ name, name, name });
        const job_id = processing.submit(testing.allocator, yaml, .{}) catch |err| {
            if (live.client.lastError()) |last| std.debug.print("submit: {s}\n", .{last.message});
            return err;
        };
        testing.allocator.free(job_id);
    }

    var seen = Seen.init();
    defer seen.deinit();
    var cursor: Cursor = .{};
    defer cursor.deinit();
    var pages: usize = 0;
    while (true) {
        pages += 1;
        try testing.expect(pages <= 2 * n);
        var page = try processing.list(testing.allocator, .{ .limit = PAGE, .cursor = cursor.get() });
        defer page.deinit();
        try testing.expect(page.jobs.len <= PAGE);
        for (page.jobs) |e| try seen.add(e.name);
        if (!page.has_more) break;
        try cursor.set(page.cursor orelse return error.MoreWithoutCursor);
    }
    try testing.expect(pages >= n / PAGE);
    try seen.expectExactly("job-", n);
}

test "live: a running job can't be removed; a cancelled one can, and is then gone" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var processing = flo.Processing.init(&live.client);
    const yaml =
        \\kind: Processing
        \\name: removable
        \\sources:
        \\  - stream:
        \\      name: removable-in
        \\sinks:
        \\  - kv:
        \\      key_prefix: removable-out
        \\
    ;
    const job_id = try processing.submit(testing.allocator, yaml, .{});
    defer testing.allocator.free(job_id);
    var st = try processing.status(testing.allocator, job_id, .{});
    defer st.deinit();
    try testing.expectEqualStrings("removable", st.name);
    try testing.expectEqualStrings(yaml, st.yaml);

    try testing.expectError(flo.FloError.Conflict, processing.remove(job_id, .{}));
    try testing.expectEqual(flo.Reason.job_running, live.client.lastError().?.reason);
    try processing.cancel(job_id, .{});
    try processing.remove(job_id, .{});
    try testing.expectError(flo.FloError.NotFound, processing.status(testing.allocator, job_id, .{}));
}

/// Creates a workflow whose runs wait for a signal no test sends, so they
/// stay open for signals and cancels. (A run of an action no one registered
/// would stay open too, waiting for the action up to the server's
/// missing_action_wait_ms, but a signal wait doesn't hang on that setting.)
fn createWaitingWorkflow(workflow: *flo.Workflow, name: []const u8) !void {
    var yaml_buf: [512]u8 = undefined;
    const yaml = try std.fmt.bufPrint(&yaml_buf,
        \\kind: Workflow
        \\name: {s}
        \\version: 1.0.0
        \\terminals:
        \\  Approved:
        \\    status: completed
        \\  Rejected:
        \\    status: failed
        \\start:
        \\  wait_for_signal:
        \\    type: never-sent
        \\    timeout_ms: 600000
        \\  transitions:
        \\    success: Approved
        \\    timeout: Rejected
        \\
    , .{name});
    try workflow.create(name, yaml, .{});
}

/// A run listRuns returned, owned.
const ListedRun = struct { run_id: []u8, workflow: []u8, created_at: i64 };

/// Every run listRuns pages back for `workflow_name` (null for all), in
/// the order the pages gave them; checks each page's limit and the order.
fn listAllRuns(workflow: *flo.Workflow, workflow_name: ?[]const u8, out: *std.ArrayList(ListedRun)) !void {
    var cursor: Cursor = .{};
    defer cursor.deinit();
    var pages: usize = 0;
    while (true) {
        pages += 1;
        try testing.expect(pages <= 100);
        var page = try workflow.listRuns(testing.allocator, .{ .workflow_name = workflow_name, .limit = PAGE, .cursor = cursor.get() });
        defer page.deinit();
        try testing.expect(page.runs.len <= PAGE);
        for (page.runs) |r| {
            const run_id = try testing.allocator.dupe(u8, r.run_id);
            errdefer testing.allocator.free(run_id);
            const name = try testing.allocator.dupe(u8, r.workflow);
            errdefer testing.allocator.free(name);
            try out.append(testing.allocator, .{ .run_id = run_id, .workflow = name, .created_at = r.created_at });
        }
        if (!page.has_more) break;
        try cursor.set(page.cursor orelse return error.MoreWithoutCursor);
    }
    // Newest first, then by id: strictly, so no run came back twice.
    for (out.items[0..out.items.len -| 1], out.items[@min(1, out.items.len)..]) |a, b| {
        const ordered = a.created_at > b.created_at or (a.created_at == b.created_at and std.mem.lessThan(u8, a.run_id, b.run_id));
        if (!ordered) {
            std.debug.print("{s}@{d} came before {s}@{d}\n", .{ a.run_id, a.created_at, b.run_id, b.created_at });
            return error.OutOfOrder;
        }
    }
}

fn freeRuns(runs: *std.ArrayList(ListedRun)) void {
    for (runs.items) |r| {
        testing.allocator.free(r.run_id);
        testing.allocator.free(r.workflow);
    }
    runs.deinit(testing.allocator);
}

test "live: a workflow run is deleted only once it ends" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var workflow = flo.Workflow.init(&live.client);
    try createWaitingWorkflow(&workflow, "rd-wf");
    const id = try workflow.start(testing.allocator, "rd-wf", "{}", .{});
    defer testing.allocator.free(id);
    try testing.expectError(flo.FloError.BadRequest, workflow.runDelete(id, .{}));
    try testing.expectEqual(flo.Reason.run_live, live.client.lastError().?.reason);
    try workflow.cancel(id, null, .{});
    try workflow.runDelete(id, .{});
    try testing.expectError(flo.FloError.NotFound, workflow.status(testing.allocator, id, .{}));
    try testing.expectError(flo.FloError.NotFound, workflow.runDelete(id, .{}));
}

test "live: a workflow run started with a client-chosen id is deleted on whichever shard its workflow is, and the id may start again" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var workflow = flo.Workflow.init(&live.client);
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }) |w| {
        var name_buf: [16]u8 = undefined;
        var id_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "rdc-{s}", .{w});
        const id = try std.fmt.bufPrint(&id_buf, "chosen-{s}", .{w});
        try createWaitingWorkflow(&workflow, name);
        const got = try workflow.start(testing.allocator, name, "{}", .{ .run_id = id });
        testing.allocator.free(got);
        try testing.expectError(flo.FloError.BadRequest, workflow.runDelete(id, .{}));
        try testing.expectEqual(flo.Reason.run_live, live.client.lastError().?.reason);
        try workflow.cancel(id, null, .{});
        try workflow.runDelete(id, .{});
        try testing.expectError(flo.FloError.NotFound, workflow.status(testing.allocator, id, .{}));
        try testing.expectError(flo.FloError.NotFound, workflow.runDelete(id, .{}));
        const again = try workflow.start(testing.allocator, name, "{}", .{ .run_id = id });
        defer testing.allocator.free(again);
        try testing.expectEqualStrings(id, again);
    }
}

test "live: workflow listRuns pages every run back exactly once, newest first" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var workflow = flo.Workflow.init(&live.client);
    const names = [_][]const u8{ "runs-a", "runs-b", "runs-c", "runs-d" };
    const per = 4;
    var started: [names.len * per][]u8 = undefined;
    var n: usize = 0;
    defer for (started[0..n]) |id| testing.allocator.free(id);
    for (names) |name| try createWaitingWorkflow(&workflow, name);
    for (0..per) |_| for (names) |name| {
        started[n] = try workflow.start(testing.allocator, name, "{}", .{});
        n += 1;
    };

    // Every workflow's runs.
    var all: std.ArrayList(ListedRun) = .empty;
    defer freeRuns(&all);
    try listAllRuns(&workflow, null, &all);
    try testing.expectEqual(started.len, all.items.len);
    for (started, 0..) |id, i| {
        const listed = for (all.items) |r| {
            if (std.mem.eql(u8, r.run_id, id)) break r;
        } else {
            std.debug.print("run {s} never came back\n", .{id});
            return error.MissingRun;
        };
        try testing.expectEqualStrings(names[i % names.len], listed.workflow);
    }

    // One workflow's runs: exactly the ones it started.
    var one: std.ArrayList(ListedRun) = .empty;
    defer freeRuns(&one);
    try listAllRuns(&workflow, "runs-b", &one);
    try testing.expectEqual(@as(usize, per), one.items.len);
    for (one.items) |r| try testing.expectEqualStrings("runs-b", r.workflow);
    for (started, 0..) |id, i| if (i % names.len == 1) {
        for (one.items) |r| {
            if (std.mem.eql(u8, r.run_id, id)) break;
        } else return error.MissingRun;
    };
}

test "live: a run started with a client-chosen id is found by that id, and a later start of the id on another workflow is refused" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var workflow = flo.Workflow.init(&live.client);
    const others = [_][]const u8{ "chosen-b", "chosen-c", "chosen-d", "chosen-e", "chosen-f", "chosen-g" };
    try createWaitingWorkflow(&workflow, "chosen-a");
    for (others) |name| try createWaitingWorkflow(&workflow, name);

    var uuid_buf: [36]u8 = undefined;
    var raw: [16]u8 = undefined;
    std.crypto.random.bytes(&raw);
    const uuid = std.fmt.bufPrint(&uuid_buf, "{x}-{x}-{x}-{x}-{x}", .{ raw[0..4], raw[4..6], raw[6..8], raw[8..10], raw[10..16] }) catch unreachable;

    for ([_][]const u8{ "order-123", "run-1", uuid }) |id| {
        const got = try workflow.start(testing.allocator, "chosen-a", "{}", .{ .run_id = id });
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(id, got);

        const st = try workflow.status(testing.allocator, id, .{});
        defer st.deinit(testing.allocator);
        try testing.expectEqualStrings(id, st.run_id);
        try testing.expectEqualStrings("chosen-a", st.workflow);
        // A running run keeps its input.
        try testing.expectEqualStrings("{}", st.input);

        try workflow.signal(id, "nudge", "{}", .{});

        // The id is this run's on any workflow, whichever shard holds it.
        for (others) |name| {
            try testing.expectError(flo.FloError.Conflict, workflow.start(testing.allocator, name, "{}", .{ .run_id = id }));
        }

        try workflow.cancel(id, "done", .{});
        const after = try workflow.status(testing.allocator, id, .{});
        defer after.deinit(testing.allocator);
        try testing.expectEqualStrings("cancelled", after.status);
        try testing.expectEqualStrings("chosen-a", after.workflow);
        // An ended run's input is in its history, not its status.
        try testing.expectEqualStrings("", after.input);
        try testing.expect(!after.output_truncated);

        var hist = try workflow.history(testing.allocator, id, .{});
        defer hist.deinit();
        try testing.expect(!hist.has_more and hist.cursor == null);
        try testing.expect(hist.events.len >= 2);
        try testing.expectEqualStrings("workflow_started", hist.events[0].event_type);
        try testing.expectEqualStrings("workflow_cancelled", hist.events[hist.events.len - 1].event_type);
        for (hist.events[1..], hist.events[0 .. hist.events.len - 1]) |e, before| try testing.expect(e.timestamp_ms >= before.timestamp_ms);
        // Newest first is the same events the other way round.
        var back = try workflow.history(testing.allocator, id, .{ .newest_first = true });
        defer back.deinit();
        try testing.expectEqual(hist.events.len, back.events.len);
        for (hist.events, 0..) |e, i| try testing.expectEqualStrings(e.event_type, back.events[back.events.len - 1 - i].event_type);
    }
}

test "live: stream info of a stream that doesn't exist is not found" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    // The namespace exists, the stream doesn't.
    _ = try stream.append("present", "x", .{});
    try testing.expectError(flo.FloError.NotFound, stream.info("absent", .{}));
    const info = try stream.info("present", .{});
    try testing.expectEqual(@as(u64, 1), info.count);
}

test "live: a read in a namespace never created is no_namespace" {
    var live: Live = .{ .client = undefined };
    try live.initIn(newNamespace(&live.ns_buf));
    defer live.deinit();
    var kv = flo.KV.init(&live.client);
    try testing.expectError(flo.FloError.NoNamespace, kv.get("k", .{}));
    try testing.expectError(flo.FloError.NoNamespace, kv.scan("", .{}));
    // A write creates it; the read then finds no key.
    _ = try kv.put("other", "x", .{});
    try testing.expect((try kv.get("k", .{})) == null);
}

const StopAfterOne = struct {
    var worker: ?*flo.StreamWorker = null;
    var handled = std.atomic.Value(u32).init(0);

    /// Cut short by the stop, as a long handler checking `stopping` is.
    fn handle(ctx: *flo.StreamContext) anyerror!void {
        _ = handled.fetchAdd(1, .monotonic);
        worker.?.stop();
        if (ctx.stopping()) return error.Stopped;
    }

    fn run(w: *flo.StreamWorker) void {
        w.start() catch |err| std.log.err("live stream worker: {}", .{err});
    }
};

test "live: a stream worker stopped mid-batch abandons the record its stop cut short and those unstarted: read again with deliveries 2, none dead" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    // One attempt: a record whose hand-back counted a failure would be dead.
    _ = try stream.groupCreate("stopping", "g", .{ .max_deliver = 1 });
    for ([_][]const u8{ "a", "b", "c" }) |p| _ = try stream.append("stopping", p, .{});

    var w = try flo.StreamWorker.init(testing.allocator, .{ .endpoint = try endpoint(), .namespace = live.namespace, .api_key = liveKey(), .stream = "stopping", .group = "g", .consumer = "c1", .batch_size = 3, .block_ms = 500 }, StopAfterOne.handle);
    defer w.deinit();
    StopAfterOne.worker = &w;
    StopAfterOne.handled.store(0, .monotonic);
    const thread = try std.Thread.spawn(.{}, StopAfterOne.run, .{&w});
    thread.join();
    try testing.expectEqual(@as(u32, 1), StopAfterOne.handled.load(.monotonic));

    // Ready at once, not after the 30 s lease.
    var again = try stream.groupRead("stopping", "g", "c2", .{ .count = 10, .block_ms = 1000 });
    defer again.deinit();
    try testing.expectEqual(@as(usize, 3), again.records.len);
    try testing.expectEqualStrings("a", again.records[0].payload);
    for (again.records) |r| try testing.expectEqual(@as(u32, 2), r.deliveries);
    const info = try stream.groupInfo("stopping", "g", .{});
    try testing.expectEqual(@as(u64, 0), info.dead);
    try testing.expectEqual(@as(u64, 3), info.leased);
}

test "live: a record abandoned more times than max_deliver is not dead; a nack is" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    _ = try stream.groupCreate("abandoned", "g", .{ .max_deliver = 2 });
    _ = try stream.append("abandoned", "x", .{});

    for (1..5) |n| {
        var got = try stream.groupRead("abandoned", "g", "c1", .{ .block_ms = 1000 });
        defer got.deinit();
        try testing.expectEqual(@as(usize, 1), got.records.len);
        try testing.expectEqual(@as(u32, @intCast(n)), got.records[0].deliveries);
        var back = try stream.groupNack("abandoned", "g", got.lease, got.records, .{ .consumer = "c1", .abandon = true });
        defer back.deinit();
        try testing.expectEqual(@as(u32, 1), back.applied);
    }
    try testing.expectEqual(@as(u64, 0), (try stream.groupInfo("abandoned", "g", .{})).dead);
    try testing.expectEqual(@as(u64, 1), (try stream.groupInfo("abandoned", "g", .{})).ready);

    // The server refuses abandon with an error, too; sent by hand past the
    // SDK's own check.
    var got = try stream.groupRead("abandoned", "g", "c1", .{ .block_ms = 1000 });
    defer got.deinit();
    var buf: [128]u8 = undefined;
    var bw: std.Io.Writer = .fixed(&buf);
    try bw.writeInt(u16, 1, .little);
    try bw.writeAll("g");
    try bw.writeInt(u16, 2, .little);
    try bw.writeAll("c1");
    try bw.writeInt(u64, got.lease.term, .little);
    try bw.writeInt(u64, got.lease.index, .little);
    try bw.writeInt(u32, 1, .little);
    try bw.writeInt(u64, got.records[0].id.timestamp_ms, .little);
    try bw.writeInt(u64, got.records[0].id.sequence, .little);
    try bw.writeInt(u32, got.records[0].deliveries, .little);
    try bw.writeInt(u16, 4, .little);
    try bw.writeAll("boom");
    var resp = try live.client.sendRequest(.stream_group_nack, live.namespace, "abandoned", bw.buffered(), "\x34\x00");
    resp.deinit();
    try testing.expectEqual(flo.StatusCode.bad_request, resp.status);

    // Two failures spend the group's 2 attempts: dead.
    var failed = try stream.groupNack("abandoned", "g", got.lease, got.records, .{ .consumer = "c1" });
    failed.deinit();
    try testing.expectEqual(@as(u32, 1), failed.applied);
    var last = try stream.groupRead("abandoned", "g", "c1", .{ .block_ms = 1000 });
    defer last.deinit();
    var dead = try stream.groupNack("abandoned", "g", last.lease, last.records, .{ .consumer = "c1" });
    dead.deinit();
    try testing.expectEqual(@as(u64, 1), (try stream.groupInfo("abandoned", "g", .{})).dead);
}

test "live: a nack carries a 1024-byte error; the server refuses a longer one" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    _ = try stream.append("nack-error", "x", .{});
    var got = try stream.groupRead("nack-error", "g", "c1", .{ .block_ms = 1000 });
    defer got.deinit();
    try testing.expectEqual(@as(usize, 1), got.records.len);

    // Past the SDK's check, by hand: the server's own bound.
    var buf: [128 + flo.MAX_NACK_ERROR + 1]u8 = undefined;
    var bw: std.Io.Writer = .fixed(&buf);
    try bw.writeInt(u16, 1, .little);
    try bw.writeAll("g");
    try bw.writeInt(u16, 2, .little);
    try bw.writeAll("c1");
    try bw.writeInt(u64, got.lease.term, .little);
    try bw.writeInt(u64, got.lease.index, .little);
    try bw.writeInt(u32, 1, .little);
    try bw.writeInt(u64, got.records[0].id.timestamp_ms, .little);
    try bw.writeInt(u64, got.records[0].id.sequence, .little);
    try bw.writeInt(u32, got.records[0].deliveries, .little);
    try bw.writeInt(u16, flo.MAX_NACK_ERROR + 1, .little);
    try bw.splatByteAll('e', flo.MAX_NACK_ERROR + 1);
    var resp = try live.client.sendRequest(.stream_group_nack, live.namespace, "nack-error", bw.buffered(), "");
    resp.deinit();
    try testing.expectEqual(flo.StatusCode.bad_request, resp.status);
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "1024") != null);

    const longest = "e" ** flo.MAX_NACK_ERROR;
    try testing.expectError(flo.FloError.ValueTooLarge, stream.groupNack("nack-error", "g", got.lease, got.records, .{ .consumer = "c1", .error_message = longest ++ "e" }));
    var nacked = try stream.groupNack("nack-error", "g", got.lease, got.records, .{ .consumer = "c1", .error_message = longest });
    defer nacked.deinit();
    try testing.expectEqual(@as(u32, 1), nacked.applied);
    try testing.expectEqual(@as(usize, 0), nacked.refused.len);
}

test "live: a report to a deleted group is not found" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    _ = try stream.append("deleted-group", "x", .{});
    var got = try stream.groupRead("deleted-group", "g", "c1", .{ .block_ms = 1000 });
    defer got.deinit();
    try testing.expectEqual(@as(usize, 1), got.records.len);
    _ = try stream.groupDelete("deleted-group", "g", .{});
    try testing.expectError(flo.FloError.NotFound, stream.groupAck("deleted-group", "g", got.lease, got.records, .{ .consumer = "c1" }));
    try testing.expectEqual(flo.Reason.not_found, live.client.lastError().?.reason);
    try testing.expectError(flo.FloError.NotFound, stream.groupNack("deleted-group", "g", got.lease, got.records, .{ .consumer = "c1", .abandon = true }));
}

/// 5000 points over three series, two to a time, each valued its write
/// order, from `base` ns on: the write order is the (time, write) order.
const ts_points = 5000;

fn writeTsPoints(ts: *flo.TimeSeries, measurement: []const u8, base: i64) !void {
    const hosts = [_][]const u8{ "host=a", "host=b", "host=c" };
    for (0..ts_points) |i| {
        const at = base + @as(i64, @intCast(i / 2)) * 1000;
        const w = try ts.write(measurement, @floatFromInt(i), .{ .tags = hosts[i % 3], .time_ns = at });
        try testing.expectEqual(at, w.time_ns);
    }
}

test "live: ts.read pages 5000 points over three series in both orders, each once and in order" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var ts = flo.TimeSeries.init(&live.client);
    const base: i64 = @intCast(std.time.nanoTimestamp() - 10 * std.time.ns_per_min);
    try writeTsPoints(&ts, "load", base);

    // Oldest first, through the iterator.
    var it = ts.readAll("load", .{ .limit = 700 });
    defer it.deinit();
    var n: usize = 0;
    while (try it.next()) |p| : (n += 1) {
        try testing.expectEqual(@as(f64, @floatFromInt(n)), p.value);
        try testing.expectEqual(base + @as(i64, @intCast(n / 2)) * 1000, p.time_ns);
    }
    try testing.expectEqual(@as(usize, ts_points), n);

    // Newest first, page by page until the cursor is none.
    var cursor_buf: [flo.timeseries.CURSOR_LEN]u8 = undefined;
    var cursor: ?[]const u8 = null;
    var want: usize = ts_points;
    var pages: usize = 0;
    while (true) {
        pages += 1;
        var page = try ts.read("load", .{ .limit = 999, .order = .newest_first, .cursor = cursor });
        defer page.deinit();
        for (page.points) |p| {
            want -= 1;
            try testing.expectEqual(@as(f64, @floatFromInt(want)), p.value);
        }
        const next = page.cursor orelse break;
        @memcpy(cursor_buf[0..next.len], next);
        cursor = cursor_buf[0..next.len];
    }
    try testing.expectEqual(@as(usize, 0), want);
    try testing.expect(pages >= 6);

    // Newest first with limit 1 is the last point written.
    var last = try ts.read("load", .{ .limit = 1, .order = .newest_first });
    defer last.deinit();
    try testing.expectEqual(@as(usize, 1), last.points.len);
    try testing.expectEqual(@as(f64, ts_points - 1), last.points[0].value);
    try testing.expect(last.cursor != null);

    // A tag filter takes only its series.
    var b = ts.readAll("load", .{ .tags = "host=b" });
    defer b.deinit();
    var b_count: usize = 0;
    while (try b.next()) |p| : (b_count += 1) try testing.expectEqual(@as(f64, 1), @mod(p.value, 3));
    // i % 3 == 1 for i below 5000.
    try testing.expectEqual(@as(usize, (ts_points + 1) / 3), b_count);

    // A raw FloQL answer of more than 4096 points is refused, with the server's text.
    try testing.expectError(flo.FloError.BadRequest, ts.floql("load[1h]", .{}));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "the answer holds more than 4096 points; aggregate them, narrow the query, or page through them with ts read") != null);
    // Within the cap it answers, in ms.
    var small = try ts.floql("load{host=\"a\"}[1h] | window(1m) | count()", .{});
    defer small.deinit();
    try testing.expect(small.series.len >= 1);
}

test "live: a point written at a time that isn't a whole ms reads back at exactly that time" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var ts = flo.TimeSeries.init(&live.client);
    const at: i64 = 1_700_000_000_123_456_789;
    const w = try ts.write("exact", 2.5, .{ .field = "f", .time_ns = at });
    try testing.expectEqual(at, w.time_ns);
    var page = try ts.read("exact", .{ .field = "f", .from_ns = at, .to_ns = at });
    defer page.deinit();
    try testing.expectEqual(@as(usize, 1), page.points.len);
    try testing.expectEqual(flo.timeseries.Point{ .time_ns = at, .value = 2.5 }, page.points[0]);
    try testing.expect(page.cursor == null);

    // No time: the server's, now, in ns.
    const before: i64 = @intCast(std.time.nanoTimestamp());
    const now = try ts.write("exact", 1, .{ .field = "f" });
    try testing.expect(now.time_ns >= before - std.time.ns_per_s and now.time_ns <= before + std.time.ns_per_min);
}

test "live: the server refuses a ts write before 1970 and a read cursor it didn't answer" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var ts = flo.TimeSeries.init(&live.client);
    try testing.expectError(flo.FloError.BadRequest, ts.write("refused", 1, .{ .time_ns = -1 }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "ts write: a point's time must not be before 1970") != null);
    _ = try ts.write("refused", 1, .{});
    try testing.expectError(flo.FloError.BadRequest, ts.read("refused", .{ .cursor = "short" }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "a cursor is the 16 bytes a page answered") != null);
}

test "live: a non-blocking read of a stream never written is not found; one read past its end is empty; a blocking one waits" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var stream = flo.Stream.init(&live.client);
    try testing.expectError(flo.FloError.NotFound, stream.read("never-written", .{}));
    try testing.expectEqual(flo.StatusCode.not_found, @as(flo.StatusCode, @enumFromInt(live.client.lastError().?.code)));

    const last = (try stream.append("written", "one", .{})).id;
    var past = try stream.read("written", .{ .start = last });
    defer past.deinit();
    try testing.expectEqual(@as(usize, 0), past.records.len);

    // A blocking read of a stream not there yet waits, then answers empty.
    var waited = try stream.read("not-yet", .{ .block_ms = 200 });
    defer waited.deinit();
    try testing.expectEqual(@as(usize, 0), waited.records.len);
}

test "live: a ts.read of a measurement never written is not found; a range with no points is an empty page" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var ts = flo.TimeSeries.init(&live.client);
    try testing.expectError(flo.FloError.NotFound, ts.read("never-written", .{}));
    var it = ts.readAll("never-written", .{});
    defer it.deinit();
    try testing.expectError(flo.FloError.NotFound, it.next());

    _ = try ts.write("real", 1, .{ .time_ns = 1_000_000_000 });
    var none = try ts.read("real", .{ .from_ns = 2_000_000_000 });
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.points.len);
    try testing.expect(none.cursor == null);
}

test "live: a ts query buckets points by an ns window, and FloQL and info answer the ns times written" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    try live.createNamespace();
    var ts = flo.TimeSeries.init(&live.client);
    const window: i64 = 1000;
    // Ten minutes back, on a window boundary.
    const base: i64 = @divFloor(@as(i64, @intCast(std.time.nanoTimestamp())) - 10 * std.time.ns_per_min, window) * window;
    const offsets = [_]i64{ 0, 100, 1500, 2999 };
    for (offsets, 0..) |o, i| _ = try ts.write("agg", @floatFromInt(i + 1), .{ .time_ns = base + o });

    var got = try ts.query("agg", .{ .from_ns = base, .to_ns = base + 2999, .window_ns = window, .aggregation = .sum });
    defer got.deinit();
    try testing.expectEqualSlices(flo.timeseries.Bucket, &.{
        .{ .start_ns = base, .value = 3 },
        .{ .start_ns = base + 1000, .value = 3 },
        .{ .start_ns = base + 2000, .value = 4 },
    }, got.buckets);

    var fq = try ts.floql("agg[1h]", .{});
    defer fq.deinit();
    try testing.expectEqual(@as(usize, 1), fq.series.len);
    try testing.expectEqual(offsets.len, fq.series[0].points.len);
    for (fq.series[0].points, offsets) |p, o| try testing.expectEqual(base + o, p.time_ns);

    var info = try ts.info("agg", .{});
    defer info.deinit();
    try testing.expectEqual(@as(u64, offsets.len), info.points);
    try testing.expectEqual(@as(?i64, base), info.oldest_ns);
    try testing.expectEqual(@as(?i64, base + 2999), info.newest_ns);

    // A point every ns for 1100 ns: a 1 ns window makes more than 1024 windows.
    for (0..1100) |i| _ = try ts.write("many", 1, .{ .time_ns = base + @as(i64, @intCast(i)) });
    try testing.expectError(flo.FloError.BadRequest, ts.query("many", .{ .from_ns = base, .window_ns = 1 }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "widen the window (it is in nanoseconds)") != null);
}

test "live: a steal takes an idle holder's records under a new lease, and refuses those touched within the idle time or delivered since" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    _ = try stream.groupCreate("stolen", "g", .{ .ack_timeout_ms = 60_000 });
    _ = try stream.append("stolen", "a", .{});
    _ = try stream.append("stolen", "b", .{});
    var held = try stream.groupRead("stolen", "g", "c1", .{ .count = 10 });
    defer held.deinit();
    try testing.expectEqual(@as(usize, 2), held.records.len);
    const a: flo.LeasedRecord = .{ .id = held.records[0].id, .deliveries = held.records[0].deliveries };
    const b: flo.LeasedRecord = .{ .id = held.records[1].id, .deliveries = held.records[1].deliveries };

    // Read a moment ago: not idle for a minute.
    var early = try stream.groupSteal("stolen", "g", "c2", 60_000, &.{ a, b }, .{});
    defer early.deinit();
    try testing.expectEqual(@as(usize, 0), early.stolen.len);
    try testing.expectEqual(@as(i64, 0), early.expires_at_ms);
    try testing.expectEqual(@as(usize, 2), early.refused.len);
    for (early.refused) |r| try testing.expectEqual(flo.GroupRefusalWhy.not_idle, r.why);
    try testing.expect(early.refused[0].reason.len > 0);

    // Idle 100 ms, past the 50 named: a is taken; b, named with deliveries
    // it doesn't have, is refused delivered_again.
    std.Thread.sleep(100 * std.time.ns_per_ms);
    const wrong_b: flo.LeasedRecord = .{ .id = b.id, .deliveries = b.deliveries + 1 };
    var taken = try stream.groupSteal("stolen", "g", "c2", 50, &.{ a, wrong_b }, .{ .lease_ms = 30_000 });
    defer taken.deinit();
    try testing.expectEqual(@as(usize, 1), taken.stolen.len);
    try testing.expectEqual(a.id, taken.stolen[0].id);
    try testing.expectEqual(@as(u32, 2), taken.stolen[0].deliveries);
    try testing.expect(taken.expires_at_ms > 0);
    try testing.expectEqual(@as(usize, 1), taken.refused.len);
    try testing.expectEqual(flo.GroupRefusalWhy.delivered_again, taken.refused[0].why);

    // c1's delivery of a moved on; c2 acks the new one.
    var stale = try stream.groupAck("stolen", "g", held.lease, held.records[0..1], .{ .consumer = "c1" });
    defer stale.deinit();
    try testing.expectEqual(@as(u32, 0), stale.applied);
    var acked = try stream.groupAck("stolen", "g", taken.lease, taken.stolen, .{ .consumer = "c2" });
    defer acked.deinit();
    try testing.expectEqual(@as(u32, 1), acked.applied);

    try testing.expectError(flo.FloError.NotFound, stream.groupSteal("stolen", "nobody", "c2", 1, &.{a}, .{}));

    // Naming no records takes nothing, and logs nothing: no lease.
    var none = try stream.groupSteal("stolen", "g", "c2", 1, &.{}, .{});
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.stolen.len);
    try testing.expectEqual(@as(usize, 0), none.refused.len);
    try testing.expectEqual(@as(u64, 0), none.lease.index);
    try testing.expectEqual(@as(i64, 0), none.expires_at_ms);
}

test "live: a group's dead letters list by page, requeue with failures reset, and delete; one not dead is refused not_dead" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    _ = try stream.groupCreate("deadgroup", "g", .{ .ack_timeout_ms = 60_000, .max_deliver = 3 });
    for ([_][]const u8{ "a", "b", "c" }) |p| _ = try stream.append("deadgroup", p, .{});
    var got = try stream.groupRead("deadgroup", "g", "c1", .{ .count = 10 });
    defer got.deinit();
    try testing.expectEqual(@as(usize, 3), got.records.len);

    // a and b dead now, with an error; c still leased.
    var killed = try stream.groupNack("deadgroup", "g", got.lease, got.records[0..2], .{ .consumer = "c1", .dead = true, .error_message = "boom" });
    killed.deinit();
    try testing.expectEqual(@as(u32, 2), killed.applied);

    // Two pages of one, oldest dead first.
    var first = try stream.groupDlqList("deadgroup", "g", .{ .limit = 1 });
    defer first.deinit();
    try testing.expectEqual(@as(usize, 1), first.letters.len);
    try testing.expectEqual(got.records[0].id, first.letters[0].id);
    try testing.expectEqualStrings("boom", first.letters[0].error_message);
    try testing.expectEqual(@as(u32, 1), first.letters[0].deliveries);
    try testing.expectEqual(@as(u32, 1), first.letters[0].failures);
    try testing.expect(first.letters[0].dead_at_ms > 0);
    try testing.expect(first.cursor != null);
    var second = try stream.groupDlqList("deadgroup", "g", .{ .limit = 1, .after = first.cursor });
    defer second.deinit();
    try testing.expectEqual(@as(usize, 1), second.letters.len);
    try testing.expectEqual(got.records[1].id, second.letters[0].id);
    try testing.expectEqual(@as(?flo.GroupDlqCursor, null), second.cursor);

    // A dry-run delete of a and c: a would go, c isn't dead. Nothing goes.
    const ids = [_]flo.StreamID{ got.records[0].id, got.records[2].id };
    var dry = try stream.groupDlqDelete("deadgroup", "g", &ids, .{ .dry_run = true });
    defer dry.deinit();
    try testing.expectEqual(@as(u32, 1), dry.applied);
    try testing.expectEqual(@as(usize, 1), dry.refused.len);
    try testing.expectEqual(got.records[2].id, dry.refused[0].id);
    try testing.expectEqual(flo.GroupRefusalWhy.not_dead, dry.refused[0].why);
    try testing.expectEqual(@as(u64, 2), (try stream.groupInfo("deadgroup", "g", .{})).dead);

    // Requeue a and c: a is ready again; c is refused not_dead.
    var requeued = try stream.groupDlqRequeue("deadgroup", "g", &ids, .{});
    defer requeued.deinit();
    try testing.expectEqual(@as(u32, 1), requeued.applied);
    try testing.expectEqual(flo.GroupRefusalWhy.not_dead, requeued.refused[0].why);
    var back = try stream.groupRead("deadgroup", "g", "c2", .{ .count = 10 });
    defer back.deinit();
    try testing.expectEqual(@as(usize, 1), back.records.len);
    try testing.expectEqualStrings("a", back.records[0].payload);
    try testing.expectEqual(@as(u32, 2), back.records[0].deliveries);

    // Delete all, a batch of one at a time: b, then nothing more.
    var gone = try stream.groupDlqDelete("deadgroup", "g", &.{}, .{ .all = true, .limit = 1 });
    defer gone.deinit();
    try testing.expectEqual(@as(u32, 1), gone.applied);
    try testing.expect(!gone.more);
    var empty = try stream.groupDlqList("deadgroup", "g", .{});
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.letters.len);
    try testing.expectEqual(@as(u64, 0), (try stream.groupInfo("deadgroup", "g", .{})).dead);
    try testing.expectError(flo.FloError.NotFound, stream.groupDlqList("deadgroup", "nobody", .{}));
}

test "live: an alter on a stream an append made works, and info shows it; a create must then name the same settings" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    _ = try stream.append("appended", "x", .{});
    try stream.alter("appended", .{ .retention_count = 1000, .retention_age_s = 3600 });
    const info = try stream.info("appended", .{});
    try testing.expectEqual(@as(u64, 1000), info.retention_count);
    try testing.expectEqual(@as(u64, 3600), info.retention_age_s);
    try testing.expectEqual(@as(u64, 1), info.count);

    // An alter of one bound keeps the other.
    try stream.alter("appended", .{ .retention_count = 500 });
    const altered = try stream.info("appended", .{});
    try testing.expectEqual(@as(u64, 500), altered.retention_count);
    try testing.expectEqual(@as(u64, 3600), altered.retention_age_s);

    // A create naming other settings is refused; the same ones succeed.
    try testing.expectError(flo.FloError.Conflict, stream.create("appended", .{}));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "other settings") != null);
    try stream.create("appended", .{ .retention_count = 500, .retention_age_s = 3600 });

    // A create of one an append made, never altered, gives it settings.
    _ = try stream.append("appended-too", "x", .{});
    try stream.create("appended-too", .{ .retention_count = 10 });
    try testing.expectEqual(@as(u64, 10), (try stream.info("appended-too", .{})).retention_count);

    try testing.expectError(flo.FloError.NotFound, stream.alter("never-made", .{ .retention_count = 1 }));

    // A stream of three partitions: info shows them, the same create again
    // succeeds, and one naming fewer is refused.
    try stream.create("parted", .{ .partitions = 3, .retention_count = 100 });
    try testing.expectEqual(@as(u32, 3), (try stream.info("parted", .{})).partition_count);
    try stream.create("parted", .{ .partitions = 3, .retention_count = 100 });
    try testing.expectError(flo.FloError.Conflict, stream.create("parted", .{ .retention_count = 100 }));
    try testing.expectError(flo.FloError.BadRequest, stream.alter("parted", .{ .partitions = 4 }));
    try testing.expectEqual(@as(u32, 3), (try stream.info("parted", .{})).partition_count);
}

fn le64(v: u64) [8]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u64, v));
}

test "live: an alter clears a retention bound; set and clear together, a create's clear and a bound of u64 max are refused" {
    var live: Live = .{ .client = undefined };
    try live.init();
    defer live.deinit();
    var stream = flo.Stream.init(&live.client);
    try stream.create("bounded", .{ .retention_age_s = 3600, .retention_count = 100 });

    // Each clear drops its bound alone; 0 left the other as it stood.
    try stream.alter("bounded", .{ .clear_retention_age = true });
    const no_age = try stream.info("bounded", .{});
    try testing.expectEqual(@as(u64, 0), no_age.retention_age_s);
    try testing.expectEqual(@as(u64, 100), no_age.retention_count);
    try stream.alter("bounded", .{ .clear_retention_count = true });
    const none = try stream.info("bounded", .{});
    try testing.expectEqual(@as(u64, 0), none.retention_age_s);
    try testing.expectEqual(@as(u64, 0), none.retention_count);
    // A clear and a set of the other bound go together.
    try stream.alter("bounded", .{ .retention_age_s = 60, .clear_retention_count = true });
    try testing.expectEqual(@as(u64, 60), (try stream.info("bounded", .{})).retention_age_s);

    // Set and clear of one bound: the SDK refuses it unsent, and so does
    // the server when it is sent.
    try testing.expectError(flo.FloError.BadRequest, stream.alter("bounded", .{ .retention_count = 5, .clear_retention_count = true }));
    for ([_][]const u8{
        "\x2a\x08" ++ le64(60) ++ "\x2d\x00",
        "\x29\x08" ++ le64(5) ++ "\x2e\x00",
    }) |opts| {
        var resp = try live.client.sendRequest(.stream_alter, live.namespace, "bounded", "", opts);
        resp.deinit();
        try testing.expectEqual(flo.StatusCode.bad_request, resp.status);
        try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "both sets and clears") != null);
    }
    try testing.expectEqual(@as(u64, 60), (try stream.info("bounded", .{})).retention_age_s);

    // Only an alter drops a bound: a create sending a clear is refused.
    try testing.expectError(flo.FloError.BadRequest, stream.create("cleared", .{ .clear_retention_count = true }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "only an alter drops") != null);
    try testing.expectError(flo.FloError.NotFound, stream.info("cleared", .{}));

    // A count of u64 max is how a clear is logged: refused on create and alter.
    const max = std.math.maxInt(u64);
    try testing.expectError(flo.FloError.BadRequest, stream.create("huge", .{ .retention_count = max }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "retention bound too large") != null);
    try testing.expectError(flo.FloError.BadRequest, stream.alter("bounded", .{ .retention_count = max }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "retention bound too large") != null);
    // An age of u64 max is past the 100-year cap, refused for that first.
    try testing.expectError(flo.FloError.BadRequest, stream.alter("bounded", .{ .retention_age_s = max }));
    try testing.expect(std.mem.indexOf(u8, live.client.lastError().?.message, "over 100 years") != null);
    try testing.expectEqual(@as(u64, 60), (try stream.info("bounded", .{})).retention_age_s);
}
