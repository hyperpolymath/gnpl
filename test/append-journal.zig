// SPDX-License-Identifier: MPL-2.0
//! Test producer only. Each invocation appends one raw event via the real
//! storage core, closes the file and exits. The reader never imports this.
const std = @import("std");
const lith = @import("lith");

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const args = try std.process.argsAlloc(alloc);
    if (args.len != 3) return error.ExpectedDatabaseAndEventFile;
    const payload = try std.fs.cwd().readFileAlloc(alloc, args[2], lith.PAYLOAD_SIZE);
    const db = try lith.BlockStorage.open(alloc, args[1]);
    defer db.deinit();
    _ = try db.appendJournal(payload);
}
