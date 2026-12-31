const std = @import("std");
const guest = @import("guest.zig");
const Dialog = guest.Dialog;
const Program = @import("check").context.CheckedProgram;
const Capacity = guest.Capacity;

pub const Protected = opaque {
    pub const Exit = union(enum(u8)) {
        returned: bool,
        failed: u8,
        cancelled: u8,
        disposed,
        cleanup_failed: u8,

        fn code(self: Exit) u8 {
            return switch (self) {
                .returned => |bit| @intFromBool(bit),
                .disposed => 0,
                .failed, .cancelled, .cleanup_failed => |v| v,
            };
        }
    };

    pub const Duty = struct { block: usize, resource: u8 };
    pub const Operation = struct { owner: usize, duty: usize, instruction: usize };
    pub const CleanupRequest = struct { operation: Operation, binding: Dialog.Request };
    pub const Acquired = struct { operation: Operation, reply: Dialog.Reply };
    pub const Cancellation = struct { remaining: usize, reason: u8 };
    pub const Status = struct {
        root: ?Exit,
        primary: ?Exit,
        remaining: usize,
        secondary: []const u8,
        cancellations: []const Cancellation,
    };
    pub const Event = union(enum) {
        paused,
        request: Dialog.Request,
        observed: Dialog.Observation,
        performed: Dialog.Receipt,
        settled,
    };

    const State = struct {
        run: *guest.Run,
        stack: []Duty,
        root: ?Exit = null,
        cleaning: bool = false,
        failures: []u8,
        failed: usize = 0,
        log: []Cancellation,
        recorded: usize = 0,

        fn settled(s: *const State) bool {
            return s.root != null and s.stack.len == 0;
        }

        fn primary(s: *const State) ?Exit {
            const root = s.root orelse return null;
            if (root == .returned and s.failed > 0) return .{ .cleanup_failed = s.failures[0] };
            return root;
        }

        fn unwind(s: *State, exit: Exit) void {
            std.debug.assert(s.root == null);
            s.run.ordinal = 0;
            s.root = exit;
        }

        fn finish(s: *State, success: bool) void {
            std.debug.assert(s.cleaning and s.stack.len != 0);
            if (!success) {
                s.failures[s.failed] = s.stack[s.stack.len - 1].resource;
                s.failed += 1;
            }
            s.stack.len -= 1;
            s.cleaning = false;
        }
    };

    fn requests(program: *const Program, duty: Duty, capacity: Capacity) !u64 {
        const block = program.blockRef(duty.block) orelse return error.InvalidCleanup;
        if (block.capture == null or block.capture.? != .byte or block.branch != null)
            return error.InvalidCleanup;
        const sig = program.signature(block.signature).?;
        if (sig.input != .record or sig.output != .bit or sig.performs)
            return error.InvalidCleanup;
        const reason = program.product(sig.input.record).?;
        if (reason.left != .byte or reason.right != .byte) return error.InvalidCleanup;
        if (capacity.records == 0 or block.first() + block.body.len > capacity.values)
            return error.NoSpace;
        var count: u64 = 0;
        var available = capacity.records - 1;
        for (block.body) |op| switch (op) {
            .literal, .byte, .add_bytes, .bit_at, .copy, .negate, .both, .xor_bits => {},
            .project, .observe, .require_true => {},
            .pair => {
                if (available == 0) return error.NoSpace;
                available -= 1;
            },
            .request => |q| {
                count += 1;
                if (q.computation != null or q.nested != null or q.repeatable or
                    program.replyKind(q.site).? == .names) return error.InvalidCleanup;
            },
            else => return error.InvalidCleanup,
        };
        return count;
    }

    pub fn start(
        alloc: std.mem.Allocator,
        program: *const Program,
        input: bool,
        names: []const Dialog.Name,
        duties: []const Duty,
        cancellation_capacity: usize,
        capacity: Capacity,
    ) !*Protected {
        var reserved: u64 = cancellation_capacity;
        for (duties) |duty| {
            const count = try requests(program, duty, capacity);
            reserved = try std.math.add(u64, reserved, count);
        }
        if (reserved == std.math.maxInt(u64)) return error.NoSpace;
        for (0..program.blockCount()) |i| {
            for (program.blockRef(i).?.body) |op| {
                if (op == .request and op.request.nested != null) return error.NestedRequest;
            }
        }
        var owner: []State = undefined;
        var stack: []Duty = undefined;
        var log: []Cancellation = undefined;
        var failures: []u8 = undefined;
        const scratch = .{
            .{ &owner, 1 },
            .{ &stack, duties.len },
            .{ &log, cancellation_capacity },
            .{ &failures, duties.len },
        };
        const run = try guest.Run.create(
            alloc,
            program,
            program.entry(),
            input,
            .{ .linear = names },
            capacity,
            scratch,
        );
        run.ordinal = reserved;
        @memcpy(stack, duties);
        owner[0] = .{ .run = run, .stack = stack, .log = log, .failures = failures };
        return @ptrCast(&owner[0]);
    }

    fn state(self: *Protected) *State {
        return @ptrCast(@alignCast(self));
    }

    pub fn status(self: *Protected) Status {
        const s = self.state();
        const primary = s.primary();
        const promoted = primary != null and primary.? == .cleanup_failed;
        return .{
            .root = s.root,
            .primary = primary,
            .remaining = s.stack.len,
            .secondary = s.failures[@intFromBool(promoted)..s.failed],
            .cancellations = s.log[0..s.recorded],
        };
    }

    pub fn pump(self: *Protected, fuel: *usize) !Event {
        const s = self.state();
        while (!s.settled()) {
            if (s.root != null and !s.cleaning) {
                if (fuel.* == 0) return .paused;
                fuel.* -= 1;
                const duty = s.stack[s.stack.len - 1];
                const exit = s.primary().?;
                const tag = @backingInt(std.meta.activeTag(exit));
                s.run.cleanup(duty.block, duty.resource, tag, exit.code());
                s.cleaning = true;
            }
            const event = s.run.advance(fuel, true) catch |err| switch (err) {
                error.RequirementFailed, error.ByteOverflow => {
                    if (s.cleaning) {
                        s.finish(false);
                    } else {
                        s.unwind(.{ .failed = if (err == error.RequirementFailed) 1 else 2 });
                    }
                    continue;
                },
                else => |other| return other,
            };
            switch (event) {
                .paused => return .paused,
                .request => |q| return .{ .request = q },
                .observed => |v| return .{ .observed = v },
                .performed => |r| return .{ .performed = r },
                .returned => |bit| {
                    if (s.cleaning) s.finish(bit) else s.unwind(.{ .returned = bit });
                },
            }
        }
        return .settled;
    }

    pub fn cancel(self: *Protected, reason: u8) !void {
        const s = self.state();
        if (s.root == null) return s.unwind(.{ .cancelled = reason });
        if (s.settled()) return error.Settled;
        if (s.recorded == s.log.len) return error.LogFull;
        if (s.cleaning) try s.run.rebind();
        s.log[s.recorded] = .{ .remaining = s.stack.len, .reason = reason };
        s.recorded += 1;
    }

    pub fn dispose(self: *Protected) !void {
        const s = self.state();
        if (s.root != null) return error.AlreadyExiting;
        s.unwind(.disposed);
    }

    pub fn respond(self: *Protected, q: Dialog.Request, reply: Dialog.Reply, fuel: *usize) !bool {
        const s = self.state();
        if (s.root != null and !s.cleaning) return error.NotWaiting;
        const dialog: *Dialog = @ptrCast(s.run);
        return dialog.respond(q, reply, fuel);
    }

    pub fn pendingCleanup(self: *Protected) ?CleanupRequest {
        const s = self.state();
        if (!s.cleaning or s.run.phase != .waiting) return null;
        std.debug.assert(s.run.depth == 1 and s.stack.len > 0);
        return .{
            .operation = .{
                .owner = @backingInt(s.run.generation),
                .duty = s.stack.len,
                .instruction = s.run.frames[0].pc,
            },
            .binding = s.run.phase.waiting,
        };
    }

    pub fn respondAcquired(
        self: *Protected,
        binding: Dialog.Request,
        acquired: Acquired,
        fuel: *usize,
    ) !bool {
        const pending = self.pendingCleanup() orelse return error.NotWaiting;
        if (!std.meta.eql(pending.operation, acquired.operation)) return error.WrongOperation;
        return self.respond(binding, acquired.reply, fuel);
    }

    pub fn deinit(self: *Protected) !void {
        const s = self.state();
        if (!s.settled()) return error.Unsettled;
        s.run.destroy();
    }
};
