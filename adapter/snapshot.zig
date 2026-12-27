// SPDX-License-Identifier: MPL-2.0
//! Read-only projection of a dedicated Lithoglyph appendJournal stream.
//! No database open/create, repair, rollback or transaction methods are used.
const std = @import("std");
const lith = @import("lith");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Text = []const u8;
const max_events = 512;
const Digest = std.crypto.hash.sha2.Sha256;

fn equal(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn field(obj: Value, key: Text) !Value {
    if (obj != .object) return error.ExpectedObject;
    return obj.object.get(key) orelse error.MissingField;
}

fn nonblank(v: Value) !Text {
    if (v != .string or std.mem.trim(u8, v.string, " \t\r\n").len == 0)
        return error.ExpectedText;
    return v.string;
}

fn text(obj: Value, key: Text) !Text {
    return nonblank(try field(obj, key));
}

fn exact(obj: Value, count: usize) !void {
    if (obj != .object or obj.object.count() != count) return error.InvalidFields;
}

// Each event has exactly four keys. The operation is its fourth key.
// Keep the entire structured evidence value. Only withdrawal status may change.
const Replay = struct {
    stream: ?Text = null,
    items: std.ArrayList(Value) = .empty,
    by_id: std.StringHashMapUnmanaged(usize) = .empty,

    fn apply(self: *Replay, alloc: Allocator, payload: Text, index: u64) !void {
        if (!std.unicode.utf8ValidateSlice(payload)) return error.InvalidUtf8;
        const event = try std.json.parseFromSliceLeaky(Value, alloc, payload, .{
            .duplicate_field_behavior = .@"error",
            .allocate = .alloc_always,
        });
        try exact(event, 4);
        if (!equal(try text(event, "format"), "gnpl-lith-v1")) return error.UnknownFormat;
        const stream = try text(event, "stream");
        if (self.stream) |s| {
            if (!equal(stream, s)) return error.MixedStreams;
        } else self.stream = stream;
        const rev = try field(event, "revision");
        if (rev != .integer or rev.integer != index) return error.RevisionMismatch;

        if (event.object.get("withdraw")) |v| {
            const i = self.by_id.get(try nonblank(v)) orelse return error.UnknownWithdrawal;
            const flag = self.items.items[i].object.getPtr("withdrawn") orelse return error.MissingField;
            if (flag.bool) return error.RepeatedWithdrawal;
            flag.* = .{ .bool = true };
            return;
        }

        const e = try field(event, "assert");
        try exact(e, 7);
        const id = try text(e, "id");
        if (self.by_id.contains(id)) return error.DuplicateId;
        _ = try text(e, "source");
        _ = try text(e, "rationale");
        const claim = try field(e, "claim");
        try exact(claim, 3);
        for ([_]Text{ "subject", "slot", "value" }) |key| _ = try text(claim, key);
        const score = try field(e, "confidence");
        if (score != .integer or score.integer < 0 or score.integer > 100)
            return error.InvalidConfidence;
        const audience = try field(e, "audience");
        if (audience != .array) return error.InvalidAudience;
        for (audience.array.items) |actor| _ = try nonblank(actor);
        const flag = try field(e, "withdrawn");
        if (flag != .bool or flag.bool) return error.InvalidInitialStatus;
        try self.by_id.put(alloc, id, self.items.items.len);
        try self.items.append(alloc, e);
    }
};

fn readBlock(file: std.fs.File, id: u64, kind: lith.BlockType) !lith.Block {
    var buf: [lith.BLOCK_SIZE]u8 = undefined;
    if (try file.preadAll(&buf, id * lith.BLOCK_SIZE) != buf.len) return error.ShortRead;
    const block = try lith.Block.fromBytes(&buf);
    const h = block.header;
    if (h.block_id != id or h.block_type != @intFromEnum(kind) or h.flags != 0 or h.reserved != 0)
        return error.InvalidBlock;
    return block;
}

fn snapshot(alloc: Allocator, path: Text, selector: Text) !Text {
    if (@import("builtin").cpu.arch.endian() != .little) return error.UnsupportedEndian;
    const file = try std.fs.cwd().openFile(path, .{ .mode = .read_only });
    defer file.close();
    const first = try readBlock(file, 0, .superblock);
    const sb = try lith.Superblock.fromBlock(&first);
    // For a journal-only file the first append is block 1. Lithoglyph then
    // counts head as 1 + entries. The second segment has sequence 3, not 2.
    if (sb.version != 1 or sb.flags != 0 or sb.free_list_head != 0 or sb.root_collection_id != 0 or
        sb.block_count < 2 or sb.block_count > max_events + 1 or
        sb.journal_tail != sb.block_count - 1 or sb.journal_head != sb.block_count or
        first.header.sequence != 0 or first.header.prev_block_id != 0)
        return error.NotDedicatedJournal;
    const size = sb.block_count * lith.BLOCK_SIZE;
    if (try file.getEndPos() != size) return error.UnstableExtent;
    const limit = if (equal(selector, "latest")) sb.journal_tail else blk: {
        if (selector.len == 0 or selector[0] == '0') return error.InvalidRevision;
        for (selector) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidRevision;
        break :blk try std.fmt.parseInt(u64, selector, 10);
    };
    if (limit > sb.journal_tail) return error.FutureRevision;

    var replay: Replay = .{};
    var hash = Digest.init(.{});
    hash.update("gnpl-lith-v1\x00");
    var id: u64 = 1;
    while (id <= limit) : (id += 1) {
        const block = try readBlock(file, id, .journal_segment);
        const expected = if (id == 1) @as(u64, 1) else id + 1;
        if (block.header.prev_block_id != id - 1 or block.header.sequence != expected)
            return error.BrokenChain;
        const payload = block.getPayload();
        try replay.apply(alloc, payload, id);
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, block.header.payload_len, .little);
        hash.update(&length);
        hash.update(payload);
    }
    const last = try readBlock(file, 0, .superblock);
    if (!std.mem.eql(u8, &first.toBytes(), &last.toBytes()) or try file.getEndPos() != size)
        return error.ChangedDuringRead;

    var digest: [Digest.digest_length]u8 = undefined;
    hash.final(&digest);
    const identity = try std.fmt.allocPrint(alloc, "lith:{s}:{s}", .{
        replay.stream.?, std.fmt.bytesToHex(digest, .lower),
    });
    return std.json.Stringify.valueAlloc(alloc, .{
        .format = "gnpl-evidence-v1",
        .snapshot = identity,
        .revision = limit,
        .evidence = replay.items.items,
    }, .{});
}

fn run() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const args = try std.process.argsAlloc(alloc);
    if (args.len != 3) return error.ExpectedDatabaseAndRevision;
    const output = try snapshot(alloc, args[1], args[2]);
    try std.fs.File.stdout().writeAll(output);
}

pub fn main() void {
    run() catch |err| {
        std.debug.print("gnpl-snapshot: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
}
