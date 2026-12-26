const std = @import("std");
const check = @import("check");
const run = @import("run");
const d = @import("praxis_data");
const Allocator = std.mem.Allocator;

pub const Action = union(enum) {
    activate: u2,
    reply: u1,
    stale: u2,
    remove: u2,
    add: u2,

    fn code(self: Action) u16 {
        return switch (self) {
            .activate => |y| y,
            .reply => |r| 4 + @as(u16, r),
            .stale => |y| 6 + @as(u16, y),
            .remove => |atom| 10 + @as(u16, atom),
            .add => |atom| 14 + @as(u16, atom),
        };
    }

    fn key(self: Action) ?u1 {
        return switch (self) {
            .activate => 0,
            .reply => 1,
            else => null,
        };
    }
};

pub const Request = struct {
    action: Action,
    if_revision: ?u64 = null,
};

pub const Result = struct {
    output: u32,
    status: enum { committed, replayed, rejected },
};

pub const Checkpoint = struct {
    generation: u64,
    revision: u64,
    bytes: [run.cut_size]u8,
};

pub const Handle = opaque {};
const Token = struct {
    previous: ?*Token,
};

var generations: u64 = 0;

fn issue() !u64 {
    var current = @atomicLoad(u64, &generations, .monotonic);
    while (true) {
        const next = try std.math.add(u64, current, 1);
        current = @cmpxchgWeak(u64, &generations, current, next, .monotonic, .monotonic) orelse return next;
    }
}

const State = struct {
    alloc: Allocator,
    plan: *const check.CheckedPlan,
    current: Checkpoint,
    token: *Token,
    preconditions: [2]?u64 = .{ null, null },
    mutex: std.atomic.Mutex = .unlocked,

    fn handle(self: *const State) *const Handle {
        return @ptrCast(self.token);
    }
};

pub const Session = opaque {
    fn acquire(self: *Session, handle: *const Handle) !*State {
        const state: *State = @ptrCast(@alignCast(self));
        if (!state.mutex.tryLock()) return error.Busy;
        errdefer state.mutex.unlock();
        if (state.handle() != handle) return error.NotOwner;
        return state;
    }

    pub fn view(self: *Session, handle: *const Handle) !d.State {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        return run.view(state.plan, try run.restore(state.plan, &state.current.bytes));
    }

    pub fn checkpoint(self: *Session, handle: *const Handle) !Checkpoint {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        return state.current;
    }

    pub fn transfer(self: *Session, handle: *const Handle, saved: Checkpoint) !*const Handle {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        if (!std.meta.eql(saved, state.current)) return error.StaleCheckpoint;
        const token = try state.alloc.create(Token);
        errdefer state.alloc.destroy(token);
        const generation = try issue();
        token.* = .{ .previous = state.token };
        state.token = token;
        state.current.generation = generation;
        return state.handle();
    }

    pub fn submit(self: *Session, handle: *const Handle, request: Request) !Result {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        const plan = state.plan;
        const cut = try run.restore(plan, &state.current.bytes);
        const phase = (try run.view(plan, cut)).sort;
        const key = request.action.key();
        const retry = if (key) |k| phase > k else false;
        if (retry) {
            if (state.preconditions[key.?] != request.if_revision) return .{ .output = 3, .status = .rejected };
        } else if (request.if_revision) |expected| {
            if (expected != state.current.revision) return error.StaleRevision;
        }

        const next = try run.step(plan, cut, request.action.code());
        const output = next.output;
        const accepted = switch (request.action) {
            .activate => output == 1,
            .reply => output >= 6 and output <= 11,
            .stale => false,
            .remove, .add => output == 5,
        };
        if (!accepted or retry) {
            if (next.cut.class != cut.class) return error.InvalidProtocol;
            return .{ .output = output, .status = if (accepted) .replayed else .rejected };
        }

        const target = (try run.view(plan, next.cut)).sort;
        if (key) |k| {
            if (phase != k or target != phase + 1) return error.InvalidProtocol;
        } else if (phase != 0 or target != 0) return error.InvalidProtocol;
        var pending = state.current;
        pending.revision = try std.math.add(u64, pending.revision, 1);
        _ = try run.freeze(plan, next.cut, &pending.bytes);
        if (key) |k| state.preconditions[k] = request.if_revision;
        state.current = pending;
        return .{ .output = output, .status = .committed };
    }

    pub fn deinit(self: *Session) void {
        const state: *State = @ptrCast(@alignCast(self));
        var cursor: ?*Token = state.token;
        while (cursor) |token| {
            cursor = token.previous;
            state.alloc.destroy(token);
        }
        state.alloc.destroy(state);
    }
};

pub const Started = struct {
    session: *Session,
    handle: *const Handle,
};

pub fn start(alloc: Allocator, plan: *const check.CheckedPlan, entry: run.Entry) !Started {
    const cut = try run.enter(plan, entry);
    if ((try run.view(plan, cut)).sort != 0) return error.NotEntry;
    const state = try alloc.create(State);
    errdefer alloc.destroy(state);
    const token = try alloc.create(Token);
    errdefer alloc.destroy(token);
    token.* = .{ .previous = null };
    state.* = .{
        .alloc = alloc,
        .plan = plan,
        .current = .{ .generation = try issue(), .revision = 0, .bytes = undefined },
        .token = token,
    };
    _ = try run.freeze(plan, cut, &state.current.bytes);
    return .{ .session = @ptrCast(state), .handle = state.handle() };
}
