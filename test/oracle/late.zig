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
