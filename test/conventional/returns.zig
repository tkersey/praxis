const std = @import("std");
const equal = std.testing.expectEqual;

const Action = enum { nest, park, done };
const Frame = struct { owed: bool };

const Service = struct {
    value: u8 = 0,
    frames: [12]Frame = undefined,
    pending: u8 = 0,

    fn up(self: *Service) void {
        self.value += 1;
    }

    fn visit(self: *Service, k: anytype) void {
        k.call(self);
        if (self.value & 1 != 0) k.call(self);
    }

    fn down(self: *Service, k: anytype) Action {
        std.debug.assert(self.pending < self.frames.len);
        self.frames[self.pending] = .{ .owed = self.value == 0 };
        self.pending += 1;
        self.value -|= 1;
        const action = k.enter(self);
        if (action == .done) self.leave();
        return action;
    }

    fn leave(self: *Service) void {
        std.debug.assert(self.pending > 0);
        self.pending -= 1;
        if (self.frames[self.pending].owed) self.up();
    }
};

const Setup = struct {
    choices: u12,
    remaining: u8 = 12,

    fn enter(self: *Setup, service: *Service) Action {
        if (self.remaining == 0) return .park;
        if (self.choices & 0x800 == 0) service.up();
        self.choices <<= 1;
        self.remaining -= 1;
        return .nest;
    }
};

fn park(service: *Service, flags: u12) void {
    var setup = Setup{ .choices = flags };
    var action = setup.enter(service);
    for (0..service.frames.len + 1) |_| switch (action) {
        .nest => action = service.down(&setup),
        .park => {
            std.debug.assert(service.value == 0 and setup.choices == 0);
            std.debug.assert(service.pending == service.frames.len);
            return;
        },
        .done => unreachable,
    };
    unreachable;
}

const Toggle = struct {
    value: bool = false,

    fn call(self: *Toggle, _: *Service) void {
        self.value = !self.value;
    }
};

fn parity(service: *Service) bool {
    var local = Toggle{};
    service.visit(&local);
    return !local.value;
}

const Blank = struct {
    fn enter(_: Blank, _: *Service) Action {
        return .done;
    }
};

const Inspector = struct {
    result: bool,

    fn enter(self: *Inspector, service: *Service) Action {
        self.result = parity(service);
        return .done;
    }
};

fn observe(service: *Service, blanks: ?u8) bool {
    const count = blanks orelse return parity(service);
    for (0..count) |_| _ = service.down(Blank{});
    var inspector: Inspector = undefined;
    _ = service.down(&inspector);
    return inspector.result;
}

pub const BarrierTrace = struct {
    trace: u12,
    final: bool,
};

pub fn barriers(mask: u12, flags: u12, modify: bool) !BarrierTrace {
    if (mask & 0x800 == 0) return error.InvalidLayout;
    var service = Service{};
    park(&service, flags);
    var changed = false;
    var trace: u12 = 0;
    for (0..12) |i| {
        service.leave();
        const bit = @as(u12, 1) << @intCast(i);
        if (mask & bit == 0) continue;
        if (modify and !changed) {
            service.up();
            changed = true;
        }
        if (parity(&service)) trace |= bit;
    }
    std.debug.assert(service.pending == 0);
    return .{ .trace = trace, .final = parity(&service) };
}

pub fn probe(flags: u12, depth: u8, blanks: ?u8) !bool {
    if (depth == 0 or depth > 12) return error.InvalidProbe;
    if (blanks) |n| if (n > 11) return error.InvalidProbe;
    var service = Service{};
    park(&service, flags);
    for (0..depth) |_| service.leave();
    const answer = observe(&service, blanks);
    for (depth..12) |_| service.leave();
    std.debug.assert(service.pending == 0);
    return answer;
}

test "unlimited open decrements answer 638976 fresh return probes" {
    var trials: usize = 0;
    for (0..4096) |word| {
        for (1..13) |depth| {
            const prefix = (@as(usize, 1) << @intCast(depth)) - 1;
            const value: usize = @popCount(word & prefix);
            for (0..13) |question| {
                const blanks: ?u8 = if (question == 0) null else @intCast(question - 1);
                const expected = (value -| question) & 1 != 0;
                const answer = try probe(@intCast(word), @intCast(depth), blanks);
                try equal(expected, answer);
                trials += 1;
            }
        }
    }
    try equal(638976, trials);
}

test "visit reloads after callback and down compensates the resulting value" {
    const Mutator = struct {
        calls: usize = 0,

        fn call(self: *@This(), service: *Service) void {
            self.calls += 1;
            service.up();
        }

        fn enter(self: *@This(), service: *Service) Action {
            service.visit(self);
            return .done;
        }
    };
    var service = Service{};
    var mutate = Mutator{};
    try equal(Action.done, service.down(&mutate));
    try equal(2, mutate.calls);
    try equal(3, service.value);
    try equal(0, service.pending);
}

test "an inspector at zero reads before compensation even after blank calls" {
    var service = Service{};
    try equal(false, observe(&service, 0));
    try equal(1, service.value);
    try equal(false, observe(&service, 1));
    try equal(1, service.value);
    try equal(false, observe(&service, 2));
    try equal(0, service.value);
    try equal(0, service.pending);
}

test "return probes require a completed original return and a supported question" {
    try std.testing.expectError(error.InvalidProbe, probe(0, 0, null));
    try std.testing.expectError(error.InvalidProbe, probe(0, 13, 0));
    try std.testing.expectError(error.InvalidProbe, probe(0, 1, 12));
    try std.testing.expectError(error.InvalidLayout, barriers(0x7ff, 0, false));
    const plain = try barriers(0x801, 0x001, false);
    const altered = try barriers(0x801, 0x001, true);
    try equal(@as(u12, 0x801), plain.trace ^ altered.trace);
    try equal(plain.final, !altered.final);
}
