# flo-zig

Zig SDK for the Flo distributed platform.

## Installation

Add to your `build.zig.zon`:

```zig
.dependencies = .{
    .flo = .{
        .url = "https://github.com/floruntime/flo-zig/archive/refs/tags/v0.1.0-dev.N.tar.gz", // the newest release
        .hash = "...",
    },
},
```

Then in your `build.zig`:

```zig
const flo = b.dependency("flo", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("flo", flo.module("flo"));
```

## Quick Start

```zig
const std = @import("std");
const flo = @import("flo");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Connect to Flo server with default namespace
    var client = flo.Client.init(allocator, "localhost:9000", .{ .namespace = "myapp" });
    defer client.deinit();
    try client.connect();

    // KV operations (uses default namespace "myapp")
    var kv = flo.KV.init(&client);

    _ = try kv.put("key", "value", .{});

    if (try kv.get("key", .{})) |found| {
        var got = found;
        defer got.deinit(allocator);
        std.debug.print("Got: {s}\n", .{got.value});
    }

    // Override namespace for specific operation
    _ = try kv.put("other-key", "other-value", .{ .namespace = "other-ns" });

    // Queue operations
    var queue = flo.Queue.init(&client);

    const seq = try queue.enqueue("tasks", "payload", .{ .priority = 5 });
    std.debug.print("Enqueued message seq={d}\n", .{seq});

    var result = try queue.dequeue("tasks", 10, .{});
    defer result.deinit();

    for (result.messages) |msg| {
        std.debug.print("Message: {s}\n", .{msg.payload});
    }

    // Leased, not consumed: complete them within the lease, or they're
    // delivered again (see Queue Operations).
    if (result.messages.len > 0) {
        var done = try queue.complete("tasks", result.lease, result.messages, .{});
        done.deinit();
    }
}
```

## API Reference

### Client

```zig
// Create client with default namespace
var client = flo.Client.init(allocator, "localhost:9000", .{ .namespace = "myapp" });
defer client.deinit();

// Or use "default" namespace
var client = flo.Client.init(allocator, "localhost:9000", .{});

// With timeout and debug logging
var client = flo.Client.init(allocator, "localhost:9000", .{
    .namespace = "myapp",
    .timeout_ms = 10_000,  // 10 second timeout
    .debug = true,
    // Retries of refused, not-run requests (these are the defaults)
    .retry = .{ .max_attempts = 4, .initial_backoff_ms = 50, .max_backoff_ms = 1000 },
});

// Connect to server
try client.connect();

// Check connection status
if (client.isConnected()) { ... }

// Reconnect with exponential backoff (retries up to 5 minutes)
try client.reconnect();

// Forcibly close connection (unblocks blocking operations)
client.interrupt();

// Disconnect
client.disconnect();
```

### Keys

A server that asks for keys refuses a client without one. Make a key with
`flo auth key create` on the server, and give it to the client:

```zig
var client = flo.Client.init(allocator, "localhost:9000", .{ .api_key = key });
```

Without `api_key` the client uses `FLO_API_KEY`, if set. If the text isn't a key,
`connect` returns `error.InvalidApiKey`. The client copies the key, and
`deinit` wipes the copy. Workers take the same options in their config.

`connect` waits until the server has judged the key. One it refuses returns
`error.Unauthorized` at once. One it doesn't know yet is asked about for up to 5
seconds, then returns `error.Unavailable`: connecting again may work.

The connection isn't encrypted, so the client sends a key only to a loopback
address. To reach a server on another host, use a tunnel that ends on the
client's machine. If only trusted hosts can reach the network between them, set
`.trusted_network = true` or `FLO_PLAINTEXT_CLIENTS=trusted-network`. Otherwise
`connect` returns `error.KeyOffLoopback`, and nothing is sent.

A request refused for its key (`error.Unauthorized`), its role
(`error.Forbidden`) or its namespace (`error.NoNamespace`) is never sent again,
and a worker that gets one stops: `start` returns the error.

### Order of requests

A request sees every write that the same connection sent before it to the same
name on the same shard. No order is promised between different names, shards or
connections: where it matters, wait for the first answer before sending the next
request.

### KV Operations

```zig
var kv = flo.KV.init(&client);

// Get value (returns null if not found); expires_at_ms is when its TTL
// runs out, in Unix milliseconds, or null when it has none
const value = try kv.get("key", .{});

// Wait up to 5 seconds for the key to exist (answers at once if it does)
const value = try kv.get("key", .{ .wait_ms = 5000 });

// Wait up to 5 seconds for the key's next version
const value = try kv.get("key", .{ .wait_ms = 5000, .wait_for = .change });

// Put value (uses client's default namespace)
try kv.put("key", "value", .{});

// Put with options
try kv.put("key", "value", .{
    .ttl_ms = 3_600_000,        // Expire after 1 hour
    .cas_version = 5,           // Compare-and-swap
    .condition = .if_absent,    // Only set if key doesn't exist (or .if_present)
});

// Put to different namespace (override default)
try kv.put("key", "value", .{ .namespace = "other-ns" });

// Delete key: returns whether it existed (a missing key is not an error)
const existed = try kv.delete("key", .{});
// Delete only if the key is still at version 5
_ = try kv.delete("key", .{ .cas_version = 5 });

// Scan key names with a prefix ("" for all); limit is 1-1024, default 1024.
// Pass each page's cursor back for the next; it is null on the last page.
var cursor_buf: [64]u8 = undefined;
var cursor: ?[]const u8 = null;
while (true) {
    var page = try kv.scan("prefix:", .{ .limit = 100, .cursor = cursor });
    defer page.deinit();
    for (page.keys) |name| std.debug.print("{s}\n", .{name});
    const next = page.cursor orelse break;
    if (page.keys.len == 0) break; // an empty page ends the loop too
    @memcpy(cursor_buf[0..next.len], next);
    cursor = cursor_buf[0..next.len];
}

// Version history, newest first, a page at a time (limit 1-65, default 10);
// each entry has version, at_ms (write time), deleted (a delete wrote it;
// value is empty) and value. A missing key has no versions. While `more` is
// set, ask again with before_version set to the page's last version. A
// delete drops the versions before it, so history ends at its tombstone,
// and the server removes old tombstones in time.
var before: ?u64 = null;
while (true) {
    var history = try kv.history("key", .{ .limit = 10, .before_version = before });
    defer history.deinit();
    if (history.versions.len == 0) break;
    for (history.versions) |v| std.debug.print("v{d} at {d}\n", .{ v.version, v.at_ms });
    if (!history.more) break;
    before = history.versions[history.versions.len - 1].version;
}

// Many keys at once (1-256, each at most 4096 bytes): one entry per key, in
// order, with `found`
var many = try kv.mget(&.{ "a", "b", "c" }, .{});
defer many.deinit();

// Counters: returns the new value and version
const counter = try kv.incr("hits", .{ .delta = 5 });

// TTL: set it on an existing key, or clear it with 0
try kv.expire("session", 30_000, .{});
try kv.expire("session", 0, .{});
// Renew a lease only if you still hold its version
try kv.expire("lease", 30_000, .{ .cas_version = 7 });

const present = (try kv.exists("key", .{})).exists;

// JSON documents; path "" or "$" is the whole document
_ = try kv.jsonSet("user:1", "$", "{\"name\":\"ada\"}", .{});
if (try kv.jsonGet("user:1", "$.name", .{})) |found| {
    var doc = found;
    defer doc.deinit(allocator);
}
// Returns the new version, or null when "$" deleted the key
_ = try kv.jsonDel("user:1", "$.name", .{});
```

A key routes to its shard by its `{tag}`, the part between the first `{`
and the next `}`, or by the whole key when it has none: keys stored
together, as a transaction needs them, share a tag (`{user:1}:balance`,
`{user:1}:history`). An empty tag `{}` routes every key that has one
together, and a `{` with no `}` after it routes by the whole key. `mget` takes keys on any shards; the server gathers
them.

A request frame is at most 256 KiB (`Client.max_request_size`), enough for
the largest value (257916 bytes) or JSON document (256918 bytes) the server
takes; a bigger
frame returns `error.PayloadTooLarge` without sending anything. `mget`
splits its keys across as many requests as it needs.

#### Transactions

`kv.begin(key)` pins a transaction to the shard that owns `key`, by its
`{tag}` (or the whole key when it has none). Inside it, `put`, `get`,
`delete`, `incr`, `expire` and `exists` are buffered until commit, each on
a key that must route with the one it began with: give them all the same
tag. A key that routes elsewhere is refused with `error.BadRequest`, reason
`keys_not_colocated` (`client.lastError()`), without running. `scan`,
`mget`, `history` and the JSON ops are refused with
`error.TxnUnsupportedOp`.

```zig
var txn = try kv.begin("{account:42}:balance", .{});
defer txn.deinit();
errdefer txn.rollback() catch {};

_ = try txn.put("{account:42}:balance", "100", .{});
try txn.incr("{account:42}:ops", 1);
try txn.expire("{account:42}:lock", 0, .{});
try txn.delete("{account:42}:hold", .{ .cas_version = 3 });

const committed = try txn.commit(); // commit_index, op_count
```

A condition, `cas_version` or `incr` inside a transaction is decided at commit,
not at the op: a commit that one of them refuses returns `error.Conflict` (or
`error.BadRequest` for an incr that can't apply) and applies nothing. Outside a
transaction a refused condition or `cas_version` still costs a commit, since
it's decided in log order as the write applies. A transaction holds at most 64
ops and 256 KiB by default; both are operator settings.

### Queue Operations

```zig
var queue = flo.Queue.init(&client);

// Enqueue message (uses client's default namespace)
const seq = try queue.enqueue("queue-name", "payload", .{
    .priority = 5, // Lower is dequeued first (0 = default, taken before 5)
});

// Enqueue to different namespace
const seq = try queue.enqueue("queue-name", "payload", .{ .namespace = "other-ns" });

// Ready after a delay, at most a day
_ = try queue.enqueue("queue-name", "later", .{ .delay_ms = 60_000 });

// Dequeue up to 10 messages, waiting up to 5 s for one. They are leased to
// the consumer, not consumed: delivery is at least once. Complete each within
// its lease (30 s unless `lease_ms` says otherwise, 5 s to 12 h) or touch it;
// one whose lease runs out is ready again, with `deliveries` one higher.
var result = try queue.dequeue("queue-name", 10, .{ .consumer = "c1", .block_ms = 5000 });
defer result.deinit();

// Reports name the dequeue's lease, the messages (seq and deliveries) and the
// same consumer: pass `.consumer` in every complete, fail and touch, or each
// message is refused `.other_holder`. Each message is applied or refused on its own, inside an ok
// answer; for a complete, a message refused `.gone` was completed already.
var done = try queue.complete("queue-name", result.lease, result.messages, .{ .consumer = "c1" });
defer done.deinit();
for (done.refused) |r| std.debug.print("{d}: {s} ({s})\n", .{ r.seq, @tagName(r.why), r.reason });

// Fail them back: ready again after delay_ms, or dead once their attempts are
// spent (`.dead = true` now). Touch keeps the lease; it renews with half of it
// or less left, up to 12 h from the dequeue.
var failed = try queue.fail("queue-name", result.lease, result.messages, .{ .consumer = "c1", .delay_ms = 1000 });
defer failed.deinit();

// A one-shot consume: completed as they're taken. If the leader fails in
// between, they come back once their lease runs out.
var taken = try queue.dequeue("queue-name", 10, .{ .ack = true });
defer taken.deinit();

// Remove every message, ready, leased and dead; returns how many
const removed = try queue.purge("queue-name", .{});

// A queue holds at most its cap of messages and bytes, and a shard's queues
// and groups together a cap of bytes (server settings). Past one, an enqueue
// is refused `overloaded`, reason `queue_full`, without running. It drains as
// messages are acked, so the client retries it like any such refusal (about
// 350 ms), then returns error.Overloaded, and `client.lastError()` names the
// cap: back off and send again.

// The next ready messages, 1 to 100, in dequeue order, without taking them;
// each shows up to 4 KiB of its payload (`size` is its whole length)
var next = try queue.peek("queue-name", 20, .{});
defer next.deinit();

// Dead messages wait until they are requeued or deleted, or the queue is
// purged. dlqList pages them oldest dead first, up to 100 at a time, each
// with its failures, last error and up to 4 KiB of its payload: pass the
// page's cursor as `after` until it is null.
var dlq = try queue.dlqList("queue-name", .{ .limit = 50 });
defer dlq.deinit();
for (dlq.letters) |d| std.debug.print("{d} failed {d}x: {s}\n", .{ d.seq, d.failures, d.error_message });

// Ready again with their failures reset, or deleted for good (dry_run says
// what it would delete). Name seqs, or .all = true for the oldest up to
// `limit`, with `more` set while others remain; one not dead is refused
// not_dead.
var requeued = try queue.dlqRequeue("queue-name", &.{dlq.letters[0].seq}, .{});
defer requeued.deinit();
var deleted = try queue.dlqDelete("queue-name", &.{}, .{ .all = true });
defer deleted.deinit();
```

### Stream Operations

```zig
var stream = flo.Stream.init(&client);

// Append record to stream
const result = try stream.append("events", "payload data", .{});

// With headers, stored with the record and read back as key/value pairs
_ = try stream.append("events", "payload data", .{ .headers = &.{.{ .key = "source", .value = "web" }} });
std.debug.print("Appended at seq={d}\n", .{result.id.sequence});

// Read from beginning
var records = try stream.read("events", .{});
defer records.deinit();

for (records.records) |rec| {
    std.debug.print("seq={d}: {s}\n", .{ rec.id.sequence, rec.payload });
}

// `start` is exclusive: pass the last id you read and get what came after it
var next = try stream.read("events", .{
    .start = records.records[records.records.len - 1].id,
    .count = 50,
});
defer next.deinit();

// Long polling from the tail: wait up to 5 seconds for new records
var fresh = try stream.read("events", .{
    .tail = true,
    .block_ms = 5000,
});
defer fresh.deinit();

// Get stream info
const info = try stream.info("events", .{});
std.debug.print("Stream has {d} records\n", .{info.count});

// Trim stream
const trimmed = try stream.trim("events", .{ .max_len = 1000 });
_ = trimmed.removed;

// Delete a stream; a stream that still holds records needs force
try stream.delete("events", .{ .force = true });
```

An append makes its stream if there is none, with one partition and no
retention. `create` makes one with its partitions (`partitions`, fixed once
it exists; 0 is one) and retention (`retention_age_s`, `retention_count`),
and `alter` changes the retention on any stream, one an append made
included (an alter naming `partitions` is `error.BadRequest`): each bound
set replaces the stream's, one left 0 stays, and `clear_retention_age` or
`clear_retention_count` drops one. An alter that sets and clears the same
bound is `error.BadRequest`, sent nowhere; a create that sends a clear is
refused by the server (`error.BadRequest`), as is a `retention_count` of the
u64 max ("retention bound too large"). Creating a stream again with
the settings it has succeeds, as a retry does; with others it is
`error.Conflict` ("the stream exists with other settings"). So once a stream
has been altered, a create must name its settings as they are now. A create
of a stream an append made and nothing altered gives it the settings named.
A name whose 64-bit hash another stream's name in the namespace has is
`error.Conflict` too: choose another name. `info` shows both.

```zig
try stream.create("audit", .{ .partitions = 4, .retention_age_s = 7 * 24 * 3600 });
try stream.alter("events", .{ .retention_count = 1_000_000 });
// Drop the age bound, keeping the count
try stream.alter("audit", .{ .clear_retention_age = true });
const settings = try stream.info("events", .{});
std.debug.print("keeps {d} records\n", .{settings.retention_count});
```

### Stream Consumer Groups

A group read leases records to its consumer: those ready again first (a
lease ran out, or a nack), then the stream's past the group's last. Ack
each within the group's lease (its ack timeout, 5 s to 12 h, 30 s by
default), or touch it to keep it: a record left past its lease is ready
for the next read, by any consumer, so delivery is at least once. A
record nacked or expired `max_deliver` times (5 by default) is dead, and
stays until it is requeued or deleted, or the group is. Ack, nack and touch name the read's
`lease` and each record's `deliveries`; one for a delivery that has moved
on applies nothing, and its `GroupReport` says why (`delivered_again`,
`expired`, ...). A report to a group that isn't there (never made, or
deleted) is `error.NotFound` as a whole. Groups have no join or leave. The
first read of a group creates it at the defaults; a group name
is at most 256 bytes.

A group holding as many records as its caps allow (leased, ready and dead
together), or a shard whose queues and groups together hold their cap of
bytes, takes nothing new: a read returns `error.GroupHeldFull` (status
`overloaded`, reason `group_held_full`; the message says which cap). Reading
again won't help, so the client doesn't retry it; the stream worker logs it
once and backs off. The group's room comes back as its consumers ack or nack,
but dead records count too and stay until they are requeued or deleted, the
group is deleted, or a trim of the stream cuts them. At the shard's cap, it clears as any of the shard's
groups and queues, this one included, are acked, consumed or purged.

A nack carries an error of up to 1024 bytes. A nack with `.abandon = true`
hands records back unstarted: ready at once, the delivery counted but no
failure, so it never dead-letters. Abandon only records you never started
(a worker stopping); nack a failure without it, or a poison record cycles
forever. It takes no `delay_ms`, `dead` or error.

```zig
var stream = flo.Stream.init(&client);

// Optional: create the group with its own lease and attempts. Its settings
// are fixed: creating it again with others is error.Conflict.
_ = try stream.groupCreate("events", "my-group", .{ .ack_timeout_ms = 60_000, .max_deliver = 3 });

var batch = try stream.groupRead("events", "my-group", "worker-1", .{
    .count = 10,
    .block_ms = 5000,
});
defer batch.deinit();

for (batch.records) |rec| {
    // rec.payload; rec.deliveries > 1 means it came round again
    _ = rec;
}

// Ack them all, naming the read's lease; a read that leased nothing has
// nothing to ack (a report takes 1 to 100 records)
if (batch.records.len > 0) {
    var report = try stream.groupAck("events", "my-group", batch.lease, batch.records, .{ .consumer = "worker-1" });
    defer report.deinit();
    for (report.refused) |r| std.debug.print("{} not acked: {s}\n", .{ r.id, @tagName(r.why) });
}

// Or: nack (ready again after delay_ms, or dead), or touch to keep holding
// var n = try stream.groupNack("events", "my-group", batch.lease, batch.records, .{ .consumer = "worker-1", .delay_ms = 1000, .error_message = "timeout" });

// The group's records by state, its consumers holding records, and the
// stream's groups
const info = try stream.groupInfo("events", "my-group", .{});
_ = info.dead;
var members = try stream.groupMembers("events", "my-group", .{});
defer members.deinit();
var groups = try stream.groupList("events", .{});
defer groups.deinit();
```

An operator can take records from a consumer that holds them but has gone
quiet, and handle a group's dead letters. `groupSteal` takes the records it
names (each with the deliveries its holder has) that have been idle at least
`min_idle_ms`: idle is the time since the holder's read, a steal or any
touch, so a holder that touches more often is never stolen from (refused
`not_idle`). What it takes is leased to the new consumer under one new lease,
to ack as after a read. A read takes expired records by itself; steal is for
not waiting out a lease.

`groupDlqList` pages the dead letters, oldest dead first, by an opaque
cursor. `groupDlqRequeue` makes them ready again with their failures reset;
`groupDlqDelete` removes them (`dry_run` says what it would). Each takes
records by id, or `.all = true` for the oldest up to `limit`, with `more` set
while others remain; one that isn't dead is refused `not_dead`.

```zig
var dead = try stream.groupDlqList("events", "my-group", .{ .limit = 20 });
defer dead.deinit();
for (dead.letters) |d| std.debug.print("{} failed {d}x: {s}\n", .{ d.id, d.failures, d.error_message });
// dead.cursor, if set, is the next page's .after

var again = try stream.groupDlqRequeue("events", "my-group", &.{}, .{ .all = true });
defer again.deinit();

// Take what worker-1 has held untouched for a minute
const held = [_]flo.LeasedRecord{.{ .id = some_id, .deliveries = 1 }};
var taken = try stream.groupSteal("events", "my-group", "worker-2", 60_000, &held, .{});
defer taken.deinit();
if (taken.stolen.len > 0) {
    var acked = try stream.groupAck("events", "my-group", taken.lease, taken.stolen, .{ .consumer = "worker-2" });
    defer acked.deinit();
}
```

### Time Series

Every time and window is nanoseconds, as `i64`, on the way in and out.

```zig
var ts = flo.TimeSeries.init(&client);

// A point at a time of your choosing, in ns; leave time_ns 0 for the
// server's time. A time before 1970 is refused bad_request.
const w = try ts.write("cpu", 0.42, .{ .field = "user", .tags = "host=web-1,dc=eu", .time_ns = 1_700_000_000_123_456_789 });
std.debug.print("written at {d} ns\n", .{w.time_ns});

// One page, newest first: up to `limit` (1 to 4096) points of every series
// matching the tag filter, merged in time order, then write order.
var page = try ts.read("cpu", .{ .field = "user", .tags = "host=web-1", .limit = 100, .order = .newest_first });
defer page.deinit();
// Pass page.cursor back as .cursor for the next page; null means the last.

// Every point, page by page.
var it = ts.readAll("cpu", .{ .field = "user", .from_ns = 1_700_000_000_000_000_000 });
defer it.deinit();
while (try it.next()) |p| std.debug.print("{d} {d}\n", .{ p.time_ns, p.value });

// Windows of 5 minutes (in ns), summed; each bucket's start_ns is aligned
// to the epoch. No window means a minute; more than 1024 windows is refused.
var q = try ts.query("cpu", .{ .field = "user", .from_ns = 1_700_000_000_000_000_000, .window_ns = 5 * std.time.ns_per_min, .aggregation = .sum });
defer q.deinit();
for (q.buckets) |b| std.debug.print("{d} {d}\n", .{ b.start_ns, b.value });

// A measurement's series, fields, points, and oldest_ns and newest_ns.
var info = try ts.info("cpu", .{});
defer info.deinit();

// FloQL; its answer's times are ns.
var result = try ts.floql("cpu{host=\"web-1\"}[1h] | window(5m) | avg()", .{});
defer result.deinit();
```

A page continues strictly after the cursor (before it, newest first), so
a point that was there for the whole read is read once, none skipped. Page
until the cursor is null, not until a page comes back short: a page can be
short, or empty, with more to come. The cursor is opaque bytes; one that
isn't the 16 bytes a page answered is refused bad_request. `readAll` returns any refusal
from `next`, so a not-found read ends it with `error.NotFound`, not as the
end of the points. A read is not found when the field has no series matching
the tag filter (a measurement never written, say); a series with no points in
the range is an empty page. A not-found marked stale is `error.StaleNotFound`
(see Error Handling): read again rather than treat the series as gone.

In FloQL text, `[1h]` and `[2h..1h]` count back from now, and a bare number
in a range is epoch milliseconds (`cpu[1700000000000..1700000060000]`); a
range whose start is after its end, or a bare number past the year 3000, is
refused. A FloQL query whose answer holds more than 4096 raw points is refused
bad_request: aggregate them, narrow the query, or page them with `read`.
`client.lastError()` carries the server's text.

### Action Operations

Actions are task types that workers process. `Actions` is the low-level API; for a
handler-based worker that registers, awaits, and heartbeats for you, see `ActionWorker`.

`ActionWorker.registerAction(name, handler, options)` registers the action with exactly
`options` (`.{}`: the server's 300 s lease, and 3 attempts). Registering replaces an
action's settings, so workers that register one action with different options leave it
with whichever registered last. The timeout is the lease a worker holds each run for: the
server takes 5000 to 43200000 ms, and 0 (the default here) for its default, 300000.
Whatever the touches, a worker holds a run at most 12 h from its delivery. A run whose
handler goes past its lease without touching it is taken back and run again;
`.auto_touch = true` in `WorkerConfig` touches each run every sixth of its lease, counted
from when it arrived, from a thread on its own connection while the handler runs; that
thread allocates, so the worker's allocator must then be thread-safe. It's off by
default; without it, call `ctx.touch()` from long handlers, at least every half lease.
An action's `owner` is at most 256 bytes, and so is its name: a longer name is
refused (`error.BadRequest`).

A handler that returns an error fails the run with retry: it runs again while attempts
are left (return `error.NonRetryable` to fail it for good). `stop()` stops taking work:
running handlers are not interrupted, and finish and send their results before `start`
returns. `drain()` does the same and also tells the server.

`WorkerConfig.concurrency` is how many tasks an `ActionWorker` runs at once. The default,
1, runs them one after another on the polling loop. Above 1, each runs on a thread and a
connection of its own, so handlers must be safe to run concurrently and the worker's
allocator must be thread-safe (a GPA, `c_allocator` or `page_allocator`, not an arena).
`start` and `deinit` wait for running handlers to return, however long they take.

```zig
var actions = flo.Actions.init(&client);

// Register an action (task type)
try actions.registerAction("send-email", .user, .{
    .owner = "notifications",
    .timeout_ms = 30000,
    .max_retries = 3,
});

// Invoke an action (create a task)
var invoked = try actions.invoke("send-email", "{\"to\": \"user@example.com\"}", .{});
defer invoked.deinit();

// Only workers whose registered labels include every key/value get this run
var gpu_run = try actions.invoke("render", "{}", .{ .labels = "{\"gpu\":true}" });
defer gpu_run.deinit();

// Check task status
var status = try actions.getStatus(invoked.run_id, .{});
defer status.deinit();
std.debug.print("Status: {s}, attempt {d}\n", .{ @tagName(status.status), status.attempt });
// output and error_message are their first 256 bytes; output_truncated and
// error_truncated say when more was cut, and the run's history holds the whole
if (status.output) |out| std.debug.print("Output: {s}\n", .{out});
// The outcome a completed run's worker named; null for success
if (status.outcome) |o| std.debug.print("Outcome: {s}\n", .{o});

// The run's history, a page at a time: its invoke, deliveries, failures and
// result, in order. `action_settled` carries the whole result, its extra the
// outcome named; a delivery's, retried failure's or hand-back's extra is
// "truncated" when its detail is only the first 256 bytes.
var history = try actions.history(invoked.run_id, .{});
defer history.deinit();
for (history.events) |e| std.debug.print("{d} {s}: {s}\n", .{ e.timestamp_ms, e.event_type, e.detail });

// An action's definition, its runs by status and how long completed ones took
// (latency_count of them, the newest only when latency_sampled)
var info = try actions.info("send-email", .{});
defer info.deinit();
std.debug.print("{d} pending, {d} running, lease {d} ms\n", .{ info.pending, info.running, info.timeout_ms });

// The action's runs, newest first, a page at a time (limit 1 to 1024, null
// for the server's 100). A page can hold none while more follow: ask again
// with its cursor as `after` until the cursor is null. Copy the cursor's
// run id out before freeing the page.
var page = try actions.listRuns("send-email", .{ .limit = 100 });
defer page.deinit();
for (page.runs) |r| std.debug.print("{s} {s}\n", .{ r.run_id, @tagName(r.status) });

// Delete an ended run and its history. One that hasn't ended is
// error.BadRequest with lastError().?.reason == .run_live; one the server
// doesn't hold, a resent delete included, error.NotFound.
try actions.runDelete(invoked.run_id, .{});
```

Invoke has no priority, delay or idempotency key; see
[flo#181](https://github.com/floruntime/flo/issues/181).

#### Processing Tasks (Worker Pattern)

```zig
var actions = flo.Actions.init(&client);

// Register as a worker for specific task types
try actions.register("worker-1", &[_][]const u8{ "send-email", "process-order" }, .{});

// Main worker loop
while (true) {
    // Await task (blocks until task available or timeout). A retry with the
    // same request_key gets the task the first try got.
    var task = (try actions.awaitTask("worker-1", &[_][]const u8{"send-email"}, .{
        .block_ms = 30000, // Wait up to 30s (0 = don't wait, max 300000)
    })) orelse continue;
    defer task.deinit();

    std.debug.print("Got run {s}, delivery {d}\n", .{ task.run_id, task.deliveries });

    // Process the task...
    const result = processTask(task.payload);

    // Each report echoes the task's delivery. One for a delivery that has
    // moved on (its lease ran out, it was delivered again) is
    // error.StaleReport; a resend of one that already applied is ok.
    if (result.success) {
        try actions.complete("worker-1", task.delivery(), result.output, .{});
    } else {
        // Ready again after delay_ms while attempts are left; .abandoned
        // hands it back without counting a failure
        try actions.fail("worker-1", task.delivery(), result.error_msg, .{ .delay_ms = 1000 });
    }
}
```

#### Keeping a Task's Lease

```zig
// With half the lease or less left, a touch renews it for a full lease;
// with more left it changes nothing. Touch at least every half lease; a run
// is still held at most 12 h from its delivery.
const expires_at_ms = try actions.touch("worker-1", task.delivery(), .{});
```

#### Inspecting Workers

```zig
// A page of the namespace's workers, in id order; `action` lists only the
// workers that run it
var page = try actions.listWorkers(.{});
defer page.deinit();
var senders = try actions.listWorkers(.{ .action = "send-email" });
defer senders.deinit();

// One worker: its row (machine_id included), the metadata it registered
// with as raw bytes, and its processes, each with a kind and run counts.
// error.NotFound if the server doesn't know it.
var info = try actions.workerInfo("worker-1", .{});
defer info.deinit();
for (info.processes) |p| std.debug.print("{s} {s} ran {d}\n", .{ p.name, @tagName(p.kind), p.run_count });
```

The server judges a registration's limits; a refusal comes back as
`error.BadRequest`, with `client.lastError()` giving its reason and message: more
than 1024 processes is `out_of_range`; a process name over 4096 bytes, processes too
long to list together, or a machine id over 255 bytes is `field_too_long`.

### Workflow Operations

```zig
var workflow = flo.Workflow.init(&client);

// Create workflow from YAML. A definition whose name or version is over 256
// bytes is refused (error.BadRequest).
try workflow.create("my-workflow", yaml_bytes, .{});

// Start a workflow run (a name over 256 bytes is refused)
const run_id = try workflow.start(allocator, "my-workflow", input_json, .{});
defer allocator.free(run_id);

// Get run status. An ended run's input is empty and its output a 256-byte
// preview (output_truncated says when more was cut)
var status = try workflow.status(allocator, run_id, .{});
defer status.deinit(allocator);

// The run's history, a page at a time; workflow_output carries its whole
// output. Ask again with the page's cursor while has_more is set
var cursor: ?u64 = null;
while (true) {
    var page = try workflow.history(allocator, run_id, .{ .limit = 100, .cursor = cursor });
    defer page.deinit();
    for (page.events) |e| std.debug.print("{s}: {s}\n", .{ e.event_type, e.detail });
    if (!page.has_more) break;
    cursor = page.cursor;
}

// Send a signal to a running workflow. Each signal ends one wait (the
// oldest of its type is taken); untaken ones are kept until the run ends.
try workflow.signal(run_id, "approval", "{\"approved\": true}", .{});

// Cancel a running workflow
try workflow.cancel(run_id, "no longer needed", .{});

// Delete the ended run and its history; its id and idempotency key may then
// start a new run. A run that hasn't ended is error.BadRequest with
// lastError().?.reason == .run_live: cancel it first.
try workflow.runDelete(run_id, .{});
```

A `listRuns` page can hold no runs while `has_more` is set: read on until it isn't.

`workflow.history` and `actions.history` answer the same page (`RunHistoryPage`).
`RunHistoryOptions` fields left null take the server's defaults: 100 events, oldest
first; a `limit` outside 1 to 1000 is refused as `BadRequest` before sending. A history
read may be held up to 5 s while the run's history catches up. `history_lost` and
`history_missing` events mark a gap: events a repair skipped or the log no longer
holds, or not landed in time. A definition calling an action named over 256 bytes is
refused at create, and a step whose call target is longer than an action name fails.

```zig
// List workflow definitions, a page at a time. A page can be short while
// more remain: stop on has_more, not on the page's size.
var defs_cursor: ?[]u8 = null;
defer if (defs_cursor) |c| allocator.free(c);
while (true) {
    var defs = try workflow.listDefinitions(allocator, .{ .limit = 50, .cursor = defs_cursor });
    defer defs.deinit();
    for (defs.definitions) |def| std.debug.print("{s} v{s}\n", .{ def.name, def.version });
    if (!defs.has_more) break;
    if (defs_cursor) |c| allocator.free(c);
    defs_cursor = try allocator.dupe(u8, defs.cursor.?);
}

// Disable/enable workflow definitions
try workflow.disable("my-workflow", .{});
try workflow.enable("my-workflow", .{});

// Declarative sync (version-aware create/update)
var result = try workflow.syncBytes(allocator, yaml_bytes, .{});
defer result.deinit();
std.debug.print("Workflow {s}: {s}\n", .{ result.name, result.action });
```

### Processing (Stream Processing)

```zig
var processing = flo.Processing.init(&client);

// Submit a processing job from YAML. A definition whose name is over 4096
// bytes is refused (error.BadRequest).
const job_id = try processing.submit(allocator, yaml_bytes, .{});
defer allocator.free(job_id);

// Get job status
var status = try processing.status(allocator, job_id, .{});
defer status.deinit();
std.debug.print("Job {s}: {s} (processed {d} records)\n", .{
    status.name, status.status, status.records_processed,
});
// Why a failed job failed, or why this node holds a running one
if (status.reason) |reason| std.debug.print("{s}\n", .{reason});
// A job reading a time-series source with a lateness window counts points
// that came later than it; null when there is no count to show.
if (status.late()) |late| std.debug.print("at least {d} points later than {d} ms\n", .{ late.at_least, late.edge_ms });

// A stopped, cancelled or failed job keeps its slot until it is removed
try processing.remove(job_id, .{});

// List all processing jobs, a page at a time. A page can be short while
// more remain: stop on has_more, not on the page's size.
var jobs_cursor: ?[]u8 = null;
defer if (jobs_cursor) |c| allocator.free(c);
while (true) {
    var jobs = try processing.list(allocator, .{ .limit = 50, .cursor = jobs_cursor });
    defer jobs.deinit();
    for (jobs.jobs) |entry| std.debug.print("{s}: {s}\n", .{ entry.name, entry.status });
    if (!jobs.has_more) break;
    if (jobs_cursor) |c| allocator.free(c);
    jobs_cursor = try allocator.dupe(u8, jobs.cursor.?);
}

// Gracefully stop a job
try processing.stop(job_id, .{});

// Force-cancel a job
try processing.cancel(job_id, .{});

// Declarative sync (submit from YAML bytes)
var result = try processing.syncBytes(allocator, yaml_bytes, .{});
defer result.deinit();
std.debug.print("Job {s} submitted as {s}\n", .{ result.name, result.job_id });
```

## Error Handling

All operations return `flo.FloError` which includes:

- `NotConnected` - Client not connected
- `ConnectionFailed` - TCP connection failed
- `NotFound` - Key/queue/stream not found
- `BadRequest` - Invalid request
- `Conflict` - CAS conflict
- `Unauthorized` - The server asks for a key and the client has none (reason `no_key`), or its key doesn't work there (`bad_key`)
- `Forbidden` - The key's role on the namespace is too low for the request (reason `role_too_low`)
- `NoNamespace` - The namespace doesn't exist, or the key has no role on it
- `InvalidApiKey` - `api_key` or `FLO_API_KEY` isn't a Flo key
- `KeyOffLoopback` - The client has a key and the server isn't on this machine; nothing was sent
- `Overloaded` - Server overloaded, and the client's retries ran out
- `RateLimited` - Request rate limit exceeded
- `Unavailable` - No leader yet, records still being read from disk, or the shard isn't taking writes or is offline, and the client's retries ran out (an offline shard needs an operator)
- `InternalError` - Internal server error (not retryable: the write may have committed)
- `OutcomePending` - The write committed but hasn't applied, because its shard halted (never retried)
- `StaleNotFound` - A not-found answer marked stale: `get` or `jsonGet` on a halted shard (the key is missing as of the halt, which isn't the same as missing), or a `stream.read` or `ts.read` whose stream or series the answering node hasn't seen yet. It may exist: read again rather than treat it as gone
- `StaleReport` - An action complete, fail or touch for a delivery that has moved on (never resent)
- `Limit` - The node is at a limit on what it holds (status `limit`); `lastError().?.reason` names which. Retrying won't clear it until something is deleted or the operator raises the limit, so it isn't retried, save `start_rate` (a run started faster than the start rate allows) and `starts_busy` (a shard starting runs as fast as it may), which pass in moments: those are retried for up to 5 seconds, or `timeout_ms` if shorter, then returned. It doesn't mean permanent. It never ran
- `GroupHeldFull` - A group read took nothing new (status `overloaded`, reason `group_held_full`): the group is at its caps, leased, ready and dead records together, or the shard's queues and groups are at their shared cap. Not retried. It clears as the group's records are acked or nacked, its dead records removed (deleting the group, or a stream trim), or, at the shard's cap, as this group's records and the shard's other groups and queues are acked, consumed or purged
- `UnexpectedResponse` - Unexpected response format
- `ServerError` - Generic server error, including status codes this SDK doesn't know

Zig errors carry no payload: after a failed call, `client.lastError()` gives the
numeric status, the reason and the server's message. A status or reason this
SDK predates still decodes, keeping its number (`std.enums.tagName` is null for
it).

### Retries

When the server refuses a request as `overloaded` or `unavailable` and says it
didn't run it (`client.lastError().?.ran == .no`), the client sends it again
itself, as a new request with a new request id, after a jittered wait. Because
the server never ran it, this is safe for writes too. A group read refused
`group_held_full` is the exception: it is returned at once. Any other refusal, or one
that may have run, comes straight back.

The client never retries two refusals from a halted shard. `unavailable` with
reason `shard_halted` didn't run, but the shard takes no writes until an operator
repairs it, so a retry can't succeed. `outcome_pending` (`error.OutcomePending`,
reason `shard_halted`, ran unknown) is a write that committed and hasn't applied:
sending it again would write it twice, or halt the shard again. The message says
whether it applies when the shard resumes.

The workers are different: their registration and polls are theirs
to retry. On `shard_halted` they wait, from 100 ms up to 30 s, logging a warning
with the server's message each time, and carry on by themselves once the shard is
repaired; a stop or drain ends the wait. A worker started during a halt comes up
once it's over. They wait only on a refusal that didn't run: a registration
answered `outcome_pending` ends `start()` with `error.OutcomePending`, since
resending it could halt the shard again, and a complete, fail or ack refused
either way is not sent again.

A halted shard still answers reads, from its state just before the entry it
halted at, and so does a node whose log reads are blocked, from its state as last
applied. Such a read succeeds with `stale` set on its result (`GetResult`,
`MGetEntry`, `ScanResult`, `HistoryResult`, `ExistsResult`): it is not an error,
but it doesn't hold anything written since. A key missing from such an answer
may exist since, so `get` and `jsonGet` return `error.StaleNotFound` rather than
null. A not-found from `stream.read` or `ts.read` marked stale is
`error.StaleNotFound` too: the stream or series may exist, but the node
that answered hasn't seen it yet, so read again. Other reads (queues,
actions, workers) drop the flag.

| `RetryPolicy` field | Default | |
|---|---|---|
| `max_attempts` | 4 | Tries in all, the first included; 1 turns retrying off |
| `initial_backoff_ms` | 50 | Ceiling of the first wait; it doubles each retry |
| `max_backoff_ms` | 1000 | Largest ceiling (raised to `initial_backoff_ms` if below it) |

Each wait is uniform between 0 and its ceiling, so with the defaults a refused
request is given back after at most about 350 ms of waiting, as
`error.Overloaded` or `error.Unavailable` with `lastError()` describing the last
refusal. The request goes again on the same connection; the server routes it
afresh.

A start refused by the start rate or a busy shard (`start_rate`, `starts_busy`),
and any request a server still reading its keys refuses (`keys_behind`), pass in
moments: the client retries these three for up to 5 seconds, or `timeout_ms` if
shorter, whatever `max_attempts` is (1 still turns retrying off), then returns
the refusal.

The action and stream workers wait the same way between failed polls, from
100 ms up to 5 s, starting again from 100 ms after a poll that succeeds; `stop()`
ends a wait within about 10 ms. A group read refused `unavailable` without
running (its records are still being read from disk, say) is read again with
the same group and consumer: it leased nothing. For `limit`, start fails with the limit error; a limit hit while running is
logged and backed off (a group read refused `group_held_full` too): a registration refused `limit` makes `start()` return
`error.Limit` after one request, with the reason and message in
`lastError()`, and a poll refused `limit` is backed off the same way as any
other, never spun on, and logged once per reason until a poll succeeds. `WorkerConfig` and `StreamWorkerConfig` take a `retry` field
for the connection each worker opens.

A worker whose complete, fail, ack or nack is lost with its connection (or
times out) reconnects and sends the same result again, up to three sends in
all; a resent complete or fail that already applied answers ok, a resent ack
is answered `gone` (done), and a refusal is not resent. Delivery is at-least-once: a handler may see a
task or record again, so make handlers safe to repeat.

```zig
// Up to 8 tries, waiting at most 2 s between them
var client = flo.Client.init(allocator, "localhost:9000", .{
    .retry = .{ .max_attempts = 8, .initial_backoff_ms = 100, .max_backoff_ms = 2000 },
});

// No retries
var client = flo.Client.init(allocator, "localhost:9000", .{ .retry = .{ .max_attempts = 1 } });
```

`StreamWorkerConfig.concurrency` (default 1) is how many records of a batch a stream
worker handles at once (at most `batch_size`). Above 1, each runs on a thread with a
connection of its own for its ack or nack, so a batch's records are handled out of order,
and handlers and the worker's allocator must be thread-safe. The next read waits for the
whole batch. `drain()` and `stop()` are safe to call from any thread.

A group read answered not found ends the worker's run: `start()` returns
`error.NotFound` rather than reading again or stopping as if there were no
more records. A worker that may start before its stream exists should catch
it and start again.

A `stream.read` without `block_ms` of a stream that isn't there (never
created by a create or a first append, or deleted) is `error.NotFound`; one
that is there with nothing to read is empty. A blocking read of a stream not
created yet waits for its first append. A reader that may start before its
stream exists should catch not found and read again.

A stream worker acks a record whose handler returns, and nacks one whose handler
fails, naming the read's lease. The group's lease runs for the whole batch from its
read, records waiting their turn included, so handle it within the lease, call
`ctx.touch()`, or set `.auto_touch = true` in `StreamWorkerConfig`. That touches
every record of the batch not yet acked or nacked, in one touch, every sixth of the
lease (at least 100 ms apart, counted from the batch's arrival), re-pacing off each
touch answer's expiry. A touch refused conflict, not_found or bad_request stops the
touching; any other failure is tried again with back-off, and a record the server
refuses is dropped from it. A record left past its lease is read again, by this
consumer or another. `stop()` lets started records finish (it can't interrupt a
handler; a long one can check `ctx.stopping()` and return an error) and abandons
the unstarted ones: ready at once for the next read, spending none of their
attempts. A record whose handler returns an error after the stop is abandoned
too, not nacked, so a rolling restart doesn't spend an attempt on it (at
`max_deliver` 1 it would be dead); an error while the worker runs is still a nack.
A report refused `not_found` (the group was deleted) is logged as such, not taken
as done.

A worker polls and tells the server of its own `drain()` on one connection, so the
drain goes out once the held poll returns, up to `block_ms`. A drain sent from
elsewhere (the CLI, another client) answers an action worker's held poll at once; a
stream worker's held read isn't woken, and it sees the drain at its next heartbeat.

## Building

```bash
# Run tests
zig build test

# Run example
zig build run

# Run example with custom endpoint
zig build run -- localhost:9001
```

## License

Apache-2.0 - see [LICENSE](LICENSE) for details.
