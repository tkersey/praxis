const std = @import("std");
const w = @import("praxis").run.word;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;

fn separate(left: []const u8, right: []const u8) !void {
    errdefer std.debug.print("left '{s}' right '{s}'\n", .{ left, right });
    const a = try w.Word.init(alloc, .{});
    defer a.deinit();
    const b = try w.Word.init(alloc, .{});
    defer b.deinit();
    try a.append(left);
    try b.append(right);
    try a.append("a");
    try b.append("a");

    const same_length = left.len == right.len;
    const last = if (same_length) left.len else @min(left.len, right.len) + 1;
    const rows = try alloc.alloc(w.Row, last + 2);
    defer alloc.free(rows);
    for (rows, 0..) |*row, i| {
        row.* = @splat(.{ .target = @min(i + 1, rows.len - 1), .match = @intFromBool(i == last) });
    }
    if (same_length) {
        const i = std.mem.findDiff(u8, left, right).?;
        rows[i][left[i] - 'a'].match = 1;
    } else {
        for (&rows[0]) |*edge| edge.match = 1;
    }
    try a.begin(.{ .rows = rows });
    try b.begin(.{ .rows = rows });
    const accepts_left = left.len >= right.len;
    try equal(accepts_left, (try a.step(left.len + 1)).?);
    try equal(!accepts_left, (try b.step(right.len + 1)).?);
}

fn prefix(code: usize, buf: *[4]u8) []const u8 {
    const n = std.math.log2_int(usize, code);
    for (buf[0..n], 0..) |*letter, i| letter.* = "ab"[(code >> @intCast(i)) & 1];
    return buf[0..n];
}

test "§7.5 a classifier supplied after ingestion separates every pair through four labels" {
    var l: [4]u8 = undefined;
    var r: [4]u8 = undefined;
    for (1..32) |i| {
        for (1..i) |j| try separate(prefix(i, &l), prefix(j, &r));
    }
    try separate("aababbaabb", "aababbbbaa");
    var long: [301]u8 = @splat('a');
    const same = long;
    long[300] = 'b';
    try separate(&long, &same);
    try separate(same[0..300], &same);
}

const table193 = [_]w.Row{
    .{ .{ .target = 1, .match = 0 }, .{ .target = 0, .match = 0 } },
    .{ .{ .target = 0, .match = 0 }, .{ .target = 1, .match = 1 } },
};

test "§7.5 immutable chunks and a private classifier survive every pause in abb and bab" {
    for ([_][]const u8{ "ab", "ba" }, [_]bool{ true, false }) |prefix_bytes, expected| {
        const stream = try w.Word.init(alloc, .{});
        defer stream.deinit();
        var input = prefix_bytes[0..2].*;
        try stream.append(&input);
        @memset(&input, 'b');
        try stream.append("");
        try stream.append("b");
        try reject(error.NotStarted, stream.step(1));
        var rows = table193;
        try stream.begin(.{ .rows = &rows });
        try reject(error.Finished, stream.append("b"));
        try reject(error.Finished, stream.begin(.{ .rows = &rows }));
        rows[1][1].match = 0;
        for (0..2) |_| {
            try equal(null, try stream.step(0));
            try equal(null, try stream.step(1));
        }
        try equal(expected, (try stream.step(1)).?);
        try reject(error.Finished, stream.step(1));
    }
}

test "§7.5 invalid labels, descriptors and exhausted limits preserve the open prefix" {
    const stream = try w.Word.init(alloc, .{ .max_labels = 3, .max_states = 2 });
    defer stream.deinit();
    try stream.append("a");
    try reject(error.InvalidLetter, stream.append("ax"));
    try reject(error.Exhausted, stream.append("bbb"));
    try reject(error.InvalidClassifier, stream.begin(.{ .rows = &.{} }));
    try reject(error.InvalidClassifier, stream.begin(.{ .initial = 1, .rows = &table193 }));
    try reject(error.InvalidClassifier, stream.begin(.{ .initial = 2, .rows = &table193 }));
    var bad = table193;
    bad[1][1].target = 2;
    try reject(error.InvalidClassifier, stream.begin(.{ .rows = &bad }));
    bad = table193;
    bad[1][1].match = 2;
    try reject(error.InvalidClassifier, stream.begin(.{ .rows = &bad }));
    const too_many = table193 ++ .{table193[0]};
    try reject(error.Exhausted, stream.begin(.{ .rows = &too_many }));
    try stream.append("bb");
    try stream.begin(.{ .rows = &table193 });
    try equal(true, (try stream.step(3)).?);
}

test "§10.3 failed chunk and descriptor allocations can be retried without losing or duplicating input" {
    var f = std.testing.FailingAllocator.init(alloc, .{});
    const stream = try w.Word.init(f.allocator(), .{});
    defer stream.deinit();
    try stream.append("a");
    f.fail_index = f.alloc_index;
    try reject(error.OutOfMemory, stream.append("a"));
    f.fail_index = std.math.maxInt(usize);
    try stream.append("bb");
    f.fail_index = f.alloc_index;
    try reject(error.OutOfMemory, stream.begin(.{ .rows = &table193 }));
    f.fail_index = std.math.maxInt(usize);
    try stream.begin(.{ .rows = &table193 });
    try equal(true, (try stream.step(3)).?);
}

test "§7.5 an empty word and a saturated count each yield a single terminal answer" {
    const empty = try w.Word.init(alloc, .{ .max_labels = 0 });
    defer empty.deinit();
    try reject(error.Exhausted, empty.append("a"));
    try empty.begin(.{ .rows = &table193 });
    try equal(false, (try empty.step(0)).?);
    try reject(error.Finished, empty.step(1));

    const long = try w.Word.init(alloc, .{});
    defer long.deinit();
    const run: [256]u8 = @splat('b');
    try long.append("a");
    try long.append(&run);
    try long.begin(.{ .rows = &table193 });
    try equal(null, try long.step(256));
    try equal(true, (try long.step(1)).?);
    try reject(error.Finished, long.begin(.{ .rows = &table193 }));
    try reject(error.Finished, long.append("a"));
}

fn pause(fixed: *std.heap.FixedBufferAllocator) !usize {
    const stream = try w.Word.init(fixed.allocator(), .{});
    defer stream.deinit();
    try stream.append("a");
    try stream.append("bb");
    try stream.begin(.{ .rows = &table193 });
    try equal(null, try stream.step(2));
    return fixed.end_index;
}

test "§10.3 abandoning a partial scan or failing one byte short returns the whole buffer" {
    var buffer: [1025]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(buffer[1..]);
    const need = try pause(&fixed);
    try equal(0, fixed.end_index);
    fixed = .init(buffer[1..][0..need]);
    try equal(need, try pause(&fixed));
    try equal(0, fixed.end_index);
    fixed = .init(buffer[1..][0 .. need - 1]);
    try reject(error.OutOfMemory, pause(&fixed));
    try equal(0, fixed.end_index);
}
