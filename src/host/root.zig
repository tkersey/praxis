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

pub const Handle = enum(u128) { _ };

var generation_mutex: std.atomic.Mutex = .unlocked;
var last_generation: u64 = 0;

fn issue() !u64 {
    while (!generation_mutex.tryLock()) std.atomic.spinLoopHint();
    defer generation_mutex.unlock();
    last_generation = try std.math.add(u64, last_generation, 1);
    return last_generation;
}

const State = struct {
    alloc: Allocator,
    plan: *const check.CheckedPlan,
    current: Checkpoint,
    preconditions: [2]?u64 = .{ null, null },
    mutex: std.atomic.Mutex = .unlocked,

    fn handle(self: *const State) Handle {
        const subject: u128 = @intFromPtr(self);
        return @fromBackingInt((subject << 64) | self.current.generation);
    }
};

pub const Session = opaque {
    const size = @sizeOf(State) + @alignOf(State) - 1;

    fn storage(self: *Session) *State {
        const bytes: [*]u8 = @ptrCast(self);
        const offset = std.mem.alignPointerOffset(bytes, @alignOf(State)).?;
        return @ptrCast(@alignCast(bytes + offset));
    }

    fn acquire(self: *Session, handle: Handle) !*State {
        const state = self.storage();
        if (!state.mutex.tryLock()) return error.Busy;
        errdefer state.mutex.unlock();
        if (state.handle() != handle) return error.NotOwner;
        return state;
    }

    pub fn view(self: *Session, handle: Handle) !d.State {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        return run.view(state.plan, try run.restore(state.plan, &state.current.bytes));
    }

    pub fn checkpoint(self: *Session, handle: Handle) !Checkpoint {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        return state.current;
    }

    pub fn transfer(self: *Session, handle: Handle, saved: Checkpoint) !Handle {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        if (!std.meta.eql(saved, state.current)) return error.StaleCheckpoint;
        state.current.generation = try issue();
        return state.handle();
    }

    pub fn submit(self: *Session, handle: Handle, request: Request) !Result {
        const state = try self.acquire(handle);
        defer state.mutex.unlock();
        const plan = state.plan;
        const cut = try run.restore(plan, &state.current.bytes);
        const phase = (try run.view(plan, cut)).sort;
        const key = request.action.key();
        const retry = if (key) |k| phase > k else false;
        if (retry) {
            if (state.preconditions[key.?] != request.if_revision) {
                return .{ .output = 3, .status = .rejected };
            }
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
        const state = self.storage();
        state.alloc.free(@as([*]u8, @ptrCast(self))[0..size]);
    }
};

pub const Started = struct {
    session: *Session,
    handle: Handle,
};

pub fn start(alloc: Allocator, plan: *const check.CheckedPlan, entry: run.Entry) !Started {
    const cut = try run.enter(plan, entry);
    if ((try run.view(plan, cut)).sort != 0) return error.NotEntry;
    const bytes = try alloc.alloc(u8, Session.size);
    errdefer alloc.free(bytes);
    const session: *Session = @ptrCast(bytes.ptr);
    const state = session.storage();
    state.* = .{
        .alloc = alloc,
        .plan = plan,
        .current = .{ .generation = try issue(), .revision = 0, .bytes = undefined },
    };
    _ = try run.freeze(plan, cut, &state.current.bytes);
    return .{ .session = session, .handle = state.handle() };
}
