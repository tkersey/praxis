const std = @import("std");
const p = @import("praxis");

const Source = p.language.boolean.Source;

fn readSource(init: std.process.Init) !Source {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--source")) {
        var storage: [Source.max_size]u8 = undefined;
        var reader = std.Io.File.stdin().readerStreaming(init.io, &storage);
        const limit = std.Io.Limit.limited(Source.max_size);
        const bytes = try reader.interface.allocRemaining(init.arena.allocator(), limit);
        return Source.restore(bytes);
    }
    if (args.len != 3 or args[2].len != 1 or args[2][0] < '0' or args[2][0] > '3')
        return error.InvalidPromise;
    const promise = p.language.Promise{
        .profile = std.meta.stringToEnum(p.language.Profile, args[1]) orelse
            return error.InvalidPromise,
        .visible = @intCast(args[2][0] - '0'),
    };
    return Source.init(p.language.Term.xor(), promise);
}

pub fn main(init: std.process.Init) !void {
    const source = try readSource(init);
    var budget = p.data.DerivationLimits{};
    const offer = try p.compiler.prepare(source.term, source.promise, &budget);
    var product = try offer.compile(init.gpa, &budget);
    defer product.deinit();
    const encoder = try product.encoder();
    const bytes = try p.check.encode(init.gpa, product.quotient.machine, encoder.identity.binding);
    defer init.gpa.free(bytes);
    var entries: [64]u8 = undefined;
    for (&entries, 0..) |*entry, index| {
        const start = try encoder.entry(@intCast(index / 16), @intCast(index % 16));
        entry.* = @intCast(start.class);
    }
    const out = std.Io.File.stdout();
    try out.writeStreamingAll(init.io, std.mem.asBytes(&offer.port.demands));
    try out.writeStreamingAll(init.io, std.mem.asBytes(&product.selected.demands));
    try out.writeStreamingAll(init.io, &encoder.identity.binding);
    try out.writeStreamingAll(init.io, &encoder.identity.digest);
    try out.writeStreamingAll(init.io, &entries);
    try out.writeStreamingAll(init.io, bytes);
}
