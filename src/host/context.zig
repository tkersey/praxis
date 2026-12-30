const std = @import("std");
const Dialog = @import("run").context.Dialog;
const issue = @import("generation.zig").issue;

pub const Handle = enum(u128) { _ };

pub const Receipt = struct {
    issuer: u64,
    generation: u64,
    terminal: Dialog.Terminal,
};

pub const Resident = struct {
    mutex: std.atomic.Mutex = .unlocked,
    initialized: bool = false,
    storage: [@sizeOf(Receipt)]u8 align(@alignOf(Receipt)) = undefined,

    fn state(self: *Resident) *Receipt {
        return @ptrCast(&self.storage);
    }

    fn handle(self: *const Resident, issuer: u64) Handle {
        const subject: u128 = @intFromPtr(self);
        return @fromBackingInt((subject << 64) | issuer);
    }

    pub fn openTerminal(self: *Resident, guest: *const Dialog) !Started {
        const cut = try guest.terminal();
        if (!self.mutex.tryLock()) return error.Busy;
        defer self.mutex.unlock();
        const issuer = try issue();
        const receipt = Receipt{ .issuer = issuer, .generation = 0, .terminal = cut };
        self.state().* = receipt;
        self.initialized = true;
        return .{ .session = @ptrCast(self), .handle = self.handle(issuer), .receipt = receipt };
    }
};

pub const Started = struct {
    session: *Session,
    handle: Handle,
    receipt: Receipt,
};

pub const Session = opaque {
    fn acquire(self: *Session, handle: Handle, receipt: Receipt) !*Resident {
        const resident: *Resident = @ptrCast(@alignCast(self));
        if (!resident.mutex.tryLock()) return error.Busy;
        errdefer resident.mutex.unlock();
        if (!resident.initialized) return error.NotOwner;
        const current = resident.state().*;
        if (resident.handle(current.issuer) != handle) return error.NotOwner;
        if (!std.meta.eql(receipt, current)) return error.StaleReceipt;
        return resident;
    }

    pub fn observe(self: *Session, handle: Handle, receipt: Receipt) !Dialog.Terminal {
        const resident = try self.acquire(handle, receipt);
        defer resident.mutex.unlock();
        return resident.state().terminal;
    }

    pub fn reobserve(self: *Session, handle: Handle, receipt: Receipt, quantum: u64) !Receipt {
        const resident = try self.acquire(handle, receipt);
        defer resident.mutex.unlock();
        if (quantum != 0) return error.Finished;
        const current = resident.state();
        current.generation = try std.math.add(u64, current.generation, 1);
        return current.*;
    }
};
