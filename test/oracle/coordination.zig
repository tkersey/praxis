pub const Chooser = enum { source, site };

pub fn functions(chooser: Chooser, disclosed: bool) u16 {
    var legal: u16 = 0;
    for (0..16) |assignment| {
        const table: u4 = @intCast(assignment);
        const consistent = switch (chooser) {
            .source => (table & 0b0101) == ((table >> 1) & 0b0101),
            .site => (table & 0b0011) == (table >> 2),
        };
        if (disclosed or consistent) legal |= @as(u16, 1) << table;
    }
    return legal;
}

pub const correct: u4 = 0b0110;
