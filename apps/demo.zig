const std = @import("std");
const publish = @import("fixture.zig").publish;
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    const measure = std.mem.eql(u8, args[1], "--measure");
    const alloc = init.gpa;
    const program = p.language.Term.xor();
    const port = try p.law.derive(program);
    const x = 3;
    const allowed = 10;
    if (!measure) {
        std.debug.print(
            "Open menu for 11 with permissions 0b1010 is {b:0>4}\n",
            .{port.bindFirst(x, allowed)},
        );
    }
    for ([_]p.language.Profile{ .inspect, .activate, .remove, .amend }) |profile| {
        var product = try p.compiler.compile(alloc, program, .{ .profile = profile }, .{});
        defer product.deinit();
        const table = product.quotient.machine;
        var count: usize = 0;
        for (table.states) |state| count += @intFromBool(state.sort == 0);
        if (measure) {
            const id = try product.identity();
            const raw = product.quotient.classes.len;
            const json = try std.json.Stringify.valueAlloc(alloc, .{
                .version = 1,
                .zig = @import("builtin").zig_version_string,
                .program = "xor",
                .profile = @tagName(profile),
                .runtime_digest = std.fmt.bytesToHex(id.digest, .lower),
                .open = count,
                .raw_states = raw,
                .raw_edges = raw * table.action_count,
                .states = table.states.len,
                .edges = table.edges.len,
                .cut_bytes = p.run.cut_size,
                .runtime_bytes = try p.check.encodedSize(table),
                .entry_bytes = 64 * @sizeOf(u32),
                .encoder_bytes = @sizeOf(p.compiler.Encoder),
                .simulation_bytes = raw * @sizeOf(u32),
            }, .{});
            defer alloc.free(json);
            const stdout = std.Io.File.stdout();
            try stdout.writeStreamingAll(init.io, json);
            try stdout.writeStreamingAll(init.io, "\n");
            continue;
        }
        std.debug.print(
            "{s}  {d} open / {d} total states / {d} edges\n",
            .{ @tagName(profile), count, table.states.len, table.edges.len },
        );
        if (profile != .amend) continue;
        const encoder = try product.encoder();
        const id = encoder.identity;
        const offset = 64 + p.run.cut_size;
        const buffer = try alloc.alloc(u8, offset + try p.check.encodedSize(table));
        defer alloc.free(buffer);
        @memcpy(buffer[0..32], &id.binding);
        @memcpy(buffer[32..64], &id.digest);
        const image = try p.check.encodeInto(table, id.binding, buffer[offset..]);
        const plan = try p.check.admit(alloc, image, id, .{});
        defer plan.deinit();
        const cut = try p.run.enter(plan, try encoder.entry(x, allowed));
        _ = try p.run.freeze(plan, cut, buffer[64..offset]);
        try publish(init.io, std.Io.Dir.cwd(), args[1], &.{buffer});
    }
}
