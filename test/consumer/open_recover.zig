const std = @import("std");
const check = @import("check");
const Dialog = @import("run").context.Dialog;
const Trial = Dialog.Trial;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;

fn digest(comptime hex: *const [64]u8) [32]u8 {
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch @compileError("invalid digest hex");
    return bytes;
}

const expected = Trial.ExpectedPoint{
    .runtime = .{
        .binding = digest("ca4cbfa63416e08c2d48de0f8d5760444d60a8dae69a109119a0c399296d8257"),
        .digest = digest("c48a6fdd0fe4e1482f868ce31a6687d86022efc1de4f138a167c152638563093"),
    },
    .cut = digest("5c36731f67cef0ee1434d9a74f03274c591d3ceb2406ad405cbf124c63751cd0"),
};

const Trace = struct {
    attachments: [72 + 2]Dialog.Attachment = undefined,
    calls: usize = 0,
    occurrences: [72 * 3 + 2]@FieldType(Dialog.Request, "occurrence") = undefined,
    requests: usize = 0,

    fn answer(self: *Trace, guest: *Dialog, site: u8, bit: bool) !bool {
        var fuel: usize = 128;
        const next = try guest.pumpObserved(&fuel);
        if (next != .request) return error.ExpectedRequest;
        const r = next.request;
        try equal(@as(Dialog.Name, @splat(site)), r.name);
        try expect(r.reply_kind == .bit and !r.nested);
        for (self.occurrences[0..self.requests]) |prior| try expect(prior != r.occurrence);
        self.occurrences[self.requests] = r.occurrence;
        self.requests += 1;
        try expect(try guest.reply(r, bit, &fuel));
        return r.payload;
    }

    fn dispatch(self: *Trace, guest: *Dialog, state: bool, fuel: *usize) !Dialog.Receipt {
        try expect(try self.answer(guest, 'y', state));
        const next = try guest.pumpObserved(fuel);
        if (next != .performed) return error.ExpectedProposal;
        const receipt = next.performed;
        for (self.attachments[0..self.calls]) |prior| try expect(prior != receipt.attachment);
        self.attachments[self.calls] = receipt.attachment;
        self.calls += 1;
        try equal(state, receipt.payload);
        return receipt;
    }

    fn invoke(self: *Trace, guest: *Dialog, unavailable: u8, state: bool) ![4]u8 {
        var fuel: usize = 128;
        const receipt = try self.dispatch(guest, state, &fuel);
        const receiver: u8 = switch (receipt.block) {
            3 => 'X',
            4 => 'Y',
            else => return error.UnexpectedReceiver,
        };
        try equal(state, try self.answer(guest, receiver, receiver == unavailable));
        const z = try self.answer(guest, 'Z', false);
        const result = try guest.pumpObserved(&fuel);
        if (result != .returned or (z and result.returned)) return error.InvalidRoute;
        try fails(error.Finished, guest.pumpObserved(&fuel));
        return .{
            receiver,
            if (receipt.payload) '1' else '0',
            if (z) 'Z' else if (result.returned) 'Y' else 'X',
            '\n',
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedPathAndPhase;
    const second_process = std.mem.eql(u8, args[2], "resume");
    if (!second_process and !std.mem.eql(u8, args[2], "initial")) return error.InvalidPhase;
    const code = 653;
    const cut = 524;
    var buffer: [code + cut + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &buffer);
    if (bytes.len != code + cut) return error.InvalidFixtureSize;
    const a = init.gpa;
    const program = try check.context.admit(a, bytes[0..code], expected.runtime, .{});
    defer program.deinit();
    const restored = try Trial.restore(a, program, bytes[code..], expected, .{});
    defer restored.deinit();
    var other = expected;
    other.cut[0] ^= 1;
    try fails(error.IdentityMismatch, Trial.restore(a, program, bytes[code..], other, .{}));
    const original = bytes[code..][0..cut].*;
    @memset(&buffer, 0);
    const trial = restored.trial();
    try fails(error.NoSuccessor, trial.forkUnder(a, true, 2, .{}));
    var trace: Trace = .{};
    for ("XYZ") |unavailable| {
        for (0..16) |bits| {
            const first = bits & 1;
            const order = [_]usize{ first, 1 - first };
            for (order, 0..) |receiver, position| {
                if (second_process != (bits >= 8 and position == 1)) continue;
                const state = bits & (if (position == 0) @as(usize, 2) else 4) != 0;
                const guest = try trial.forkUnder(a, true, receiver, .{});
                defer guest.deinit();
                const row = try trace.invoke(guest, unavailable, state);
                const saved = try trial.checkpoint(a, cut);
                defer saved.deinit();
                try std.testing.expectEqualSlices(u8, &original, saved.bytes);
                try std.Io.File.stdout().writeStreamingAll(init.io, &row);
            }
        }
    }
    try equal(if (second_process) @as(usize, 24) else 72, trace.calls);
    try equal(trace.calls * 3, trace.requests);
    for ([_]bool{ false, true }) |state| {
        const plain = try trial.fork(a, true, .{});
        defer plain.deinit();
        var fuel: usize = 128;
        try equal(2, (try trace.dispatch(plain, state, &fuel)).block);
        try equal(Dialog.Event{ .returned = state }, try plain.pumpObserved(&fuel));
        try fails(error.Finished, plain.pumpObserved(&fuel));
        const saved = try trial.checkpoint(a, cut);
        defer saved.deinit();
        try std.testing.expectEqualSlices(u8, &original, saved.bytes);
    }
}
