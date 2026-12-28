const std = @import("std");

fn answers(history: usize, code: usize, comptime count: usize) u8 {
    var result: u8 = 0;
    inline for (0..count) |i| {
        const demand = (code >> (3 * i)) & 7;
        if (history & demand == demand) result |= @as(u8, 1) << i;
    }
    return result;
}

fn dispatch(restricted: bool, old: usize, new: usize, history: usize) u8 {
    if (restricted and (history & 1) != ((history >> 1) & 1)) return 255;
    return answers(history, old, 3) | (answers(history, new, 2) << 3);
}

fn valid(restricted: bool, old: usize, new: usize, history: usize, value: u8) bool {
    if (restricted and history % 4 != 0 and history % 4 != 3) return value == 255;
    var present: [8]bool = @splat(false);
    var subset = history;
    for (0..present.len) |_| {
        present[subset] = true;
        if (subset == 0) break;
        subset = (subset - 1) & history;
    } else return false;
    var questions = old + 512 * new;
    var bits = value;
    for (0..5) |_| {
        if (present[questions % 8] != (bits & 1 != 0)) return false;
        bits >>= 1;
        questions /= 8;
    }
    return bits == 0;
}

pub fn main(init: std.process.Init) !void {
    if (valid(false, 0, 0, 0, 30) or valid(false, 3, 0, 1, 1) or
        valid(true, 0, 0, 1, 31)) return error.InsensitiveChecker;
    var batch: [64][8]u8 = undefined;
    for ([_]bool{ false, true }) |restricted| {
        for (0..512) |old| {
            for (&batch, 0..) |*row, new| {
                for (row, 0..) |*value, history| {
                    value.* = dispatch(restricted, old, new, history);
                    if (!valid(restricted, old, new, history, value.*)) return error.InvalidAnswers;
                }
            }
            try std.Io.File.stdout().writeStreamingAll(init.io, std.mem.asBytes(&batch));
        }
    }
}
