const std = @import("std");

// const LambdaExpression = @import("LambdaParser.zig").LambdaExpression;
// const LambdaParser = @import("LambdaParser.zig").LambdaParser;
// const LambdaVarNumType = @import("LambdaInterpreter.zig").LambdaVarNumType;

const Lambda2 = @import("LambdaInterpreter2.zig");

const ExprOrText = union(enum) {
    expr: Lambda2.ExprId,
    text: []const u8,

    pub fn toExpr(self: *const ExprOrText, interp: *Lambda2.Interpreter) !Lambda2.ExprId {
        switch (self.*) {
            .expr => |lambdaExpr| {
                return lambdaExpr;
            },
            .text => |text| {
                const expr = try Lambda2.parse(interp, text);
                return expr;
            },
        }
    }
};

const VarValOrText = union(enum) {
    value: u32,
    text: []const u8,

    pub fn toVarValue(self: *const VarValOrText, interp: *Lambda2.Interpreter) error{NotVariableValue}!u32 {
        switch (self.*) {
            .value => |value| {
                return value;
            },
            .text => |text| {
                const expr = try Lambda2.parse(interp, text);
                switch (expr) {
                    .lambda => {
                        return error.NotVariableValue;
                    },
                    .apply => {
                        return error.NotVariableValue;
                    },
                    .variable => |varExpr| {
                        return varExpr;
                    },
                }
            },
        }
    }
};

const doDebugPrintBuilder = false;

fn debugPrintBuilder(comptime fmt: []const u8, args: anytype) void {
    if (doDebugPrintBuilder) std.debug.print("LambdaBuilder::" ++ fmt, args);
}

pub const LambdaBuilder = struct {
    // arena: std.heap.ArenaAllocator,
    interp: *Lambda2.Interpreter,

    // pub fn deinit(self: *const LambdaBuilder) void {
    //     self.arena.deinit();
    // }

    pub fn apply(self: *LambdaBuilder, lexpr: ExprOrText, rexpr: ExprOrText) !Lambda2.ExprId {
        debugPrintBuilder("apply()\n", .{});
        // const expr = try self.arena.allocator().create(LambdaExpression);
        // expr.* = .{ .apply = .{ .lexpr = try lexpr.toExpr(self.arena.allocator()), .rexpr = try rexpr.toExpr(self.arena.allocator()) } };
        // return expr;
        return try self.interp.addApply(try lexpr.toExpr(self.interp), try rexpr.toExpr(self.interp));
    }

    pub fn lambda(self: *LambdaBuilder, expr: ExprOrText) !Lambda2.ExprId {
        debugPrintBuilder("lambda()\n", .{});
        // const returnExpr = try self.arena.allocator().create(LambdaExpression);
        // returnExpr.* = .{ .lambda = .{ .expr = try expr.toExpr(self.arena.allocator()) } };
        // return returnExpr;
        return try self.interp.addLambda(try expr.toExpr(self.interp));
    }

    pub fn variable(self: *LambdaBuilder, value: VarValOrText) !Lambda2.ExprId {
        debugPrintBuilder("variable()\n", .{});
        // const expr = try self.arena.allocator().create(LambdaExpression);
        // expr.* = .{ .variable = .{ .value = try value.toVarValue(self.arena.allocator()) } };
        // return expr;
        return try self.interp.addVar(try value.toVarValue(self.interp));
    }

    pub fn expression(self: *LambdaBuilder, expr: ExprOrText) !Lambda2.ExprId {
        debugPrintBuilder("expression()\n", .{});
        // const returnExpr = try expr.toExpr(self.arena.allocator());
        // return returnExpr;
        return try expr.toExpr(self.interp);
    }
};
