pub const Name = enum(u64) { _ };
pub const Policy = enum { all, known, diagonal };
pub const Route = enum { deep, bare, successor };
pub const Pair = struct { x: Name, y: Name };
pub const Body = struct { accepted: bool, chosen: Name };
pub const Answer = struct { route: Route, body: Body };
pub const Successor = struct { body: Body, marker: bool };
pub const Resumed = union(Route) { deep: Answer, bare: Body, successor: Successor };

pub const History = struct {
    request: Request,
    reply: Pair,
    body: Body,
    resumed: Resumed,
    answer: Answer,
};

pub const Request = struct {
    a: Name,
    b: Name,
    policy: Policy,
    route: Route,
    occurrence: u64,
    require_apart: bool = false,

    pub fn validate(self: Request) !void {
        if (self.require_apart and self.a == self.b) return error.NotApart;
    }

    pub fn reply(self: Request, occurrence: u64, pair: Pair) !History {
        try self.validate();
        if (self.occurrence != occurrence) return error.WrongRequest;
        const known = (pair.x == self.a or pair.x == self.b) and
            (pair.y == self.a or pair.y == self.b);
        const accept = switch (self.policy) {
            .all => true,
            .known => known,
            .diagonal => known or pair.x == pair.y,
        };
        const body = Body{ .accepted = accept, .chosen = if (accept) pair.y else pair.x };
        const answer = Answer{ .route = self.route, .body = body };
        return .{
            .request = self,
            .reply = pair,
            .body = body,
            .resumed = switch (self.route) {
                .deep => .{ .deep = answer },
                .bare => .{ .bare = body },
                .successor => .{ .successor = .{ .body = body, .marker = true } },
            },
            .answer = answer,
        };
    }
};
