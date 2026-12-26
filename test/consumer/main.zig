const p = @import("praxis");
const d = @import("praxis_data");

test "portable modules share one data vocabulary" {
    const m = p.data.Machine{ .states = &.{.{ .sort = 0, .view = 17 }}, .action_count = 1, .edges = &.{.{ .target = 0, .output = 2 }} };
    const e: d.Edge = try m.transition(0, 0);
    if (e.target != 0 or e.output != 2) return error.UnexpectedEdge;
}
