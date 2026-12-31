const std = @import("std");
const c = @import("praxis_data").context.periodic;
const Periodic = @import("run").context.Periodic;

const count = 146;

fn edge(id: u8) !u32 {
    if (id == 255) return c.none;
    if (id >= count) return error.InvalidEdge;
    return id;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedFixturePath;
    const commands = 11;
    const size = 1 + commands + count * 7;
    var buffer: [size + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &buffer);
    if (bytes.len != size or bytes[0] >= count) return error.InvalidFixture;
    const script = bytes[1..][0..commands];
    var cells: [count]c.Cell = undefined;
    for (std.mem.bytesAsSlice([7]u8, bytes[1 + commands ..]), &cells) |row, *cell| {
        if (row[3] > 1 or row[4] >= count) return error.InvalidCell;
        cell.* = .{
            .sort = .{ .site = row[0], .remaining = row[1], .depth = row[2] },
            .read = row[3],
            .up = row[4],
            .down = try edge(row[5]),
            .ret = try edge(row[6]),
        };
    }
    var run = Periodic{ .cells = &cells, .state = bytes[0] };
    var toggles: [commands]u8 = undefined;
    var out = std.Io.Writer.fixed(&toggles);
    for (script) |command| {
        const move = std.enums.fromInt(c.Step, command) orelse return error.InvalidMove;
        if (try run.step(move)) |parity| try out.writeByte(1 - parity);
    }
    const end = cells[run.state];
    if (end.sort.site != 3 or end.sort.remaining != 0 or end.sort.depth != 0 or
        end.ret != c.none or end.down != c.none) return error.IncompleteReplay;
    try std.Io.File.stdout().writeStreamingAll(init.io, out.buffered());
}
