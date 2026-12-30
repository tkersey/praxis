const std = @import("std");
const w = @import("praxis").run.word;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;

fn separate(storage: [2]std.mem.Allocator, left: []const u8, right: []const u8) !void {
    errdefer std.debug.print("left '{s}' right '{s}'\n", .{ left, right });
    const same_length = left.len == right.len;
    const last = if (same_length) left.len else @min(left.len, right.len) + 1;
    const rows = try storage[0].alloc(w.Row, last + 2);
    defer storage[0].free(rows);
    const a = try w.Word.init(storage[0], .{});
    defer a.deinit();
    const b = try w.Word.init(storage[1], .{});
    defer b.deinit();
    try a.append(left);
    try b.append(right);
    try a.append("a");
    try b.append("a");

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

fn prefix(code: usize, buf: *[8]u8) []const u8 {
    const n = std.math.log2_int(usize, code);
    for (buf[0..n], 0..) |*letter, i| letter.* = "ab"[(code >> @intCast(i)) & 1];
    return buf[0..n];
}

test "§§7.5, 13.4 post-ingestion classifiers separate every pair through eight labels" {
    var bytes: [2][1024]u8 align(8) = undefined;
    var a = std.heap.FixedBufferAllocator.init(&bytes[0]);
    var b = std.heap.FixedBufferAllocator.init(&bytes[1]);
    var l: [8]u8 = undefined;
    var r: [8]u8 = undefined;
    var pairs: usize = 0;
    for (1..512) |i| {
        const left = prefix(i, &l);
        for (1..i) |j| {
            try separate(.{ a.allocator(), b.allocator() }, left, prefix(j, &r));
            try equal(0, a.end_index);
            try equal(0, b.end_index);
            pairs += 1;
        }
    }
    try equal(130_305, pairs);
    try separate(.{ alloc, alloc }, "aababbaabb", "aababbbbaa");
    var long: [301]u8 = @splat('a');
    const same = long;
    long[300] = 'b';
    try separate(.{ alloc, alloc }, &long, &same);
    try separate(.{ alloc, alloc }, same[0..300], &same);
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

test "§10.3 failed chunk and descriptor allocations retry without losing or duplicating input" {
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

const counts_b = [_]w.Row{.{ .{ .target = 0, .match = 0 }, .{ .target = 0, .match = 1 } }};

const Hook = struct {
    backing: std.mem.Allocator,
    word: *w.Word = undefined,
    at: enum { off, acquire, release } = .off,
    nested: enum { begin, step } = .begin,
    fail: bool = false,
    result: ?anyerror = null,
    frees: usize = 0,

    fn allocator(self: *Hook) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = acquire,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn invoke(self: *Hook) void {
        self.at = .off;
        self.result = error.UnexpectedSuccess;
        switch (self.nested) {
            .begin => self.word.begin(.{ .rows = &counts_b }) catch |err| {
                self.result = err;
            },
            .step => _ = self.word.step(0) catch |err| {
                self.result = err;
                return;
            },
        }
    }

    fn acquire(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        if (self.at == .acquire) {
            self.invoke();
            if (self.fail) return null;
        }
        return self.backing.rawAlloc(len, alignment, ra);
    }

    fn release(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        if (self.at == .release) self.invoke();
        self.backing.rawFree(bytes, alignment, ra);
    }
};

test "allocator callbacks cannot capture an uncommitted prefix or replace a classifier" {
    for ([_]bool{ false, true }) |fail| {
        var hook = Hook{ .backing = alloc, .fail = fail };
        const word = try w.Word.init(hook.allocator(), .{});
        defer word.deinit();
        hook.word = word;
        hook.at = .acquire;
        if (fail) {
            try reject(error.OutOfMemory, word.append("bb"));
            try word.append("bb");
        } else try word.append("bb");
        try equal(error.Busy, hook.result.?);

        hook.result = null;
        hook.at = .release;
        try reject(error.InvalidLetter, word.append("x"));
        try equal(error.Busy, hook.result.?);
        hook.result = null;
        hook.at = .acquire;
        if (fail) {
            try reject(error.OutOfMemory, word.begin(.{ .rows = &counts_b }));
            try word.begin(.{ .rows = &counts_b });
        } else try word.begin(.{ .rows = &counts_b });
        try equal(error.Busy, hook.result.?);
        try equal(true, (try word.step(2)).?);
    }
}

test "the empty scan finishes before releasing its descriptor" {
    var hook = Hook{ .backing = alloc, .nested = .step };
    const word = try w.Word.init(hook.allocator(), .{});
    defer word.deinit();
    hook.word = word;
    try word.begin(.{ .rows = &counts_b });
    hook.at = .release;
    try equal(false, (try word.step(0)).?);
    try equal(error.Finished, hook.result.?);
    try equal(1, hook.frees);
}
