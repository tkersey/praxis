const std = @import("std");
const custody = @import("praxis").host.context;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;

const scope = custody.Scope{ .subject = @fromBackingInt(42), .revision = 9, .right = 7, .old = 4 };
const Policy = @FieldType(custody.Permit, "retention");
const Action = enum { optional, guaranteed, commit, withdraw, obtain, busy, alter_policy };
const depth = 5;

test "§10.3 expiration before withdrawal prevents reservation of the released slot" {
    var slot = custody.Slot{};
    const old = try slot.stage(scope, .optional, 1);
    try old.owner.commit(old.permit, scope);
    var expired = std.atomic.Value(bool).init(false);
    var limits = @import("praxis").data.DerivationLimits{ .max_work = 0, .expired = &expired };
    try limits.charge(0);
    expired.store(true, .monotonic);
    {
        try expect(slot.mutex.tryLock());
        defer slot.mutex.unlock();
        try fails(error.Busy, slot.stageWithin(scope, .guaranteed, 2, &limits));
    }
    try fails(error.Occupied, slot.stageWithin(scope, .guaranteed, 2, &limits));
    try equal(1, try old.owner.obtain(old.permit, scope));
    try old.owner.withdraw(old.permit);
    try fails(error.Exhausted, slot.stageWithin(scope, .guaranteed, 2, &limits));
    try fails(error.Withdrawn, old.owner.obtain(old.permit, scope));
    expired.store(false, .monotonic);
    const next = try slot.stageWithin(scope, .guaranteed, 2, &limits);
    try fails(error.WrongPermit, old.owner.obtain(old.permit, scope));
    try next.owner.commit(next.permit, scope);
    try equal(2, try next.owner.obtain(next.permit, scope));
    try equal(0, limits.max_work);
}

const Rights = enum {
    offer_optional,
    offer_guaranteed,
    revocable,
    promised,
    vacant,

    fn commit(self: Rights) error{Withdrawn}!Rights {
        return switch (self) {
            .offer_optional, .revocable => .revocable,
            .offer_guaranteed, .promised => .promised,
            .vacant => error.Withdrawn,
        };
    }

    fn withdraw(self: Rights) error{ Withdrawn, Required }!Rights {
        return switch (self) {
            .offer_optional, .offer_guaranteed, .revocable => .vacant,
            .promised => error.Required,
            .vacant => error.Withdrawn,
        };
    }

    fn obtain(self: Rights, label: u32) error{ NotCommitted, Withdrawn }!u32 {
        return switch (self) {
            .offer_optional, .offer_guaranteed => error.NotCommitted,
            .revocable, .promised => label,
            .vacant => error.Withdrawn,
        };
    }
};

fn contend(slot: *custody.Slot, current: ?custody.Reservation) !void {
    try expect(slot.mutex.tryLock());
    defer slot.mutex.unlock();
    try fails(error.Busy, slot.stage(scope, .optional, 0));
    if (current) |r| {
        try fails(error.Busy, r.owner.commit(r.permit, scope));
        try fails(error.Busy, r.owner.withdraw(r.permit));
        try fails(error.Busy, r.owner.obtain(r.permit, scope));
    }
}

fn reject(owner: *custody.Custodian, permit: custody.Permit) !void {
    try fails(error.WrongPermit, owner.commit(permit, permit.scope));
    try fails(error.WrongPermit, owner.withdraw(permit));
    try fails(error.WrongPermit, owner.obtain(permit, permit.scope));
}

const Model = struct {
    current: custody.Reservation = undefined,
    rights: Rights = .vacant,
    label: u32 = undefined,
    prior: [depth]custody.Permit = undefined,
    count: usize = 0,

    fn stage(self: *Model, slot: *custody.Slot, policy: Policy, label: u32) !void {
        const r = try slot.stage(scope, policy, label);
        try equal(policy, r.permit.retention);
        try equal(scope, r.permit.scope);
        self.current = r;
        self.rights = if (policy == .optional) .offer_optional else .offer_guaranteed;
        self.label = label;
    }

    fn observe(self: *const Model) !void {
        const r = self.current;
        for (self.prior[0..self.count]) |old| {
            try expect(old.grant != r.permit.grant);
            try reject(r.owner, old);
        }
        try equal(self.rights.obtain(self.label), r.owner.obtain(r.permit, scope));
    }

    fn step(self: *Model, slot: *custody.Slot, action: Action) !void {
        const r = self.current;
        switch (action) {
            .optional, .guaranteed => {
                const policy: Policy = if (action == .optional) .optional else .guaranteed;
                const label = self.label +% 1;
                if (self.rights != .vacant) {
                    return fails(error.Occupied, slot.stage(scope, policy, label));
                }
                self.prior[self.count] = r.permit;
                self.count += 1;
                try self.stage(slot, policy, label);
                try equal(r.owner, self.current.owner);
            },
            .commit => {
                const next = self.rights.commit() catch |err| {
                    return fails(err, r.owner.commit(r.permit, scope));
                };
                try r.owner.commit(r.permit, scope);
                self.rights = next;
            },
            .withdraw => {
                const next = self.rights.withdraw() catch |err| {
                    return fails(err, r.owner.withdraw(r.permit));
                };
                try r.owner.withdraw(r.permit);
                self.rights = next;
            },
            .obtain => try self.observe(),
            .busy => try contend(slot, r),
            .alter_policy => {
                var changed = r.permit;
                changed.retention = if (changed.retention == .optional) .guaranteed else .optional;
                try reject(r.owner, changed);
                inline for (.{ "revision", "right", "old" }) |name| {
                    changed = r.permit;
                    @field(changed.scope, name) ^= 1;
                    try reject(r.owner, changed);
                }
                changed = r.permit;
                changed.scope.subject = @fromBackingInt(43);
                try reject(r.owner, changed);
            },
        }
    }
};

test "§9.7 and §11.2 withdrawal, retry and reuse preserve the promised supplement" {
    const actions = std.enums.values(Action);
    const policies = std.enums.values(Policy);
    for (0..policies.len * std.math.pow(usize, actions.len, depth)) |seed| {
        const policy = policies[seed % policies.len];
        var code = seed / policies.len;
        var trace: [depth]Action = undefined;
        for (&trace) |*a| {
            a.* = actions[code % actions.len];
            code /= actions.len;
        }
        errdefer std.debug.print("seed={d} first={any} trace={any}\n", .{ seed, policy, trace });
        var slot = custody.Slot{};
        try contend(&slot, null);
        var model = Model{};
        try model.stage(&slot, policy, std.math.maxInt(u32));
        try model.observe();
        for (trace, 0..) |action, event| {
            errdefer std.debug.print("event={d} action={any}\n", .{ event, action });
            try model.step(&slot, action);
            try model.observe();
        }
        if (model.rights == .offer_optional or model.rights == .offer_guaranteed) {
            try model.step(&slot, .commit);
            try model.observe();
        }
        try model.step(&slot, .withdraw);
        try expect(model.rights == .vacant or model.rights == .promised);
        try model.observe();
    }
}
