const std = @import("std");
const p = @import("praxis");
const factor = p.factor;

fn questions(comptime n: usize, code: usize) [n]u64 {
    var demands: [n]u64 = undefined;
    for (&demands, 0..) |*d, i| d.* = (code >> @intCast(3 * i)) & 7;
    return demands;
}

fn refuse(out: *std.Io.Writer, pair: factor.Separation) !void {
    try out.writeAll(&.{ 0, @intCast(pair.left), @intCast(pair.right), pair.question });
}

fn issue(out: *std.Io.Writer, source: [3]u64, target: [2]u64, restricted: bool) !void {
    const together = [_]u64{ 0, 3, 4, 7 };
    var outputs: [8]u8 = @splat(255);
    if (restricted) {
        const result = try factor.Restricted(4).derive(&source, &target, .{
            .complete = &together,
        });
        switch (result) {
            .exact => |table| for (&outputs, 0..) |*slot, observed| {
                slot.* = @intCast(table.decode(observed) catch |err| switch (err) {
                    error.UnreachableInput => continue,
                    else => return err,
                });
            },
            .impossible => |pair| return refuse(out, pair),
            else => return error.Incomplete,
        }
    } else {
        const result = try factor.lift(&source, &target);
        switch (result) {
            .exact => |lift| for (0..8) |history| {
                const observed = try factor.answers(history, &source);
                outputs[@intCast(observed)] = @intCast(try lift.decode(observed, 7));
            },
            .impossible => |pair| return refuse(out, pair),
        }
    }

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("Praxis/Questions/1");
    hash.update(&.{@intFromBool(restricted)});
    for (source ++ target) |q| hash.update(&.{@intCast(q)});
    try encode(out, hash.finalResult(), &outputs, 4);
}

fn list(comptime count: usize, index: usize) [count]u64 {
    var row: [count]u64 = undefined;
    for (&row, 0..) |*mask, i| mask.* = (index >> @intCast(2 * i)) & 3;
    return row;
}

fn recover(route: *const factor.Lift, observed: usize, available: usize) !u8 {
    const answer = route.decode(observed, available) catch |err| switch (err) {
        error.MissingSupport => return 4,
        else => return err,
    };
    if (answer >= 4) return error.InvalidAnswer;
    return @intCast(answer);
}

fn chains(out: *std.Io.Writer) !void {
    for (0..64) |i| {
        const j = list(3, i);
        for (0..16) |m| {
            const k = list(2, m);
            const first = try factor.lift(&j, &k);
            if (first != .exact) continue;
            for (0..16) |n| {
                const l = list(2, n);
                const second = try factor.lift(&k, &l);
                if (second != .exact) continue;
                const staged = try first.exact.then(&second.exact);
                const direct = (try factor.lift(&j, &l)).exact;
                for ([_]factor.Lift{ staged, direct }, 0..) |route, variant| {
                    var outputs: [64]u8 = @splat(255);
                    for (0..4) |history| {
                        const old: usize = @intCast(try factor.answers(history, &j));
                        for (0..8) |available| {
                            const visible = old & available;
                            const slot = &outputs[8 * visible + available];
                            if (slot.* == 255) slot.* = try recover(&route, visible, available);
                            if (slot.* != try recover(&route, old, available))
                                return error.WithdrawalChangedAnswer;
                        }
                    }
                    var hash = std.crypto.hash.sha2.Sha256.init(.{});
                    hash.update("Praxis/Chain/1");
                    hash.update(&.{ @intCast(i), @intCast(m), @intCast(n), @intCast(variant) });
                    const groups = route.groups();
                    try out.writeAll(&.{ @intCast(groups[0]), @intCast(groups[1]) });
                    try encode(out, hash.finalResult(), &outputs, 5);
                }
            }
        }
    }
}

fn encode(
    out: *std.Io.Writer,
    binding: [32]u8,
    outputs: []const u8,
    comptime answers: usize,
) !void {
    var entries: [64]u8 = @splat(255);
    var states: [answers]p.data.State = undefined;
    var count: u8 = 0;
    for (outputs, entries[0..outputs.len]) |answer, *entry| {
        if (answer == 255) continue;
        if (answer >= answers) return error.InvalidAnswer;
        var row: u8 = 0;
        while (row < count and states[row].view != answer) row += 1;
        if (row == count) {
            states[row] = .{ .sort = 0, .view = answer };
            count += 1;
        }
        entry.* = row;
    }
    const machine = p.data.Machine{ .states = states[0..count], .edges = &.{}, .action_count = 0 };
    const id = try p.check.identity(machine, binding);
    var storage: [130]u8 = undefined;
    const image = try p.check.encodeInto(machine, id.binding, &storage);
    try out.writeByte(@intCast(image.len));
    try out.writeAll(&id.binding);
    try out.writeAll(&id.digest);
    try out.writeAll(entries[0..outputs.len]);
    try out.writeAll(image);
}

pub fn main(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--chains")) {
        try chains(&out.interface);
        return out.interface.flush();
    }
    if (args.len != 1) return error.InvalidMode;
    for ([_]bool{ false, true }) |restricted| {
        for (0..512) |i| for (0..64) |j| {
            try issue(&out.interface, questions(3, i), questions(2, j), restricted);
        };
    }
    try out.interface.flush();
}
