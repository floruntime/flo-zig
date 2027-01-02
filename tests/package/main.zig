const std = @import("std");
const flo = @import("flo");

pub fn main() !void {
    var client = flo.Client.init(std.heap.page_allocator, "localhost:9000", .{ .namespace = "myapp" });
    defer client.deinit();
    try client.connect();
    var kv = flo.KV.init(&client);
    _ = try kv.put("key", "value", .{});
}
