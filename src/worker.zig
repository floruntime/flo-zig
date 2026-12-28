//! Flo High-Level Action Worker API
//!
//! Provides an easy-to-use ActionWorker for executing actions.
//! Includes heartbeat, drain support, and graceful shutdown.
//!
//! ## Example
//!
//! ```zig
//! const flo = @import("flo");
//!
//! fn processOrder(ctx: *flo.ActionContext) ![]const u8 {
//!     const input = try ctx.json(OrderRequest);
//!     defer input.deinit();
//!
//!     // Process order...
//!     // For long tasks, keep the lease: touch at least every half lease
//!     _ = try ctx.touch();
//!
//!     return ctx.toBytes(OrderResult{ .status = "completed" });
//! }
//!
//! pub fn main() !void {
//!     var worker = try flo.ActionWorker.init(allocator, .{
//!         .endpoint = "localhost:3000",
//!         .namespace = "myapp",
//!     });
//!     defer worker.deinit();
//!
//!     try worker.registerAction("process-order", processOrder, .{});
//!     try worker.start();
//! }
//! ```

const std = @import("std");
const types = @import("types.zig");
const client_mod = @import("client.zig");
const Client = client_mod.Client;
const Actions = @import("actions.zig").Actions;
const retry_mod = @import("retry.zig");

const FloError = types.FloError;
const TaskAssignment = types.TaskAssignment;
const Allocator = std.mem.Allocator;

/// Configuration for the ActionWorker.
pub const WorkerConfig = struct {
    /// Server endpoint (e.g., "localhost:3000")
    endpoint: []const u8,
    /// Namespace for operations
    namespace: []const u8 = "default",
    /// Unique worker ID (auto-generated if null)
    worker_id: ?[]const u8 = null,
    /// How many tasks run at once. 1, the default, runs each on the polling
    /// loop, one after another. Above 1, each runs on a thread and a
    /// connection of its own, so handlers run concurrently and must be safe
    /// to, and init's allocator must be thread-safe (a GPA, c_allocator or
    /// page_allocator; not an arena or a fixed buffer).
    concurrency: u32 = 1,
    /// Long-poll wait per await in ms. 0 means DEFAULT_WORKER_BLOCK_MS; over
    /// MAX_BLOCK_MS, ActionWorker.init returns error.BlockTooLong.
    block_ms: u32 = types.DEFAULT_WORKER_BLOCK_MS,
    /// Heartbeat interval in milliseconds (default: 30s)
    heartbeat_interval_ms: u64 = 30_000,
    /// Optional metadata for this worker
    metadata: ?[]const u8 = null,
    /// Optional machine ID
    machine_id: ?[]const u8 = null,
    /// How its connection retries refused-but-not-run requests.
    retry: retry_mod.RetryPolicy = .{},
    /// The key its connections present, as `ClientOptions.api_key`.
    api_key: ?[]const u8 = null,
    /// As `ClientOptions.trusted_network`.
    trusted_network: bool = false,
    /// Touch each run every sixth of its lease while the handler runs, from
    /// a thread on a connection of its own; a run is still held at most 12 h
    /// from its delivery. Off by default: a handler that
    /// runs past the lease without calling ctx.touch is taken back and run
    /// again. That thread allocates, so with auto_touch
    /// on the allocator given to init must be thread-safe (a GPA,
    /// c_allocator or page_allocator; not an arena or a fixed buffer). The
    /// outcome waits for a touch in flight, so a slow touch can hold it for
    /// up to the touch connection's timeout, times its retries.
    auto_touch: bool = false,
};

/// Context passed to action handlers.
///
/// Provides access to task information and helper methods for
/// parsing input and formatting output.
pub const ActionContext = struct {
    run_id: []const u8,
    action_name: []const u8,
    payload: []const u8,
    attempt: u32,
    created_at: i64,
    /// How long the worker holds the run without a touch.
    lease_ms: u64,
    delivery: types.Delivery,
    namespace: []const u8,
    caller_run_id: ?[]const u8 = null,
    caller_workflow_name: ?[]const u8 = null,
    allocator: Allocator,
    actions: *Actions,
    worker_id: []const u8,

    /// Get the raw input payload.
    pub fn input(self: *const ActionContext) []const u8 {
        return self.payload;
    }

    /// Returns true if this action was invoked by a workflow.
    pub fn isCalledByWorkflow(self: *const ActionContext) bool {
        return self.caller_run_id != null;
    }

    /// Parse the input payload as JSON into the given type.
    /// Caller must call deinit() on the returned value if it contains allocated memory.
    pub fn json(self: *const ActionContext, comptime T: type) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, self.allocator, self.payload, .{});
    }

    /// Serialize a value to JSON bytes.
    /// Caller owns the returned slice and must free it.
    pub fn toBytes(self: *const ActionContext, value: anytype) ![]u8 {
        var list: std.ArrayList(u8) = .{};
        errdefer list.deinit(self.allocator);
        try list.writer(self.allocator).print("{any}", .{std.json.fmt(value, .{})});
        return list.toOwnedSlice(self.allocator);
    }

    /// Keep this task's lease, for long-running tasks: with half the lease
    /// or less left it runs a full lease from now. Touch at least every half
    /// lease. Whatever the touches, a worker holds a run at most 12 h from
    /// its delivery. Returns when the lease runs out, in Unix milliseconds;
    /// `error.StaleReport` means the run has moved on.
    pub fn touch(self: *ActionContext) !i64 {
        return self.actions.touch(self.worker_id, self.delivery, .{ .namespace = self.namespace });
    }

    /// Create an ActionResult with a named outcome.
    /// The value is serialized to JSON bytes. Caller owns the returned data.
    pub fn result(self: *ActionContext, outcome: []const u8, value: anytype) !types.ActionResult {
        const data = try self.toBytes(value);
        return types.ActionResult{
            .outcome = outcome,
            .data = data,
            .owned = true,
        };
    }
};

/// Error set for non-retryable action failures.
/// When a handler returns `error.NonRetryable`, the task is failed with retry=false.
pub const NonRetryableError = error{NonRetryable};

/// Result type for action handlers.
pub const ActionHandlerResult = union(enum) {
    /// Raw result bytes, completed as success
    bytes: []const u8,
    /// Result with named outcome for workflow routing
    result: types.ActionResult,
};

/// Action handler function type.
/// Returns bytes or ActionResult on success, or an error.
/// Return error.NonRetryable to fail without retry.
pub const ActionHandler = *const fn (*ActionContext) anyerror!ActionHandlerResult;

/// High-level worker for executing actions.
/// Includes automatic heartbeat, drain support, and graceful deregistration.
///
/// Example usage:
/// ```zig
/// var worker = try ActionWorker.init(allocator, .{
///     .endpoint = "localhost:3000",
///     .namespace = "myapp",
/// });
/// defer worker.deinit();
///
/// try worker.registerAction("my-action", myHandler, .{});
/// try worker.start();
/// ```
pub const ActionWorker = struct {
    allocator: Allocator,
    config: WorkerConfig,
    client: Client,
    worker_id: []const u8,
    handlers: std.StringHashMap(ActionHandler),
    action_names: std.ArrayListUnmanaged([]const u8),
    /// Both written from other threads (stop, drain); always accessed
    /// atomically.
    running: bool = false,
    backoff: types.EmptyPollBackoff = .{},
    draining: bool = false,
    /// Whether the server has been told of the drain, and when to try
    /// telling it again; the poll loop's alone.
    drain_sent: bool = false,
    drain_retry_ns: i128 = 0,
    active_tasks: u32 = 0,
    last_heartbeat_ns: i128 = 0,
    /// auto_touch's connection for tasks run inline (concurrency 1), opened
    /// on first use; a slot has its own.
    touch_client: ?Client = null,
    /// The limit refusal last logged, so a run of them logs once.
    limit_notice: types.LimitNotice = .{},
    /// The next await's request key, and its length; 0 until one is made.
    /// The poll loop's alone.
    poll_key: [32]u8 = undefined,
    poll_key_len: usize = 0,
    /// With concurrency above 1, one slot per task that may run at once,
    /// allocated on the first poll (the worker has its final address by
    /// then). `pool_mutex` guards each slot's `busy` and `busy_count`;
    /// `pool_free` signals a slot coming free.
    slots: []Slot = &.{},
    pool_mutex: std.Thread.Mutex = .{},
    pool_free: std.Thread.Condition = .{},
    busy_count: u32 = 0,

    const Self = @This();

    /// One task running on a thread of its own, on its own connection: the
    /// poll connection is busy awaiting the next task, and a Client serves
    /// one request at a time. The handler's ctx.actions and the task's
    /// result use it; the connection outlives the task, for the next one.
    const Slot = struct {
        worker: *Self,
        client: ?Client = null,
        /// auto_touch's connection for this slot's tasks, opened on first
        /// use: a stalled touch then delays only its own task.
        touch_client: ?Client = null,
        task: TaskAssignment = undefined,
        /// When `task`'s await answered.
        arrived: std.time.Instant = undefined,
        thread: ?std.Thread = null,
        busy: bool = false,

        fn run(slot: *Slot) void {
            const w = slot.worker;
            w.executeTask(&slot.task, slot.arrived, w.slotClient(slot), false, &slot.touch_client);
            slot.task.deinit();
            w.pool_mutex.lock();
            defer w.pool_mutex.unlock();
            slot.busy = false;
            w.busy_count -= 1;
            w.pool_free.signal();
        }
    };

    /// Initialize a new ActionWorker.
    pub fn init(allocator: Allocator, config_in: WorkerConfig) !Self {
        var config = config_in;
        config.block_ms = try types.workerBlockMs(config.block_ms);

        var client = Client.init(allocator, config.endpoint, .{
            .namespace = config.namespace,
            .retry = config.retry,
            .api_key = config.api_key,
            .trusted_network = config.trusted_network,
        });
        errdefer client.deinit();

        try client.connect();

        // Generate worker ID if not provided
        const worker_id = if (config.worker_id) |id|
            try allocator.dupe(u8, id)
        else
            try generateWorkerId(allocator);

        return Self{
            .allocator = allocator,
            .config = config,
            .client = client,
            .worker_id = worker_id,
            .handlers = std.StringHashMap(ActionHandler).init(allocator),
            .action_names = .{},
        };
    }

    /// Deinitialize the worker and free resources.
    /// Deregisters from the server if connected. Waits, without a limit, for
    /// running handlers to return: a handler that never returns blocks it.
    pub fn deinit(self: *Self) void {
        // Best-effort deregister
        var actions = self.api();
        actions.deregister(self.worker_id, .{
            .namespace = self.config.namespace,
        }) catch {};

        self.releaseSlots();
        for (self.action_names.items) |name| {
            self.allocator.free(name);
        }
        self.action_names.deinit(self.allocator);
        self.handlers.deinit();
        if (self.touch_client) |*c| c.deinit();
        self.allocator.free(self.worker_id);
        self.client.deinit();
    }

    /// Request API over this worker's connection. Built per use rather than
    /// stored: the worker is returned by value, so a pointer to its client
    /// taken in init would point at init's stack frame.
    fn api(self: *Self) Actions {
        return Actions.init(&self.client);
    }

    /// Register an action handler, and the action with the server with
    /// exactly `options` (`.{}`: the server's 300 s lease, and 3 attempts).
    /// Registering replaces the action's settings, so workers
    /// that register one action with different options leave it with
    /// whichever registered last. `options.namespace` is ignored: the action
    /// goes in the worker's. A shard at its action limit returns
    /// `error.Limit` after one request, registering nothing.
    pub fn registerAction(self: *Self, action_name: []const u8, handler: ActionHandler, options: types.ActionRegisterOptions) !void {
        if (self.handlers.contains(action_name)) {
            return error.ActionAlreadyRegistered;
        }

        var reg = options;
        reg.namespace = self.config.namespace;
        var actions = self.api();
        try actions.registerAction(action_name, .user, reg);

        // Store handler
        const name_owned = try self.allocator.dupe(u8, action_name);
        errdefer self.allocator.free(name_owned);

        try self.handlers.put(name_owned, handler);
        errdefer _ = self.handlers.remove(name_owned);
        try self.action_names.append(self.allocator, name_owned);

        std.log.info("[flo-worker] Registered action: {s}", .{action_name});
    }

    /// Start the worker and begin processing actions.
    /// This function blocks until stop() is called or drain completes, then
    /// waits, without a limit, for running handlers to return and send their
    /// results: a handler that never returns blocks it. Registration waits
    /// out a halted shard, and an overloaded or unavailable refusal that
    /// didn't run, backing off until it clears or a stop or drain ends the
    /// wait. Any other failure is returned (for a refusal, its typed error,
    /// such as `error.Limit` or `error.BadRequest`, with the reason and
    /// message in `client.lastError()`), so the worker never serves
    /// unregistered: start fails with the limit error; a limit hit while
    /// running is logged and backed off. A poll refused for the key, its
    /// role or its namespace (`error.Unauthorized`, `error.Forbidden`,
    /// `error.NoNamespace`) ends the run with that error.
    pub fn start(self: *Self) !void {
        if (self.handlers.count() == 0) {
            return error.NoActionsRegistered;
        }

        std.log.info("[flo-worker] Starting (id={s}, namespace={s}, concurrency={d})", .{
            self.worker_id,
            self.config.namespace,
            self.config.concurrency,
        });

        // Set before registering, so a stop() during it is kept. A drain is
        // cleared when the run ends, not here, so a drain() before or during
        // startup still ends it; a later start begins a fresh one.
        @atomicStore(bool, &self.running, true, .monotonic);
        errdefer @atomicStore(bool, &self.running, false, .monotonic);
        defer {
            @atomicStore(bool, &self.draining, false, .monotonic);
            self.drain_sent = false;
        }
        self.drain_retry_ns = 0;
        // A halted shard, or a refusal that didn't run and may pass
        // (overloaded, unavailable), holds the start until it clears, or a
        // stop or drain ends the wait. Any other failure is returned: a
        // registration that committed but hasn't applied (outcome_pending)
        // isn't resent, and the worker never serves unregistered.
        var halted = retry_mod.haltedBackoff();
        var refused = retry_mod.workerBackoff();
        while (true) {
            self.registerWorker() catch |err| {
                if (!self.client.waitIfHalted(err, &halted, &self.running, &self.draining, "[flo-worker]", "worker registration")) {
                    if (!self.client.refusedUnrun(err)) return err;
                    const ms = refused.next(self.client.prng.random());
                    std.log.warn("[flo-worker] Worker registration refused, not run: {s}; retrying in {d}ms", .{ self.client.lastError().?.message, ms });
                    types.pauseUnlessHalted(&self.running, &self.draining, ms);
                }
                if (types.goingOn(&self.running, &self.draining)) continue;
                std.log.info("[flo-worker] Worker stopped before registering", .{});
                @atomicStore(bool, &self.running, false, .monotonic);
                return;
            };
            break;
        }
        halted.reset();
        self.last_heartbeat_ns = std.time.nanoTimestamp();
        var failed = retry_mod.workerBackoff();

        // Main polling loop
        while (@atomicLoad(bool, &self.running, .monotonic)) {
            // A drain is checked before the connection: it never needs the
            // server, so a worker that can't reach it still stops.
            if (@atomicLoad(bool, &self.draining, .monotonic)) {
                if (self.activeTasks() == 0) {
                    // One try at telling the server, if it can be reached.
                    if (!self.drain_sent and self.client.isConnected()) {
                        var actions = self.api();
                        if (actions.drain(self.worker_id, .{ .namespace = self.config.namespace })) {
                            self.drain_sent = true;
                        } else |err| std.log.warn("[flo-worker] Failed to notify server of drain: {}", .{err});
                    }
                    std.log.info("[flo-worker] Drain complete, shutting down", .{});
                    @atomicStore(bool, &self.running, false, .monotonic);
                    break;
                }
                // Tasks still run: keep the server told, and heartbeating.
                self.drainStep();
                std.Thread.sleep(100 * std.time.ns_per_ms);
                continue;
            }

            if (!self.client.isConnected()) {
                self.reconnect() catch |err| {
                    if (client_mod.notForThisKey(err)) return self.stopFor(err);
                    std.log.warn("[flo-worker] Reconnect failed: {}, retrying...", .{err});
                    types.pauseUnlessHalted(&self.running, &self.draining, 1_000);
                    continue;
                };
            }

            // Send heartbeat if interval has elapsed
            self.maybeHeartbeat();

            self.pollAndExecute() catch |err| {
                if (client_mod.notForThisKey(err)) return self.stopFor(err);
                if (client_mod.isConnectionError(err)) {
                    std.log.warn("[flo-worker] Connection lost: {}, reconnecting...", .{err});
                    self.client.disconnect();
                } else switch (self.awaitRefused(err)) {
                    .draining => {},
                    .unhealthy => types.pauseUnlessHalted(&self.running, &self.draining, failed.next(self.client.prng.random())),
                    .other => if (!self.client.waitIfHalted(err, &halted, &self.running, &self.draining, "[flo-worker]", "await")) {
                        const ms = failed.next(self.client.prng.random());
                        // A refusal that may pass is a warning: the poll goes
                        // again with its request key. A limit is logged once
                        // per reason while it lasts.
                        if (err == FloError.Limit) {
                            self.limit_notice.note(&self.client, "[flo-worker] await");
                        } else if (err == FloError.Unavailable or err == FloError.Overloaded) {
                            std.log.warn("[flo-worker] Await refused: {}, retrying in {d}ms...", .{ err, ms });
                        } else std.log.err("[flo-worker] Await error: {}, retrying in {d}ms...", .{ err, ms });
                        types.pauseUnlessHalted(&self.running, &self.draining, ms);
                    },
                }
                continue;
            };
            failed.reset();
            halted.reset();
            self.limit_notice.clear();
        }

        // Tasks still running finish and send their results.
        self.waitIdle();
        std.log.info("[flo-worker] Worker stopped", .{});
    }

    /// End a run the server refuses for the key, its role or its namespace,
    /// once the tasks still running have finished: the error start returns.
    fn stopFor(self: *Self, err: anyerror) anyerror {
        const said = if (self.client.lastError()) |last| last.message else "";
        std.log.warn("[flo-worker] Stopping: {}: {s}", .{ err, said });
        @atomicStore(bool, &self.running, false, .monotonic);
        self.waitIdle();
        return err;
    }

    /// Open a fresh connection and register on it again. Gives up once the
    /// worker is stopped or draining: a drain finishes without the server.
    fn reconnect(self: *Self) !void {
        try self.client.reconnectWhile(&self.running, &self.draining);
        errdefer self.client.disconnect();
        try self.registerWorker();
    }

    /// Reconnect to resend a lost result. A stopping worker still tries,
    /// for about stopping_reconnect_ms, so a result produced as it stops
    /// isn't lost to a brief drop, yet stop isn't held up for long.
    /// `register`: `conn` is the poll connection, so the worker registers
    /// again on the fresh one; a slot's connection only carries results.
    fn reconnectForResult(self: *Self, conn: *Client, register: bool) !void {
        if (@atomicLoad(bool, &self.running, .monotonic)) {
            if (conn.reconnectWhile(&self.running, null)) {
                errdefer conn.disconnect();
                if (register) try self.registerWorker();
                return;
            } else |err| {
                if (@atomicLoad(bool, &self.running, .monotonic)) return err;
            }
        }
        try conn.reconnectFor(stopping_reconnect_ms);
        errdefer conn.disconnect();
        if (register) try self.registerWorker();
    }

    fn registerWorker(self: *Self) !void {
        // Each action name registers as an action process.
        var actions = self.api();
        try actions.register(
            self.worker_id,
            self.action_names.items,
            .{
                .namespace = self.config.namespace,
                .worker_type = .action,
                .max_concurrency = self.config.concurrency,
                .metadata = self.config.metadata,
                .machine_id = self.config.machine_id,
            },
        );
    }

    /// Stop taking work. Safe from any thread: it only sets a flag. The poll
    /// in flight returns within block_ms, and a task it hands out still
    /// runs; handlers already running are not interrupted, and finish and
    /// send their results before start returns. Nothing is sent to the
    /// server; drain also tells it the worker takes no more work.
    pub fn stop(self: *Self) void {
        std.log.info("[flo-worker] Stopping worker...", .{});
        @atomicStore(bool, &self.running, false, .monotonic);
    }

    /// Initiate graceful drain: finish current tasks but accept no new ones.
    /// Safe from any thread: it only sets a flag, and the poll loop tells
    /// the server on its own connection, then stops once the running tasks
    /// have reported. That connection carries the held poll, so the loop
    /// sees the flag only once the poll returns, up to block_ms, and a task
    /// handed out meanwhile is still run. A drain sent from elsewhere (the
    /// CLI, another client) answers a held poll at once with reason
    /// worker_draining, and the worker takes no more work from then.
    pub fn drain(self: *Self) void {
        std.log.info("[flo-worker] Draining worker...", .{});
        @atomicStore(bool, &self.draining, true, .monotonic);
    }

    /// While draining with tasks still running: tell the server of the drain
    /// if it hasn't heard (a failed notice is tried again, at most once a
    /// second), and keep heartbeating. A lost connection is tried once a
    /// second too, each connect bounded by the client's timeout_ms: the drain
    /// finishes without it. The fresh connection registers again, which
    /// marks the worker active, so the notice is sent again.
    fn drainStep(self: *Self) void {
        const now = std.time.nanoTimestamp();
        if (!self.client.isConnected()) {
            if (now < self.drain_retry_ns) return;
            self.drain_retry_ns = now + std.time.ns_per_s;
            self.client.connect() catch return;
            self.registerWorker() catch |err| {
                std.log.warn("[flo-worker] Failed to register again while draining: {}", .{err});
                self.client.disconnect();
                return;
            };
            self.drain_sent = false;
            self.drain_retry_ns = 0;
        }
        if (!self.drain_sent and now >= self.drain_retry_ns) {
            var actions = self.api();
            if (actions.drain(self.worker_id, .{ .namespace = self.config.namespace })) {
                self.drain_sent = true;
            } else |err| {
                std.log.warn("[flo-worker] Failed to notify server of drain: {}; trying again", .{err});
                self.drain_retry_ns = now + std.time.ns_per_s;
                if (client_mod.isConnectionError(err)) self.client.disconnect();
                return;
            }
        }
        self.maybeHeartbeat();
    }

    /// Send heartbeat if the interval has elapsed.
    fn maybeHeartbeat(self: *Self) void {
        const now = std.time.nanoTimestamp();
        const elapsed_ns = now - self.last_heartbeat_ns;
        const interval_ns: i128 = @as(i128, self.config.heartbeat_interval_ms) * std.time.ns_per_ms;

        if (elapsed_ns < interval_ns) return;

        self.heartbeat();
    }

    /// Heartbeat now. A worker the server removed for its silence is
    /// answered not found, and registers again: unregistered, it would go on
    /// taking work the registry doesn't know it holds. The registration marks
    /// it active, so a drain is told again.
    fn heartbeat(self: *Self) void {
        self.last_heartbeat_ns = std.time.nanoTimestamp();
        var actions = self.api();
        const status = actions.heartbeat(
            self.worker_id,
            self.activeTasks(),
            .{ .namespace = self.config.namespace },
        ) catch |err| {
            if (err != FloError.NotFound) {
                std.log.err("[flo-worker] Heartbeat failed: {}", .{err});
                return;
            }
            // Only worker.register is sent again: the server keeps workers in
            // memory, so it can't halt a shard or answer outcome_pending.
            std.log.warn("[flo-worker] The server no longer knows this worker; registering again", .{});
            self.registerWorker() catch |rerr| {
                std.log.warn("[flo-worker] Failed to register again: {}", .{rerr});
                if (client_mod.isConnectionError(rerr)) self.client.disconnect();
                return;
            };
            if (@atomicLoad(bool, &self.draining, .monotonic)) {
                self.drain_sent = false;
                self.drain_retry_ns = 0;
            }
            return;
        };

        // Server may tell us to drain; it knows already, so nothing is sent.
        if (status == .draining) self.serverDrained();
    }

    /// The server is draining this worker: take no more work, as for drain().
    fn serverDrained(self: *Self) void {
        if (@atomicLoad(bool, &self.draining, .monotonic)) return;
        std.log.info("[flo-worker] Server requested drain", .{});
        self.drain_sent = true;
        @atomicStore(bool, &self.draining, true, .monotonic);
    }

    /// An await refused because the server sees this worker as unhealthy or
    /// draining. Unhealthy: heartbeat at once (registering again if it was
    /// removed), and the caller backs off before polling again. Draining:
    /// stop taking work. Matched on the reason, never the message.
    fn awaitRefused(self: *Self, err: anyerror) enum { unhealthy, draining, other } {
        if (err != FloError.BadRequest) return .other;
        const last = self.client.lastError() orelse return .other;
        switch (last.reason) {
            .worker_unhealthy => {
                std.log.warn("[flo-worker] Await refused: the server missed this worker's heartbeats; heartbeating", .{});
                self.heartbeat();
                return .unhealthy;
            },
            .worker_draining => {
                self.serverDrained();
                return .draining;
            },
            else => return .other,
        }
    }

    /// Tasks running now.
    fn activeTasks(self: *Self) u32 {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        return self.active_tasks + self.busy_count;
    }

    /// Poll for a task and run it: inline with concurrency 1, else on a
    /// free slot's thread. With every slot busy it waits a little for one
    /// and returns, so the loop still heartbeats and sees stop and drain.
    fn pollAndExecute(self: *Self) !void {
        var slot: ?*Slot = null;
        if (self.config.concurrency > 1) {
            try self.ensureSlots();
            slot = self.freeSlot() orelse {
                self.pool_mutex.lock();
                defer self.pool_mutex.unlock();
                if (self.busy_count == self.slots.len) self.pool_free.timedWait(&self.pool_mutex, 100 * std.time.ns_per_ms) catch {};
                return;
            };
        }

        // Await task from server. The poll's request key is kept until an
        // await is answered: one refused, lost or timed out is sent again
        // with it, and gets the delivery the first may have been given.
        var actions = self.api();
        const polled = try std.time.Instant.now();
        if (self.poll_key_len == 0) self.poll_key_len = newRequestKey(&self.poll_key);
        const task_opt = try actions.awaitTask(
            self.worker_id,
            self.action_names.items,
            .{
                .namespace = self.config.namespace,
                .block_ms = self.config.block_ms,
                .request_key = self.poll_key[0..self.poll_key_len],
            },
        );
        self.poll_key_len = 0;
        const arrived = std.time.Instant.now() catch polled;

        // No `try`: an error here would leak a task already handed to us.
        const elapsed = if (std.time.Instant.now()) |now| now.since(polled) else |_| 0;
        const pause_ms = self.backoff.afterPoll(task_opt == null, elapsed, self.config.block_ms);
        var task = task_opt orelse {
            types.pauseWhileRunning(&self.running, pause_ms);
            return;
        };
        if (slot) |s_| {
            // Its last task's thread has finished; reap it before reuse.
            if (s_.thread) |t| t.join();
            s_.thread = null;
            s_.task = task;
            s_.arrived = arrived;
            self.pool_mutex.lock();
            s_.busy = true;
            self.busy_count += 1;
            self.pool_mutex.unlock();
            s_.thread = std.Thread.spawn(.{}, Slot.run, .{s_}) catch |err| {
                std.log.warn("[flo-worker] Can't start a thread for run {s}: {}; running it here", .{ task.run_id, err });
                s_.run();
                return;
            };
            return;
        }
        defer task.deinit();
        self.pool_mutex.lock();
        self.active_tasks += 1;
        self.pool_mutex.unlock();
        defer {
            self.pool_mutex.lock();
            self.active_tasks -= 1;
            self.pool_mutex.unlock();
        }
        self.executeTask(&task, arrived, &self.client, true, &self.touch_client);
    }

    fn ensureSlots(self: *Self) !void {
        if (self.slots.len > 0) return;
        const slots = try self.allocator.alloc(Slot, self.config.concurrency);
        for (slots) |*slot| slot.* = .{ .worker = self };
        self.slots = slots;
    }

    /// A slot no task holds, or null.
    fn freeSlot(self: *Self) ?*Slot {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        for (self.slots) |*slot| if (!slot.busy) return slot;
        return null;
    }

    /// `slot`'s connection, opened on first use and after a drop. A connect
    /// that fails leaves it closed: the handler still runs, and the result's
    /// send reconnects.
    fn slotClient(self: *Self, slot: *Slot) *Client {
        if (slot.client == null) slot.client = Client.init(self.allocator, self.config.endpoint, .{
            .namespace = self.config.namespace,
            .retry = self.config.retry,
            .timeout_ms = self.client.timeout_ms,
            .api_key = self.client.keyOption(),
            .trusted_network = self.client.trusted_network,
        });
        const client = &slot.client.?;
        if (!client.isConnected()) client.connect() catch |err| {
            std.log.warn("[flo-worker] Task connection: can't connect: {}", .{err});
        };
        return client;
    }

    /// Wait for every running task to finish and report.
    fn waitIdle(self: *Self) void {
        self.pool_mutex.lock();
        while (self.busy_count > 0) self.pool_free.wait(&self.pool_mutex);
        self.pool_mutex.unlock();
        for (self.slots) |*slot| if (slot.thread) |t| {
            t.join();
            slot.thread = null;
        };
    }

    fn releaseSlots(self: *Self) void {
        self.waitIdle();
        for (self.slots) |*slot| {
            if (slot.client) |*c| c.deinit();
            if (slot.touch_client) |*c| c.deinit();
        }
        if (self.slots.len > 0) self.allocator.free(self.slots);
        self.slots = &.{};
    }

    /// Execute a task with error handling.
    /// Run `task` and send its result on `conn`: the poll connection
    /// (`register`: register again on a fresh one) or a slot's. auto_touch
    /// touches it on `touch_conn`.
    fn executeTask(self: *Self, task: *TaskAssignment, arrived: std.time.Instant, conn: *Client, register: bool, touch_conn: *?Client) void {
        std.log.info("[flo-worker] Executing action: {s} (run={s}, attempt={d})", .{
            task.action,
            task.run_id,
            task.attempt,
        });

        var actions = Actions.init(conn);

        // Get handler
        const handler = self.handlers.get(task.action) orelse {
            // A failure, with retry: handed back as abandoned it would count
            // no attempt and be ready again at once, to come back here.
            types.logWorkerError("[flo-worker] No handler for action: {s}", .{task.action});
            _ = self.report(conn, register, task, .{ .fail = .{ .message = "No handler registered" } });
            return;
        };

        // Create action context
        var ctx = ActionContext{
            .run_id = task.run_id,
            .action_name = task.action,
            .payload = task.payload,
            .attempt = task.attempt,
            .created_at = task.created_at,
            .lease_ms = task.lease_ms,
            .delivery = task.delivery(),
            .namespace = self.config.namespace,
            .caller_run_id = task.caller_run_id,
            .caller_workflow_name = task.caller_workflow_name,
            .allocator = self.allocator,
            .actions = &actions,
            .worker_id = self.worker_id,
        };

        var toucher: Toucher = undefined;
        const touching = self.startTouching(&toucher, task, arrived, touch_conn);
        // The handler's outcome alone decides complete or fail: a complete
        // that can't be delivered is never turned into a fail.
        const outcome = handler(&ctx);
        // A touch in flight finishes before the outcome is sent.
        if (touching) |thread| {
            toucher.stop.set();
            thread.join();
        }
        if (outcome) |handler_result| {
            const sent = switch (handler_result) {
                .bytes => |data| blk: {
                    defer self.allocator.free(data);
                    break :blk self.report(conn, register, task, .{ .complete = .{ .data = data } });
                },
                .result => |ar| blk: {
                    defer if (ar.owned) self.allocator.free(ar.data);
                    break :blk self.report(conn, register, task, .{ .complete = .{ .data = ar.data, .outcome = ar.outcome } });
                },
            };
            if (sent) std.log.info("[flo-worker] Action completed: {s} (run={s})", .{ task.action, task.run_id });
        } else |err| {
            // Failure — check if non-retryable
            var error_buf: [256]u8 = undefined;
            const error_msg = std.fmt.bufPrint(&error_buf, "{}", .{err}) catch "Unknown error";

            types.logWorkerError("[flo-worker] Action failed: {s} - {s}", .{ task.action, error_msg });
            _ = self.report(conn, register, task, .{ .fail = .{ .message = error_msg, .retry = err != error.NonRetryable } });
        }
    }

    /// auto_touch never touches more often, whatever the lease.
    const min_touch_interval_ms: u64 = 100;

    /// How often to touch a run held for `lease_ms`: every sixth of it, at
    /// least min_touch_interval_ms apart. A touch renews the lease only
    /// once half of it or less is left, so the touch at half the lease
    /// renews it, and if that one fails two more come before it runs out.
    fn touchInterval(lease_ms: u64) u64 {
        return @max(lease_ms / 6, min_touch_interval_ms);
    }

    /// One task's touching thread and the event that stops it. Touches
    /// fall due every interval from when the task arrived, not from when
    /// the last one returned, so a slow touch doesn't push the rest later.
    const Toucher = struct {
        worker: *Self,
        task: *const TaskAssignment,
        client: *?Client,
        arrived: std.time.Instant,
        interval_ns: u64,
        stop: std.Thread.ResetEvent = .{},

        fn run(t: *Toucher) void {
            var due: u64 = t.interval_ns;
            while (!t.stop.isSet()) {
                const since = t.sinceArrival(due);
                if (since < due) {
                    t.stop.timedWait(due - since) catch {};
                    continue;
                }
                if (!t.worker.touchOnce(t.client, t.task)) return;
                // The next due time after the touch: those missed while it
                // ran are skipped.
                due = (t.sinceArrival(due) / t.interval_ns + 1) *| t.interval_ns;
            }
        }

        fn sinceArrival(t: *const Toucher, fallback: u64) u64 {
            return if (std.time.Instant.now()) |now| now.since(t.arrived) else |_| fallback;
        }
    };

    /// Start touching `task`, which arrived at `arrived`, on a thread, when
    /// auto_touch is on; null otherwise, or when the thread can't start.
    fn startTouching(self: *Self, toucher: *Toucher, task: *const TaskAssignment, arrived: std.time.Instant, touch_conn: *?Client) ?std.Thread {
        if (!self.config.auto_touch) return null;
        toucher.* = .{ .worker = self, .task = task, .client = touch_conn, .arrived = arrived, .interval_ns = touchInterval(task.lease_ms) *| std.time.ns_per_ms };
        return std.Thread.spawn(.{}, Toucher.run, .{toucher}) catch |err| {
            std.log.err("[flo-worker] Can't start touching run {s}: {}", .{ task.run_id, err });
            return null;
        };
    }

    /// Touch `task` once on the touch connection; false when touching should
    /// stop. A stale report, not found or bad request means the run moved
    /// on; any other refusal, or a lost touch, is tried again next interval.
    fn touchOnce(self: *Self, touch_conn: *?Client, task: *const TaskAssignment) bool {
        if (touch_conn.* == null) {
            touch_conn.* = Client.init(self.allocator, self.config.endpoint, .{
                .namespace = self.config.namespace,
                .retry = self.config.retry,
                .api_key = self.client.keyOption(),
                .trusted_network = self.client.trusted_network,
            });
        }
        const client = &touch_conn.*.?;
        if (!client.isConnected()) client.connect() catch |err| {
            std.log.warn("[flo-worker] Touch for run {s}: can't connect: {}", .{ task.run_id, err });
            return true;
        };
        var actions = Actions.init(client);
        _ = actions.touch(self.worker_id, task.delivery(), .{ .namespace = self.config.namespace }) catch |err| switch (err) {
            FloError.StaleReport, FloError.Conflict, FloError.NotFound, FloError.BadRequest => {
                std.log.warn("[flo-worker] Touch for run {s} was refused, stopping: {}", .{ task.run_id, err });
                return false;
            },
            else => {
                std.log.warn("[flo-worker] Touch for run {s} failed: {}; trying again", .{ task.run_id, err });
                if (client_mod.isConnectionError(err)) client.disconnect();
            },
        };
        return true;
    }

    /// A task's result, as the handler decided it.
    const Report = union(enum) {
        complete: struct { data: []const u8, outcome: []const u8 = "" },
        fail: struct { message: []const u8, retry: bool = true, abandoned: bool = false },
    };

    /// Deliver a task's result. A send lost to a dropped connection or a
    /// timeout is sent again, unchanged, on a fresh connection, up to
    /// max_result_sends in all; a resend of one that already applied
    /// answers ok. A refusal is not sent again: the server answered, and a
    /// stale report means the run has moved on. The exception is overloaded
    /// without running: that is sent again, with a capped backoff, until
    /// the server takes it or answers otherwise; a stopping worker gives up
    /// after stopping_overloaded_ms. Only a report that would end a run a
    /// workflow step called, refused while the caller's shard has no room
    /// for the end, has the run's lease held meanwhile. For any other the
    /// lease keeps running, and once it ends the run may be handed out
    /// again, so the result is at-least-once. On the poll connection (a task
    /// run inline, with concurrency 1) the worker heartbeats between tries:
    /// nothing else on that thread does while it waits, and a worker silent
    /// for the server's heartbeat timeout is marked unhealthy.
    /// Returns whether the server accepted it; otherwise the drop is logged
    /// and the task is left to its lease, so it may run again.
    fn report(self: *Self, conn: *Client, register: bool, task: *const TaskAssignment, rep: Report) bool {
        const kind = @tagName(rep);
        var actions = Actions.init(conn);
        var sends: u32 = 0;
        var backoff = retry_mod.workerBackoff();
        var stopping_since: ?std.time.Instant = null;
        while (true) {
            sends += 1;
            const result = switch (rep) {
                .complete => |c| actions.complete(self.worker_id, task.delivery(), c.data, .{
                    .namespace = self.config.namespace,
                    .outcome = c.outcome,
                }),
                .fail => |f| actions.fail(self.worker_id, task.delivery(), f.message, .{
                    .namespace = self.config.namespace,
                    .retry = f.retry,
                    .abandoned = f.abandoned,
                }),
            };
            const err = if (result) return true else |e| e;
            if (err == FloError.Overloaded and conn.refusedUnrun(err)) {
                sends -= 1;
                if (!@atomicLoad(bool, &self.running, .monotonic)) {
                    const now = std.time.Instant.now() catch null;
                    if (stopping_since == null) stopping_since = now;
                    if (now != null and stopping_since != null and now.?.since(stopping_since.?) >= stopping_overloaded_ms * std.time.ns_per_ms) {
                        types.logWorkerError("[flo-worker] {s} for run {s} still refused overloaded while stopping: {s}; dropped", .{ kind, task.run_id, conn.lastError().?.message });
                        return false;
                    }
                }
                const ms = backoff.next(conn.prng.random());
                std.log.warn("[flo-worker] {s} for run {s} refused overloaded, not run: {s}; resending in {d}ms", .{ kind, task.run_id, conn.lastError().?.message, ms });
                // `register` means `conn` is the poll connection, which the
                // heartbeat uses; a slot's thread leaves it to the poll loop.
                if (register) self.maybeHeartbeat();
                std.Thread.sleep(ms * std.time.ns_per_ms);
                continue;
            }
            if (!client_mod.isConnectionError(err)) {
                types.logWorkerError("[flo-worker] {s} for run {s} refused: {}; dropped", .{ kind, task.run_id, err });
                return false;
            }
            if (sends >= max_result_sends) {
                types.logWorkerError("[flo-worker] {s} for run {s} not delivered after {d} sends: {}; dropped", .{ kind, task.run_id, sends, err });
                return false;
            }
            conn.disconnect();
            self.reconnectForResult(conn, register) catch |rerr| {
                if (!@atomicLoad(bool, &self.running, .monotonic)) {
                    types.logWorkerError("[flo-worker] {s} for run {s} not delivered: worker stopping and reconnect failed: {}; dropped", .{ kind, task.run_id, rerr });
                } else {
                    types.logWorkerError("[flo-worker] {s} for run {s} not delivered: reconnect failed: {}; dropped", .{ kind, task.run_id, rerr });
                }
                return false;
            };
            std.log.warn("[flo-worker] {s} for run {s} lost: {}; resending", .{ kind, task.run_id, err });
        }
    }
};

/// How long a stopping worker keeps trying to reconnect to resend a result.
const stopping_reconnect_ms = 2_000;

/// How long a stopping worker keeps resending a result refused overloaded.
const stopping_overloaded_ms = 10_000;

/// Sends of one result, the first included, before it is dropped.
const max_result_sends = 3;

/// Write a fresh await request key into `buf`: 32 hex characters. Returns
/// its length.
fn newRequestKey(buf: *[32]u8) usize {
    var raw: [16]u8 = undefined;
    std.crypto.random.bytes(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    buf.* = hex;
    return hex.len;
}

/// Generate a random worker ID.
fn generateWorkerId(allocator: Allocator) ![]u8 {
    var id_buf: [8]u8 = undefined;
    std.crypto.random.bytes(&id_buf);

    // Format as hex with hostname prefix
    var hostname_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = std.posix.gethostname(&hostname_buf) catch "unknown";

    // Format ID as hex manually
    const hex_chars = "0123456789abcdef";
    var hex_buf: [16]u8 = undefined;
    for (id_buf, 0..) |byte, i| {
        hex_buf[i * 2] = hex_chars[byte >> 4];
        hex_buf[i * 2 + 1] = hex_chars[byte & 0x0f];
    }

    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ hostname, &hex_buf });
}

// =============================================================================
// Tests
// =============================================================================

test "WorkerConfig defaults" {
    const config = WorkerConfig{
        .endpoint = "localhost:3000",
    };
    try std.testing.expectEqual(@as(u32, 1), config.concurrency);
    try std.testing.expectEqual(@as(u32, 30_000), config.block_ms);
    try std.testing.expectEqual(@as(u64, 30_000), config.heartbeat_interval_ms);
}

test "generateWorkerId" {
    const allocator = std.testing.allocator;
    const id = try generateWorkerId(allocator);
    defer allocator.free(id);

    try std.testing.expect(id.len > 0);
}

test "ActionWorker.init refuses block_ms over MAX_BLOCK_MS before connecting" {
    try std.testing.expectError(error.BlockTooLong, ActionWorker.init(std.testing.allocator, .{
        .endpoint = "localhost:1",
        .block_ms = types.MAX_BLOCK_MS + 1,
    }));
}

test "ActionWorker.init turns block_ms 0 into 30000" {
    // A worker that polls with block_ms 0 would spin against the server.
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var server = try addr.listen(.{});
    defer server.deinit();
    var endpoint_buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "127.0.0.1:{d}", .{server.listen_address.getPort()});

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = endpoint, .block_ms = 0 });
    // Not deinit: it sends a deregister the listener never answers.
    defer {
        w.handlers.deinit();
        w.action_names.deinit(std.testing.allocator);
        std.testing.allocator.free(w.worker_id);
        w.client.deinit();
    }
    try std.testing.expectEqual(@as(u32, 30000), w.config.block_ms);
}

test "ActionWorker gives its connection the retry policy it is configured with" {
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var server = try addr.listen(.{});
    defer server.deinit();
    var endpoint_buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "127.0.0.1:{d}", .{server.listen_address.getPort()});

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = endpoint, .retry = .{ .max_attempts = 7, .initial_backoff_ms = 30, .max_backoff_ms = 9 } });
    // Not deinit: it sends a deregister the listener never answers.
    defer {
        w.handlers.deinit();
        w.action_names.deinit(std.testing.allocator);
        std.testing.allocator.free(w.worker_id);
        w.client.deinit();
    }
    try std.testing.expectEqual(retry_mod.RetryPolicy{ .max_attempts = 7, .initial_backoff_ms = 30, .max_backoff_ms = 30 }, w.client.retry);
}

fn runWorker(w: *ActionWorker) void {
    w.start() catch |err| std.debug.panic("worker start: {}", .{err});
}

test "ActionWorker reconnects after an await times out and runs the next task" {
    const handler = struct {
        fn handle(ctx: *ActionContext) anyerror!ActionHandlerResult {
            return .{ .bytes = try ctx.allocator.dupe(u8, "done") };
        }
    }.handle;
    var srv = try @import("stall_server.zig").StallServer.listen(.worker_register, .action_await, .action_complete, test_task);
    srv.empty_poll = "\x00";
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 1 });
    defer w.deinit();
    w.client.timeout_ms = 200;
    try w.registerAction("job", handler, .{});

    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    const done = srv.waitDone(1, 10_000);
    w.stop();
    thread.join();

    try std.testing.expect(done);
    try std.testing.expectEqual(@as(u32, 2), srv.connections.load(.monotonic));
}

test "ActionWorker sends requests on its own connection after init returns" {
    var srv = try @import("test_server.zig").OkServer.listen();
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint });
    defer w.deinit();
    @import("test_server.zig").clobberStack();

    const noop = struct {
        fn handle(_: *ActionContext) anyerror!ActionHandlerResult {
            return .{ .bytes = "" };
        }
    }.handle;
    try w.registerAction("noop", noop, .{});
    try std.testing.expectEqual(@as(u32, 1), srv.requests.load(.monotonic));
}

test "ActionWorker paces awaits that come back empty at once" {
    var srv = try @import("test_server.zig").OkServer.listen();
    srv.body = "\x00"; // no task
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 30_000 });
    defer w.deinit();
    w.running = true;

    // Re-polled at once, then paused 50, 100 and 200 ms.
    var timer = try std.time.Timer.start();
    for (0..4) |_| try w.pollAndExecute();
    try std.testing.expectEqual(@as(u32, 4), w.backoff.early_empties);
    try std.testing.expect(timer.read() >= 340 * std.time.ns_per_ms);
}

const ScriptServer = @import("test_server.zig").ScriptServer;

const le = std.mem.toBytes;

/// action.await's answer for a run of "job": its first delivery, at term 1,
/// index 7, held for 300 ms, with no input.
fn testTask(comptime run: []const u8) []const u8 {
    return "\x01" ++ le(@as(u16, run.len)) ++ run ++ "\x07default" ++ le(@as(u32, 1)) ++ le(@as(u64, 1)) ++ le(@as(u64, 7)) ++
        "\x03\x00job" ++ le(@as(i64, 0)) ++ le(@as(u32, 1)) ++ le(@as(u64, 300)) ++ "\x00\x00" ++ le(@as(u32, 0));
}

const test_task = testTask("t1");

const test_handlers = struct {
    fn ok(ctx: *ActionContext) anyerror!ActionHandlerResult {
        return .{ .bytes = try ctx.allocator.dupe(u8, "done") };
    }
};

/// Init a worker on `srv` with action "job", then poll once: the await gets
/// `test_task` and the handler runs.
fn pollOnce(srv: *ScriptServer, w: *ActionWorker, timeout_ms: u32) !void {
    w.* = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 1 });
    w.client.timeout_ms = timeout_ms;
    try w.registerAction("job", test_handlers.ok, .{});
    w.running = true;
    try w.pollAndExecute();
}

test "ActionWorker fails a run whose handler errs with retry, and only error.NonRetryable without" {
    const failing = struct {
        fn boom(_: *ActionContext) anyerror!ActionHandlerResult {
            return error.Boom;
        }
        fn final(_: *ActionContext) anyerror!ActionHandlerResult {
            return error.NonRetryable;
        }
    };
    inline for (.{ .{ failing.boom, "error.Boom", 1 }, .{ failing.final, "error.NonRetryable", 0 } }) |c| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } }};
        try srv.start();
        defer srv.deinit();
        var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 1 });
        defer w.deinit();
        try w.registerAction("job", c[0], .{});
        w.running = true;
        try w.pollAndExecute();
        try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_fail));
        try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_complete));
        try std.testing.expectEqual([2]u8{ c[2], 0 }, try failFlags(srv.requestOf(.action_fail, 0), c[1]));
    }
}

/// The fail a worker sent: its retry and abandoned flags, from the body's
/// end, [1][retry][1][abandoned][1][delay_ms:u64][1][len:u16][error].
fn failFlags(req: []const u8, message: []const u8) ![2]u8 {
    try std.testing.expect(std.mem.endsWith(u8, req, message));
    const at = req.len - message.len - 15;
    try std.testing.expectEqual(@as(u8, 1), req[at - 1]);
    try std.testing.expectEqual(@as(u8, 1), req[at + 1]);
    return .{ req[at], req[at + 2] };
}

test "ActionWorker fails a task it has no handler for with retry, not handed back" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 1 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    w.running = true;
    var task: TaskAssignment = .{ .run_id = "t1", .namespace = "default", .deliveries = 1, .term = 1, .index = 7, .action = "other", .created_at = 0, .attempt = 1, .lease_ms = 300, .payload = "", .allocator = std.testing.allocator };
    w.executeTask(&task, try std.time.Instant.now(), &w.client, true, &w.touch_client);
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_fail));
    // retry, not abandoned: an abandoned run counts no attempt and is ready again at once.
    try std.testing.expectEqual([2]u8{ 1, 0 }, try failFlags(srv.requestOf(.action_fail, 0), "No handler registered"));
}

test "ActionWorker registers an action with timeout 0 by default, for the server's lease" {
    const value_of = @import("test_server.zig").valueOf;
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    // [type:u8][timeout_ms:u32][max_retries:u32]...
    const value = value_of(srv.requestOf(.action_register, 0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, value[1..5]);
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, value[5..9], .little));
}

test "ActionWorker counts touches from when the task arrived, not from when the handler started" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    try srv.start();
    defer srv.deinit();
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 1, .auto_touch = true, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    try w.registerAction("job", touch_test.sleeps(60), .{});
    w.running = true;
    // A 300 ms lease touches every 100 ms. The task arrived 90 ms ago, so
    // its first touch falls due 10 ms into a 60 ms handler; counted from
    // the handler's start it wouldn't come before the handler ends.
    var task: TaskAssignment = .{ .run_id = "t1", .namespace = "default", .deliveries = 1, .term = 1, .index = 7, .action = "job", .created_at = 0, .attempt = 1, .lease_ms = 300, .payload = "", .allocator = std.testing.allocator };
    const arrived = try std.time.Instant.now();
    std.Thread.sleep(90 * std.time.ns_per_ms);
    w.executeTask(&task, arrived, &w.client, true, &w.touch_client);
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_touch));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
}

test "ActionWorker resends a complete lost with its connection, unchanged, and never fails the task" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_complete, .nth = 0, .action = .drop },
    };
    try srv.start();
    defer srv.deinit();

    var w: ActionWorker = undefined;
    try pollOnce(&srv, &w, 5_000);
    defer w.deinit();

    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.action_complete));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_fail));
    // Registered again on the new connection before the resend.
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_register));
    try std.testing.expectEqual(@as(u32, 2), srv.connections.load(.monotonic));
    const first = srv.requestOf(.action_complete, 0);
    const second = srv.requestOf(.action_complete, 1);
    try std.testing.expect(!std.mem.eql(u8, first[8..16], second[8..16]));
    try std.testing.expect(@import("test_server.zig").sameApartFromId(first, second));
}

test "ActionWorker resends a complete that timed out and never fails the task" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_complete, .nth = 0, .action = .stall },
    };
    try srv.start();
    defer srv.deinit();

    var w: ActionWorker = undefined;
    try pollOnce(&srv, &w, 200);
    defer w.deinit();

    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.action_complete));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_fail));
}

test "ActionWorker does not resend a complete the server refused" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_complete, .action = .{ .reply = .{ .status = @intFromEnum(types.StatusCode.conflict), .body = "\x09\x00\x01gone" } } },
    };
    try srv.start();
    defer srv.deinit();

    var w: ActionWorker = undefined;
    try pollOnce(&srv, &w, 5_000);
    defer w.deinit();

    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_fail));
    try std.testing.expectEqual(@as(u32, 1), srv.connections.load(.monotonic));
}

test "ActionWorker sends a result at most three times, then drops it" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_complete, .action = .drop },
    };
    try srv.start();
    defer srv.deinit();

    var w: ActionWorker = undefined;
    try pollOnce(&srv, &w, 5_000);
    defer w.deinit();

    try std.testing.expectEqual(@as(u32, 3), srv.countOf(.action_complete));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_fail));
}

/// Init a worker on `srv`, take `test_task`, stop the worker, then run the
/// task, so its result is reported while stopping.
fn executeWhileStopping(srv: *ScriptServer, w: *ActionWorker) !void {
    w.* = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 1 });
    try w.registerAction("job", test_handlers.ok, .{});
    w.running = true;
    var actions = w.api();
    var task = (try actions.awaitTask(w.worker_id, w.action_names.items, .{ .block_ms = 100 })).?;
    defer task.deinit();
    w.stop();
    w.executeTask(&task, try std.time.Instant.now(), &w.client, true, &w.touch_client);
}

test "ActionWorker still resends a lost result while stopping" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_complete, .nth = 0, .action = .drop },
    };
    try srv.start();
    defer srv.deinit();

    var w: ActionWorker = undefined;
    try executeWhileStopping(&srv, &w);
    defer w.deinit();

    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.action_complete));
    try std.testing.expectEqual(@as(u32, 2), srv.connections.load(.monotonic));
}

test "ActionWorker drops a lost result after about 2 s of reconnecting while stopping" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_complete, .nth = 0, .action = .close },
    };
    try srv.start();
    defer srv.deinit();

    var timer = try std.time.Timer.start();
    var w: ActionWorker = undefined;
    try executeWhileStopping(&srv, &w);
    defer w.deinit();
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
    try std.testing.expect(!w.client.isConnected());
    try std.testing.expect(elapsed_ms >= 1_900 and elapsed_ms < 4_000);
}

const touch_test = struct {
    fn sleeps(comptime ms: u64) ActionHandler {
        return struct {
            fn run(ctx: *ActionContext) anyerror!ActionHandlerResult {
                std.Thread.sleep(ms * std.time.ns_per_ms);
                return .{ .bytes = try ctx.allocator.dupe(u8, "done") };
            }
        }.run;
    }

    /// A worker with retrying off (so each touch the server sees is one the
    /// worker sent) and action "job", polled once: the await gets
    /// `test_task`, held for 300 ms, and `handler` runs.
    fn run(srv: *ScriptServer, w: *ActionWorker, auto_touch: bool, handler: ActionHandler) !void {
        w.* = try ActionWorker.init(std.testing.allocator, .{
            .endpoint = srv.endpoint,
            .block_ms = 100,
            .concurrency = 1,
            .auto_touch = auto_touch,
            .retry = .{ .max_attempts = 1 },
        });
        // A failing poll still hangs up, so the test fails instead of hanging.
        errdefer w.deinit();
        try w.registerAction("job", handler, .{});
        w.running = true;
        try w.pollAndExecute();
    }

    /// Where the first request with `op` sits in the server's log.
    fn indexOf(srv: *ScriptServer, op: types.OpCode) ?usize {
        srv.mutex.lock();
        defer srv.mutex.unlock();
        for (srv.log[0..srv.count], 0..) |r, i| if (r.op == op) return i;
        return null;
    }
};

test "ActionWorker registers an action with exactly the options it was given, in its own namespace" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .namespace = "mine" });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{ .namespace = "elsewhere", .timeout_ms = 600_000, .max_retries = 5, .owner = "payments" });
    // [type][timeout_ms][max_retries][owner_len][owner], as the server parses it.
    const want = "\x00" ++ "\xc0\x27\x09\x00" ++ "\x05\x00\x00\x00" ++ "\x08\x00" ++ "payments";
    const req = srv.requestOf(.action_register, 0);
    try std.testing.expect(std.mem.indexOf(u8, req, want) != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "elsewhere") == null);
}

test "ActionWorker refuses an action owner too long to register" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint });
    defer w.deinit();
    const long = "o" ** 1025;
    try std.testing.expectError(FloError.ValueTooLarge, w.registerAction("job", test_handlers.ok, .{ .owner = long }));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_register));
}

test "ActionWorker touches every sixth of a run's lease, at most every 100 ms" {
    for ([_][2]u64{
        .{ 300, 100 },
        .{ 30_000, 5_000 },
        .{ 60, 100 },
        .{ 12 * 3_600_000, 2 * 3_600_000 },
    }) |c| try std.testing.expectEqual(c[1], ActionWorker.touchInterval(c[0]));
}

test "ActionWorker sends a refused await again with its request key, and a new key once one is answered" {
    var srv = try ScriptServer.listen();
    // unavailable, leader_unknown, ran unknown: the client doesn't retry it.
    srv.rules = &.{.{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 12, .body = "\x05\x00\x02may have been given" } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    var waited: u32 = 0;
    while (srv.countOf(.action_await) < 3 and waited < 5000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
    w.stop();
    thread.join();

    // Each await body ends with its request key: present, 32 bytes.
    var keys: [3][]const u8 = undefined;
    for (&keys, 0..) |*k, i| {
        const req = srv.requestOf(.action_await, @intCast(i));
        try std.testing.expectEqualSlices(u8, "\x01\x20", req[req.len - 34 ..][0..2]);
        k.* = req[req.len - 32 ..];
    }
    try std.testing.expectEqualStrings(keys[0], keys[1]);
    try std.testing.expect(!std.mem.eql(u8, keys[1], keys[2]));
}

test "ActionWorker with auto_touch touches a running task on its own connection, and stops before the complete" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{.{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } }};
    try srv.start();
    defer srv.deinit();
    var w: ActionWorker = undefined;
    // A 300 ms lease touches every 100 ms: a 450 ms handler gets about four.
    try touch_test.run(&srv, &w, true, touch_test.sleeps(450));
    defer w.deinit();
    std.Thread.sleep(250 * std.time.ns_per_ms);
    const touches = srv.countOf(.action_touch);
    try std.testing.expect(touches >= 2 and touches <= 5);
    try std.testing.expectEqual(@as(u32, 2), srv.connections.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
    // Every touch came before the complete, keyed by run "t1" and ending
    // with its delivery: deliveries 1, term 1, index 7.
    var last_touch: usize = 0;
    srv.mutex.lock();
    for (srv.log[0..srv.count], 0..) |r, i| {
        if (r.op != .action_touch) continue;
        last_touch = i;
        const bytes = r.bytes[0..r.len];
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\x02\x00t1") != null);
        try std.testing.expect(std.mem.endsWith(u8, bytes, &(le(@as(u32, 1)) ++ le(@as(u64, 1)) ++ le(@as(u64, 7)))));
    }
    srv.mutex.unlock();
    try std.testing.expect(last_touch < touch_test.indexOf(&srv, .action_complete).?);
}

test "ActionWorker touches nothing without auto_touch" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{.{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } }};
    try srv.start();
    defer srv.deinit();
    var w: ActionWorker = undefined;
    try touch_test.run(&srv, &w, false, touch_test.sleeps(350));
    defer w.deinit();
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_touch));
}

test "ActionWorker stops touching on a refusal that means the run moved on, and carries on after others" {
    // [reason:u16][ran:u8][message]
    const refusal = "\x0c\x00\x00" ++ "no";
    const stale = "\x1a\x00\x00" ++ "stale report: the lease expired and the run moved on";
    inline for (.{
        .{ types.StatusCode.conflict, true },
        .{ types.StatusCode.conflict, true, stale },
        .{ types.StatusCode.not_found, true },
        .{ types.StatusCode.bad_request, true },
        .{ types.StatusCode.overloaded, false },
    }) |c| {
        var srv = try ScriptServer.listen();
        srv.concurrent = true;
        srv.rules = &.{
            .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
            .{ .op = .action_touch, .action = .{ .reply = .{ .status = @intFromEnum(c[0]), .body = if (c.len > 2) c[2] else refusal } } },
        };
        try srv.start();
        defer srv.deinit();
        var w: ActionWorker = undefined;
        try touch_test.run(&srv, &w, true, touch_test.sleeps(450));
        defer w.deinit();
        if (c[1]) {
            try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_touch));
        } else {
            try std.testing.expect(srv.countOf(.action_touch) >= 2);
        }
    }
}

test "ActionWorker lets a touch in flight finish before it sends the complete" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    // The touch at 100 ms is answered at 250 ms; the handler ends at 150 ms.
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_touch, .action = .{ .reply = .{ .status = 0, .delay_ms = 150 } } },
    };
    try srv.start();
    defer srv.deinit();
    var w: ActionWorker = undefined;
    var timer = try std.time.Timer.start();
    try touch_test.run(&srv, &w, true, touch_test.sleeps(150));
    defer w.deinit();
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_touch));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
    // The complete waited for the touch's answer.
    try std.testing.expect(timer.read() >= 240 * std.time.ns_per_ms);
}

const second_task = testTask("t2");

const concurrency_test = struct {
    var in_flight = std.atomic.Value(u32).init(0);
    var most = std.atomic.Value(u32).init(0);

    /// Waits up to 2 s for another handler to be running too.
    fn meets(ctx: *ActionContext) anyerror!ActionHandlerResult {
        const now = in_flight.fetchAdd(1, .acq_rel) + 1;
        _ = most.fetchMax(now, .acq_rel);
        var waited: u32 = 0;
        while (in_flight.load(.acquire) < 2 and waited < 2000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
        _ = most.fetchMax(in_flight.load(.acquire), .acq_rel);
        std.Thread.sleep(50 * std.time.ns_per_ms);
        _ = in_flight.fetchSub(1, .acq_rel);
        return .{ .bytes = try ctx.allocator.dupe(u8, "done") };
    }

    /// `meets`, then runs long enough for auto_touch to touch it.
    fn meetsLong(ctx: *ActionContext) anyerror!ActionHandlerResult {
        const result = try meets(ctx);
        std.Thread.sleep(300 * std.time.ns_per_ms);
        return result;
    }

    fn waitFor(srv: *ScriptServer, op: types.OpCode, n: u32, ms: u32) bool {
        var waited: u32 = 0;
        while (srv.countOf(op) < n) : (waited += 10) {
            if (waited >= ms) return false;
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        return true;
    }
};

test "ActionWorker runs up to `concurrency` tasks at once, each sending its result on its own connection" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_await, .nth = 1, .action = .{ .reply = .{ .status = 0, .body = second_task } } },
    };
    try srv.start();
    defer srv.deinit();
    concurrency_test.in_flight.store(0, .release);
    concurrency_test.most.store(0, .release);

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 2 });
    defer w.deinit();
    try w.registerAction("job", concurrency_test.meets, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    const done = concurrency_test.waitFor(&srv, .action_complete, 2, 5_000);
    w.stop();
    thread.join();

    try std.testing.expect(done);
    // Both handlers were running at once: one at a time, each would have
    // waited out its 2 s alone.
    try std.testing.expectEqual(@as(u32, 2), concurrency_test.most.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_fail));
    // The poll connection, and one per task that ran.
    try std.testing.expectEqual(@as(u32, 3), srv.connections.load(.monotonic));
}

test "ActionWorker stopped while a task runs still sends that task's result before start returns" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{.{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 4 });
    defer w.deinit();
    try w.registerAction("job", touch_test.sleeps(300), .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    // The handler is running once the task is out.
    try std.testing.expect(concurrency_test.waitFor(&srv, .action_await, 2, 5_000));
    w.stop();
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
}

test "ActionWorker gives each concurrent task's auto_touch a connection of its own" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_await, .nth = 1, .action = .{ .reply = .{ .status = 0, .body = second_task } } },
    };
    try srv.start();
    defer srv.deinit();
    concurrency_test.in_flight.store(0, .release);
    concurrency_test.most.store(0, .release);

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 2, .auto_touch = true });
    defer w.deinit();
    // A 300 ms lease touches every 100 ms, while the two handlers wait for
    // each other.
    try w.registerAction("job", concurrency_test.meetsLong, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    const done = concurrency_test.waitFor(&srv, .action_complete, 2, 5_000);
    w.stop();
    thread.join();

    try std.testing.expect(done);
    try std.testing.expectEqual(@as(u32, 2), concurrency_test.most.load(.acquire));
    // The poll connection, and per task one for its result and one for its
    // touches: a stalled touch holds up only its own task.
    try std.testing.expectEqual(@as(u32, 5), srv.connections.load(.monotonic));
}

test "ActionWorker drain from another thread only sets the flag, and the poll loop tells the server, then start returns" {
    var srv = try ScriptServer.listen();
    // The await is answered after 500 ms, so the poll loop is inside it when
    // drain is called.
    srv.rules = &.{.{ .op = .action_await, .action = .{ .reply = .{ .status = 0, .delay_ms = 500 } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 1000 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    std.Thread.sleep(150 * std.time.ns_per_ms);
    w.drain();
    // drain() sent nothing itself: sending from this thread would share
    // the poll connection with the await in flight.
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.worker_drain));
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_drain));
    try std.testing.expectEqual(@as(u32, 1), srv.connections.load(.monotonic));
}

test "ActionWorker tells the server of a drain once, though tasks still run while it waits for them" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{.{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 2 });
    defer w.deinit();
    // The loop goes round many times while this runs, still draining.
    try w.registerAction("job", touch_test.sleeps(400), .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    var waited: u32 = 0;
    while (srv.countOf(.action_await) < 1 and waited < 5000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
    std.Thread.sleep(50 * std.time.ns_per_ms);
    w.drain();
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_drain));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
}

const drain_test = struct {
    var returned = std.atomic.Value(bool).init(false);

    fn run(w: *ActionWorker) void {
        w.start() catch {};
        returned.store(true, .release);
    }

    /// Whether start returned within `ms`; stops the worker if not, so a
    /// failing test ends instead of hanging.
    fn returnedWithin(w: *ActionWorker, ms: u32) bool {
        var waited: u32 = 0;
        while (!returned.load(.acquire) and waited < ms) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
        const ok = returned.load(.acquire);
        if (!ok) w.stop();
        return ok;
    }
};

test "ActionWorker finishes a drain while it can't reach the server" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        // The first await loses the connection, and every reconnect's
        // registration is cut off too.
        .{ .op = .action_await, .action = .drop },
        .{ .op = .worker_register, .nth = 1, .action = .drop },
        .{ .op = .worker_register, .nth = 2, .action = .drop },
        .{ .op = .worker_register, .nth = 3, .action = .drop },
        .{ .op = .worker_register, .nth = 4, .action = .drop },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    drain_test.returned.store(false, .release);
    const thread = try std.Thread.spawn(.{}, drain_test.run, .{&w});
    defer thread.join();
    // Reconnecting by now, and failing.
    std.Thread.sleep(300 * std.time.ns_per_ms);
    w.drain();
    try std.testing.expect(drain_test.returnedWithin(&w, 3_000));
}

test "ActionWorker tells the server of a drain again when the first notice fails" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        // [reason:u16][ran:u8][message]: refused, not run.
        .{ .op = .worker_drain, .nth = 0, .action = .{ .reply = .{ .status = @intFromEnum(types.StatusCode.overloaded), .body = "\x0c\x00\x00busy" } } },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 2, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    // Runs long enough for a second notice a second after the first.
    try w.registerAction("job", touch_test.sleeps(1_600), .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    var waited: u32 = 0;
    while (srv.countOf(.action_await) < 1 and waited < 5000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
    std.Thread.sleep(50 * std.time.ns_per_ms);
    w.drain();
    thread.join();
    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.worker_drain));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
}

test "ActionWorker finishes a drain while the server refuses connections" {
    var srv = try ScriptServer.listen();
    // The first await hangs up and stops the listener: every reconnect is
    // refused, and the worker backs off between them.
    srv.rules = &.{.{ .op = .action_await, .action = .close }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    drain_test.returned.store(false, .release);
    const thread = try std.Thread.spawn(.{}, drain_test.run, .{&w});
    defer thread.join();
    // Inside the reconnect's first 1 s wait by now.
    std.Thread.sleep(300 * std.time.ns_per_ms);
    w.drain();
    try std.testing.expect(drain_test.returnedWithin(&w, 500));
}

test "ActionWorker drained before start returns without polling" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    w.drain();
    drain_test.returned.store(false, .release);
    const thread = try std.Thread.spawn(.{}, drain_test.run, .{&w});
    defer thread.join();
    try std.testing.expect(drain_test.returnedWithin(&w, 2_000));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_await));
}

test "ActionWorker registers again on the connection its drain reopens, then tells the server again" {
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        // The first notice loses the poll connection.
        .{ .op = .worker_drain, .nth = 0, .action = .drop },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 2, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    // Runs long enough for the reconnect a second after the lost notice.
    try w.registerAction("job", touch_test.sleeps(1_600), .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    var waited: u32 = 0;
    while (srv.countOf(.action_await) < 1 and waited < 5000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
    std.Thread.sleep(50 * std.time.ns_per_ms);
    w.drain();
    thread.join();
    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.worker_register));
    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.worker_drain));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
}

test "ActionWorker started again after a drain polls again" {
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const first = try std.Thread.spawn(.{}, runWorker, .{&w});
    std.Thread.sleep(100 * std.time.ns_per_ms);
    w.drain();
    first.join();

    drain_test.returned.store(false, .release);
    const awaits = srv.countOf(.action_await);
    const second = try std.Thread.spawn(.{}, drain_test.run, .{&w});
    std.Thread.sleep(300 * std.time.ns_per_ms);
    // Still running, and polling: not ended by the last run's drain.
    try std.testing.expect(!drain_test.returned.load(.acquire));
    try std.testing.expect(srv.countOf(.action_await) > awaits);
    w.stop();
    second.join();
}

/// A refusal's body: [reason:u16][ran:u8][message].
const not_found_refusal = "\x0c\x00\x00worker not found";
const unhealthy_refusal = "\x1b\x00\x00worker missed its heartbeats; send one, or register again";
const draining_refusal = "\x1c\x00\x00worker is draining";

test "ActionWorker registers again, with the same options, when its heartbeat finds it removed" {
    const value_of = @import("test_server.zig").valueOf;
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .worker_heartbeat, .nth = 0, .action = .{ .reply = .{ .status = @intFromEnum(types.StatusCode.not_found), .body = not_found_refusal } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .concurrency = 3, .metadata = "{\"gpu\":true}", .machine_id = "host-1" });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    try w.registerWorker();
    w.heartbeat();

    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.worker_register));
    const first = value_of(srv.requestOf(.worker_register, 0));
    try std.testing.expect(std.mem.indexOf(u8, first, "host-1") != null);
    try std.testing.expectEqualSlices(u8, first, value_of(srv.requestOf(.worker_register, 1)));
    // A heartbeat that finds it known registers nothing.
    w.heartbeat();
    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.worker_register));
}

test "ActionWorker removed while draining tells the server of the drain again after registering" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .worker_heartbeat, .nth = 0, .action = .{ .reply = .{ .status = @intFromEnum(types.StatusCode.not_found), .body = not_found_refusal } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .heartbeat_interval_ms = 0 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    try w.registerWorker();
    // Draining, and the server told: the step only heartbeats.
    w.draining = true;
    w.drain_sent = true;
    w.drainStep();
    try std.testing.expectEqual(@as(u32, 2), srv.countOf(.worker_register));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.worker_drain));
    w.drainStep();
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_drain));
}

test "ActionWorker heartbeats at once when an await is refused as unhealthy, and backs off before polling again" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .action_await, .action = .{ .reply = .{ .status = @intFromEnum(types.StatusCode.bad_request), .body = unhealthy_refusal } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    std.Thread.sleep(600 * std.time.ns_per_ms);
    w.stop();
    thread.join();

    const awaits = srv.countOf(.action_await);
    // Each refusal is answered with a heartbeat, though the interval (30 s)
    // is far off.
    try std.testing.expect(awaits >= 1);
    try std.testing.expectEqual(awaits, srv.countOf(.worker_heartbeat));
    // Backing off from 100 ms: a handful of polls, not a hot loop.
    try std.testing.expect(awaits <= 12);
}

test "ActionWorker stops taking work when an await is refused as draining" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .action_await, .action = .{ .reply = .{ .status = @intFromEnum(types.StatusCode.bad_request), .body = draining_refusal } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    drain_test.returned.store(false, .release);
    const thread = try std.Thread.spawn(.{}, drain_test.run, .{&w});
    defer thread.join();
    try std.testing.expect(drain_test.returnedWithin(&w, 2_000));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_await));
    // The server drained it, so it isn't told.
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.worker_drain));
}

test "ActionWorker heartbeats the handlers running, not a slot waiting on a poll" {
    const value_of = @import("test_server.zig").valueOf;
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    srv.rules = &.{
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
        .{ .op = .action_await, .action = .{ .reply = .{ .status = 0, .delay_ms = 30 } } },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .concurrency = 2, .heartbeat_interval_ms = 1 });
    defer w.deinit();
    try w.registerAction("job", touch_test.sleeps(300), .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    std.Thread.sleep(200 * std.time.ns_per_ms);
    w.stop();
    thread.join();

    // One handler ran throughout while the other slot polled: every
    // heartbeat while it ran reports 1, never 2.
    const heartbeats = srv.countOf(.worker_heartbeat);
    try std.testing.expect(heartbeats >= 1);
    var ones: u32 = 0;
    for (0..heartbeats) |i| {
        const load = std.mem.readInt(u32, value_of(srv.requestOf(.worker_heartbeat, @intCast(i)))[0..4], .little);
        try std.testing.expect(load <= 1);
        ones += @intFromBool(load == 1);
    }
    try std.testing.expect(ones >= 1);
}

/// unavailable, reason shard_halted, ran no.
const halted_refusal: @import("test_server.zig").Reply = .{ .status = 12, .body = "\x1d\x00\x00shard 0 halted at index 8; an operator must repair it" };

test "ActionWorker waits out a halted shard at registration and in its polls, then carries on" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .worker_register, .nth = 0, .action = .{ .reply = halted_refusal } },
        .{ .op = .worker_register, .nth = 1, .action = .{ .reply = halted_refusal } },
        .{ .op = .worker_register, .nth = 2, .action = .{ .reply = halted_refusal } },
        .{ .op = .action_await, .nth = 0, .action = .{ .reply = halted_refusal } },
        .{ .op = .action_await, .nth = 1, .action = .{ .reply = halted_refusal } },
        .{ .op = .action_await, .nth = 2, .action = .{ .reply = halted_refusal } },
        .{ .op = .action_await, .nth = 3, .action = .{ .reply = .{ .status = 0, .body = test_task } } },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    var waited: u32 = 0;
    while (srv.countOf(.action_complete) < 1 and waited < 5000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
    w.stop();
    thread.join();

    // Each halted refusal was one request: the client itself doesn't retry it.
    try std.testing.expectEqual(@as(u32, 4), srv.countOf(.worker_register));
    try std.testing.expect(srv.countOf(.action_await) >= 4);
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_complete));
}

/// Runs start on a thread and keeps its error, for tests that bound how long
/// it takes: one that doesn't return in time is stopped, so it can't hang.
const start_test = struct {
    var returned = std.atomic.Value(bool).init(false);
    var result: anyerror!void = {};

    fn run(w: *ActionWorker) void {
        result = w.start();
        returned.store(true, .release);
    }

    fn begin(w: *ActionWorker) !std.Thread {
        returned.store(false, .release);
        result = {};
        return std.Thread.spawn(.{}, run, .{w});
    }

    fn returnedWithin(w: *ActionWorker, ms: u32) bool {
        var waited: u32 = 0;
        while (!returned.load(.acquire) and waited < ms) : (waited += 5) std.Thread.sleep(5 * std.time.ns_per_ms);
        const ok = returned.load(.acquire);
        if (!ok) w.stop();
        return ok;
    }
};

test "ActionWorker stopped or drained while a halted shard holds its registration returns at once, sending nothing more" {
    for ([_]bool{ false, true }) |drain| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .worker_register, .action = .{ .reply = halted_refusal } }};
        try srv.start();
        defer srv.deinit();

        var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
        defer w.deinit();
        // Seeded, so the wait the stop cuts short is a long one.
        w.client.prng = std.Random.DefaultPrng.init(7);
        try w.registerAction("job", test_handlers.ok, .{});
        const thread = try start_test.begin(&w);
        var waited: u32 = 0;
        while (srv.countOf(.worker_register) < 5 and waited < 8000) : (waited += 5) std.Thread.sleep(5 * std.time.ns_per_ms);
        if (drain) w.drain() else w.stop();
        const prompt = start_test.returnedWithin(&w, 100);
        thread.join();
        try std.testing.expect(prompt);
        try start_test.result;
        try std.testing.expectEqual(@as(u32, 5), srv.countOf(.worker_register));
        try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_await));
    }
}

test "ActionWorker registers every action it handles as a process, past 64" {
    const value_of = @import("test_server.zig").valueOf;
    var srv = try ScriptServer.listen();
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint });
    defer w.deinit();
    for (0..70) |i| {
        var buf: [8]u8 = undefined;
        try w.registerAction(try std.fmt.bufPrint(&buf, "job-{d:0>2}", .{i}), test_handlers.ok, .{});
    }
    try w.registerWorker();

    // [type:u8][max_concurrency:u32][count:u16]([name_len:u16][name][kind:u8])*
    const value = value_of(srv.requestOf(.worker_register, 0));
    try std.testing.expectEqual(@as(u16, 70), std.mem.readInt(u16, value[5..7], .little));
    var off: usize = 7;
    for (0..70) |i| {
        var buf: [8]u8 = undefined;
        const len = std.mem.readInt(u16, value[off..][0..2], .little);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "job-{d:0>2}", .{i}), value[off + 2 ..][0..len]);
        try std.testing.expectEqual(@as(u8, @intFromEnum(types.ProcessKind.action)), value[off + 2 + len]);
        off += 2 + len + 1;
    }
}

test "ActionWorker whose registration is outcome_pending returns it after one try, without waiting" {
    var srv = try ScriptServer.listen();
    // outcome_pending, reason shard_halted, ran unknown.
    srv.rules = &.{.{ .op = .worker_register, .action = .{ .reply = .{ .status = 13, .body = "\x1d\x00\x02shard 0 halted at this entry; a repair skips it. Don't resend it unchanged" } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try start_test.begin(&w);
    const prompt = start_test.returnedWithin(&w, 1000);
    thread.join();
    try std.testing.expect(prompt);
    try std.testing.expectError(FloError.OutcomePending, start_test.result);
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_register));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_await));
    const last = w.client.lastError().?;
    try std.testing.expectEqual(types.Reason.shard_halted, last.reason);
    try std.testing.expectEqual(types.Ran.unknown, last.ran);
    try std.testing.expectEqualStrings("shard 0 halted at this entry; a repair skips it. Don't resend it unchanged", last.message);
}

/// A worker's complete or fail that would end a called run, refused while
/// the caller's shard has no room for the end.
const outbox_full: @import("test_server.zig").Reply = .{ .status = 10, .body = "\x0c\x00\x00overloaded: the outbox to shard 3 is full; this request was not run \xe2\x80\x94 retry later" };

test "ActionWorker resends a complete or fail refused overloaded with backoff until it is taken" {
    for ([_]types.OpCode{ .action_complete, .action_fail }) |op| {
        var srv = try ScriptServer.listen();
        const rules = [_]ScriptServer.Rule{.{ .op = op, .nth = 0, .action = .{ .reply = outbox_full } }};
        srv.rules = &rules;
        try srv.start();
        defer srv.deinit();

        // Retrying off in the client, so each send the server sees is the worker's.
        var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .retry = .{ .max_attempts = 1 } });
        defer w.deinit();
        w.running = true;
        const task: TaskAssignment = .{ .run_id = "t1", .namespace = "default", .deliveries = 1, .term = 1, .index = 7, .action = "job", .created_at = 0, .attempt = 1, .lease_ms = 300, .payload = "", .allocator = std.testing.allocator };
        const rep: ActionWorker.Report = if (op == .action_complete) .{ .complete = .{ .data = "done" } } else .{ .fail = .{ .message = "boom" } };
        try std.testing.expect(w.report(&w.client, true, &task, rep));
        try std.testing.expectEqual(@as(u32, 2), srv.countOf(op));
        // The same report, on the same connection.
        try std.testing.expect(@import("test_server.zig").sameApartFromId(srv.requestOf(op, 0), srv.requestOf(op, 1)));
        try std.testing.expectEqual(@as(u32, 1), srv.connections.load(.monotonic));
    }
}

test "ActionWorker resends a complete refused overloaded more than three times; it isn't a lost send" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_complete, .nth = 0, .action = .{ .reply = outbox_full } },
        .{ .op = .action_complete, .nth = 1, .action = .{ .reply = outbox_full } },
        .{ .op = .action_complete, .nth = 2, .action = .{ .reply = outbox_full } },
        .{ .op = .action_complete, .nth = 3, .action = .{ .reply = outbox_full } },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    w.running = true;
    const task: TaskAssignment = .{ .run_id = "t1", .namespace = "default", .deliveries = 1, .term = 1, .index = 7, .action = "job", .created_at = 0, .attempt = 1, .lease_ms = 300, .payload = "", .allocator = std.testing.allocator };
    try std.testing.expect(w.report(&w.client, true, &task, .{ .complete = .{ .data = "done" } }));
    try std.testing.expectEqual(@as(u32, 5), srv.countOf(.action_complete));
}

test "ActionWorker heartbeats between resends of a report refused overloaded on its poll connection, and not on a slot's" {
    for ([_]bool{ true, false }) |register| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{
            .{ .op = .action_complete, .nth = 0, .action = .{ .reply = outbox_full } },
            .{ .op = .action_complete, .nth = 1, .action = .{ .reply = outbox_full } },
        };
        try srv.start();
        defer srv.deinit();

        // Interval 0: every wait is past due for a heartbeat.
        var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .heartbeat_interval_ms = 0, .retry = .{ .max_attempts = 1 } });
        defer w.deinit();
        w.running = true;
        const task: TaskAssignment = .{ .run_id = "t1", .namespace = "default", .deliveries = 1, .term = 1, .index = 7, .action = "job", .created_at = 0, .attempt = 1, .lease_ms = 300, .payload = "", .allocator = std.testing.allocator };
        try std.testing.expect(w.report(&w.client, register, &task, .{ .complete = .{ .data = "done" } }));
        try std.testing.expectEqual(@as(u32, 3), srv.countOf(.action_complete));
        try std.testing.expectEqual(@as(u32, if (register) 2 else 0), srv.countOf(.worker_heartbeat));
    }
}

test "ActionWorker never resends a complete or fail a halted shard refused" {
    const pending: @import("test_server.zig").Reply = .{ .status = 13, .body = "\x1d\x00\x02committed; applies when the shard resumes" };
    for ([_]@import("test_server.zig").Reply{ halted_refusal, pending }) |refusal| {
        for ([_]types.OpCode{ .action_complete, .action_fail }) |op| {
            var srv = try ScriptServer.listen();
            const rules = [_]ScriptServer.Rule{.{ .op = op, .action = .{ .reply = refusal } }};
            srv.rules = &rules;
            try srv.start();
            defer srv.deinit();

            var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
            defer w.deinit();
            w.running = true;
            const task: TaskAssignment = .{ .run_id = "t1", .namespace = "default", .deliveries = 1, .term = 1, .index = 7, .action = "job", .created_at = 0, .attempt = 1, .lease_ms = 300, .payload = "", .allocator = std.testing.allocator };
            const rep: ActionWorker.Report = if (op == .action_complete) .{ .complete = .{ .data = "done" } } else .{ .fail = .{ .message = "boom" } };
            try std.testing.expect(!w.report(&w.client, true, &task, rep));
            try std.testing.expectEqual(@as(u32, 1), srv.countOf(op));
            try std.testing.expectEqual(@as(u32, 1), srv.connections.load(.monotonic));
        }
    }
}

test "ActionWorker backs off an await refused at a limit, logging it once, without the client retrying it" {
    var srv = try ScriptServer.listen();
    // limit, reason memory_budget, ran no.
    srv.rules = &.{.{ .op = .action_await, .action = .{ .reply = .{ .status = 15, .body = "\x20\x00\x00limit: node 1's memory budget is spent" } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    std.Thread.sleep(700 * std.time.ns_per_ms);
    w.stop();
    thread.join();
    // Backing off from 100 ms, doubling: a handful of awaits, not a spin,
    // and none of them retried by the client.
    const awaits = srv.countOf(.action_await);
    try std.testing.expect(awaits >= 2 and awaits <= 8);
    try std.testing.expect(w.limit_notice.logged(.memory_budget));
}

test "ActionWorker start fails with the limit error after one registration, awaiting nothing" {
    var srv = try ScriptServer.listen();
    // limit, reason memory_budget, ran no.
    srv.rules = &.{.{ .op = .worker_register, .action = .{ .reply = .{ .status = 15, .body = "\x20\x00\x00shard 0 memory: 900 + 200 would pass its share 1000" } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try start_test.begin(&w);
    const prompt = start_test.returnedWithin(&w, 1000);
    thread.join();
    try std.testing.expect(prompt);
    try std.testing.expectError(FloError.Limit, start_test.result);
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_register));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_await));
    const last = w.client.lastError().?;
    try std.testing.expectEqual(types.Reason.memory_budget, last.reason);
    try std.testing.expectEqualStrings("shard 0 memory: 900 + 200 would pass its share 1000", last.message);
}

test "ActionWorker.registerAction refused at the memory limit returns the limit error after one request, keeping no handler" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{.{ .op = .action_register, .action = .{ .reply = .{ .status = 15, .body = "\x20\x00\x00shard 0 memory: 900 + 200 would pass its share 1000" } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try std.testing.expectError(FloError.Limit, w.registerAction("job", test_handlers.ok, .{}));
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.action_register));
    try std.testing.expectEqual(types.Reason.memory_budget, w.client.lastError().?.reason);
    try std.testing.expect(!w.handlers.contains("job"));
}

test "ActionWorker start fails with a terminal refusal of its registration after one request, awaiting nothing" {
    var srv = try ScriptServer.listen();
    // bad_request, reason unclassified, ran no.
    srv.rules = &.{.{ .op = .worker_register, .action = .{ .reply = .{ .status = 3, .body = "\x0c\x00\x00bad request: too many processes" } } }};
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100 });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try start_test.begin(&w);
    const prompt = start_test.returnedWithin(&w, 1000);
    thread.join();
    try std.testing.expect(prompt);
    try std.testing.expectError(FloError.BadRequest, start_test.result);
    try std.testing.expectEqual(@as(u32, 1), srv.countOf(.worker_register));
    try std.testing.expectEqual(@as(u32, 0), srv.countOf(.action_await));
    try std.testing.expectEqualStrings("bad request: too many processes", w.client.lastError().?.message);
}

test "ActionWorker start waits out a registration refused overloaded without running, then awaits" {
    var srv = try ScriptServer.listen();
    const busy: @import("test_server.zig").Reply = .{ .status = 10, .body = "\x06\x00\x00overloaded: shard busy" };
    srv.rules = &.{
        .{ .op = .worker_register, .nth = 0, .action = .{ .reply = busy } },
        .{ .op = .worker_register, .nth = 1, .action = .{ .reply = busy } },
    };
    try srv.start();
    defer srv.deinit();

    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .retry = .{ .max_attempts = 1 } });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    const thread = try std.Thread.spawn(.{}, runWorker, .{&w});
    var waited: u32 = 0;
    while (srv.countOf(.action_await) < 1 and waited < 5000) : (waited += 10) std.Thread.sleep(10 * std.time.ns_per_ms);
    w.stop();
    thread.join();
    try std.testing.expectEqual(@as(u32, 3), srv.countOf(.worker_register));
    try std.testing.expect(srv.countOf(.action_await) >= 1);
}

const key_test = struct {
    const key = "flo_key_" ++ "0123456789abcdef" ** 5;

    fn on(req: []const u8) bool {
        return req.len > 32 + key.len and req[23] == 1 and std.mem.endsWith(u8, req, key);
    }

    /// Run `w` until its start returns by itself, with `want`.
    fn endsWith(w: *ActionWorker, want: anyerror) !void {
        const thread = try start_test.begin(w);
        const prompt = start_test.returnedWithin(w, 3000);
        thread.join();
        try std.testing.expect(prompt);
        try std.testing.expectError(want, start_test.result);
    }
};

test "ActionWorker presents its key and stops when a poll is refused for it, its role or its namespace" {
    const cases = [_]struct { @import("test_server.zig").Reply, anyerror }{
        .{ .{ .status = 7, .body = "\x30\x00\x00no" }, FloError.Unauthorized },
        .{ .{ .status = 16, .body = "\x33\x00\x00no" }, FloError.Forbidden },
        .{ .{ .status = 14, .body = "\x0d\x00\x00no" }, FloError.NoNamespace },
    };
    for (cases) |c| {
        var srv = try ScriptServer.listen();
        srv.rules = &.{.{ .op = .action_await, .action = .{ .reply = c[0] } }};
        try srv.start();
        defer srv.deinit();
        var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .api_key = key_test.key });
        defer w.deinit();
        try w.registerAction("job", test_handlers.ok, .{});
        try key_test.endsWith(&w, c[1]);
        try std.testing.expectEqual(1, srv.countOf(.action_await));
        try std.testing.expect(key_test.on(srv.requestOf(.system_auth, 0)));
        try std.testing.expect(!w.running);
    }
}

test "ActionWorker stops when it connects again and its key is refused" {
    var srv = try ScriptServer.listen();
    srv.rules = &.{
        .{ .op = .action_await, .action = .drop },
        .{ .op = .system_auth, .nth = 1, .action = .{ .reply = .{ .status = 0, .body = "\x03\x00\x01" } } },
    };
    try srv.start();
    defer srv.deinit();
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = srv.endpoint, .block_ms = 100, .api_key = key_test.key });
    defer w.deinit();
    try w.registerAction("job", test_handlers.ok, .{});
    try key_test.endsWith(&w, FloError.Unauthorized);
    try std.testing.expectEqual(1, srv.countOf(.worker_register));
    try std.testing.expect(key_test.on(srv.requestOf(.system_auth, 1)));
}

test "ActionWorker's task and touch connections present its key, on the network it trusts" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var srv = try ScriptServer.listen();
    srv.concurrent = true;
    try srv.start();
    defer srv.deinit();
    // Not a loopback address, so a connection without the trust would fail.
    var buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buf, "0.0.0.0:{d}", .{srv.server.listen_address.getPort()});
    var w = try ActionWorker.init(std.testing.allocator, .{ .endpoint = endpoint, .api_key = key_test.key, .trusted_network = true });
    defer w.deinit();
    var slot: ActionWorker.Slot = .{ .worker = &w };
    var actions = Actions.init(w.slotClient(&slot));
    defer slot.client.?.deinit();
    try actions.deregister("slot", .{});
    try std.testing.expect(key_test.on(srv.requestOf(.system_auth, 0)));

    var touching: ?Client = null;
    const task: TaskAssignment = .{ .run_id = "run-1", .namespace = "default", .action = "job", .payload = "", .created_at = 0, .attempt = 1, .lease_ms = 1000, .deliveries = 1, .term = 1, .index = 1, .allocator = std.testing.allocator };
    _ = w.touchOnce(&touching, &task);
    defer touching.?.deinit();
    try std.testing.expect(srv.countOf(.action_touch) == 1 and key_test.on(srv.requestOf(.system_auth, 1)));
}
