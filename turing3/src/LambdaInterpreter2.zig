const Parser2 = @import("LambdaParser2.zig").Parser;

const std = @import("std");

pub const ExprId = u32;

pub const Expr = union(enum) {
    variable: u32, // 1-based De Bruijn index
    lambda: ExprId,
    apply: struct { func: ExprId, arg: ExprId },
};

pub const Interpreter = struct {
    arena: *std.heap.ArenaAllocator,
    // allocator: std.mem.Allocator,
    nodes: std.ArrayList(Expr) = .empty,
    table: std.AutoHashMapUnmanaged(Expr, ExprId) = .empty,
    whnf_cache: std.AutoHashMapUnmanaged(ExprId, ExprId) = .empty,
    steps_taken: u32 = 0,
    steps_remaining: ?u32 = null,

    pub fn init(allocator: std.mem.Allocator) !Interpreter {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        return .{
            .arena = arena, //
            // .allocator = arena.allocator(),
        };
    }

    pub fn deinit(self: *Interpreter) void {
        var arena = self.arena.*;
        arena.child_allocator.destroy(self.arena);
        arena.deinit();
        // self.nodes.deinit(self.arena.allocator());
        // self.table.deinit(self.arena.allocator());
        // self.whnf_cache.deinit(self.arena.allocator());
    }

    // https://arxiv.org/pdf/1210.2610
    // the sizes i used are like this:
    // var a = 0
    // lambda t = size(t) + 1
    // app(a, b) = size(a) + size(b) + 1
    pub fn getExprSize(self: *Interpreter, expr: ExprId) u32 {
        switch (self.nodes.items[expr]) {
            .variable => return 0,
            .lambda => |body| {
                return self.getExprSize(body) + 1;
            },
            .apply => |app| {
                return self.getExprSize(app.func) + self.getExprSize(app.arg) + 1;
            },
        }
    }

    fn intern(self: *Interpreter, expr: Expr) error{OutOfMemory}!ExprId {
        if (self.table.get(expr)) |existing| return existing;
        const id: ExprId = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena.allocator(), expr);
        try self.table.put(self.arena.allocator(), expr, id);
        return id;
    }

    pub fn addVar(self: *Interpreter, idx: u32) !ExprId {
        return try self.intern(.{ .variable = idx });
    }

    pub fn addLambda(self: *Interpreter, body: ExprId) !ExprId {
        return try self.intern(.{ .lambda = body });
    }

    pub fn addApply(self: *Interpreter, func: ExprId, arg: ExprId) !ExprId {
        return try self.intern(.{ .apply = .{ .func = func, .arg = arg } });
    }

    fn tick(self: *Interpreter) error{MAX_TRAVERSES}!void {
        if (self.steps_remaining) |*rem| {
            if (rem.* == 0) return error.MAX_TRAVERSES;
            rem.* -= 1;
        }
        self.steps_taken += 1;
    }

    /// Shift free variables >= `cutoff` by `delta`.
    fn shift(self: *Interpreter, expr: ExprId, delta: i32, cutoff: u32) error{OutOfMemory}!ExprId {
        if (delta == 0) return expr;
        return switch (self.nodes.items[expr]) {
            .variable => |idx| if (idx >= cutoff)
                try self.addVar(@intCast(@as(i64, idx) + delta))
            else
                expr,
            .lambda => |body| try self.addLambda(try self.shift(body, delta, cutoff + 1)),
            .apply => |app| try self.addApply(
                try self.shift(app.func, delta, cutoff),
                try self.shift(app.arg, delta, cutoff),
            ),
        };
    }

    /// Substitute `target` with `val` inside `expr`.
    fn subst(self: *Interpreter, expr: ExprId, target: u32, val: ExprId) error{OutOfMemory}!ExprId {
        return switch (self.nodes.items[expr]) {
            .variable => |idx| if (idx == target)
                try self.shift(val, @intCast(target - 1), 1)
            else if (idx > target)
                try self.addVar(idx - 1)
            else
                expr,
            .lambda => |body| try self.addLambda(try self.subst(body, target + 1, val)),
            .apply => |app| try self.addApply(
                try self.subst(app.func, target, val),
                try self.subst(app.arg, target, val),
            ),
        };
    }

    /// Reduce to Weak Head Normal Form with memoization (Call-by-Need).
    fn whnf(self: *Interpreter, expr: ExprId) error{ OutOfMemory, MAX_TRAVERSES }!ExprId {
        if (self.whnf_cache.get(expr)) |cached| return cached;

        var cur = expr;
        while (true) {
            if (self.whnf_cache.get(cur)) |cached| {
                cur = cached;
                break;
            }
            switch (self.nodes.items[cur]) {
                .apply => |app| {
                    const func = try self.whnf(app.func);
                    switch (self.nodes.items[func]) {
                        .lambda => |body| {
                            try self.tick();
                            cur = try self.subst(body, 1, app.arg);
                        },
                        else => {
                            cur = try self.addApply(func, app.arg);
                            break;
                        },
                    }
                },
                else => break,
            }
        }

        try self.whnf_cache.put(self.arena.allocator(), expr, cur);
        return cur;
    }

    /// Full Normal-Order Reduction to Normal Form with an optional step limit.
    pub fn normalize(self: *Interpreter, expr: ExprId, max_steps: ?u32) error{ OutOfMemory, MAX_TRAVERSES }!ExprId {
        self.steps_taken = 0;
        self.steps_remaining = max_steps;
        return try self.normalizeInner(expr);
    }

    fn normalizeInner(self: *Interpreter, expr: ExprId) error{ OutOfMemory, MAX_TRAVERSES }!ExprId {
        const head = try self.whnf(expr);
        return switch (self.nodes.items[head]) {
            .variable => head,
            .lambda => |body| try self.addLambda(try self.normalizeInner(body)),
            .apply => |app| try self.addApply(
                try self.normalizeInner(app.func),
                try self.normalizeInner(app.arg),
            ),
        };
    }

    pub fn formatExpr(self: *const Interpreter, expr: ExprId, buf: *std.ArrayList(u8)) !void {
        switch (self.nodes.items[expr]) {
            .variable => |idx| try buf.print(self.arena.allocator(), "{d}", .{idx}),
            .lambda => |body| {
                try buf.appendSlice(self.arena.allocator(), "/(");
                try self.formatExpr(body, buf);
                try buf.appendSlice(self.arena.allocator(), ")");
            },
            .apply => |app| {
                try buf.appendSlice(self.arena.allocator(), "(");
                try self.formatExpr(app.func, buf);
                try buf.appendSlice(self.arena.allocator(), " ");
                try self.formatExpr(app.arg, buf);
                try buf.appendSlice(self.arena.allocator(), ")");
            },
        }
    }

    pub fn debugPrint(self: *const Interpreter, expr: ExprId) void {
        switch (self.nodes.items[expr]) {
            .variable => |idx| std.debug.print("{d} ", .{idx}),
            .lambda => |body| {
                std.debug.print("/(", .{});
                self.debugPrint(body);
                std.debug.print(")", .{});
            },
            .apply => |app| {
                std.debug.print("(", .{});
                self.debugPrint(app.func);
                std.debug.print(" ", .{});
                self.debugPrint(app.arg);
                std.debug.print(")", .{});
            },
        }
    }
};

pub fn parse(interp: *Interpreter, src: []const u8) !ExprId {
    var pos: usize = 0;
    return try parseExpr(interp, src, &pos);
}

fn skipWs(src: []const u8, pos: *usize) void {
    while (pos.* < src.len and std.ascii.isWhitespace(src[pos.*])) pos.* += 1;
}

fn parseExpr(interp: *Interpreter, src: []const u8, pos: *usize) anyerror!ExprId {
    skipWs(src, pos);
    if (pos.* < src.len and (src[pos.*] == '/' or src[pos.*] == '\\')) {
        pos.* += 1;
        return try interp.addLambda(try parseExpr(interp, src, pos));
    }

    var lhs = try parseAtom(interp, src, pos);
    while (true) {
        skipWs(src, pos);
        if (pos.* >= src.len or src[pos.*] == ')') break;
        if (src[pos.*] == '/' or src[pos.*] == '\\') {
            pos.* += 1;
            const rhs = try interp.addLambda(try parseExpr(interp, src, pos));
            lhs = try interp.addApply(lhs, rhs);
            break;
        }
        lhs = try interp.addApply(lhs, try parseAtom(interp, src, pos));
    }
    return lhs;
}

fn parseAtom(interp: *Interpreter, src: []const u8, pos: *usize) anyerror!ExprId {
    skipWs(src, pos);
    if (pos.* >= src.len) return error.UnexpectedEOF;

    if (src[pos.*] == '(') {
        pos.* += 1;
        const inner = try parseExpr(interp, src, pos);
        skipWs(src, pos);
        if (pos.* >= src.len or src[pos.*] != ')') return error.ExpectedRParen;
        pos.* += 1;
        return inner;
    }

    if (std.ascii.isDigit(src[pos.*])) {
        const start = pos.*;
        while (pos.* < src.len and std.ascii.isDigit(src[pos.*])) pos.* += 1;
        const idx = try std.fmt.parseInt(u32, src[start..pos.*], 10);
        if (idx == 0) return error.ZeroIndex;
        return try interp.addVar(idx);
    }

    return error.UnexpectedChar;
}

test "barebones: 2 * 2 = 4 and factorial(3) = 6" {
    // try std.testing.expect(false);
    var interp = Interpreter.init(std.testing.allocator);
    defer interp.deinit();

    // 1. Test 2 * 2 = 4
    const mul_expr = try parse(&interp, "((///(3 (2 1))) (//(2 (2 1)))) (//(2 (2 1)))");
    const mul_res = try interp.normalize(mul_expr, 100_000);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try interp.formatExpr(mul_res, &buf);
    try std.testing.expectEqualStrings("/(/((2 (2 (2 (2 1))))))", buf.items);

    // // 2. Test Y-combinator factorial(3) = 6
    // const fact_src =
    //     "((/((/(2 (1 1))) (/(2 (1 1))))) " ++ // Y
    //     "(//(((/(1 (/ //1) //2)) 1) (//(2 1)) (((///(3 (2 1))) 1) (2 ((///(((3 (//(1 (2 4)))) (/2)) (/1))) 1)))))) " ++ // FACT_STEP
    //     "(//(2 (2 (2 1))))"; // 3

    // const fact_expr = try parse(&interp, fact_src);
    // const fact_res = try interp.normalize(fact_expr, 100_000);

    // buf.clearRetainingCapacity();
    // try interp.formatExpr(fact_res, &buf);
    // try std.testing.expectEqualStrings("/(/((2 (2 (2 (2 (2 (2 1))))))))", buf.items);
}

pub fn buildChurchNumeral(interp: *Interpreter, n: u32) !ExprId {
    var body = try interp.addVar(1); // x
    const f = try interp.addVar(2); // f
    for (0..n) |_| {
        body = try interp.addApply(f, body);
    }
    return try interp.addLambda(try interp.addLambda(body));
}

test "Y-combinator factorial(3) = 6 and factorial(4) = 24" {
    var interp = Interpreter.init(std.testing.allocator);
    defer interp.deinit();

    // Standard Church building blocks:
    // Y       = λf. (λx. f (x x)) (λx. f (x x))
    // IS_ZERO = λn. n (λx. FALSE) TRUE
    // MULT    = λm. λn. λf. m (n f)
    // PRED    = λn. λf. λx. n (λg. λh. h (g f)) (λu. x) (λu. u)
    // FACT    = Y (λf. λn. (IS_ZERO n) 1 (MULT n (f (PRED n))))
    const fact_fn =
        "((/((/(2 (1 1))) (/(2 (1 1))))) " ++
        "(//(((/(1 (/ //1) //2)) 1) (//(2 1)) (((///(3 (2 1))) 1) (2 ((///(((3 (//(1 (2 4)))) (/2)) (/1))) 1))))))";

    var actual_buf: std.ArrayList(u8) = .empty;
    defer actual_buf.deinit(std.testing.allocator);

    var expected_buf: std.ArrayList(u8) = .empty;
    defer expected_buf.deinit(std.testing.allocator);

    // 1. Test factorial(3) = 6
    {
        const expr = try parse(&interp, fact_fn ++ " (//(2 (2 (2 1))))");
        const actual = try interp.normalize(expr, 10_000);
        const expected = try buildChurchNumeral(&interp, 6);

        actual_buf.clearRetainingCapacity();
        expected_buf.clearRetainingCapacity();
        try interp.formatExpr(actual, &actual_buf);
        try interp.formatExpr(expected, &expected_buf);

        try std.testing.expectEqualStrings(expected_buf.items, actual_buf.items);
    }

    // 2. Test factorial(4) = 24
    {
        const expr = try parse(&interp, fact_fn ++ " (//(2 (2 (2 (2 1)))))");
        const actual = try interp.normalize(expr, 50_000);
        const expected = try buildChurchNumeral(&interp, 24);

        actual_buf.clearRetainingCapacity();
        expected_buf.clearRetainingCapacity();
        try interp.formatExpr(actual, &actual_buf);
        try interp.formatExpr(expected, &expected_buf);

        try std.testing.expectEqualStrings(expected_buf.items, actual_buf.items);
    }
}

test "step counter tracks reductions and catches infinite loops" {
    var interp = Interpreter.init(std.testing.allocator);
    defer interp.deinit();

    // 1. Finite reduction: 2 * 2 = 4 (takes 11 beta-reductions)
    // const mul_expr = try parse(&interp, "((///(3 (2 1))) (//(2 (2 1)))) (//(2 (2 1)))");
    // _ = try interp.normalize(mul_expr, 100);
    // try std.testing.expectEqual(@as(u32, 11), interp.steps_taken);

    // 2. Infinite loop: Ω = (/(1 1)) (/(1 1)) -> cleanly hits MAX_TRAVERSES
    const omega = try parse(&interp, "(/(1 1)) (/(1 1))");
    try std.testing.expectError(error.MAX_TRAVERSES, interp.normalize(omega, 50000));
    try std.testing.expectEqual(@as(u32, 50000), interp.steps_taken);
}

test "exotic stress test: higher-order Ackermann A(2, 2) = 7, A(3, 1) = 13, A(3, 2) = 29" {
    var interp = Interpreter.init(std.testing.allocator);
    defer interp.deinit();

    // Higher-order Ackermann function (wrapped in parens so `m` binds cleanly):
    //   SUCC = λn. λf. λx. f (n f x)            -> ///(2 ((3 2) 1))
    //   STEP = λg. λn. n g (g ONE)              -> //((1 2) (2 (//(2 1))))
    //   ACK  = λm. m STEP SUCC                  -> (/((1 (//((1 2) (2 (//(2 1)))))) (///(2 ((3 2) 1)))))
    const ack_fn =
        "(/((1 (//((1 2) (2 (//(2 1)))))) (///(2 ((3 2) 1)))))";
    //    /((1  //((1 2) (2  //(2 1))))    ///(2 ((3 2) 1)))

    const one = "//(2 1)";
    const two = "//(2 (2 1))";
    const three = "//(2 (2 (2 1)))";

    // 1. A(2, 2) = 7
    {
        const expr = try parse(&interp, "(" ++ ack_fn ++ " (" ++ two ++ ")) (" ++ two ++ ")");
        const actual = try interp.normalize(expr, 50_000);
        const expected7 = try buildChurchNumeral(&interp, 7);
        try std.testing.expectEqual(expected7, actual);
    }

    // 2. A(3, 1) = 13
    {
        const expr = try parse(&interp, "(" ++ ack_fn ++ " (" ++ three ++ ")) (" ++ one ++ ")");
        const actual = try interp.normalize(expr, 100_000);
        const expected13 = try buildChurchNumeral(&interp, 13);
        try std.testing.expectEqual(expected13, actual);
    }

    // 3. A(3, 2) = 29
    {
        const expr = try parse(&interp, "(" ++ ack_fn ++ " (" ++ three ++ ")) (" ++ two ++ ")");
        const actual = try interp.normalize(expr, 500_000);
        const expected29 = try buildChurchNumeral(&interp, 29);
        try std.testing.expectEqual(expected29, actual);
    }
}
