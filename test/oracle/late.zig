pub fn table193(prefix: []const u8, suffix: []const u8) bool {
    var control = false;
    var matches: usize = 0;
    for ([_][]const u8{ prefix, suffix }) |part| {
        for (part) |letter| switch (letter) {
            'a' => control = !control,
            'b' => matches += @intFromBool(control),
            else => unreachable,
        };
    }
    return matches >= 2;
}

pub const Scan = struct {
    control: u8 = 0,
    matches: usize = 0,
};

pub fn scan(controls: u8, table: u8, word: []const u8) Scan {
    var rules: [2][2]u8 = undefined;
    var digits = table;
    for (&rules) |*row| {
        for (row[0..controls]) |*rule| {
            rule.* = digits % (2 * controls);
            digits /= 2 * controls;
        }
    }
    var result: Scan = .{};
    for (word) |letter| {
        const rule = rules[letter - 'a'][result.control];
        if (rule >= controls) result.matches += 1;
        result.control = rule % controls;
    }
    return result;
}
