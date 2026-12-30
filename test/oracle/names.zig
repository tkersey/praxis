pub const Name = enum(u64) { _ };
pub const Policy = enum { all, known, diagonal };
pub const Route = enum { deep, bare, successor };
pub const Pair = struct { x: Name, y: Name };
pub const Body = struct { accepted: bool, chosen: Name };
pub const Answer = struct { route: Route, body: Body };
pub const Successor = struct { body: Body, marker: bool };
pub const Resumed = union(Route) { deep: Answer, bare: Body, successor: Successor };

pub const History = struct {
    request: Request,
    reply: Pair,
    body: Body,
    resumed: Resumed,
    answer: Answer,
};

pub const Request = struct {
    a: Name,
    b: Name,
    policy: Policy,
    route: Route,
    occurrence: u64,
    require_apart: bool = false,

    pub fn validate(self: Request) !void {
        if (self.require_apart and self.a == self.b) return error.NotApart;
    }

    pub fn reply(self: Request, occurrence: u64, pair: Pair) !History {
        try self.validate();
        if (self.occurrence != occurrence) return error.WrongRequest;
        const known = (pair.x == self.a or pair.x == self.b) and
            (pair.y == self.a or pair.y == self.b);
        const accept = switch (self.policy) {
            .all => true,
            .known => known,
            .diagonal => known or pair.x == pair.y,
        };
        const body = Body{ .accepted = accept, .chosen = if (accept) pair.y else pair.x };
        const answer = Answer{ .route = self.route, .body = body };
        return .{
            .request = self,
            .reply = pair,
            .body = body,
            .resumed = switch (self.route) {
                .deep => .{ .deep = answer },
                .bare => .{ .bare = body },
                .successor => .{ .successor = .{ .body = body, .marker = true } },
            },
            .answer = answer,
        };
    }
};

const std = @import("std");

pub const atoms = [_]Name{
    @fromBackingInt(0x100000007),
    @fromBackingInt(0),
    @fromBackingInt(0x10100000007),
    @fromBackingInt(7),
    @fromBackingInt(0xffffffffffffffff),
};

fn writeBody(out: *std.Io.Writer, value: Body) !void {
    try out.writeByte(@intFromBool(value.accepted));
    try out.writeInt(u64, @backingInt(value.chosen), .little);
}

fn writeHistory(out: *std.Io.Writer, h: History) !void {
    try out.writeByte(switch (h.request.route) {
        .deep => 4,
        .bare => 3,
        .successor => 5,
    });
    try out.writeByte(@intFromBool(h.body.accepted));
    try writeBody(out, h.body);
    switch (h.resumed) {
        .deep => |original| {
            try out.writeAll(&.{ 1, 1 });
            try writeBody(out, original.body);
        },
        .bare => |plain| {
            try out.writeAll(&.{ 0, 0 });
            try writeBody(out, plain);
        },
        .successor => |next| {
            try out.writeAll(&.{ 2, @intFromBool(next.marker) });
            try writeBody(out, next.body);
        },
    }
    try out.writeByte(switch (h.answer.route) {
        .deep => 1,
        .bare => 2,
        .successor => 3,
    });
    try writeBody(out, h.answer.body);
    try out.writeByte(@intFromBool(h.answer.body.accepted));
}

pub fn transcript(alloc: std.mem.Allocator) ![]const u8 {
    const bytes = try alloc.alloc(u8, 5625 * 33);
    errdefer alloc.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    for ([_]Policy{ .all, .known, .diagonal }) |policy| {
        for (0..625) |i| {
            const late = Pair{ .x = atoms[i / 5 % 5], .y = atoms[i % 5] };
            for ([_]Route{ .deep, .bare, .successor }) |route| {
                const request = Request{
                    .a = atoms[i / 125],
                    .b = atoms[i / 25 % 5],
                    .route = route,
                    .policy = policy,
                    .occurrence = 37,
                };
                try writeHistory(&out, try request.reply(37, late));
            }
        }
    }
    if (out.end != bytes.len) return error.WrongTraceSize;
    return bytes;
}
