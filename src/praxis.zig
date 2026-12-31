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
    pub const context = struct {
        const std = @import("std");
        const Allocator = std.mem.Allocator;

        pub const compileRoutes = derive.routes.build;
        pub const compileRound = derive.round.compile;
        pub const projectRound = derive.round.project;
        pub const issueRound = @import("round.zig").build;
        pub const Offer = derive.offer.Offer;

        pub fn classifyOffer(
            program: *const check.context.CheckedProgram,
            root: usize,
            limits: *data.DerivationLimits,
        ) !derive.offer.Offer {
            return derive.offer.classify(program, root, limits);
        }

        const periodic = data.context.periodic;
        const Trial = run.context.Dialog.Trial;
        const Path = Trial.ReturnPath;

        pub const Window = struct {
            client: usize,
            down: bool = true,
            grant: ?u8 = null,
        };

        pub const ReturnMap = struct {
            machine: periodic.Machine,
            program: *const check.context.CheckedProgram,
            inner: usize,
            count: usize,
            frames: [Path.max_depth]Path.Return,

            pub fn deinit(self: *ReturnMap, alloc: Allocator) void {
                self.machine.deinit(alloc);
                self.* = undefined;
            }

            fn assignment(
                self: *const ReturnMap,
                trial: *const Trial,
                limits: *data.DerivationLimits,
            ) !u32 {
                const path = try trial.returnPath(limits);
                if (path.program != self.program or path.inner != self.inner or
                    path.count != self.count) return error.DifferentPath;
                for (self.frames[0..self.count], path.frames[0..path.count]) |a, b| {
                    try limits.charge(1);
                    if (!std.meta.eql(a, b)) return error.DifferentPath;
                }
                try limits.charge(0);
                return path.conditions;
            }

            pub fn select(
                self: *const ReturnMap,
                trial: *const Trial,
                limits: *data.DerivationLimits,
            ) !run.context.Periodic {
                const index = try self.assignment(trial, limits);
                return .{ .cells = self.machine.cells, .state = self.machine.entries[index] };
            }
        };

        pub fn compileReturns(
            alloc: Allocator,
            trial: *const Trial,
            initial: u8,
            windows: []const Window,
            limits: *data.DerivationLimits,
        ) !ReturnMap {
            const path = try trial.returnPath(limits);
            if (windows.len == 0 or windows[0].client != path.inner or
                windows[0].grant != null) return error.DifferentPath;
            var sites: [Path.max_depth + 1]periodic.Site = undefined;
            var i: usize = 0;
            var width: u8 = 0;
            for (path.frames[0..path.count], 0..) |frame, index| {
                try limits.charge(1);
                if (index == 0 or path.frames[index - 1].call != frame.call) {
                    const down = try classifyOffer(path.program, frame.call, limits);
                    const cleanup = try classifyOffer(path.program, frame.target, limits);
                    if (down != .down or cleanup != .up) return error.Unsupported;
                }
                width += 1;
                const client = frame.client orelse continue;
                const w = windows[i];
                sites[i] = .{ .width = width, .down = w.down, .grant = w.grant };
                width = 0;
                i += 1;
                if (i >= windows.len or windows[i].client != client) return error.DifferentPath;
            }
            if (width != 0) return error.Unsupported;
            if (i + 1 != windows.len) return error.DifferentPath;
            const last = windows[i];
            sites[i] = .{ .width = 0, .down = last.down, .grant = last.grant };
            return .{
                .program = path.program,
                .inner = path.inner,
                .count = path.count,
                .frames = path.frames,
                .machine = try compilePeriodic(alloc, .{
                    .sites = sites[0 .. i + 1],
                    .initial = initial,
                }, limits),
            };
        }

        const checker = @import("simulation").periodic;
        pub const verifyPeriodic = checker.verify;
        pub const proposePeriodic = derive.periodic.build;

        pub fn compilePeriodic(
            alloc: Allocator,
            source: periodic.Source,
            limits: *data.DerivationLimits,
        ) !periodic.Machine {
            var space: derive.Workspace = undefined;
            var proposal = try derive.periodic.buildWithin(&space, alloc, source, limits);
            defer space.deinit();
            const prefix = space.stagedPrefix();
            var m = verifyPeriodic(space.allocator(), source, proposal.proof, limits) catch |err| {
                if (prefix == null) proposal.deinit();
                return err;
            };
            const bytes = prefix orelse {
                proposal.deinit();
                errdefer m.deinit(alloc);
                try limits.charge(0);
                return m;
            };
            try limits.charge(m.entries.len + m.cells.len);
            const storage = bytes[0..m.storage.len];
            const image = try checker.layout(storage, m.entries.len, m.cells.len);
            for (image.entries, m.entries, 0..) |*out, id, i| {
                try limits.pollScan(i);
                out.* = id;
            }
            for (image.cells, m.cells, 0..) |*out, cell, i| {
                try limits.pollScan(i);
                out.* = cell;
            }
            try limits.charge(0);
            space.retain(storage.len);
            return .{ .storage = storage, .entries = image.entries, .cells = image.cells };
        }

        pub fn distinguishPeriodic(
            cells: []const periodic.Cell,
            left: u32,
            right: u32,
            scratch: []periodic.Step,
            limits: *data.DerivationLimits,
        ) !?[]const periodic.Step {
            var a = left;
            var b = right;
            if (a == b) {
                try limits.charge(1);
                if (a >= cells.len) return error.InvalidMachine;
                return null;
            }
            for (scratch, 0..) |*step, index| {
                try limits.charge(1);
                if (a >= cells.len or b >= cells.len or a == b) return error.InvalidMachine;
                const x = cells[a];
                const y = cells[b];
                if (!std.meta.eql(x.sort, y.sort)) return error.DifferentSort;
                if (x.read != y.read) {
                    step.* = .read;
                    return scratch[0 .. index + 1];
                }
                if (x.down != y.down) {
                    step.* = .down;
                    a = x.down;
                    b = y.down;
                } else if (x.ret != y.ret) {
                    step.* = .ret;
                    a = x.ret;
                    b = y.ret;
                } else {
                    step.* = .up;
                    a = x.up;
                    b = y.up;
                }
            }
            return error.Exhausted;
        }

        pub const verifyRefinement = @import("simulation").refinement.verify;

        pub const Choice = struct {
            left: *const ReturnMap,
            right: *const ReturnMap,
            target: *const ReturnMap,
            supplement: derive.refinement.Solution,

            pub fn deinit(self: *Choice) void {
                self.supplement.deinit();
                self.* = undefined;
            }

            fn combine(a: u32, b: u32, r: u32) data.context.Pair {
                return .{ .old = @as(u64, a) << 32 | b, .target = r };
            }

            pub fn image(
                self: Choice,
                trial: *const Trial,
                limits: *data.DerivationLimits,
            ) !data.context.Pair {
                const index = try self.left.assignment(trial, limits);
                return combine(
                    self.left.machine.entries[index],
                    self.right.machine.entries[index],
                    self.target.machine.entries[index],
                );
            }

            pub const Grant = struct {
                revision: u64,
                right: u64,
                retention: @FieldType(host.context.Permit, "retention"),
            };

            pub const Prepared = struct {
                scope: host.context.Scope,
                reservation: ?host.context.Reservation,
            };

            pub fn prepare(
                self: Choice,
                trial: *const Trial,
                grant: Grant,
                slot: *host.context.Slot,
                limits: *data.DerivationLimits,
            ) !Prepared {
                const subject = trial.subject() orelse return error.Inert;
                const pair = try self.image(trial, limits);
                const scope = host.context.Scope{
                    .subject = subject,
                    .old = pair.old,
                    .revision = grant.revision,
                    .right = grant.right,
                };
                const table = self.supplement.table;
                try limits.charge(3 * (1 + @as(u64, std.math.log2_int(usize, table.image.len))));
                const label = try table.save(pair.old, pair.target);
                try limits.charge(0);
                return .{
                    .scope = scope,
                    .reservation = if (label) |value|
                        try slot.stageWithin(scope, grant.retention, value, limits)
                    else
                        null,
                };
            }
        };

        pub fn compileChoice(
            alloc: Allocator,
            left: *const ReturnMap,
            right: *const ReturnMap,
            target: *const ReturnMap,
            limits: *data.DerivationLimits,
        ) !Choice {
            const n = left.machine.entries.len;
            for ([_]*const ReturnMap{ right, target }) |other| {
                if (left.program != other.program or left.inner != other.inner or
                    left.count != other.count or n != other.machine.entries.len)
                    return error.DifferentPath;
                for (0..left.count) |i| {
                    try limits.charge(1);
                    if (!std.meta.eql(left.frames[i], other.frames[i])) return error.DifferentPath;
                }
            }
            const Pair = data.context.Pair;
            if (n > limits.max_edges or n > limits.max_frontier_bytes / (2 * @sizeOf(Pair)))
                return error.Exhausted;
            try limits.charge(n);
            var space = try derive.Workspace.initForScratch(alloc, Pair, n);
            defer space.deinit();
            var solution = blk: {
                const pairs = try space.temporary(Pair, n);
                defer space.release(pairs);
                for (pairs, 0..) |*pair, i| {
                    try limits.pollScan(i);
                    pair.* = Choice.combine(
                        left.machine.entries[i],
                        right.machine.entries[i],
                        target.machine.entries[i],
                    );
                }
                limits.max_frontier_bytes -= n * @sizeOf(Pair);
                defer limits.max_frontier_bytes += n * @sizeOf(Pair);
                break :blk try compileRefinement(space.allocator(), pairs, limits);
            };
            errdefer solution.deinit();
            try limits.charge(0);
            space.finish(&solution);
            return .{ .left = left, .right = right, .target = target, .supplement = solution };
        }

        pub fn compileRefinement(
            alloc: Allocator,
            source: []const data.context.Pair,
            limits: *data.DerivationLimits,
        ) !derive.refinement.Solution {
            var prepared = try derive.refinement.build(alloc, source, limits);
            errdefer prepared.solution.deinit();
            try @import("simulation").refinement.verifyWithin(
                alloc,
                source,
                prepared.solution.table,
                limits,
                prepared.work,
            );
            try limits.charge(0);
            return prepared.solution;
        }

        pub fn verifySupport(
            alloc: Allocator,
            source: law.context.Support,
            table: data.context.SupportTable,
            order: law.context.Order,
            result: data.context.SupportResult,
            limits: *data.DerivationLimits,
        ) !void {
            try source.validateDimensions(limits);
            try @import("simulation").support.verify(alloc, source, table, order, result, limits);
        }

        pub fn compileSupport(
            alloc: Allocator,
            source: law.context.Support,
            order: law.context.Order,
            limits: *data.DerivationLimits,
        ) !derive.support.Solution {
            try source.validate(limits);
            const proof = @import("simulation").support;
            var solution = blk: {
                const proposal = try derive.support.propose(alloc, source, order, limits);
                errdefer alloc.free(proposal.labels);
                try proof.prepare(
                    source,
                    proposal.labels,
                    proposal.cells,
                    order,
                    proposal.pathLen(),
                    limits,
                );
                break :blk try derive.support.emit(alloc, source, order, proposal, limits);
            };
            errdefer solution.deinit();
            try proof.finish(alloc, source, solution.table, order, solution.result, limits);
            try limits.charge(0);
            return solution;
        }

        const verify = @import("simulation").context.verifyLate;

        pub fn verifyLate(
            alloc: Allocator,
            source: law.context.Late,
            machine: data.Machine,
            classes: []const u32,
            limits: *data.DerivationLimits,
        ) !void {
            _ = try verify(alloc, source, machine, classes, limits);
        }

        pub const LateReport = struct {
            raw_states: usize = 0,
            rounds: usize = 0,
            states: usize = 0,
            edges: usize = 0,
            proof_bytes: usize = 0,
            frontier_bytes: usize = 0,
        };

        pub const LateImage = Image(check.Identity);
        pub const JoinImage = Image(run.context.JoinIdentity);
        const Limits = data.DerivationLimits;
        const action_proof = @import("simulation").action;

        fn Image(comptime Identity: type) type {
            return struct {
                allocator: Allocator,
                bytes: []const u8,
                expected: Identity,
                report: LateReport = .{},

                pub fn deinit(self: *@This()) void {
                    self.allocator.free(self.bytes);
                    self.* = undefined;
                }
            };
        }

        pub fn compileLate(alloc: Allocator, source: law.context.Late, limits: *Limits) !LateImage {
            return issueLate(false, alloc, source, limits);
        }

        pub fn compileLateJoin(
            alloc: Allocator,
            source: law.context.Late,
            limits: *Limits,
        ) !JoinImage {
            return issueLate(true, alloc, source, limits);
        }

        fn machineBytes(m: data.Machine) u64 {
            return @as(u64, std.mem.sliceAsBytes(m.states).len) + std.mem.sliceAsBytes(m.edges).len;
        }

        fn verifyAndRefine(
            comptime join: bool,
            alloc: Allocator,
            source: law.context.Late,
            result: *const quotient.Result,
            limits: *Limits,
            peak: *usize,
        ) !?derive.action.Result {
            const online = result.machine;
            const frontier = limits.max_frontier_bytes;
            defer limits.max_frontier_bytes = frontier;
            const held = if (join) machineBytes(online) else 0;
            if (held > frontier) return error.Exhausted;
            limits.max_frontier_bytes -= @intCast(held);
            const verification = try verify(alloc, source, online, result.classes, limits);
            peak.* = @max(peak.*, frontier - limits.max_frontier_bytes + verification);
            if (!join) return null;
            const compatible = try action_proof.compatible(alloc, online, limits);
            const compat_bytes = @as(usize, @intCast(held)) +
                (online.states.len - 1) * 2 * @sizeOf(u32);
            peak.* = @max(peak.*, compat_bytes);
            if (compatible) return null;
            var actions = try derive.action.build(alloc, online, limits);
            errdefer actions.deinit();
            peak.* = @max(peak.*, frontier - limits.max_frontier_bytes + actions.frontier_bytes);
            const graph = machineBytes(actions.machine);
            if (graph > limits.max_frontier_bytes) return error.Exhausted;
            limits.max_frontier_bytes -= @intCast(graph);
            try action_proof.verify(alloc, online, actions.machine, limits);
            const refine_bytes: usize = @intCast(
                held + graph + action_proof.frontierBytes(actions.machine),
            );
            peak.* = @max(peak.*, refine_bytes);
            return actions;
        }

        fn issueLate(
            comptime join: bool,
            alloc: Allocator,
            source: law.context.Late,
            limits: *Limits,
        ) !(if (join) JoinImage else LateImage) {
            try limits.charge(1 + 4 * @as(u64, @min(source.tables.len, 256)));
            const binding = if (join) try source.joinBinding() else try source.binding();
            var storage = derive.Workspace.init(alloc);
            defer storage.deinit();
            const scratch = storage.allocator();
            var image: if (join) JoinImage else LateImage = built: {
                var peak: usize = undefined;
                var result = try derive.late.lower(scratch, source, limits, &peak, join);
                defer result.deinit();
                var actions = try verifyAndRefine(join, scratch, source, &result, limits, &peak);
                defer if (actions) |*owned| owned.deinit();
                const machine = if (actions) |a| a.machine else result.machine;
                const encode_cost = 2 * @as(u64, machine.states.len) +
                    4 * @as(u64, machine.edges.len);
                try limits.charge(encode_cost);
                const expected = try check.identity(machine, binding);
                const bytes = try check.encode(scratch, machine, binding);
                errdefer scratch.free(bytes);
                try limits.charge(0);
                break :built .{
                    .allocator = alloc,
                    .bytes = bytes,
                    .expected = if (join) .{ .identity = expected } else expected,
                    .report = .{
                        .raw_states = result.classes.len,
                        .rounds = result.rounds.len,
                        .states = machine.states.len,
                        .edges = machine.edges.len,
                        .proof_bytes = result.round_capacity * @sizeOf(quotient.Round) +
                            result.rounds.len * std.mem.sliceAsBytes(result.classes).len,
                        .frontier_bytes = peak,
                    },
                };
            };
            image.bytes = storage.keepBytes(image.bytes);
            return image;
        }
    };

    pub const ScopedImage = struct {
        bytes: []const u8,
        entry: run.Entry,
    };

    pub const verifyScope = @import("simulation").verifyScope;

    pub fn compileScope(
        alloc: @import("std").mem.Allocator,
        source: language.Scope,
        limits: data.DerivationLimits,
        out: []u8,
    ) !ScopedImage {
        var budget = limits;
        var local: [512]u8 align(@alignOf(quotient.Round)) = undefined;
        var scratch = @import("std").heap.BufferFirstAllocator.init(&local, alloc);
        var result = try derive.emit.scoped(scratch.allocator(), source, &budget);
        defer result.deinit();
        const machine = result.machine;
        try verifyScope(source, machine, result.classes, &budget);
        try budget.charge(1 + 2 * (machine.states.len + machine.edges.len));
        const binding = source.binding();
        const id = try check.identity(machine, binding);
        try budget.charge(0);
        return .{
            .bytes = try check.encodeInto(machine, binding, out),
            .entry = .{
                .identity = id,
                .class = result.classes[@backingInt(language.Scope.State.paused)],
            },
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
        selected: law.Port,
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
            const sim = @import("simulation");
            const truth = try sim.evaluate(
                self.term,
                self.promise,
                self.binding,
                self.selected,
                &budget,
            );
            try sim.verify(
                truth,
                self.promise,
                self.quotient.machine,
                self.quotient.classes,
                &budget,
            );
        }
        pub fn identity(self: *const Product) !check.Identity {
            try self.verify();
            return check.identity(self.quotient.machine, self.binding);
        }
    };

    pub const Offer = struct {
        term: language.Term,
        promise: language.Promise,
        binding: [32]u8,
        port: law.Port,

        pub fn compile(
            self: Offer,
            alloc: @import("std").mem.Allocator,
            budget: *data.DerivationLimits,
        ) !Product {
            const sim = @import("simulation");
            const truth = try sim.evaluate(
                self.term,
                self.promise,
                self.binding,
                self.port,
                budget,
            );
            const emitted = try derive.emit.lower(alloc, self.port, self.promise, budget);
            var product = Product{
                .term = self.term,
                .promise = self.promise,
                .binding = self.binding,
                .selected = emitted.selected,
                .quotient = emitted.quotient,
            };
            errdefer product.deinit();
            try sim.verify(
                truth,
                product.promise,
                product.quotient.machine,
                product.quotient.classes,
                budget,
            );
            return product;
        }
    };

    pub fn prepare(
        term: language.Term,
        promise: language.Promise,
        budget: *data.DerivationLimits,
    ) !Offer {
        try budget.charge(1 + 2 * @as(u64, term.len));
        const binding = try term.binding(promise);
        try budget.charge(2 * @as(u64, term.len) + 32 + 16);
        return .{
            .term = term,
            .promise = promise,
            .binding = binding,
            .port = try law.derive(term),
        };
    }

    pub fn compile(
        alloc: @import("std").mem.Allocator,
        term: language.Term,
        promise: language.Promise,
        limits: derive.quotient.Limits,
    ) !Product {
        var budget = limits;
        const offer = try prepare(term, promise, &budget);
        return offer.compile(alloc, &budget);
    }
};
