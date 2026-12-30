const std = @import("std");
const check = @import("check");
const run = @import("run").context;
const Dialog = run.Dialog;
const Trial = Dialog.Trial;
const Writer = std.Io.Writer;
const equal = std.testing.expectEqual;
const capacity = run.Capacity{
    .frames = 6,
    .values = 64,
    .closures = 16,
    .cells = 0,
    .records = 32,
};
const atoms = [_]Dialog.Atom{
    @fromBackingInt(0x100000007),
    @fromBackingInt(0),
    @fromBackingInt(0x10100000007),
    @fromBackingInt(7),
    @fromBackingInt(0xffffffffffffffff),
};

fn observe(guest: *Dialog, fuel: *usize) !Dialog.Observation {
    return switch (try guest.pumpObserved(fuel)) {
        .observed => |value| value,
        else => error.ExpectedObservation,
    };
}

fn record(value: Dialog.Observation, product: usize) !*const Dialog.Record {
    if (value != .record or value.record.product() != product) return error.WrongSchema;
    return value.record;
}

fn body(out: *Writer, value: Dialog.Observation) !void {
    const row = try record(value, 0);
    if (row.left() != .bit or row.right() != .name) return error.WrongShape;
    try out.writeByte(@intFromBool(row.left().bit));
    try out.writeInt(u64, @backingInt(row.right().name), .little);
}

fn answer(out: *Writer, value: Dialog.Observation) !void {
    const row = try record(value, 1);
    if (row.left() != .byte) return error.MissingTag;
    try out.writeByte(row.left().byte);
    try body(out, row.right());
}

fn report(out: *Writer, guest: *Dialog) !void {
    var fuel: usize = 512;
    const next = try guest.pumpObserved(&fuel);
    if (next != .performed or next.performed.block > 255) return error.MissingRecipient;
    try out.writeByte(@intCast(next.performed.block));
    try out.writeByte(@intFromBool(next.performed.payload));
    try body(out, try observe(guest, &fuel));
    const resumed = try observe(guest, &fuel);
    if (resumed != .record) return error.WrongShape;
    switch (resumed.record.product()) {
        0 => {
            try out.writeAll(&.{ 0, 0 });
            try body(out, resumed);
        },
        1 => {
            try out.writeByte(1);
            try answer(out, resumed);
        },
        2 => {
            if (resumed.record.right() != .bit) return error.MissingMarker;
            try out.writeByte(2);
            try out.writeByte(@intFromBool(resumed.record.right().bit));
            try body(out, resumed.record.left());
        },
        else => return error.UnknownProduct,
    }
    try answer(out, try observe(guest, &fuel));
    const result = try guest.pumpObserved(&fuel);
    if (result != .returned) return error.MissingReturn;
    try out.writeByte(@intFromBool(result.returned));
    try std.testing.expectError(error.Finished, guest.pumpObserved(&fuel));
}

fn respond(io: std.Io, trial: *const Trial, a: std.mem.Allocator) !void {
    var rows: [25 * 3 * 33]u8 = undefined;
    var out = Writer.fixed(&rows);
    for (atoms) |x| {
        for (atoms) |y| {
            const reply = Dialog.Reply{ .names = .{ .x = x, .y = y } };
            for (0..3) |route| {
                const guest = switch (route) {
                    0 => try trial.forkReply(a, reply, null, capacity),
                    1 => try trial.forkShallow(a, reply, capacity),
                    else => try trial.forkReply(a, reply, 0, capacity),
                };
                defer guest.deinit();
                try report(&out, guest);
            }
        }
    }
    try equal(rows.len, out.end);
    try std.Io.File.stdout().writeStreamingAll(io, &rows);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedFixturePath;
    const code_size = 929;
    const cut_size = 521;
    const group_size = code_size + 25 * cut_size;
    var buffer: [3 * group_size + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &buffer);
    if (bytes.len != buffer.len - 1) return error.WrongSize;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    const expected = "0605cf440c34c7b467be2070b94b97055d3caefebef47c86f8b541d9134c6121";
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), expected)) return error.WrongFixture;
    for (std.mem.bytesAsSlice([group_size]u8, bytes)) |*group| {
        const code = group[0..code_size];
        const id = check.Identity{ .binding = code[50..82].*, .digest = code[16..48].* };
        const program = try check.context.admit(init.gpa, code, id, .{});
        defer program.deinit();
        @memset(code, 0);
        for (std.mem.bytesAsSlice([cut_size]u8, group[code_size..])) |*cut| {
            const point = Trial.ExpectedPoint{ .runtime = id, .cut = cut[16..48].* };
            var wrong = point;
            wrong.cut[0] ^= 1;
            try std.testing.expectError(
                error.IdentityMismatch,
                Trial.restore(init.gpa, program, cut, wrong, .{ .capacity = capacity }),
            );
            const loaded = try Trial.restore(init.gpa, program, cut, point, .{
                .capacity = capacity,
            });
            defer loaded.deinit();
            const original = cut.*;
            @memset(cut, 0);
            var memory: [32768]u8 align(16) = undefined;
            var scratch = std.heap.FixedBufferAllocator.init(&memory);
            try respond(init.io, loaded.trial(), scratch.allocator());
            try equal(0, scratch.end_index);
            const saved = try loaded.trial().checkpoint(init.gpa, cut_size);
            defer saved.deinit();
            try std.testing.expectEqualSlices(u8, &original, saved.bytes);
        }
    }
}
