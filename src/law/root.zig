const std = @import("std");
const BooleanAction = @import("praxis_data").catalog.Action;

pub const Profile = enum(u8) {
    inspect = 1,
    activate = 2,
    remove = 3,
    amend = 4,

    const calls = [_]BooleanAction{
        .{ .activate = 0 }, .{ .activate = 1 }, .{ .activate = 2 }, .{ .activate = 3 },
        .{ .reply = 0 },    .{ .reply = 1 },    .{ .stale = 0 },    .{ .stale = 1 },
        .{ .stale = 2 },    .{ .stale = 3 },
    };
    const restrictions = calls ++ [_]BooleanAction{
        .{ .remove = 0 }, .{ .remove = 1 }, .{ .remove = 2 }, .{ .remove = 3 },
    };
    const amendments = restrictions ++ [_]BooleanAction{
        .{ .add = 0 }, .{ .add = 1 }, .{ .add = 2 }, .{ .add = 3 },
    };
    comptime {
        for (amendments, 0..) |event, column| {
            if (event.code() != column) @compileError("Boolean action column changed");
        }
    }

    pub fn tests(self: Profile) []const BooleanAction {
        return switch (self) {
            .inspect => &.{},
            .activate => &calls,
            .remove => &restrictions,
            .amend => &amendments,
        };
    }

    pub fn actionCount(self: Profile) u16 {
        return @intCast(self.tests().len);
    }
};
pub const Promise = struct {
    profile: Profile,
    visible: u2 = 3,
    pub fn receipt(self: Promise, r: u1, z: u1) u32 {
        const shown = (self.visible >> r) & 1 != 0;
        return 6 + 3 * @as(u32, r) + (if (shown) @as(u32, z) else 2);
    }
};
pub const Op = enum(u8) {
    reply = 1,
    zero = 2,
    one = 3,
    first = 4,
    second = 5,
    negate = 6,
    xor_bits = 7,
    both = 8,
    either = 9,
};
pub const max_ops = 64;
pub const Error = error{ InvalidTerm, InvalidBinding };
pub const Term = struct {
    code: [max_ops]Op = @splat(.zero),
    len: u8 = 0,
    pub fn init(ops: []const Op) Error!Term {
        if (ops.len > max_ops) return error.InvalidTerm;
        var term = Term{ .len = @intCast(ops.len) };
        @memcpy(term.code[0..ops.len], ops);
        try term.validate();
        return term;
    }
    pub fn xor() Term {
        return comptime init(&.{ .reply, .first, .reply, .second, .xor_bits }) catch
            @compileError("invalid Term.xor");
    }
    pub fn validate(self: *const Term) Error!void {
        if (self.len > max_ops) return error.InvalidTerm;
        var depth: usize = 0;
        for (self.code[0..self.len]) |op| switch (op) {
            .reply, .zero, .one => depth += 1,
            .negate, .first, .second => if (depth == 0) return error.InvalidTerm,
            .xor_bits, .both, .either => {
                if (depth < 2) return error.InvalidTerm;
                depth -= 1;
            },
        };
        if (depth != 1) return error.InvalidTerm;
    }

    pub fn binding(self: *const Term, promise: Promise) Error![32]u8 {
        try self.validate();
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("Praxis/Boolean/1");
        hash.update(&.{ @backingInt(promise.profile), promise.visible, self.len });
        for (self.code[0..self.len]) |op| hash.update(&.{@backingInt(op)});
        return hash.finalResult();
    }

    pub fn evaluate(self: *const Term, x: u2, y: u2, r: u1) Error!u1 {
        try self.validate();
        var stack: [max_ops]u1 = undefined;
        var n: usize = 0;
        for (self.code[0..self.len]) |op| switch (op) {
            .zero, .one, .reply => {
                stack[n] = switch (op) {
                    .zero => 0,
                    .one => 1,
                    else => r,
                };
                n += 1;
            },
            .first, .second => stack[n - 1] = apply(if (op == .first) x else y, stack[n - 1]),
            .negate => stack[n - 1] = ~stack[n - 1],
            .xor_bits, .both, .either => {
                n -= 1;
                const a = stack[n - 1];
                const b = stack[n];
                stack[n - 1] = switch (op) {
                    .both => a & b,
                    .either => a | b,
                    else => a ^ b,
                };
            },
        };
        return stack[0];
    }
};

pub fn apply(f: u2, r: u1) u1 {
    return @truncate(f >> ~r);
}

pub const Port = struct {
    demands: [4][4]u8,
    pub fn fits(self: *const Port, x: u8, y: u8, allowed: u8) bool {
        return x < 4 and y < 4 and allowed < 16 and self.demands[x][y] & ~allowed == 0;
    }
    pub fn bindFirst(self: *const Port, x: u8, allowed: u8) u8 {
        var menu: u8 = 0;
        for (0..4) |y| if (self.fits(x, @intCast(y), allowed)) {
            menu |= @as(u8, 1) << @intCast(y);
        };
        return menu;
    }
    pub fn bindSecond(self: *const Port, y: u8, allowed: u8) u8 {
        var menu: u8 = 0;
        for (0..4) |x| if (self.fits(@intCast(x), y, allowed)) {
            menu |= @as(u8, 1) << @intCast(x);
        };
        return menu;
    }
};

pub fn derive(term: Term) Error!Port {
    try term.validate();
    var stack: [max_ops]u32 = undefined;
    var n: usize = 0;
    var masks: [2][2]u32 = @splat(@splat(0));
    for (0..32) |i| {
        const b = @as(u32, 1) << @intCast(i);
        for ([_]u2{ @truncate(i >> 3), @truncate(i >> 1) }, 0..) |f, h| {
            if (apply(f, 0) != 0) masks[h][0] |= b;
            if (apply(f, 1) != 0) masks[h][1] |= b;
        }
    }
    for (term.code[0..term.len]) |op| switch (op) {
        .reply, .zero, .one => {
            stack[n] = switch (op) {
                .reply => 0xaaaaaaaa,
                .one => 0xffffffff,
                else => 0,
            };
            n += 1;
        },
        .first, .second => {
            const x = stack[n - 1];
            const m = masks[@intFromBool(op == .second)];
            stack[n - 1] = (~x & m[0]) | (x & m[1]);
        },
        .negate => stack[n - 1] = ~stack[n - 1],
        .both, .either, .xor_bits => {
            n -= 1;
            const a = stack[n - 1];
            const b = stack[n];
            stack[n - 1] = switch (op) {
                .both => a & b,
                .either => a | b,
                else => a ^ b,
            };
        },
    };
    var port: Port = undefined;
    for (0..16) |i| {
        const row = stack[0] >> @intCast(2 * i);
        const low = @as(u8, 1) << @intCast(row & 1);
        const high = @as(u8, 4) << @intCast((row >> 1) & 1);
        port.demands[i / 4][i % 4] = low | high;
    }
    return port;
}

pub fn Generator(comptime alphabet: usize) type {
    return struct {
        pub const Call = union(enum) { previous, consume: [alphabet]u8 };
        body: [2]Call,

        pub fn validate(self: @This()) error{InvalidGenerator}!void {
            var prior = false;
            for (self.body) |call| switch (call) {
                .previous => {
                    if (prior) return error.InvalidGenerator;
                    prior = true;
                },
                .consume => |mapping| for (mapping) |symbol| {
                    if (symbol >= alphabet) return error.InvalidGenerator;
                },
            };
            if (!prior) return error.InvalidGenerator;
        }
    };
}

pub const Scope = struct {
    handlers: [3]u2,
    target: enum { scoped, outer },
    show_receiver: bool,

    pub const Action = enum(u16) { keep, replace, perform_zero, perform_one };
    pub const State = enum(u2) {
        paused,
        kept,
        replaced,
        done,

        pub fn phase(self: State) u16 {
            return switch (self) {
                .paused => 3,
                .kept, .replaced => 4,
                .done => 5,
            };
        }
    };

    pub const Step = struct { state: State, output: u32 };

    pub fn advance(self: Scope, state: State, action: Action) Step {
        const refused = Step{ .state = state, .output = 0 };
        switch (action) {
            .keep, .replace => {
                if (state != .paused) return refused;
                return .{ .state = if (action == .keep) .kept else .replaced, .output = 1 };
            },
            .perform_zero, .perform_one => {
                if (state != .kept and state != .replaced) return refused;
                const receiver: u32 = switch (self.target) {
                    .scoped => @intFromBool(state == .replaced),
                    .outer => 2,
                };
                const bit = apply(self.handlers[receiver], @intFromBool(action == .perform_one));
                const tag = if (self.show_receiver) receiver * 2 else 0;
                return .{ .state = .done, .output = 2 + tag + bit };
            },
        }
    }

    pub fn binding(self: Scope) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("Praxis/Scope/1");
        hash.update(&.{
            self.handlers[0],
            self.handlers[1],
            self.handlers[2],
            @intFromBool(self.target == .outer),
            @intFromBool(self.show_receiver),
        });
        return hash.finalResult();
    }
};

pub const context = @import("context.zig");
pub const protocol = @import("protocol.zig");
