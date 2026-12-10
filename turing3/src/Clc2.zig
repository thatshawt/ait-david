//thx gemini
const std = @import("std");
const Lambda2 = @import("LambdaInterpreter2.zig");

const SpineInfo = struct {
    depth: u32,
    head_var: u32,
    args: []const Lambda2.ExprId,
};

/// Unwraps leading lambdas and collects spine arguments from the expression pool:
/// λx_1 ... λx_k. (head_var arg_1 arg_2 ... arg_m)
fn decomposeNormalForm(
    allocator: std.mem.Allocator,
    pool: []const Lambda2.Expr,
    root: Lambda2.ExprId,
    initial_depth: u32,
) !SpineInfo {
    var curr = root;
    var depth = initial_depth;

    // 1. Strip outer abstractions
    while (pool[curr] == .lambda) {
        depth += 1;
        curr = pool[curr].lambda;
    }

    // 2. Unwind left-associated application spine: ((head arg1) arg2) ...
    var args: std.ArrayListUnmanaged(Lambda2.ExprId) = .empty;
    errdefer args.deinit(allocator);

    while (pool[curr] == .apply) {
        try args.append(allocator, pool[curr].apply.arg);
        curr = pool[curr].apply.func;
    }

    // Reverse so args is the leftmost argument
    std.mem.reverse(Lambda2.ExprId, args.items);

    const head_var = switch (pool[curr]) {
        .variable => |idx| idx,
        .lambda, .apply => unreachable, // Input must already be in normal form
    };

    return .{
        .depth = depth,
        .head_var = head_var,
        .args = try args.toOwnedSlice(allocator),
    };
}

/// Returns true if the subterm's head variable is the outermost binder in scope.
fn isOutermostHead(
    allocator: std.mem.Allocator,
    pool: []const Lambda2.Expr,
    expr_id: Lambda2.ExprId,
    current_depth: u32,
) !bool {
    const info = try decomposeNormalForm(allocator, pool, expr_id, current_depth);
    defer allocator.free(info.args);

    return info.head_var == info.depth;
}

/// Maps any closed normal-form expression surjectively onto `{0, 1}*`.
/// Caller owns the returned slice.
pub fn normalFormToBinary(
    allocator: std.mem.Allocator,
    pool: []const Lambda2.Expr,
    root: Lambda2.ExprId,
) ![]u8 {
    const info = try decomposeNormalForm(allocator, pool, root, 0);
    defer allocator.free(info.args);

    // ~50% split: if the head variable is the outermost binder, return "".
    if (info.head_var == info.depth) {
        return try allocator.dupe(u8, "");
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    for (info.args) |arg_id| {
        const bit: u8 = if (try isOutermostHead(allocator, pool, arg_id, info.depth)) '0' else '1';
        try out.append(allocator, bit);
    }

    return try out.toOwnedSlice(allocator);
}

// --- Example Usage ---
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Example pool representing: λa. λb. b a b a  -> "010"
    const pool = [_]Lambda2.Expr{
        .{ .variable = 1 }, // 0: b (innermost)
        .{ .variable = 2 }, // 1: a (outermost)
        .{ .apply = .{ .func = 0, .arg = 1 } }, // 2: (b a)
        .{ .apply = .{ .func = 2, .arg = 0 } }, // 3: (b a b)
        .{ .apply = .{ .func = 3, .arg = 1 } }, // 4: (b a b a)
        .{ .lambda = 4 }, // 5: λb. b a b a
        .{ .lambda = 5 }, // 6: λa. λb. b a b a
    };

    const result = try normalFormToBinary(allocator, &pool, 6);
    defer allocator.free(result);

    std.debug.print("Output: \"{s}\"\n", .{result}); // Output: "010"
}
