//! Semantic admission and inert verification of profile-2 guest trial cuts.
//! Structural wire parsing runs first in `praxis_data.trial_cut` with zero
//! allocations and no program lookups; this layer validates program references,
//! inferred slot sorts, graph reachability, aliasing, and control-flow links.
const std = @import("std");
const data = @import("praxis_data");
const catalog = data.catalog;
const wire = data.trial_cut;
const d = data.context.calls;
const Identity = @import("root.zig").Identity;
const context = @import("context.zig");
const Program = context.CheckedProgram;
const Allocator = std.mem.Allocator;

pub const Atom = enum(u64) { _ };
pub const Names = struct { x: Atom, y: Atom };
pub const Route = enum { deep, bare, successor };

pub const Value = union(enum) {
    unit,
    bit: bool,
    byte: u8,
    cell: usize,
    function: usize,
    name: usize,
    names: usize,
    record: usize,
    natural: usize,
};
pub const Row = struct {
    owner: ?*const anyopaque = null,
    product: usize,
    left: Value,
    right: Value,
};
pub const Datum = union(enum) {
    name: Atom,
    names: Names,
    record: Row,
    natural: []const u32,
};
pub const Closure = struct { block: usize, capture: Value };
pub const Frame = struct {
    code: usize,
    block: *const d.Block,
    base: usize,
    installation: ?usize,
    clause: d.Slot = 0,
    dispatch: extern union { attachment: u64, owner: usize } = .{ .attachment = 0 },
    pc: usize = 0,
    route: Route = .deep,
    converting: bool = false,
};

pub const Capacity = struct {
    frames: usize = 64,
    values: usize = 1024,
    closures: usize = 256,
    cells: usize = 64,
    records: usize = 256,
    limbs: usize = 0,
};

pub const ExpectedPoint = struct {
    runtime: Identity,
    cut: [32]u8,
};

pub const Limits = struct {
    max_bytes: usize = 64 << 20,
    capacity: Capacity = .{},
    max_link_steps: usize = 1 << 22,
};

pub const Shell = struct { sort: d.Sort, value: Value };

pub const Graph = struct {
    program: *const Program,
    frames: []Frame,
    values: []Value,
    closures: []Closure,
    cells: []Value,
    records: []Datum,
    limbs: []u32 = &.{},
    used_limbs: usize = 0,
    record_owner: ?*const anyopaque = null,
    depth: usize = 0,
    functions: usize = 0,
    locations: usize = 0,
    stored: usize = 0,
    installations: u64 = 0,
};

pub const Prepared = struct {
    program: *const Program,
    parsed: wire.Parsed,
    exact: Capacity,
    heap_nodes: usize,
    max_link_steps: usize,
};

fn offeredIn(h: @FieldType(d.Op, "handle"), slot: d.Slot) bool {
    const range = h.successors orelse return false;
    return slot >= range.first and slot - range.first < range.count;
}

fn isOfferedSuccessor(op: d.Op, slot: d.Slot) bool {
    return switch (op) {
        .handle => |h| offeredIn(h, slot),
        .interpret => |h| slot == h.successor,
        else => unreachable,
    };
}

fn offered(owner: Frame, slot: d.Slot) bool {
    const op = owner.block.body[owner.pc];
    return switch (op) {
        .handle => |h| offeredIn(h, slot),
        .interpret => |h| owner.route == .successor and slot == h.successor,
        else => unreachable,
    };
}

fn checkFrameDispatch(
    op: d.Op,
    dispatch: wire.Dispatch,
    installations: u64,
    serial: *u64,
) !void {
    switch (op) {
        .handle => |h| {
            if (dispatch != .handle) return error.Malformed;
            const hd = dispatch.handle;
            if (hd.attachment <= serial.* or hd.attachment > installations)
                return error.Malformed;
            serial.* = hd.attachment;
            const clause: usize = @backingInt(hd.clause);
            if (clause != h.clause and !offeredIn(h, clause)) return error.Malformed;
        },
        .interpret => |h| {
            if (dispatch != .interpret) return error.Malformed;
            const hd = dispatch.interpret;
            if (hd.attachment <= serial.* or hd.attachment > installations)
                return error.Malformed;
            serial.* = hd.attachment;
            const expected: usize = if (hd.route == .successor) h.successor else h.clause;
            if (@backingInt(hd.clause) != expected) return error.Malformed;
        },
        .perform => if (dispatch != .perform) return error.Malformed,
        else => if (dispatch != .plain) return error.Malformed,
    }
}

fn precheckFrames(
    program: *const Program,
    parsed: wire.Parsed,
    value_limit: usize,
) !usize {
    var r = parsed.frames.reader;
    var total: usize = 0;
    var serial: u64 = 0;
    for (0..parsed.frames.len) |i| {
        const fh = try r.frameHeader(std.math.maxInt(usize));
        const block = program.blockRef(@backingInt(fh.code)) orelse return error.Malformed;
        if (fh.pc >= block.body.len) return error.Malformed;
        if (fh.slot_count != block.first() + fh.pc) return error.Malformed;
        const width = block.first() + block.body.len;
        if (width > value_limit - total) return error.TooLarge;
        total += width;
        const op = block.body[fh.pc];
        try checkFrameDispatch(op, fh.dispatch, parsed.installations, &serial);
        for (0..fh.slot_count) |_| _ = try r.value();
        if (i + 1 == parsed.frames.len) {
            if (op != .request or !op.request.repeatable) return error.Malformed;
            if (@backingInt(parsed.pending_site) != op.request.site) return error.Malformed;
        }
    }
    std.debug.assert(r.rest.len == 0);
    return total;
}

/// Validate envelope, identity, full wire syntax to EOF, exact capacities, and
/// frame/dispatch/pending metadata before any heap allocation occurs.
pub fn prepare(
    program: *const Program,
    bytes: []const u8,
    expected: ?ExpectedPoint,
    limits: Limits,
) !Prepared {
    const hdr = try wire.header(bytes, limits.max_bytes);
    const runtime = (program.runtime() orelse return error.NoRuntime).identity;
    if (expected) |e| {
        if (!runtime.eql(e.runtime) or !std.mem.eql(u8, &hdr.digest, &e.cut))
            return error.IdentityMismatch;
    }
    if (!std.mem.eql(u8, &hdr.binding, &runtime.binding) or
        !std.mem.eql(u8, &hdr.runtime_digest, &runtime.digest))
        return error.IdentityMismatch;
    const cap = limits.capacity;
    const max_nodes = @min(cap.cells +| cap.closures +| cap.records, std.math.maxInt(u32));
    const parsed = try wire.parse(hdr.rest, .{
        .max_bytes = limits.max_bytes,
        .max_imports = limits.max_bytes / wire.import_name_bytes,
        .max_frames = cap.frames,
        .max_nodes = max_nodes,
        .max_values = cap.values,
        .max_limbs = cap.limbs,
    });
    if (parsed.closures > cap.closures or parsed.cells > cap.cells or parsed.records > cap.records)
        return error.TooLarge;
    if (parsed.records != 0 and !program.usesRecords()) return error.Malformed;
    if (@backingInt(parsed.entry) != program.entry()) return error.Malformed;
    const entry_block = program.blockRef(program.entry()).?;
    if (@backingInt(parsed.entry_signature) != entry_block.signature) return error.Malformed;
    if (parsed.import_count != program.imports()) return error.Malformed;
    const values = try precheckFrames(program, parsed, cap.values);
    return .{
        .program = program,
        .parsed = parsed,
        .exact = .{
            .frames = parsed.frames.len,
            .values = values,
            .closures = parsed.closures,
            .cells = parsed.cells,
            .records = parsed.records,
            .limbs = parsed.limbs,
        },
        .heap_nodes = parsed.nodes.len,
        .max_link_steps = limits.max_link_steps,
    };
}

const Decoder = struct {
    graph: *Graph,
    shells: []Shell,
    discovered: usize = 0,

    fn reference(self: *Decoder, id: u32, sort: d.Sort) !Value {
        if (id == 0 or id > self.shells.len or id > self.discovered + 1) return error.Malformed;
        const shell = &self.shells[id - 1];
        if (id <= self.discovered) {
            if (!std.meta.eql(sort, shell.sort)) return error.Malformed;
            return shell.value;
        }
        const graph = self.graph;
        if (sort == .name or sort == .names or sort == .record or sort == .natural) {
            if (graph.stored >= graph.records.len) return error.Malformed;
            shell.value = switch (sort) {
                .name => .{ .name = graph.stored },
                .names => .{ .names = graph.stored },
                .record => .{ .record = graph.stored },
                .natural => .{ .natural = graph.stored },
                else => unreachable,
            };
            graph.stored += 1;
        } else if (sort == .function) {
            if (graph.functions >= graph.closures.len) return error.Malformed;
            shell.value = .{ .function = graph.functions };
            graph.functions += 1;
        } else {
            if (graph.locations >= graph.cells.len) return error.Malformed;
            shell.value = .{ .cell = graph.locations };
            graph.locations += 1;
        }
        shell.sort = sort;
        self.discovered += 1;
        return shell.value;
    }

    fn value(self: *Decoder, r: *wire.Reader, sort: d.Sort) !Value {
        const expected: catalog.TrialValue = switch (sort) {
            .unit => .unit,
            .bit => .bit,
            .byte => .byte,
            .cell, .byte_cell, .natural_cell, .binding => .cell,
            .function => .function,
            .name => .name,
            .names => .names,
            .record => .record,
            .natural => .natural,
        };
        const raw = try r.value();
        if (std.meta.activeTag(raw) != expected) return error.Malformed;
        return switch (raw) {
            .unit => .unit,
            .bit => |b| .{ .bit = b },
            .byte => |b| .{ .byte = b },
            .cell, .function, .name, .names, .record, .natural => |id| self.reference(id, sort),
        };
    }

    fn nodeRecord(self: *Decoder, r: *wire.Reader, shell: Shell) !void {
        const hdr = try r.nodeHeader();
        const graph = self.graph;
        if (shell.sort == .name) {
            if (hdr.kind != .name or hdr.type_index != @backingInt(catalog.CallSort.name))
                return error.Malformed;
            graph.records[shell.value.name] = .{ .name = @fromBackingInt(try r.atom()) };
        } else if (shell.sort == .names) {
            if (hdr.kind != .names or hdr.type_index != @backingInt(catalog.CallSort.names))
                return error.Malformed;
            graph.records[shell.value.names] = .{ .names = .{
                .x = @fromBackingInt(try r.atom()),
                .y = @fromBackingInt(try r.atom()),
            } };
        } else if (shell.sort == .natural) {
            if (hdr.kind != .natural) return error.Malformed;
            const free = graph.limbs[graph.used_limbs..];
            const words = try r.natural(free.len);
            const limbs = free[0..words.len];
            for (limbs, words) |*dest, word| dest.* = std.mem.littleToNative(u32, word);
            graph.records[shell.value.natural] = .{ .natural = limbs };
            graph.used_limbs += limbs.len;
        } else if (shell.sort == .record) {
            if (hdr.kind != .record or hdr.type_index != shell.sort.record) return error.Malformed;
            const prod = graph.program.product(shell.sort.record) orelse return error.Malformed;
            graph.records[shell.value.record] = .{ .record = .{
                .owner = graph.record_owner,
                .product = shell.sort.record,
                .left = try self.value(r, prod.left),
                .right = try self.value(r, prod.right),
            } };
        } else if (shell.sort == .function) {
            if (hdr.kind != .closure or hdr.type_index != shell.sort.function)
                return error.Malformed;
            const ch = try r.closureHeader();
            const code: usize = @backingInt(ch.block);
            const b = graph.program.blockRef(code) orelse return error.Malformed;
            if (b.signature != shell.sort.function) return error.Malformed;
            if (ch.has_capture != (b.capture != null)) return error.Malformed;
            graph.closures[shell.value.function] = .{
                .block = code,
                .capture = if (b.capture) |sort| try self.value(r, sort) else .unit,
            };
        } else {
            const k: catalog.CallSort = switch (shell.sort) {
                .cell => .cell,
                .byte_cell => .byte_cell,
                .natural_cell => .natural_cell,
                .binding => .binding,
                else => unreachable,
            };
            if (hdr.kind != .cell or hdr.type_index != @backingInt(k)) return error.Malformed;
            _ = try r.cellAccess();
            const contents: d.Sort = switch (shell.sort) {
                .cell => .bit,
                .byte_cell => .byte,
                .natural_cell => .natural,
                .binding => |sig| .{ .function = sig },
                else => unreachable,
            };
            graph.cells[shell.value.cell] = try self.value(r, contents);
        }
    }
};

fn buildFrame(program: *const Program, fh: wire.FrameHeader, base: usize) struct {
    frame: Frame,
    entered: ?d.Slot,
} {
    const code: usize = @backingInt(fh.code);
    var frame: Frame = .{
        .code = code,
        .block = program.blockRef(code).?,
        .base = base,
        .installation = null,
        .pc = fh.pc,
    };
    var entered: ?d.Slot = null;
    switch (fh.dispatch) {
        .plain => |p| frame.installation = if (p.owner) |o| @as(usize, o) else null,
        .handle => |h| {
            frame.installation = if (h.owner) |o| @as(usize, o) else null;
            frame.clause = @backingInt(h.clause);
            frame.dispatch = .{ .attachment = h.attachment };
        },
        .interpret => |h| {
            frame.installation = if (h.owner) |o| @as(usize, o) else null;
            frame.clause = @backingInt(h.clause);
            frame.dispatch = .{ .attachment = h.attachment };
            frame.route = switch (h.route) {
                .deep => .deep,
                .bare => .bare,
                .successor => .successor,
            };
            frame.converting = h.converting;
        },
        .perform => |p| {
            frame.installation = if (p.live) @as(usize, p.owner) else null;
            frame.dispatch = .{ .owner = p.owner };
            entered = if (p.entered) |s| @backingInt(s) else null;
        },
    }
    return .{ .frame = frame, .entered = entered };
}

fn bindFrame(parents: []const Frame, f: *Frame, entered: ?d.Slot) !void {
    const performs = f.block.body[f.pc] == .perform;
    const origin = if (performs) f.dispatch.owner else f.installation orelse return;
    if (origin >= parents.len) return error.Malformed;
    const owner = parents[origin];
    const op = owner.block.body[owner.pc];
    if (op != .handle and op != .interpret) return error.Malformed;
    if (!performs) return;
    const removed = f.installation == null;
    f.clause = entered orelse owner.clause;
    if (entered != null and f.clause == owner.clause) return error.Malformed;
    if (op == .interpret) {
        if (owner.converting or removed != (owner.route == .bare)) return error.Malformed;
        if (entered) |slot| {
            if (owner.route == .deep) return error.Malformed;
            const prior = if (removed) op.interpret.successor else op.interpret.clause;
            if (slot != prior) return error.Malformed;
        }
    } else {
        if (removed and !op.handle.allow_shallow) return error.Malformed;
        if ((removed or entered != null) and !offered(owner, owner.clause)) return error.Malformed;
        if (f.clause != op.handle.clause and !offered(owner, f.clause)) return error.Malformed;
    }
    if (removed) f.installation = owner.installation;
    for (parents[origin + 1 ..]) |prior| {
        if (prior.block.body[prior.pc] == .perform and prior.dispatch.owner == origin) {
            if (!isOfferedSuccessor(op, f.clause)) return error.Malformed;
            break;
        }
    }
}

/// Closures are immutable and allocated from earlier slots; legal heap cycles
/// must cross at least one mutable binding cell. Reuses the finished `shells`
/// byte storage for O(closures) three-color cycle detection without allocating.
fn checkAcyclicClosures(closures: []const Closure, scratch: []u8) !void {
    std.debug.assert(scratch.len >= closures.len);
    const marks = scratch[0..closures.len];
    @memset(marks, 0);
    for (0..closures.len) |start| {
        if (marks[start] != 0) continue;
        var cur = start;
        for (0..closures.len) |_| {
            marks[cur] = 1;
            switch (closures[cur].capture) {
                .function => |next| {
                    cur = next;
                    if (marks[cur] == 1) return error.Malformed;
                    if (marks[cur] == 2) break;
                },
                else => break,
            }
        }
        var mark = start;
        for (0..closures.len) |_| {
            if (marks[mark] != 1) break;
            marks[mark] = 2;
            switch (closures[mark].capture) {
                .function => |next| mark = next,
                else => break,
            }
        }
    }
}

fn closureAt(graph: *const Graph, f: Frame, slot: usize) Closure {
    return graph.closures[graph.values[f.base + slot].function];
}

fn follows(graph: *const Graph, f: Frame, first: Closure, remaining: *usize) !bool {
    var code = first.block;
    var anchor = code;
    var power: usize = 1;
    var steps: usize = 0;
    var unseen = graph.program.blockCount();
    while (code != f.code) {
        if (unseen == 1) return false;
        unseen -= 1;
        if (remaining.* == 0) return error.TooLarge;
        remaining.* -= 1;
        const branch = graph.program.block(code).?.branch orelse return false;
        code = branch.target;
        if (code == anchor) return false;
        steps += 1;
        if (steps == power) {
            anchor = code;
            power *|= 2;
            steps = 0;
        }
    }
    return f.block.capture == null or std.meta.eql(first.capture, graph.values[f.base + 1]);
}

fn hasChoice(ops: []const d.Op, removed: bool, remaining: *usize) !bool {
    for (ops) |op| {
        if (remaining.* == 0) return error.TooLarge;
        remaining.* -= 1;
        if (op != .request or op.request.successor_target != .performer) continue;
        if (!removed or op.request.computation != null) return true;
    }
    return false;
}

fn loopSelect(
    graph: *const Graph,
    target: usize,
    start: usize,
    removed: bool,
    initial: bool,
    remaining: *usize,
) !bool {
    var code = start;
    var anchor = target;
    var power: usize = 1;
    var steps: usize = 1;
    var selected = initial;
    var unseen = graph.program.blockCount();
    while (code != target) {
        if (code == anchor or unseen == 1) return false;
        unseen -= 1;
        if (steps == power) {
            anchor = code;
            power *|= 2;
            steps = 0;
        }
        const block = graph.program.block(code).?;
        if (!selected) selected = try hasChoice(block.body, removed, remaining);
        const edge = block.branch orelse return false;
        if (remaining.* == 0) return error.TooLarge;
        remaining.* -= 1;
        code = edge.target;
        steps += 1;
    }
    return selected;
}

fn couldSelect(graph: *const Graph, i: usize, first: usize, remaining: *usize) !bool {
    const f = graph.frames[i];
    const performer = graph.frames[i - 1];
    const removed = performer.installation != performer.dispatch.owner;
    const injected = i + 1 < graph.depth and
        graph.frames[i + 1].installation == performer.installation;
    var code = first;
    var unseen = graph.program.blockCount();
    while (code != f.code) {
        std.debug.assert(unseen > 1);
        unseen -= 1;
        const block = graph.program.block(code).?;
        if (try hasChoice(block.body, removed, remaining)) return true;
        if (remaining.* == 0) return error.TooLarge;
        remaining.* -= 1;
        code = block.branch.?.target;
    }
    const start = f.pc + @as(usize, @intFromBool(injected));
    if (try hasChoice(f.block.body[0..start], removed, remaining)) return true;
    const first_edge = f.block.branch orelse return false;
    if (remaining.* == 0) return error.TooLarge;
    remaining.* -= 1;
    const selected = try hasChoice(f.block.body[start..], removed, remaining);
    return loopSelect(graph, f.code, first_edge.target, removed, selected, remaining);
}

fn inRemovedScope(graph: *const Graph, origin: usize, start: usize) bool {
    var j = start;
    while (j > origin + 1) {
        const caller = graph.frames[j - 1];
        switch (caller.block.body[caller.pc]) {
            .call => j -= 1,
            .handle, .interpret => {
                if (graph.frames[j].installation == j - 1) return false;
                j -= 1;
            },
            .perform => {
                const p_owner = caller.dispatch.owner;
                if (p_owner <= origin) return false;
                j = p_owner;
            },
            .request => |req| {
                if (req.successor_target == .performer and req.computation != null and j >= 2) {
                    const prev = graph.frames[j - 2];
                    if (prev.block.body[prev.pc] == .perform and prev.dispatch.owner == origin)
                        return true;
                }
                j -= 1;
            },
            else => return false,
        }
    }
    return j == origin + 1;
}

fn linkedPerform(graph: *const Graph, i: usize, caller: Frame, f: Frame, remaining: *usize) !bool {
    const origin = caller.dispatch.owner;
    const owner = graph.frames[origin];
    const live = caller.installation == origin;
    const body = graph.frames[origin + 1];
    if (live != (body.installation == origin)) return false;
    const handler = owner.block.body[owner.pc];
    if (!live) {
        if (handler == .handle and handler.handle.on_return != null and
            !try follows(graph, body, closureAt(graph, owner, handler.handle.body), remaining))
            return false;
        if (!inRemovedScope(graph, origin, i - 1)) return false;
    }
    if (f.installation != owner.installation) return false;
    const entered = closureAt(graph, owner, caller.clause);
    if (!try follows(graph, f, entered, remaining)) return false;
    if (live and caller.clause == owner.clause) return true;
    return couldSelect(graph, i, entered.block, remaining);
}

fn linked(graph: *const Graph, i: usize, remaining: *usize) !bool {
    const f = graph.frames[i];
    if (i == 0) {
        if (f.installation != null) return false;
        return follows(graph, f, .{ .block = graph.program.entry(), .capture = .unit }, remaining);
    }
    const caller = graph.frames[i - 1];
    const op = caller.block.body[caller.pc];
    switch (op) {
        .interpret => |h| {
            const install = if (!caller.converting and caller.route != .bare)
                i - 1
            else
                caller.installation;
            if (f.installation != install) return false;
            const slot = if (caller.converting) switch (caller.route) {
                .deep => h.on_return,
                .bare => h.on_bare,
                .successor => h.on_successor,
            } else h.body;
            return follows(graph, f, closureAt(graph, caller, slot), remaining);
        },
        .handle => |h| {
            if (f.installation == i - 1)
                return follows(graph, f, closureAt(graph, caller, h.body), remaining);
            if (f.installation != caller.installation) return false;
            if (h.on_return) |slot| {
                if (try follows(graph, f, closureAt(graph, caller, slot), remaining)) return true;
            }
            if (!h.allow_shallow) return false;
            return follows(graph, f, closureAt(graph, caller, h.body), remaining);
        },
        .perform => return linkedPerform(graph, i, caller, f, remaining),
        .call => |pair| {
            if (f.installation != caller.installation) return false;
            return follows(graph, f, closureAt(graph, caller, pair[0]), remaining);
        },
        .request => |request| {
            const slot = request.computation orelse return false;
            if (f.installation != caller.installation) {
                if (request.successor_target != .performer or i < 2) return false;
                const performer = graph.frames[i - 2];
                if (performer.block.body[performer.pc] != .perform) return false;
                if (f.installation != performer.installation) return false;
                const owner = graph.frames[performer.dispatch.owner];
                if (!offered(owner, owner.clause)) return false;
            }
            return follows(graph, f, closureAt(graph, caller, slot), remaining);
        },
        else => return false,
    }
}

fn validateLinks(graph: *const Graph, max_link_steps: usize) !void {
    var remaining = max_link_steps;
    for (0..graph.depth) |i| {
        if (!try linked(graph, i, &remaining)) return error.Malformed;
    }
    const last = graph.frames[graph.depth - 1];
    const op = last.block.body[last.pc];
    std.debug.assert(op == .request and op.request.repeatable);
}

/// Populate and verify the prepared trial graph using caller-owned storage and
/// `shells` workspace without allocating any per-block slot sort buffer.
pub fn materialize(prepared: Prepared, graph: *Graph, shells: []Shell) !void {
    std.debug.assert(graph.program == prepared.program);
    std.debug.assert(graph.frames.len == prepared.exact.frames);
    std.debug.assert(graph.values.len == prepared.exact.values);
    std.debug.assert(graph.closures.len == prepared.exact.closures);
    std.debug.assert(graph.cells.len == prepared.exact.cells);
    std.debug.assert(graph.records.len == prepared.exact.records);
    std.debug.assert(graph.limbs.len == prepared.exact.limbs);
    std.debug.assert(shells.len == prepared.heap_nodes);
    graph.depth = 0;
    graph.functions = 0;
    graph.locations = 0;
    graph.stored = 0;
    graph.used_limbs = 0;
    graph.installations = prepared.parsed.installations;
    var dec: Decoder = .{ .graph = graph, .shells = shells };
    var frames_in = prepared.parsed.frames.reader;
    var base: usize = 0;
    for (graph.frames, 0..) |*f, i| {
        const fh = try frames_in.frameHeader(std.math.maxInt(usize));
        const built = buildFrame(graph.program, fh, base);
        f.* = built.frame;
        var cursor = graph.program.slotCursor(f.code).?;
        for (0..fh.slot_count) |j| {
            const sort = (try cursor.next()) orelse return error.Malformed;
            graph.values[base + j] = try dec.value(&frames_in, sort);
        }
        try bindFrame(graph.frames[0..i], f, built.entered);
        base += f.block.first() + f.block.body.len;
    }
    std.debug.assert(frames_in.rest.len == 0 and base == graph.values.len);
    graph.depth = graph.frames.len;
    var nodes_in = prepared.parsed.nodes.reader;
    for (shells, 0..) |*shell, i| {
        if (i == dec.discovered) return error.Malformed;
        try dec.nodeRecord(&nodes_in, shell.*);
    }
    std.debug.assert(nodes_in.rest.len == 0);
    std.debug.assert(graph.used_limbs == graph.limbs.len);
    std.debug.assert(graph.functions == graph.closures.len and
        graph.locations == graph.cells.len and graph.stored == graph.records.len);
    try checkAcyclicClosures(graph.closures, std.mem.sliceAsBytes(shells));
    try validateLinks(graph, prepared.max_link_steps);
    const last = graph.frames[graph.depth - 1];
    const request = last.block.body[last.pc].request;
    if (prepared.parsed.pending_payload != graph.values[last.base + request.payload].bit)
        return error.Malformed;
}

/// Structurally and semantically verify a candidate cut without retaining a
/// runnable trial or selecting an expected checkpoint.
pub fn decodeInert(
    alloc: Allocator,
    program: *const Program,
    bytes: []const u8,
    limits: Limits,
) !void {
    const prepared = try prepare(program, bytes, null, limits);
    var records: []Datum = undefined;
    var frames: []Frame = undefined;
    var values: []Value = undefined;
    var closures: []Closure = undefined;
    var cells: []Value = undefined;
    var shells: []Shell = undefined;
    var limbs: []u32 = undefined;
    const memory = try context.reserve(alloc, .{
        .{ &records, prepared.exact.records },
        .{ &frames, prepared.exact.frames },
        .{ &values, prepared.exact.values },
        .{ &closures, prepared.exact.closures },
        .{ &cells, prepared.exact.cells },
        .{ &shells, prepared.heap_nodes },
        .{ &limbs, prepared.exact.limbs },
    });
    defer alloc.free(memory);
    var graph: Graph = .{
        .program = program,
        .frames = frames,
        .values = values,
        .closures = closures,
        .cells = cells,
        .records = records,
        .limbs = limbs,
    };
    try materialize(prepared, &graph, shells);
}
