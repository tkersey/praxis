const std = @import("std");
const p = @import("praxis");
const Encoded = struct { trusted: []const u8, image: []const u8 };
const Assignment = struct { index: u8, a: Encoded, b: Encoded, delivery: ?Encoded };

fn encode(arena: std.mem.Allocator, program: anytype) !Encoded {
    return .{
        .trusted = try std.fmt.allocPrint(arena, "{x}{x}", .{
            &program.trusted.binding,
            &program.trusted.digest,
        }),
        .image = try std.fmt.allocPrint(arena, "{x}", .{program.bytes()}),
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.InvalidRound;
    var source = p.law.context.Round{ .worlds = try std.fmt.parseInt(u4, args[1], 10) };
    source.disclosure = std.meta.stringToEnum(@TypeOf(source.disclosure), args[2]) orelse
        return error.InvalidRound;
    var limits = p.data.DerivationLimits{};
    const result = try p.compiler.context.compileRound(source, &limits);
    var accepted: std.ArrayList(Assignment) = .empty;
    var winners = result.winners;
    while (winners != 0) : (winners &= winners - 1) {
        const index: u8 = @intCast(@ctz(winners));
        const pair = try p.compiler.context.issueRound(source, index, &limits);
        try accepted.append(arena, .{
            .index = index,
            .a = try encode(arena, &pair.a),
            .b = try encode(arena, &pair.b),
            .delivery = if (pair.delivery) |*gate| try encode(arena, gate) else null,
        });
    }
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .size = result.total,
        .accepted = accepted.items,
    }, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
}
