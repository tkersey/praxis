pub const data = @import("praxis_data");
const derive = @import("derive");
pub const factor = derive.factor;
pub const finite = derive.finite;
pub const evidence = derive.evidence;
pub const law = @import("law");
pub const language = @import("language");
pub const quotient = derive.quotient;
pub const amendments = derive.amendments;
pub const strategy = derive.strategy;
pub const stream = derive.stream;
pub const check = @import("check");
pub const run = @import("run");
pub const host = @import("host");
pub const compiler = struct {
    pub const ScopedImage = struct {
        bytes: []const u8,
        entry: run.Entry,
    };

    pub fn compileScope(alloc: @import("std").mem.Allocator, source: language.Scope, limits: data.DerivationLimits, out: []u8) !ScopedImage {
        var budget = limits;
        var local: [512]u8 align(@alignOf(quotient.Round)) = undefined;
        var scratch = @import("std").heap.BufferFirstAllocator.init(&local, alloc);
        var result = try derive.emit.scoped(scratch.allocator(), source, &budget);
        defer result.deinit();
        const machine = result.machine;
        try budget.charge(1 + 2 * (machine.states.len + machine.edges.len));
        const binding = source.binding();
        const id = try check.identity(machine, binding);
        try budget.charge(0);
        return .{
            .bytes = try check.encodeInto(machine, binding, out),
            .entry = .{ .identity = id, .class = result.classes[@backingInt(language.Scope.State.paused)] },
        };
    }

    pub const Encoder = struct {
        identity: check.Identity,
        classes: [64]u32,

        pub fn entry(self: *const Encoder, x: u8, allowed: u8) !run.Entry {
            if (x >= 4 or allowed >= 16) return error.InvalidBinding;
            return .{ .identity = self.identity, .class = self.classes[16 * x + allowed] };
        }
    };

    pub const Product = struct {
        term: language.Term,
        promise: language.Promise,
        binding: [32]u8,
        quotient: derive.quotient.Result,
        pub fn deinit(self: *Product) void {
            self.quotient.deinit();
            self.* = undefined;
        }
        pub fn encoder(self: *const Product) !Encoder {
            const id = try self.identity();
            return .{ .identity = id, .classes = self.quotient.classes[0..64].* };
        }

        pub fn entry(self: *const Product, x: u8, allowed: u8) !run.Entry {
            return (try self.encoder()).entry(x, allowed);
        }
        pub fn verify(self: *const Product) !void {
            var budget = data.DerivationLimits{};
            try self.verifyWithin(&budget);
        }
        fn verifyWithin(self: *const Product, budget: *data.DerivationLimits) !void {
            try @import("simulation").verify(self.term, self.promise, self.binding, self.quotient.machine, self.quotient.classes, budget);
        }
        pub fn identity(self: *const Product) !check.Identity {
            try self.verify();
            return check.identity(self.quotient.machine, self.binding);
        }
    };
    pub fn compile(alloc: @import("std").mem.Allocator, term: language.Term, promise: language.Promise, limits: derive.quotient.Limits) !Product {
        var budget = limits;
        try budget.charge(1 + 2 * @as(u64, term.len));
        const binding = try term.binding(promise);
        var product = Product{ .term = term, .promise = promise, .binding = binding, .quotient = try derive.emit.lower(alloc, term, promise, &budget) };
        errdefer product.deinit();
        try product.verifyWithin(&budget);
        return product;
    }
};
