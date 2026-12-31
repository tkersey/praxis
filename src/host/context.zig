const std = @import("std");
const Limits = @import("praxis_data").DerivationLimits;
const Dialog = @import("run").context.Dialog;
const issue = @import("generation.zig").issue;
const delivery = @import("delivery.zig");
pub const Ticket = delivery.Ticket;
pub const View = delivery.View;
pub const Attempt = delivery.Attempt;
pub const Application = delivery.Application;

pub const Handle = enum(u128) { _ };

pub const Receipt = struct {
    issuer: u64,
    generation: u64,
    terminal: Dialog.Terminal,
};

const State = union(enum) {
    terminal: Receipt,
    active: delivery.Active,

    fn owner(self: *const State) u64 {
        return switch (self.*) {
            .terminal => |receipt| receipt.issuer,
            .active => |*job| @backingInt(job.owner),
        };
    }
};

pub const Resident = struct {
    mutex: std.atomic.Mutex = .unlocked,
    initialized: bool = false,
    busy: bool = false,
    storage: [@sizeOf(State)]u8 align(@alignOf(State)) = undefined,

    fn state(self: *Resident) *State {
        return @ptrCast(&self.storage);
    }

    fn handle(self: *Resident) Handle {
        const subject: u128 = @intFromPtr(self);
        return @fromBackingInt((subject << 64) | self.state().owner());
    }

    fn enter(self: *Resident) !void {
        if (!self.mutex.tryLock()) return error.Busy;
        errdefer self.mutex.unlock();
        if (self.busy) return error.Busy;
    }

    fn available(self: *Resident) !void {
        try self.enter();
        errdefer self.mutex.unlock();
        if (self.initialized and self.state().* == .active) return error.Busy;
    }

    fn prepare(self: *Resident) void {
        self.busy = true;
        self.mutex.unlock();
    }

    fn reacquire(self: *Resident) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        std.debug.assert(self.busy);
        self.busy = false;
    }

    pub fn openDialog(
        self: *Resident,
        alloc: std.mem.Allocator,
        program: *const @import("check").context.CheckedProgram,
        input: bool,
        names: []const Dialog.Name,
        capacity: @import("run").context.Capacity,
    ) !Opened {
        try self.available();
        self.prepare();
        const result = delivery.Active.start(alloc, program, input, names, capacity);
        self.reacquire();
        defer self.mutex.unlock();
        const job = try result;
        self.state().* = .{ .active = job };
        self.initialized = true;
        return .{ .session = @ptrCast(self), .handle = self.handle(), .view = job.view() };
    }

    pub fn openTerminal(self: *Resident, guest: *const Dialog) !Started {
        const cut = try guest.terminal();
        try self.available();
        defer self.mutex.unlock();
        const receipt = Receipt{ .issuer = try issue(), .generation = 0, .terminal = cut };
        self.state().* = .{ .terminal = receipt };
        self.initialized = true;
        return .{ .session = @ptrCast(self), .handle = self.handle(), .receipt = receipt };
    }
};

pub const Started = struct {
    session: *Session,
    handle: Handle,
    receipt: Receipt,
};

pub const Opened = struct {
    session: *Session,
    handle: Handle,
    view: View,
};

pub const Session = opaque {
    pub const ObserveError = error{ Busy, NotOwner, StaleReceipt };
    pub const ReobserveError = ObserveError || error{ Finished, Overflow };

    fn lock(self: *Session, handle: Handle) !*Resident {
        const resident: *Resident = @ptrCast(@alignCast(self));
        try resident.enter();
        errdefer resident.mutex.unlock();
        if (!resident.initialized or resident.handle() != handle) return error.NotOwner;
        return resident;
    }

    fn acquire(self: *Session, handle: Handle, receipt: Receipt) !*Resident {
        const resident = try self.lock(handle);
        errdefer resident.mutex.unlock();
        const current = resident.state();
        if (current.* != .terminal or !std.meta.eql(receipt, current.terminal))
            return error.StaleReceipt;
        return resident;
    }

    pub fn observe(self: *Session, handle: Handle, receipt: Receipt) ObserveError!Dialog.Terminal {
        const resident = try self.acquire(handle, receipt);
        defer resident.mutex.unlock();
        return resident.state().terminal.terminal;
    }

    pub fn reobserve(
        self: *Session,
        handle: Handle,
        receipt: Receipt,
        quantum: u64,
    ) ReobserveError!Receipt {
        const resident = try self.acquire(handle, receipt);
        defer resident.mutex.unlock();
        if (quantum != 0) return error.Finished;
        const current = &resident.state().terminal;
        current.generation = try std.math.add(u64, current.generation, 1);
        return current.*;
    }

    fn active(self: *Session, handle: Handle) !*Resident {
        const resident = try self.lock(handle);
        errdefer resident.mutex.unlock();
        if (resident.state().* != .active) return error.Finished;
        return resident;
    }

    pub fn view(self: *Session, handle: Handle) !View {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        return resident.state().active.view();
    }

    pub fn pump(self: *Session, handle: Handle, ticket: Ticket, fuel: *usize) !View {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        const job = &resident.state().active;
        try job.match(ticket);
        var next = job.*;
        resident.prepare();
        const result = next.pump(fuel);
        resident.reacquire();
        std.debug.assert(std.meta.eql(job.view().ticket, ticket));
        job.* = next;
        return result;
    }

    pub fn dispatch(self: *Session, handle: Handle, ticket: Ticket) !Attempt {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        return resident.state().active.dispatch(ticket);
    }

    pub fn capture(self: *Session, handle: Handle, attempt: Attempt, raw: u8) !void {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        try resident.state().active.capture(attempt, raw);
    }

    pub fn apply(self: *Session, handle: Handle, attempt: Attempt, fuel: *usize) !Application {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        return resident.state().active.apply(attempt, fuel);
    }

    pub fn transfer(self: *Session, handle: Handle, ticket: Ticket) !Opened {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        const moved = try resident.state().active.transfer(ticket);
        return .{ .session = self, .handle = resident.handle(), .view = moved };
    }

    pub fn transferReceipt(self: *Session, handle: Handle, before: Ticket) !View {
        const resident = try self.active(handle);
        defer resident.mutex.unlock();
        return resident.state().active.transferReceipt(before);
    }

    pub fn close(self: *Session, handle: Handle) !void {
        const resident = try self.active(handle);
        const job = &resident.state().active;
        defer resident.mutex.unlock();
        if (!job.settled()) return error.Unsettled;
        const guest = job.guest;
        resident.initialized = false;
        resident.prepare();
        guest.deinit();
        resident.reacquire();
    }
};

pub const Scope = struct {
    subject: Dialog.Occurrence,
    revision: u64,
    right: u64,
    old: u64,
};

pub const Permit = struct {
    scope: Scope,
    grant: u64,
    retention: enum { optional, guaranteed },
};

const Entry = struct {
    permit: Permit,
    label: u32,
    phase: enum { staged, held, withdrawn } = .staged,
};

pub const Slot = struct {
    mutex: std.atomic.Mutex = .unlocked,
    initialized: bool = false,
    storage: [@sizeOf(Entry)]u8 align(@alignOf(Entry)) = undefined,

    fn state(self: *Slot) *Entry {
        return @ptrCast(&self.storage);
    }

    const Retention = @FieldType(Permit, "retention");
    pub const StageError = error{ Busy, Occupied, Overflow };

    fn lockVacant(self: *Slot) !void {
        if (!self.mutex.tryLock()) return error.Busy;
        errdefer self.mutex.unlock();
        if (self.initialized and self.state().phase != .withdrawn) return error.Occupied;
    }

    fn publish(self: *Slot, scope: Scope, retention: Retention, label: u32) !Reservation {
        const permit = Permit{
            .scope = scope,
            .grant = try issue(),
            .retention = retention,
        };
        self.state().* = .{ .permit = permit, .label = label };
        self.initialized = true;
        return .{ .owner = @ptrCast(self), .permit = permit };
    }

    pub fn stage(
        self: *Slot,
        scope: Scope,
        retention: Retention,
        label: u32,
    ) StageError!Reservation {
        try self.lockVacant();
        defer self.mutex.unlock();
        return self.publish(scope, retention, label);
    }

    pub fn stageWithin(
        self: *Slot,
        scope: Scope,
        retention: Retention,
        label: u32,
        limits: *Limits,
    ) (StageError || error{Exhausted})!Reservation {
        try self.lockVacant();
        defer self.mutex.unlock();
        try limits.charge(0);
        return self.publish(scope, retention, label);
    }
};

pub const Reservation = struct {
    owner: *Custodian,
    permit: Permit,
};

pub const Custodian = opaque {
    fn acquire(self: *Custodian, permit: Permit, expected: ?Scope) !*Slot {
        const slot: *Slot = @ptrCast(@alignCast(self));
        if (!slot.mutex.tryLock()) return error.Busy;
        errdefer slot.mutex.unlock();
        if (!slot.initialized or !std.meta.eql(permit, slot.state().permit))
            return error.WrongPermit;
        if (slot.state().phase == .withdrawn) return error.Withdrawn;
        if (expected) |scope| {
            if (!std.meta.eql(scope, permit.scope)) return error.WrongScope;
        }
        return slot;
    }

    pub fn commit(self: *Custodian, permit: Permit, expected: Scope) !void {
        const slot = try self.acquire(permit, expected);
        defer slot.mutex.unlock();
        slot.state().phase = .held;
    }

    pub fn withdraw(self: *Custodian, permit: Permit) !void {
        const slot = try self.acquire(permit, null);
        defer slot.mutex.unlock();
        const entry = slot.state();
        if (entry.phase == .held and permit.retention == .guaranteed) return error.Required;
        entry.label = 0;
        entry.phase = .withdrawn;
    }

    pub fn obtain(self: *Custodian, permit: Permit, expected: Scope) !u32 {
        const slot = try self.acquire(permit, expected);
        defer slot.mutex.unlock();
        if (slot.state().phase != .held) return error.NotCommitted;
        return slot.state().label;
    }
};
