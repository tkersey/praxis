pub const Name = enum(u64) { _ };
pub const Policy = enum { all, known, diagonal };
pub const Route = enum { deep, bare, successor };
pub const Inputs = struct { atoms: []const Name, occurrence: u64 };
pub const Pair = struct { x: Name, y: Name };
pub const Body = struct { accepted: bool, chosen: Name };
pub const Answer = struct { route: Route, body: Body };
pub const Successor = struct { body: Body, marker: bool };

pub const Scope = struct {
    const Binding = struct { label: u16, value: Name };

    bindings: [4]?Binding = @splat(null),

    pub fn bind(self: *Scope, label: u16, value: Name) !usize {
        for (&self.bindings, 0..) |*entry, index| {
            if (entry.* != null) continue;
            entry.* = .{ .label = label, .value = value };
            return index;
        }
        return error.FullScope;
    }

    pub fn resolve(self: Scope, label: u16) !usize {
        for (0..self.bindings.len) |depth| {
            const index = self.bindings.len - 1 - depth;
            const entry = self.bindings[index] orelse continue;
            if (entry.label == label) return index;
        }
        return error.Unbound;
    }

    pub fn lookup(self: Scope, index: usize) !Name {
        if (index >= self.bindings.len) return error.Unbound;
        return (self.bindings[index] orelse return error.Unbound).value;
    }
};

pub const Projection = struct {
    slots: [2]usize,

    pub fn substitute(self: Projection, map: []const usize) !Projection {
        var result: Projection = undefined;
        for (self.slots, &result.slots) |from, *to| {
            if (from >= map.len) return error.Unbound;
            to.* = map[from];
        }
        return result;
    }
};

pub const Request = struct {
    scope: Scope,
    capture: Projection,
    policy: Policy,
    route: ?Route = null,
    receivers: struct { outer: u8, local: u8, replacement: u8 } = .{
        .outer = 3,
        .local = 4,
        .replacement = 5,
    },
    occurrence: u64,
    require_apart: bool = false,

    pub fn wait(self: Request) !Pending {
        const a = try self.scope.lookup(self.capture.slots[0]);
        const b = try self.scope.lookup(self.capture.slots[1]);
        if (self.require_apart and a == b) return error.NotApart;
        return .{ .request = self };
    }

    fn admits(self: Request, pair: Pair) !bool {
        switch (self.policy) {
            .all => return true,
            .diagonal => if (pair.x == pair.y) return true,
            .known => {},
        }
        for ([_]Name{ pair.x, pair.y }) |candidate| {
            for (self.capture.slots) |slot| {
                if (candidate == try self.scope.lookup(slot)) break;
            } else return false;
        }
        return true;
    }
};

pub const Resumed = union(Route) {
    deep: Answer,
    bare: Body,
    successor: Successor,

    fn interpret(route: Route, body: Body) Resumed {
        return switch (route) {
            .deep => .{ .deep = .{ .route = .deep, .body = body } },
            .bare => .{ .bare = body },
            .successor => .{ .successor = .{ .body = body, .marker = true } },
        };
    }

    pub fn finish(self: Resumed, route: Route) !Answer {
        if (@as(Route, self) != route) return error.WrongRoute;
        const body = switch (self) {
            .deep => |original| {
                if (original.route != route) return error.WrongRoute;
                return original;
            },
            .bare => |value| value,
            .successor => |next| if (next.marker) next.body else return error.InvalidMarker,
        };
        return .{ .route = route, .body = body };
    }
};

pub const Result = struct {
    reply: Pair,
    performed: struct { block: u8, payload: bool },
    body: Body,
    resumed: Resumed,
    answer: Answer,
};

pub const Pending = struct {
    request: Request,
    result: ?Result = null,

    pub fn checkpoint(self: Pending) !Request {
        if (self.result != null) return error.AlreadyAnswered;
        return self.request;
    }

    pub fn fork(self: Pending, route: Route) !Pending {
        var frame = try self.checkpoint();
        if (frame.route) |chosen| {
            if (chosen != route) return error.WrongRoute;
        }
        frame.route = route;
        return frame.wait();
    }

    pub fn reply(self: *Pending, occurrence: u64, pair: Pair) !Result {
        const request = try self.checkpoint();
        if (request.occurrence != occurrence) return error.WrongRequest;
        const route = request.route orelse return error.MissingRoute;
        const block = switch (route) {
            .deep => request.receivers.local,
            .bare => request.receivers.outer,
            .successor => request.receivers.replacement,
        };
        const accept = try request.admits(pair);
        const body = Body{ .accepted = accept, .chosen = if (accept) pair.y else pair.x };
        const resumed = Resumed.interpret(route, body);
        const result = Result{
            .reply = pair,
            .performed = .{ .block = block, .payload = accept },
            .body = body,
            .resumed = resumed,
            .answer = try resumed.finish(route),
        };
        self.result = result;
        return result;
    }
};
