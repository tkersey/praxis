const Counter = struct {
    value: u8 = 0,

    fn finishBlock(self: *Counter, flags: u4) void {
        var remaining = flags;
        for (0..4) |_| {
            if (remaining & 1 != 0) self.value += 1;
            remaining >>= 1;
        }
    }

    fn down(self: *Counter) bool {
        if (self.value == 0) return true;
        self.value -= 1;
        return false;
    }

    fn parity(self: Counter) u1 {
        return @truncate(self.value);
    }
};

pub const Observations = packed struct(u7) {
    after_first: u1,
    after_second: u1,
    after_third: u1,
    first_down: u1,
    final_down: u1,
    final_nested: u1,
    sequential_nested: u1,
};

pub fn observe(flags: u12) Observations {
    var plain = Counter{};
    plain.finishBlock(@truncate(flags));
    var sequential = plain;
    const first = plain.parity();
    const compensate = sequential.down();
    const inside = sequential.parity();
    if (compensate) sequential.value += 1;
    plain.finishBlock(@truncate(flags >> 4));
    const second = plain.parity();
    plain.finishBlock(@truncate(flags >> 8));
    const third = plain.parity();
    _ = plain.down();
    const outer = plain.parity();
    _ = plain.down();
    sequential.finishBlock(@truncate(flags >> 4));
    sequential.finishBlock(@truncate(flags >> 8));
    _ = sequential.down();
    _ = sequential.down();
    return .{
        .after_first = first,
        .after_second = second,
        .after_third = third,
        .first_down = inside,
        .final_down = outer,
        .final_nested = plain.parity(),
        .sequential_nested = sequential.parity(),
    };
}
