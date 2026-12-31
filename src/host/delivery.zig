const std = @import("std");
const check = @import("check");
const run = @import("run").context;
const Dialog = run.Dialog;
const issue = @import("generation.zig").issue;
const Phase = enum { private, offered, possible, acquired, projected, returned, failed };
const Subject = enum(u64) { _ };
const Owner = enum(u64) { _ };

pub const Ticket = struct {
    subject: Subject,
    owner: Owner,
    runtime: check.Identity,
    revision: u64,
    epoch: u64,
    phase: Phase,
};

pub const View = struct {
    ticket: Ticket,
    event: Dialog.Progress,
};

pub const Attempt = struct {
    offer: Ticket,
    request: Dialog.Request,
};

const Capture = struct {
    attempt: Attempt,
    raw: u8,
};

const Receipt = struct {
    attempt: Attempt,
    raw: u8,
    revision: u64,
    disposition: enum { applied, rejected },
};

pub const Application = struct {
    receipt: Receipt,
    replayed: bool,
};

const Status = union(Phase) {
    private,
    offered: Dialog.Request,
    possible: Attempt,
    acquired: Capture,
    projected: Capture,
    returned: bool,
    failed,

    fn pending(self: *const Status) ?Attempt {
        return switch (self.*) {
            .possible => |a| a,
            .acquired, .projected => |c| c.attempt,
            else => null,
        };
    }
};

pub const Active = struct {
    guest: *Dialog,
    subject: Subject,
    owner: Owner,
    runtime: check.Identity,
    revision: u64 = 0,
    epoch: u64 = 0,
    status: Status = .private,
    last: ?Receipt = null,
    transferred: ?View = null,

    pub fn start(
        alloc: std.mem.Allocator,
        program: *const check.context.CheckedProgram,
        input: bool,
        names: []const Dialog.Name,
        capacity: run.Capacity,
    ) !Active {
        const runtime = program.runtime() orelse return error.NoRuntime;
        for (0..program.imports()) |i| {
            if (program.replyKind(i).? != .bit) return error.Unsupported;
        }
        for (0..program.blockCount()) |i| {
            for (program.blockRef(i).?.body) |op| {
                if (op == .request and op.request.nested != null) return error.Unsupported;
                if (op == .observe) return error.Unsupported;
            }
        }
        const guest = try Dialog.startLinear(alloc, program, input, names, capacity);
        errdefer guest.deinit();
        const issuer = try issue();
        return .{
            .guest = guest,
            .subject = @fromBackingInt(issuer),
            .owner = @fromBackingInt(issuer),
            .runtime = runtime.identity,
        };
    }

    fn ticket(self: *const Active) Ticket {
        return .{
            .subject = self.subject,
            .owner = self.owner,
            .runtime = self.runtime,
            .revision = self.revision,
            .epoch = self.epoch,
            .phase = self.status,
        };
    }

    pub fn view(self: *const Active) View {
        const event: Dialog.Progress = switch (self.status) {
            .private, .failed => .paused,
            .returned => |answer| .{ .returned = answer },
            .offered => |request| .{ .request = request },
            else => .{ .request = self.status.pending().?.request },
        };
        return .{ .ticket = self.ticket(), .event = event };
    }

    pub fn match(self: *const Active, expected: Ticket) !void {
        if (!std.meta.eql(self.ticket(), expected)) return error.StaleTicket;
    }

    pub fn settled(self: *const Active) bool {
        return self.status.pending() == null;
    }

    pub fn transfer(self: *Active, expected: Ticket) !View {
        try self.match(expected);
        if (self.status != .offered and self.status != .returned) return error.Unsettled;
        const next = try issue();
        self.transferred = self.view();
        self.owner = @fromBackingInt(next);
        return self.view();
    }

    pub fn transferReceipt(self: *const Active, before: Ticket) !View {
        var result = self.transferred orelse return error.StaleTicket;
        if (!std.meta.eql(result.ticket, before)) return error.StaleTicket;
        result.ticket.owner = self.owner;
        return result;
    }

    pub fn pump(self: *Active, fuel: *usize) !View {
        if (self.status != .private) return error.NotPrivate;
        if (fuel.* == 0) return self.view();
        const limit = std.math.maxInt(u64);
        const offered: usize = @intCast(@min(fuel.*, limit - self.epoch));
        if (offered == 0 or self.revision == limit) return error.CounterExhausted;
        var left = offered;
        const result = self.guest.pump(&left);
        const used = offered - left;
        fuel.* -= used;
        self.epoch += used;
        const event = result catch |err| {
            self.status = .failed;
            return err;
        };
        self.status = switch (event) {
            .paused => return self.view(),
            .request => |request| .{ .offered = request },
            .returned => |answer| .{ .returned = answer },
        };
        self.revision += 1;
        return self.view();
    }

    pub fn dispatch(self: *Active, expected: Ticket) !Attempt {
        try self.match(expected);
        if (self.status != .offered) return error.NotOffered;
        const limit = std.math.maxInt(u64);
        if (self.epoch > limit - 2 or self.revision == limit) return error.CounterExhausted;
        const attempt = Attempt{ .offer = expected, .request = self.status.offered };
        self.status = .{ .possible = attempt };
        return attempt;
    }

    fn accepted(self: *const Active, attempt: Attempt) !?Receipt {
        if (self.last) |receipt| {
            if (receipt.attempt.request.occurrence == attempt.request.occurrence) {
                if (!std.meta.eql(receipt.attempt, attempt)) return error.Conflict;
                return receipt;
            }
            if (attempt.offer.subject == self.subject and attempt.offer.revision < receipt.revision)
                return error.Expired;
        }
        const pending = self.status.pending() orelse return error.NotPending;
        if (!std.meta.eql(pending, attempt)) return error.WrongAttempt;
        return null;
    }

    pub fn capture(self: *Active, attempt: Attempt, raw: u8) !void {
        if (try self.accepted(attempt)) |receipt| {
            if (receipt.raw != raw) return error.Conflict;
            return;
        }
        switch (self.status) {
            .possible => self.status = .{ .acquired = .{ .attempt = attempt, .raw = raw } },
            .acquired, .projected => |c| if (c.raw != raw) return error.Conflict,
            else => unreachable,
        }
    }

    pub fn apply(self: *Active, attempt: Attempt, fuel: *usize) !Application {
        if (try self.accepted(attempt)) |receipt| {
            return .{ .receipt = receipt, .replayed = true };
        }
        if (self.status == .possible) return error.NoCapture;
        if (self.status == .acquired) {
            if (fuel.* == 0) return error.Exhausted;
            fuel.* -= 1;
            self.epoch += 1;
            const captured = self.status.acquired;
            if (captured.raw > 1) return self.finish(captured, .rejected);
            self.status = .{ .projected = captured };
        }
        const projected = self.status.projected;
        if (!try self.guest.reply(attempt.request, projected.raw == 1, fuel))
            return error.Exhausted;
        self.epoch += 1;
        return self.finish(projected, .applied);
    }

    fn finish(
        self: *Active,
        c: Capture,
        disposition: @FieldType(Receipt, "disposition"),
    ) Application {
        self.revision += 1;
        self.status = if (disposition == .applied) .private else .failed;
        const receipt = Receipt{
            .attempt = c.attempt,
            .raw = c.raw,
            .revision = self.revision,
            .disposition = disposition,
        };
        self.last = receipt;
        return .{ .receipt = receipt, .replayed = false };
    }
};
