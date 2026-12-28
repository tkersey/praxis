const std = @import("std");
const law = @import("law");
const l = @import("root.zig");
pub const Source = @import("source.zig").Source;
const Port = [21]u8;
const Image = [28]u8;
const Assignment = @import("assignment.zig");

fn encode(relation: law.Port, allowed: u4) Port {
    return "PXP1".* ++ [_]u8{allowed} ++ @as([16]u8, @bitCast(relation.demands));
}

pub fn port(term: l.Term, allowed: u4) !Port {
    return encode(try law.derive(term), allowed);
}

fn readPort(bytes: []const u8) !law.Port {
    if (bytes.len != 21 or !std.mem.eql(u8, bytes[0..4], "PXP1") or bytes[4] > 15)
        return error.InvalidRecord;
    for (bytes[5..]) |mask| switch (mask) {
        5, 6, 9, 10 => {},
        else => return error.InvalidRecord,
    };
    return .{ .demands = @bitCast(bytes[5..21].*) };
}

pub const Nominal = opaque {};
pub const Hole = opaque {};

const Record = struct {
    owner: *const Linker,
    shared: ?*const Nominal,
    relation: law.Port,
    allowed: u4,
    assignment: Assignment = .{},

    fn status(self: *const Record) !l.Status {
        return self.assignment.status(&self.relation, self.allowed);
    }
};

pub const Linker = struct {
    arena: std.heap.ArenaAllocator,

    pub fn init(alloc: std.mem.Allocator) Linker {
        return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    }

    pub fn deinit(self: *Linker) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn install(self: *Linker, record: Record) !*Instance {
        if (record.shared) |name| {
            const defining: *const Record = @ptrCast(@alignCast(name));
            if (defining.owner != self) return error.WrongNominal;
        }
        const stored = try self.arena.allocator().create(Record);
        stored.* = record;
        return @ptrCast(stored);
    }

    pub fn open(self: *Linker, bytes: []const u8, shared: ?*const Nominal) !*Instance {
        const relation = try readPort(bytes);
        return self.install(.{
            .owner = self,
            .shared = shared,
            .relation = relation,
            .allowed = @intCast(bytes[4]),
        });
    }

    pub fn restore(
        self: *Linker,
        expected: []const u8,
        saved: []const u8,
        shared: ?*const Nominal,
    ) !*Instance {
        if (saved.len != 28 or !std.mem.eql(u8, saved[0..4], "PXL1")) return error.InvalidRecord;
        const assignment = try Assignment.decode(saved[25..28].*);
        const relation = try readPort(saved[4..25]);
        if (!std.mem.eql(u8, expected, saved[4..25])) return error.WrongPort;
        const record = Record{
            .owner = self,
            .shared = shared,
            .relation = relation,
            .allowed = @intCast(saved[8]),
            .assignment = assignment,
        };
        _ = try record.status();
        return self.install(record);
    }
};

pub const Instance = opaque {
    fn record(self: *const Instance) *const Record {
        return @ptrCast(@alignCast(self));
    }

    pub fn nominal(self: *const Instance) *const Nominal {
        return self.record().shared orelse @ptrCast(self);
    }

    pub fn hole(self: *const Instance, slot: l.Slot) *const Hole {
        const index: usize = if (slot == .first) 0 else 1;
        return @ptrCast(&self.record().assignment.imports[index]);
    }

    pub fn status(self: *const Instance) l.Status {
        return self.record().status() catch |err|
            std.debug.panic("invalid installed component: {s}", .{@errorName(err)});
    }

    pub fn fill(
        self: *Instance,
        binder: *const Hole,
        name: *const Nominal,
        bytes: []const u8,
    ) !void {
        if (bytes.len != 7 or !std.mem.eql(u8, bytes[0..4], "PXC1") or
            bytes[4] > 1 or bytes[5] > 1 or bytes[6] > 1) return error.InvalidRecord;
        const slot: l.Slot = if (bytes[4] == 0) .first else .second;
        if (binder != self.hole(slot)) return error.WrongBinder;
        if (name != self.nominal()) return error.WrongNominal;
        const current: *Record = @ptrCast(@alignCast(self));
        if (current.assignment.imports[bytes[4]] != null) return error.Duplicate;
        var candidate = current.*;
        candidate.assignment.imports[bytes[4]] = @intCast(bytes[5] * 2 + bytes[6]);
        _ = try candidate.status();
        current.* = candidate;
    }

    pub fn respond(self: *Instance, reply: u1) !u1 {
        const current: *Record = @ptrCast(@alignCast(self));
        if (current.assignment.reply) |old| if (old != reply) return error.Conflict;
        var candidate = current.*;
        candidate.assignment.reply = reply;
        const result = try candidate.status();
        current.* = candidate;
        return result.returned;
    }

    pub fn freeze(self: *const Instance) Image {
        const r = self.record();
        return "PXL1".* ++ encode(r.relation, r.allowed) ++ r.assignment.encode();
    }
};
