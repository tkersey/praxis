const data = @import("praxis_data");
const g = @import("guest.zig");
const Program = @import("check").context.CheckedProgram;
const Limits = data.DerivationLimits;
const bad = error.Unsupported;

pub const Path = struct {
    pub const max_depth = 30;
    pub const Return = struct { call: usize, target: usize, client: ?usize };

    program: *const Program,
    inner: usize,
    frames: [max_depth]Return = undefined,
    count: u8 = 0,
    conditions: u32 = 0,
};

fn closure(run: *const g.Run, value: g.Value, location: usize) !usize {
    if (value != .function) return bad;
    const c = run.closures[value.function];
    if (c.capture != .cell or c.capture.cell != location) return bad;
    return c.block;
}

fn boundary(run: *const g.Run, parent: g.Frame, location: usize) !?usize {
    const b = parent.block;
    const after = b.body[parent.pc + 1 ..];
    if (b.branch != null or b.result != b.first() + b.body.len - 1) return bad;
    if (after.len == 0) return null;
    const answer = b.first() + parent.pc;
    if (after.len != 2 or after[0] != .close or
        after[1] != .call or after[1].call[0] != answer + 1 or
        after[1].call[1] != answer) return bad;
    const capture = after[0].close.capture orelse return bad;
    if (capture >= answer) return bad;
    const value = run.values[parent.base + capture];
    if (value != .cell or value.cell != location) return bad;
    return after[0].close.block;
}

fn examine(run: *const g.Run, index: usize, location: usize, path: *Path) !void {
    const parent = run.frames[index - 1];
    const f = run.frames[index];
    const b = f.block;
    if (parent.installation != null or f.installation != null) return bad;
    if (b.capture == null or b.capture.? != .natural_cell or b.body.len != f.pc + 1)
        return bad;
    const slots = run.values[f.base..][0 .. b.first() + f.pc];
    const edge = b.branch orelse return bad;
    if (slots[1].cell != location or edge.when >= slots.len or b.result >= slots.len)
        return bad;
    const op = b.body[f.pc];
    if (op != .call or slots[0] != .function or slots[op.call[0]].function != slots[0].function or
        slots[op.call[1]] != .bit or slots[op.call[1]].bit or
        slots[b.result] != .bit or slots[b.result].bit) return bad;

    const owner = parent.block;
    if (owner.capture == null or owner.capture.? != .natural_cell) return bad;
    const call = owner.body[parent.pc];
    if (call != .call) return bad;
    const outer = run.values[parent.base..][0 .. owner.first() + parent.pc];
    if (outer[1].cell != location or try closure(run, outer[call.call[0]], location) != f.code)
        return bad;
    if (outer[call.call[1]] != .function or
        outer[call.call[1]].function != slots[0].function) return bad;
    _ = try closure(run, slots[0], location);
    path.frames[path.count] = .{
        .call = f.code,
        .target = edge.target,
        .client = try boundary(run, parent, location),
    };
    if (slots[edge.when].bit) path.conditions |= @as(u32, 1) << @intCast(path.count);
    path.count += 1;
}

pub fn inspect(trial: *const g.Dialog.Trial, limits: *Limits) !Path {
    const run: *const g.Run = @ptrCast(@alignCast(trial));
    try limits.charge(1);
    if (run.origin != null or run.depth < 4 or run.depth % 2 != 0) return bad;
    const root = run.frames[0];
    const top = run.frames[run.depth - 1];
    if (top.installation != null or root.installation != null or top.pc != 0 or
        top.block.capture == null or top.block.capture.? != .natural_cell or
        top.block.body[0] != .request or root.block.body[root.pc] != .call) return bad;
    const location = run.values[top.base + 1].cell;
    if (try boundary(run, root, location) != null) return bad;
    const n = run.cells[location].natural;
    if (run.liveDatum(n).natural.len != 0) return bad;
    var path = Path{ .program = run.program, .inner = top.code };
    if ((run.depth - 2) / 2 > path.frames.len) return error.Exhausted;
    var i = run.depth - 2;
    while (i > 0) : (i -= 2) {
        try limits.charge(1);
        try examine(run, i, location, &path);
    }
    try limits.charge(0);
    return path;
}
