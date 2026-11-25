//! Flo SDK for Zig
//!
//! A client library for the Flo distributed platform.
//!
//! ## Quick Start
//!
//! ```zig
//! const flo = @import("flo");
//!
//! pub fn main() !void {
//!     var gpa = std.heap.GeneralPurposeAllocator(.{}){};
//!     defer _ = gpa.deinit();
//!     const allocator = gpa.allocator();
//!
//!     // Create and connect client with default namespace
//!     var client = flo.Client.init(allocator, "localhost:9000", .{ .namespace = "myapp" });
//!     defer client.deinit();
//!     try client.connect();
//!
//!     // KV operations (uses default namespace)
//!     var kv = flo.KV.init(&client);
//!     try kv.put("key", "value", .{});
//!     const value = try kv.get("key", .{});
//!     defer if (value) |v| allocator.free(v);
//!
//!     // Queue operations
//!     var queue = flo.Queue.init(&client);
//!     _ = try queue.enqueue("tasks", "payload", .{});
//!     var result = try queue.dequeue("tasks", 10, .{});
//!     defer result.deinit();
//!     // Leased, not consumed: complete them within the lease.
//!     if (result.messages.len > 0) {
//!         var done = try queue.complete("tasks", result.lease, result.messages, .{});
//!         done.deinit();
//!     }
//! }
//! ```

const std = @import("std");

// Re-export core types
pub const types = @import("types.zig");
pub const wire = @import("wire.zig");

// Re-export main components
pub const Client = @import("client.zig").Client;
pub const KV = @import("kv.zig").KV;
pub const Transaction = @import("kv.zig").Transaction;
pub const Queue = @import("queue.zig").Queue;
pub const Stream = @import("stream.zig").Stream;

// Low-level Actions API
pub const Actions = @import("actions.zig").Actions;

// Workflow API
pub const Workflow = @import("workflow.zig").Workflow;

// Processing API
pub const Processing = @import("processing.zig").Processing;

// Time series
pub const timeseries = @import("timeseries.zig");
pub const TimeSeries = timeseries.TimeSeries;

// High-level Worker API
const worker_mod = @import("worker.zig");
pub const ActionWorker = worker_mod.ActionWorker;
pub const WorkerConfig = worker_mod.WorkerConfig;
pub const ActionContext = worker_mod.ActionContext;
pub const ActionHandler = worker_mod.ActionHandler;
pub const ActionHandlerResult = worker_mod.ActionHandlerResult;
pub const NonRetryableError = worker_mod.NonRetryableError;

// High-level Stream Worker API
const stream_worker_mod = @import("stream_worker.zig");
pub const StreamWorker = stream_worker_mod.StreamWorker;
pub const StreamWorkerConfig = stream_worker_mod.StreamWorkerConfig;
pub const StreamContext = stream_worker_mod.StreamContext;
pub const StreamRecordHandler = stream_worker_mod.StreamRecordHandler;

// Re-export commonly used types
pub const FloError = types.FloError;
pub const MAX_BLOCK_MS = types.MAX_BLOCK_MS;
pub const DEFAULT_WORKER_BLOCK_MS = types.DEFAULT_WORKER_BLOCK_MS;
pub const StatusCode = types.StatusCode;
pub const OpCode = types.OpCode;

// Result types
pub const ScanResult = types.ScanResult;
pub const Message = types.Message;
pub const DequeueResult = types.DequeueResult;
pub const VersionEntry = types.VersionEntry;
pub const HistoryResult = types.HistoryResult;
pub const ExistsResult = types.ExistsResult;
pub const PutResult = types.PutResult;
pub const GetResult = types.GetResult;
pub const IncrResult = types.IncrResult;
pub const KVCommitResult = types.KVCommitResult;
pub const StreamRecord = types.StreamRecord;
pub const StreamReadResult = types.StreamReadResult;
pub const StreamAppendResult = types.StreamAppendResult;
pub const StreamInfo = types.StreamInfo;
pub const StorageTier = types.StorageTier;
pub const TaskAssignment = types.TaskAssignment;
pub const Delivery = types.Delivery;
pub const ActionInfo = types.ActionInfo;
pub const ActionListEntry = types.ActionListEntry;
pub const ActionRunStatus = types.ActionRunStatus;
pub const ActionInvokeResult = types.ActionInvokeResult;
pub const ActionType = types.ActionType;
pub const ActionListOptions = types.ActionListOptions;
pub const ActionListPage = types.ActionListPage;
pub const ActionListRunsOptions = types.ActionListRunsOptions;
pub const ActionRunCursor = types.ActionRunCursor;
pub const ActionRunEntry = types.ActionRunEntry;
pub const ActionRunListPage = types.ActionRunListPage;
pub const MAX_ACTION_LIST_RUNS = types.MAX_ACTION_LIST_RUNS;
pub const RunStatus = types.RunStatus;
pub const WorkerType = types.WorkerType;
pub const WorkerStatus = types.WorkerStatus;
pub const WorkerInfo = types.WorkerInfo;
pub const WorkerListPage = types.WorkerListPage;
pub const WorkerListOptions = types.WorkerListOptions;
pub const WorkerDetails = types.WorkerDetails;
pub const WorkerProcess = types.WorkerProcess;
pub const WorkerInfoOptions = types.WorkerInfoOptions;
pub const ProcessKind = types.ProcessKind;
pub const ProcessEntry = types.ProcessEntry;
pub const ActionResult = types.ActionResult;

// Processing result types
pub const ProcessingStatusResult = types.ProcessingStatusResult;
pub const ProcessingListEntry = types.ProcessingListEntry;
pub const ProcessingListResult = types.ProcessingListResult;
pub const ProcessingSyncResult = types.ProcessingSyncResult;
pub const LatePoints = types.LatePoints;
pub const NO_LATE_EDGE = types.NO_LATE_EDGE;

// Option types - KV
pub const PutOptions = types.PutOptions;
pub const ScanOptions = types.ScanOptions;
pub const HistoryOptions = types.HistoryOptions;

// Option types - Queue
pub const EnqueueOptions = types.EnqueueOptions;
pub const DequeueOptions = types.DequeueOptions;
pub const QueueLease = types.QueueLease;
pub const QueueReport = types.QueueReport;
pub const QueueRefusal = types.QueueRefusal;
pub const QueueRefusalWhy = types.QueueRefusalWhy;
pub const QueueReportOptions = types.QueueReportOptions;
pub const QueueFailOptions = types.QueueFailOptions;
pub const PurgeOptions = types.PurgeOptions;
pub const DlqListOptions = types.DlqListOptions;
pub const DlqPage = types.DlqPage;
pub const DeadLetter = types.DeadLetter;
pub const DlqCursor = types.DlqCursor;
pub const DlqOptions = types.DlqOptions;
pub const DlqResult = types.DlqResult;
pub const PeekOptions = types.PeekOptions;
pub const PeekResult = types.PeekResult;
pub const PeekedMessage = types.PeekedMessage;

// Option types - Stream
pub const StreamID = types.StreamID;
pub const StreamAppendOptions = types.StreamAppendOptions;
pub const Header = types.Header;
pub const StreamReadOptions = types.StreamReadOptions;
pub const StreamTrimOptions = types.StreamTrimOptions;
pub const StreamInfoOptions = types.StreamInfoOptions;
pub const StreamSettingsOptions = types.StreamSettingsOptions;
pub const StreamDeleteOptions = types.StreamDeleteOptions;
pub const StreamGroupCreateOptions = types.StreamGroupCreateOptions;
pub const StreamGroupOptions = types.StreamGroupOptions;
pub const StreamGroupReadOptions = types.StreamGroupReadOptions;
pub const StreamGroupReportOptions = types.StreamGroupReportOptions;
pub const StreamGroupNackOptions = types.StreamGroupNackOptions;
pub const StreamGroupInfo = types.StreamGroupInfo;
pub const GroupLease = types.GroupLease;
pub const GroupReadResult = types.GroupReadResult;
pub const GroupReport = types.GroupReport;
pub const GroupRefusal = types.GroupRefusal;
pub const GroupRefusalWhy = types.GroupRefusalWhy;
pub const StreamGroupListOptions = types.StreamGroupListOptions;
pub const StreamGroupList = types.StreamGroupList;
pub const StreamGroupSummary = types.StreamGroupSummary;
pub const StreamGroupMembers = types.StreamGroupMembers;
pub const StreamGroupMember = types.StreamGroupMember;
pub const StreamGroupMemberState = types.StreamGroupMemberState;
pub const LeasedRecord = types.LeasedRecord;
pub const StreamGroupStealOptions = types.StreamGroupStealOptions;
pub const GroupStealResult = types.GroupStealResult;
pub const GroupCommandRefusal = types.GroupCommandRefusal;
pub const GroupDlqCursor = types.GroupDlqCursor;
pub const GroupDlqListOptions = types.GroupDlqListOptions;
pub const GroupDeadLetter = types.GroupDeadLetter;
pub const GroupDlqPage = types.GroupDlqPage;
pub const GroupDlqOptions = types.GroupDlqOptions;
pub const GroupDlqResult = types.GroupDlqResult;

// Option types - Worker/Action
pub const ActionRegisterOptions = types.ActionRegisterOptions;
pub const ActionInvokeOptions = types.ActionInvokeOptions;
pub const ActionStatusOptions = types.ActionStatusOptions;
pub const WorkerRegisterOptions = types.WorkerRegisterOptions;
pub const WorkerAwaitOptions = types.WorkerAwaitOptions;
pub const WorkerCompleteOptions = types.WorkerCompleteOptions;
pub const WorkerFailOptions = types.WorkerFailOptions;
pub const WorkerTouchOptions = types.WorkerTouchOptions;
pub const WorkerHeartbeatOptions = types.WorkerHeartbeatOptions;
pub const WorkerDeregisterOptions = types.WorkerDeregisterOptions;
pub const WorkerDrainOptions = types.WorkerDrainOptions;

// Option types - Workflow
pub const WorkflowCreateOptions = types.WorkflowCreateOptions;
pub const WorkflowGetDefinitionOptions = types.WorkflowGetDefinitionOptions;
pub const WorkflowStartOptions = types.WorkflowStartOptions;
pub const WorkflowStatusOptions = types.WorkflowStatusOptions;
pub const WorkflowStatusResult = types.WorkflowStatusResult;
pub const WorkflowDefinitionEntry = types.WorkflowDefinitionEntry;
pub const WorkflowListDefinitionsResult = types.WorkflowListDefinitionsResult;
pub const WorkflowSignalOptions = types.WorkflowSignalOptions;
pub const WorkflowCancelOptions = types.WorkflowCancelOptions;
pub const RunHistoryOptions = types.RunHistoryOptions;
pub const RunHistoryEvent = types.RunHistoryEvent;
pub const RunHistoryPage = types.RunHistoryPage;
pub const WorkflowListRunsOptions = types.WorkflowListRunsOptions;
pub const WorkflowRunEntry = types.WorkflowRunEntry;
pub const WorkflowListRunsResult = types.WorkflowListRunsResult;
pub const WorkflowListDefinitionsOptions = types.WorkflowListDefinitionsOptions;
pub const WorkflowDisableOptions = types.WorkflowDisableOptions;
pub const WorkflowEnableOptions = types.WorkflowEnableOptions;
pub const WorkflowSyncOptions = types.WorkflowSyncOptions;

// Option types - Processing
pub const ProcessingSubmitOptions = types.ProcessingSubmitOptions;
pub const ProcessingStatusOptions = types.ProcessingStatusOptions;
pub const ProcessingListOptions = types.ProcessingListOptions;
pub const ProcessingStopOptions = types.ProcessingStopOptions;
pub const ProcessingCancelOptions = types.ProcessingCancelOptions;
pub const ProcessingRemoveOptions = types.ProcessingRemoveOptions;
pub const ProcessingSyncOptions = types.ProcessingSyncOptions;

// Protocol constants
pub const MAGIC = types.MAGIC;
pub const VERSION = types.VERSION;
pub const TABLE_HASH = types.TABLE_HASH;
pub const Reason = types.Reason;
pub const Ran = types.Ran;
/// The longest error a group nack carries.
pub const MAX_NACK_ERROR = types.MAX_NACK_ERROR;

// =============================================================================
// Convenience Functions
// =============================================================================

/// Client configuration options
pub const ClientOptions = @import("client.zig").ClientOptions;
pub const RetryPolicy = @import("retry.zig").RetryPolicy;

/// Create a new connected client
pub fn connect(allocator: std.mem.Allocator, endpoint: []const u8, options: ClientOptions) FloError!Client {
    var client = Client.init(allocator, endpoint, options);
    errdefer client.deinit();
    try client.connect();
    return client;
}

// =============================================================================
// Tests
// =============================================================================

test {
    // Run all tests from submodules
    std.testing.refAllDecls(@This());
    _ = @import("types.zig");
    _ = @import("wire.zig");
    _ = @import("client.zig");
    _ = @import("retry.zig");
    _ = @import("kv.zig");
    _ = @import("timeseries.zig");
    _ = @import("queue.zig");
    _ = @import("stream.zig");
    _ = @import("actions.zig");
    _ = @import("worker.zig");
    _ = @import("stream_worker.zig");
    _ = @import("workflow.zig");
    _ = @import("run_history.zig");
}
