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
    pub const Product = struct {
        term: language.Term,
        promise: language.Promise,
        binding: [32]u8,
        quotient: derive.quotient.Result,
        pub fn deinit(self: *Product) void {
            self.quotient.deinit();
            self.* = undefined;
        }
        pub fn entry(self: *const Product, x: u8, allowed: u8) !u32 {
            if (x >= 4 or allowed >= 16) return error.InvalidBinding;
            return self.quotient.classes[16 * x + allowed];
        }
        pub fn verify(self: *const Product) !void {
            try @import("simulation").verify(self.term, self.promise, self.binding, self.quotient.machine, self.quotient.classes);
        }
        pub fn identity(self: *const Product) !check.Identity {
            try self.verify();
            return check.identity(self.quotient.machine, self.binding);
        }
    };
    pub fn compile(alloc: @import("std").mem.Allocator, term: language.Term, promise: language.Promise, limits: derive.quotient.Limits) !Product {
        const binding = try term.binding(promise);
        var product = Product{ .term = term, .promise = promise, .binding = binding, .quotient = try derive.emit.lower(alloc, term, promise, limits) };
        errdefer product.deinit();
        try product.verify();
        return product;
    }
};
