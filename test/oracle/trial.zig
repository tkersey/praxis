fn route(unavailable: u8, receiver: u8, state: u8) u8 {
    if (unavailable != receiver) return receiver;
    if (state == '1') return 'Z';
    return if (receiver == 'X') 'Y' else 'X';
}

pub fn transcript(comptime second_process: bool) [if (second_process) 96 else 288]u8 {
    var out: [if (second_process) 96 else 288]u8 = undefined;
    var cursor: usize = 0;
    for ("XYZ") |unavailable| {
        for ([_]bool{ false, true }) |restart| {
            for ([_][]const u8{ "00", "10", "01", "11" }) |states| {
                for ([_][]const u8{ "XY", "YX" }) |order| {
                    for (order, states, 0..) |receiver, state, index| {
                        if ((restart and index == 1) != second_process) continue;
                        out[cursor..][0..4].* = .{
                            receiver,
                            state,
                            route(unavailable, receiver, state),
                            '\n',
                        };
                        cursor += 4;
                    }
                }
            }
        }
    }
    @import("std").debug.assert(cursor == out.len);
    return out;
}
