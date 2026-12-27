const std = @import("std");
const Workspace = @import("workspace.zig");
const Allocator = std.mem.Allocator;

const max_block = std.math.maxInt(usize) / 4;
const slot_bytes = 1 + @sizeOf([]const u8) + @sizeOf(u32);
const max_slots = std.math.floorPowerOfTwo(u32, @min(std.math.maxInt(u32), max_block / slot_bytes));
const max_index_rows: u32 = @intCast(
    @as(u64, max_slots) * std.hash_map.default_max_load_percentage / 100,
);

fn wrap(head: usize, offset: usize, size: usize) usize {
    const tail = size - head;
    return if (offset < tail) head + offset else offset - tail;
}

pub const Order = enum { newest_first, oldest_first };
pub const Visibility = enum { terminal, terminal_and_work };
pub const Contract = struct {
    latest_switch: ?usize,
    order: Order = .newest_first,
    visibility: Visibility = .terminal,
};
pub const Limits = struct {
    max_classes: u32 = 8192,
    max_coordinates: usize = 32768,
    max_work: usize = 100_000_000,
    max_window_bytes: usize = 1 << 20,
};
pub const Error = Allocator.Error || error{
    InvalidHandler,
    InvalidSymbol,
    InvalidQuery,
    InvalidClass,
    IncompatibleSummary,
    CapacityExceeded,
    UnsupportedOrder,
    DerivationLimit,
    WrongPhase,
    WrongCheckpoint,
    CounterExhausted,
};

const Ticket = enum(usize) {
    _,

    var next = std.atomic.Value(usize).init(1);

    fn issue() Error!Ticket {
        var id = next.load(.monotonic);
        while (id != std.math.maxInt(usize)) {
            id = next.cmpxchgWeak(id, id + 1, .monotonic, .monotonic) orelse
                return @fromBackingInt(@intCast(id));
        }
        return error.CounterExhausted;
    }
};

fn StreamCore(comptime alphabet: usize, comptime states: usize) type {
    return struct {
        pub const Handler = [alphabet][states]u8;
        pub const Query = struct {
            first: u32,
            second: u32,
            after: usize,
            seed: u8,

            pub fn validate(self: Query, count: usize, cap: ?usize) Error!void {
                if (self.first >= count or self.second >= count or self.seed >= states) {
                    return error.InvalidQuery;
                }
                if (cap) |k| if (self.after > k) return error.InvalidQuery;
            }

            pub fn apply(self: *Query, handlers: []const Handler, symbol: u8) void {
                const which = if (self.after > 0) self.first else self.second;
                self.seed = handlers[which][symbol][self.seed];
                self.after -|= 1;
            }
        };

        pub const Row = struct { answers: []const u8, edges: [alphabet]u32 };
        pub const Index = std.StringHashMapUnmanaged(u32);
        pub const Origin = [32]u8;
        pub const Summary = struct {
            origin: Origin,
            class: u32,

            pub fn initial(origin: Origin) Summary {
                return .{ .origin = origin, .class = 0 };
            }
        };

        pub const Table = struct {
            allocator: Allocator,
            origin: Origin,
            handlers: []const Handler,
            cap: usize,
            order: Order,
            rows: []const Row,
            capacity: usize,
            storage: ?[]u8 = null,

            pub fn freeRows(self: *const Table) void {
                if (self.storage) |bytes| return self.allocator.free(bytes);
                for (self.rows) |row| self.allocator.free(row.answers);
                self.allocator.free(self.rows.ptr[0..self.capacity]);
            }

            pub fn deinit(self: *Table) void {
                self.freeRows();
                self.allocator.free(self.handlers);
                self.* = undefined;
            }

            pub fn count(self: *const Table) usize {
                return self.rows.len;
            }

            pub fn initial(self: *const Table) Summary {
                return .initial(self.origin);
            }

            pub fn rowFor(self: *const Table, summary: Summary) Error!*const Row {
                if (!std.mem.eql(u8, &summary.origin, &self.origin)) {
                    return error.IncompatibleSummary;
                }
                if (summary.class >= self.count()) return error.InvalidClass;
                return &self.rows[summary.class];
            }

            pub fn push(self: *const Table, summary: Summary, symbol: u8) Error!Summary {
                const row = try self.rowFor(summary);
                if (symbol >= alphabet) return error.InvalidSymbol;
                return .{ .origin = self.origin, .class = row.edges[symbol] };
            }

            pub fn answer(self: *const Table, summary: Summary, query: Query) Error!u8 {
                const row = try self.rowFor(summary);
                try query.validate(self.handlers.len, self.cap);
                const first: usize = if (self.cap == 0) 0 else query.first;
                const pair = first * self.handlers.len + query.second;
                const test_index = pair * (self.cap + 1) + query.after;
                return row.answers[test_index * states + query.seed];
            }
        };

        pub const Builder = struct {
            allocator: Allocator,
            handlers: []const Handler,
            cap: usize,
            order: Order,
            rows: std.ArrayList(Row) = .empty,

            pub fn intern(self: *Builder, seen: *Index, answers: []const u8, max: u32) Error!u32 {
                if (seen.get(answers)) |class| return class;
                if (self.rows.items.len >= max) return error.DerivationLimit;
                const class: u32 = @intCast(self.rows.items.len);
                if (class == self.rows.capacity) {
                    const next_cap = @min(max, 2 * class + 1);
                    try self.rows.ensureTotalCapacityPrecise(self.allocator, next_cap);
                }
                const owned = try self.allocator.dupe(u8, answers);
                errdefer self.allocator.free(owned);
                try seen.putNoClobber(self.allocator, owned, class);
                self.rows.appendAssumeCapacity(.{ .answers = owned, .edges = undefined });
                return class;
            }

            pub fn advance(self: *const Builder, from: []const u8, symbol: u8, to: []u8) void {
                const first_count = if (self.cap == 0) 1 else self.handlers.len;
                var base: usize = 0;
                for (self.handlers[0..first_count]) |*first| {
                    for (self.handlers) |*second| {
                        for (0..self.cap + 1) |after| {
                            const action = if (after == 0) &second[symbol] else &first[symbol];
                            const older = if (after == 0) base else base - states;
                            for (action, 0..) |next, seed| {
                                to[base + seed] = switch (self.order) {
                                    .newest_first => from[older + next],
                                    .oldest_first => action[from[base + seed]],
                                };
                            }
                            base += states;
                        }
                    }
                }
            }
        };

        pub const Ring = struct {
            tail: union(enum) { whole: Origin, folded: Summary },
            head: usize = 0,
            len: usize = 0,

            pub fn init(table: *const Table) Ring {
                return .{ .tail = .{ .whole = table.origin } };
            }

            pub fn summary(self: Ring) Summary {
                return switch (self.tail) {
                    .whole => |origin| .initial(origin),
                    .folded => |saved| saved,
                };
            }

            pub fn absorb(self: *Ring, table: *const Table, symbol: u8) Error!void {
                const next = try table.push(self.summary(), symbol);
                self.tail = .{ .folded = next };
            }

            pub fn push(
                self: *Ring,
                table: *const Table,
                storage: []u8,
                cap: usize,
                symbol: u8,
            ) Error!void {
                if (symbol >= alphabet) return error.InvalidSymbol;
                if (self.len == cap) {
                    if (cap == 0 or table.order == .oldest_first) return self.absorb(table, symbol);
                    try self.absorb(table, storage[self.head]);
                    self.head = (self.head + 1) % storage.len;
                    self.len -= 1;
                } else _ = try table.rowFor(self.summary());
                storage[wrap(self.head, self.len, storage.len)] = symbol;
                self.len += 1;
            }

            pub fn symbolAt(self: Ring, storage: []const u8, offset: usize) u8 {
                return storage[wrap(self.head, offset, storage.len)];
            }

            pub fn finish(self: Ring, table: *const Table, query: Query) Error!u8 {
                if (self.tail == .folded) return table.answer(self.tail.folded, query);
                _ = try table.rowFor(self.summary());
                return query.seed;
            }
        };
    };
}

fn StreamSession(comptime alphabet: usize, comptime states: usize) type {
    const Core = StreamCore(alphabet, states);
    return struct {
        pub const Representation = enum { table, window, persistent };
        pub const Reply = union(enum) {
            pending,
            terminal: u8,
            terminal_and_work: struct { result: u8, calls: usize },
        };

        const Node = struct { symbol: u8, next: ?*Node = null };
        const Stack = struct {
            handlers: []const Core.Handler,
            first: ?*Node = null,
            last: ?*Node = null,

            fn append(self: *Stack, allocator: Allocator, order: Order, symbol: u8) Error!void {
                const node = try allocator.create(Node);
                node.* = .{ .symbol = symbol };
                if (order == .newest_first) {
                    node.next = self.first;
                    self.first = node;
                } else {
                    if (self.last) |tail| tail.next = node else self.first = node;
                    self.last = node;
                }
            }

            fn freeNodes(self: *Stack, allocator: Allocator, order: Order) void {
                if (order == .oldest_first) {
                    var remaining = self.first;
                    self.first = null;
                    while (remaining) |node| {
                        remaining = node.next;
                        node.next = self.first;
                        self.first = node;
                    }
                }
                while (self.first) |node| {
                    self.first = node.next;
                    allocator.destroy(node);
                }
            }
        };

        pub const Machine = union(Representation) {
            table: struct { code: Core.Table, summary: Core.Summary },
            window: struct { code: Core.Table, buffer: []u8, ring: Core.Ring },
            persistent: Stack,
        };
        const Cursor = struct {
            query: Core.Query,
            next: ?*const Node = null,
            calls: usize = 0,
        };
        const Phase = union(enum) { open, sealed: Cursor };
        pub const Owner = struct {
            allocator: Allocator,
            contract: Contract,
            allocation_len: usize,
            machine: Machine,
            status: union(enum) {
                active: Phase,
                pushing,
                parked: struct { phase: Phase, ticket: Ticket },
                delivered,
            } = .{ .active = .open },

            fn active(self: *Owner) Error!*Phase {
                if (self.status != .active) return error.WrongPhase;
                return &self.status.active;
            }
        };

        pub const Session = opaque {
            fn state(self: *Session) *Owner {
                return @ptrCast(@alignCast(self));
            }

            pub fn deinit(self: *Session) void {
                const owner = self.state();
                const alloc = owner.allocator;
                const storage = switch (owner.machine) {
                    .table => |*t| blk: {
                        t.code.freeRows();
                        break :blk std.mem.sliceAsBytes(t.code.handlers);
                    },
                    .window => |*w| blk: {
                        alloc.free(w.buffer);
                        w.code.freeRows();
                        break :blk std.mem.sliceAsBytes(w.code.handlers);
                    },
                    .persistent => |*stack| blk: {
                        stack.freeNodes(alloc, owner.contract.order);
                        break :blk std.mem.sliceAsBytes(stack.handlers);
                    },
                };
                const allocation = storage.ptr[0..owner.allocation_len];
                alloc.destroy(owner);
                alloc.free(allocation);
            }

            pub fn representation(self: *Session) Representation {
                return self.state().machine;
            }

            pub fn push(self: *Session, symbol: u8) Error!void {
                const owner = self.state();
                if ((try owner.active()).* != .open) return error.WrongPhase;
                if (symbol >= alphabet) return error.InvalidSymbol;
                switch (owner.machine) {
                    .table => |*t| t.summary = try t.code.push(t.summary, symbol),
                    .window => |*w| try w.ring.push(&w.code, w.buffer, w.buffer.len, symbol),
                    .persistent => |*s| {
                        owner.status = .pushing;
                        defer owner.status = .{ .active = .open };
                        try s.append(owner.allocator, owner.contract.order, symbol);
                    },
                }
            }

            pub fn seal(self: *Session, query: Core.Query) Error!void {
                const owner = self.state();
                if ((try owner.active()).* != .open) return error.WrongPhase;
                var cursor = Cursor{ .query = query };
                switch (owner.machine) {
                    .table => |*t| cursor.query.seed = try t.code.answer(t.summary, query),
                    .window => |*w| try query.validate(w.code.handlers.len, w.buffer.len),
                    .persistent => |*s| {
                        try query.validate(s.handlers.len, owner.contract.latest_switch);
                        cursor.next = s.first;
                    },
                }
                owner.status.active = .{ .sealed = cursor };
            }

            pub fn reply(self: *Session, budget: usize) Error!Reply {
                const owner = self.state();
                const phase = try owner.active();
                if (phase.* != .sealed) return error.WrongPhase;
                const cursor = &phase.sealed;
                var remaining = budget;
                switch (owner.machine) {
                    .table => {},
                    .window => |*w| {
                        while (cursor.calls < w.ring.len) {
                            if (remaining == 0) return .pending;
                            const offset = switch (w.code.order) {
                                .newest_first => w.ring.len - 1 - cursor.calls,
                                .oldest_first => cursor.calls,
                            };
                            cursor.query.apply(w.code.handlers, w.ring.symbolAt(w.buffer, offset));
                            cursor.calls += 1;
                            remaining -= 1;
                        }
                        cursor.query.seed = try w.ring.finish(&w.code, cursor.query);
                    },
                    .persistent => |*s| while (cursor.next) |node| {
                        if (remaining == 0) return .pending;
                        cursor.query.apply(s.handlers, node.symbol);
                        cursor.next = node.next;
                        cursor.calls += 1;
                        remaining -= 1;
                    },
                }
                const result = cursor.query.seed;
                const calls = cursor.calls;
                owner.status = .delivered;
                return switch (owner.contract.visibility) {
                    .terminal => .{ .terminal = result },
                    .terminal_and_work => .{ .terminal_and_work = .{
                        .result = result,
                        .calls = calls,
                    } },
                };
            }

            pub fn checkpoint(self: *Session) Error!Ticket {
                const owner = self.state();
                const active = (try owner.active()).*;
                const ticket = try Ticket.issue();
                owner.status = .{ .parked = .{ .phase = active, .ticket = ticket } };
                return ticket;
            }

            pub fn restore(self: *Session, ticket: Ticket) Error!void {
                const owner = self.state();
                if (owner.status != .parked or owner.status.parked.ticket != ticket) {
                    return error.WrongCheckpoint;
                }
                const resumed = owner.status.parked.phase;
                owner.status = .{ .active = resumed };
            }
        };
    };
}

pub fn Stream(comptime alphabet: usize, comptime states: usize) type {
    if (alphabet == 0 or alphabet > 256 or states == 0 or states > 256) {
        @compileError("Symbols and handler states must form nonempty byte domains");
    }
    const Core = StreamCore(alphabet, states);
    const Runtime = StreamSession(alphabet, states);
    return struct {
        pub const Handler = Core.Handler;
        pub const Query = Core.Query;
        const Row = Core.Row;
        const Index = Core.Index;
        const Origin = Core.Origin;
        pub const Summary = Core.Summary;
        pub const Table = Core.Table;
        const Builder = Core.Builder;
        const Ring = Core.Ring;

        fn validate(handlers: []const Handler) Error!void {
            if (handlers.len == 0 or handlers.len > std.math.maxInt(u32)) {
                return error.InvalidHandler;
            }
            for (handlers) |*handler| {
                for (handler) |*outputs| {
                    for (outputs) |output| if (output >= states) return error.InvalidHandler;
                }
            }
        }

        fn tableOrigin(handlers: []const Handler, cap: usize, order: Order) Origin {
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            hash.update("Praxis/Stream/1");
            hash.update(&.{ alphabet - 1, states - 1, @intFromBool(order == .newest_first) });
            var depth: [8]u8 = undefined;
            std.mem.writeInt(u64, &depth, cap, .little);
            hash.update(&depth);
            for (handlers) |*handler| {
                for (handler) |*outputs| hash.update(outputs);
            }
            return hash.finalResult();
        }

        pub fn derive(
            allocator: Allocator,
            handlers: []const Handler,
            cap: usize,
            order: Order,
            limits: Limits,
        ) Error!Table {
            try validate(handlers);
            if (!supportsTable(cap, order)) return error.UnsupportedOrder;
            const shape = dimensions(handlers.len, cap, limits) orelse return error.DerivationLimit;
            var budget = limits;
            const owned = try allocator.dupe(Handler, handlers);
            errdefer allocator.free(owned);
            return deriveWithin(allocator, owned, shape, order, &budget);
        }

        fn supportsTable(cap: usize, order: Order) bool {
            return cap == 0 or order == .newest_first;
        }

        const Dimensions = struct { cap: usize, width: usize, max_rows: u32 };

        fn dimensions(count: usize, cap: usize, limits: Limits) ?Dimensions {
            const first_count = if (cap == 0) 1 else count;
            const max_switches =
                @min(limits.max_coordinates, max_block) / first_count / count / states;
            if (cap >= max_switches) return null;
            const width = first_count * count * states * (cap + 1);
            const max_rows = @min(
                limits.max_classes,
                max_index_rows,
                max_block / @sizeOf(Row),
                limits.max_work / width / alphabet,
            );
            if (max_rows == 0) return null;
            return .{ .cap = cap, .width = width, .max_rows = max_rows };
        }

        fn windowDimensions(count: usize, cap: usize, limits: Limits) ?Dimensions {
            if (cap == 0 or cap > @min(limits.max_window_bytes, max_block)) return null;
            return dimensions(count, 0, limits);
        }

        fn deriveWithin(
            allocator: Allocator,
            handlers: []const Handler,
            shape: Dimensions,
            order: Order,
            limits: *Limits,
        ) Error!Table {
            var workspace = Workspace.init(allocator);
            defer workspace.deinit();
            var table = try buildTable(workspace.allocator(), handlers, shape, order, limits);
            workspace.finish(&table);
            return table;
        }

        fn buildTable(
            allocator: Allocator,
            handlers: []const Handler,
            shape: Dimensions,
            order: Order,
            limits: *Limits,
        ) Error!Table {
            const cap = shape.cap;
            var table = Builder{
                .allocator = allocator,
                .handlers = handlers,
                .order = order,
                .cap = cap,
            };
            errdefer {
                for (table.rows.items) |row| allocator.free(row.answers);
                table.rows.deinit(allocator);
            }
            var seen: Index = .empty;
            defer seen.deinit(allocator);
            const scratch = try allocator.alloc(u8, shape.width);
            defer allocator.free(scratch);
            for (scratch, 0..) |*entry, i| entry.* = @intCast(i % states);
            _ = try table.intern(&seen, scratch, shape.max_rows);
            var current: usize = 0;
            while (current < table.rows.items.len) : (current += 1) {
                const from = table.rows.items[current].answers;
                for (0..alphabet) |symbol| {
                    limits.max_work -= shape.width;
                    table.advance(from, @intCast(symbol), scratch);
                    const next = try table.intern(&seen, scratch, shape.max_rows);
                    table.rows.items[current].edges[symbol] = next;
                }
            }
            return .{
                .allocator = allocator,
                .origin = tableOrigin(handlers, cap, order),
                .handlers = handlers,
                .order = order,
                .cap = cap,
                .rows = table.rows.items,
                .capacity = table.rows.capacity,
            };
        }

        pub fn Window(comptime capacity: usize) type {
            return struct {
                const Self = @This();
                table: *const Table,
                cap: usize,
                ring: Ring,
                buffer: [capacity]u8 = @splat(0),

                pub fn init(table: *const Table, cap: usize) Error!Self {
                    if (cap > capacity) return error.CapacityExceeded;
                    try checkTable(table);
                    return .{ .table = table, .cap = cap, .ring = .init(table) };
                }

                fn checkTable(table: *const Table) Error!void {
                    if (table.cap != 0 or table.order != .newest_first) {
                        return error.IncompatibleSummary;
                    }
                }

                fn checkLimit(self: *const Self) Error!void {
                    try checkTable(self.table);
                    if (self.cap > capacity or self.cap < self.ring.len) {
                        return error.IncompatibleSummary;
                    }
                    if (self.ring.tail == .folded and self.cap != self.ring.len) {
                        return error.IncompatibleSummary;
                    }
                }

                pub fn push(self: *Self, symbol: u8) Error!void {
                    try self.checkLimit();
                    try self.ring.push(self.table, &self.buffer, self.cap, symbol);
                }

                pub fn extend(self: *Self, symbol: u8) Error!void {
                    try self.checkLimit();
                    if (self.cap == capacity) return error.CapacityExceeded;
                    try self.ring.push(self.table, &self.buffer, self.cap + 1, symbol);
                    self.cap += 1;
                }

                pub fn answer(self: *const Self, query: Query) Error!u8 {
                    try self.checkLimit();
                    try query.validate(self.table.handlers.len, self.cap);
                    var current = query;
                    var left = self.ring.len;
                    while (left > 0) {
                        left -= 1;
                        current.apply(self.table.handlers, self.ring.symbolAt(&self.buffer, left));
                    }
                    return self.ring.finish(self.table, current);
                }
            };
        }

        pub const Representation = Runtime.Representation;
        pub const Reply = Runtime.Reply;
        const Machine = Runtime.Machine;
        const Owner = Runtime.Owner;
        pub const Checkpoint = Ticket;
        pub const Session = Runtime.Session;

        fn bounded(
            allocator: Allocator,
            handlers: []const Handler,
            cap: usize,
            order: Order,
            first: Dimensions,
            limits: Limits,
        ) Error!Machine {
            var budget = limits;
            var shape = first;
            if (shape.cap == cap) {
                if (deriveWithin(allocator, handlers, shape, order, &budget)) |table| {
                    return .{ .table = .{ .code = table, .summary = table.initial() } };
                } else |err| {
                    if (err != error.DerivationLimit) return err;
                    shape = windowDimensions(handlers.len, cap, budget) orelse return err;
                }
            }
            const summary = try deriveWithin(allocator, handlers, shape, order, &budget);
            errdefer summary.freeRows();
            const buffer = try allocator.alloc(u8, cap);
            return .{ .window = .{ .code = summary, .buffer = buffer, .ring = .init(&summary) } };
        }

        pub const Observer = struct {
            latest_switch: ?usize,
            visibility: Visibility = .terminal,
        };

        pub fn lower(
            allocator: Allocator,
            generator: @import("law").Generator(alphabet),
            handlers: []const Handler,
            observer: Observer,
            limits: Limits,
        ) !*Session {
            try generator.validate();
            try validate(handlers);
            const newest = generator.body[0] == .consume;
            const mapping = generator.body[@intFromBool(!newest)].consume;
            const contract = Contract{
                .latest_switch = observer.latest_switch,
                .order = if (newest) .newest_first else .oldest_first,
                .visibility = observer.visibility,
            };
            return start(allocator, handlers, contract, limits, .{ .generator = mapping });
        }

        pub fn compile(
            allocator: Allocator,
            handlers: []const Handler,
            contract: Contract,
            limits: Limits,
        ) Error!*Session {
            try validate(handlers);
            return start(allocator, handlers, contract, limits, .direct);
        }

        fn start(
            allocator: Allocator,
            handlers: []const Handler,
            contract: Contract,
            limits: Limits,
            source: union(enum) { direct, generator: [alphabet]u8 },
        ) Error!*Session {
            var first: ?Dimensions = null;
            if (contract.latest_switch) |cap| {
                if (contract.visibility == .terminal) {
                    if (supportsTable(cap, contract.order)) {
                        first = dimensions(handlers.len, cap, limits);
                    }
                    if (first == null) first = windowDimensions(handlers.len, cap, limits);
                    if (first == null and source == .direct) return error.DerivationLimit;
                }
            }
            const owned = try allocator.alloc(Handler, handlers.len);
            var storage = std.mem.sliceAsBytes(owned);
            errdefer allocator.free(storage);
            {
                const end_ptr = storage.ptr + storage.len;
                const padding = std.mem.alignPointerOffset(end_ptr, @alignOf(Owner)) orelse 0;
                if (padding != 0 and allocator.resize(storage, storage.len + padding)) {
                    storage.len += padding;
                }
            }
            switch (source) {
                .direct => @memcpy(owned, handlers),
                .generator => |mapping| for (owned, handlers) |*row, *handler| {
                    for (mapping, 0..) |symbol, i| row[i] = handler[symbol];
                },
            }
            const owner = try allocator.create(Owner);
            errdefer allocator.destroy(owner);
            var machine = Machine{ .persistent = .{ .handlers = owned } };
            if (first) |shape| {
                const cap = contract.latest_switch.?;
                if (bounded(allocator, owned, cap, contract.order, shape, limits)) |finite| {
                    machine = finite;
                } else |err| {
                    if (err != error.DerivationLimit or source == .direct) return err;
                }
            }
            owner.* = .{
                .allocator = allocator,
                .contract = contract,
                .allocation_len = storage.len,
                .machine = machine,
            };
            return @ptrCast(owner);
        }
    };
}
