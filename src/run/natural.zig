const Natural = @This();

pub const Op = @import("praxis_data").context.calls.Change;

op: ?Op,
input: []const u32,
scratch: []u32,
index: usize = 0,
carry: u1 = 1,

pub fn start(op: Op, input: []const u32, scratch: []u32) !Natural {
    if (input.len != 0 and input[input.len - 1] == 0) return error.InvalidNatural;
    if (input.len != 0 and scratch.len != 0) {
        const a = @intFromPtr(input.ptr);
        const b = @intFromPtr(scratch.ptr);
        const gap = (@max(a, b) - @min(a, b)) / @sizeOf(u32);
        if (gap < (if (a <= b) input.len else scratch.len)) return error.Overlap;
    }
    return .{ .op = op, .input = input, .scratch = scratch };
}

fn finish(self: *Natural) []const u32 {
    self.op = null;
    return self.scratch[0..self.index];
}

pub fn pump(self: *Natural, fuel: *usize) !?[]const u32 {
    const op = self.op orelse return error.Finished;
    const shift = op.shift(self.input.len == 0).?;
    errdefer self.op = null;
    while (fuel.* != 0) {
        fuel.* -= 1;
        const i = self.index;
        if (i == self.input.len) {
            if (shift == .same) return self.finish();
            if (i == self.scratch.len) return error.ShortOutput;
            self.scratch[i] = 1;
            self.index += 1;
            return self.finish();
        }
        const limb, self.carry = switch (shift) {
            .increase => @addWithOverflow(self.input[i], self.carry),
            .decrease => @subWithOverflow(self.input[i], self.carry),
            .same => unreachable,
        };
        const last = i + 1 == self.input.len;
        if (last and shift == .decrease and limb == 0) return self.finish();
        if (i == self.scratch.len) return error.ShortOutput;
        self.scratch[i] = limb;
        self.index += 1;
        if (last and self.carry == 0) return self.finish();
    }
    return null;
}
