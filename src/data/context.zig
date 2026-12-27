pub const Order = enum { payload, joint };

pub const SupportTable = struct {
    labels: []align(1) const u32,
    columns: usize,
    answers: []align(1) const ?u32,

    pub fn encode(self: SupportTable, row: usize) !u32 {
        if (row >= self.labels.len) return error.InvalidRow;
        return self.labels[row];
    }

    pub fn decode(self: SupportTable, message: u32, side: usize) !u32 {
        if (side >= self.columns) return error.InvalidColumn;
        if (message >= self.answers.len / self.columns) return error.InvalidMessage;
        return self.answers[@as(usize, message) * self.columns + side] orelse error.UnreachableInput;
    }
};

pub const Witness = struct {
    rows: usize,
    path: []align(1) const u32,
    column: usize,

    pub fn encode(self: Witness, step: usize, row: usize) !u32 {
        const std = @import("std");
        if (step >= self.path.len -| 1) return error.InvalidStep;
        if (row >= self.rows) return error.InvalidRow;
        const id = std.math.cast(u32, row) orelse return error.InvalidRow;
        return if (id == self.path[step + 1]) self.path[step] else id;
    }
};

pub const SupportResult = union(enum) { least, no_least: Witness };
