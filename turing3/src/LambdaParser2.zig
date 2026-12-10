const std = @import("std");
const Lambda2 = @import("LambdaInterpreter2.zig");

pub const ParseError = error{
    UnexpectedEOF,
    UnexpectedToken,
    InvalidVariableIndex,
    OutOfMemory,
};

pub const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    interp: *Lambda2.Interpreter,

    pub fn parse(interp: *Lambda2.Interpreter, src: []const u8) ParseError!Lambda2.ExprId {
        var parser = Parser{
            .src = src,
            .interp = interp,
        };
        const expr = try parser.parseExpr();
        parser.skipWhitespace();
        if (parser.pos < parser.src.len) {
            return error.UnexpectedToken;
        }
        return expr;
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.pos < self.src.len and std.ascii.isWhitespace(self.src[self.pos])) {
            self.pos += 1;
        }
    }

    fn peek(self: *Parser) ?u8 {
        self.skipWhitespace();
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn consumeLambdaPrefix(self: *Parser) bool {
        const c = self.peek() orelse return false;
        if (c == '/' or c == '\\') {
            self.pos += 1;
            if (self.peek() == '.') self.pos += 1;
            return true;
        }
        // UTF-8 'λ' (0xCE 0xBB)
        if (c == 0xCE and self.pos + 1 < self.src.len and self.src[self.pos + 1] == 0xBB) {
            self.pos += 2;
            if (self.peek() == '.') self.pos += 1;
            return true;
        }
        return false;
    }

    /// Parses a lambda abstraction OR a left-associative chain of applications.
    fn parseExpr(self: *Parser) ParseError!Lambda2.ExprId {
        // Leading lambda: body extends as far right as possible (to ')' or EOF)
        if (self.consumeLambdaPrefix()) {
            const body = try self.parseExpr();
            return try self.interp.addLambda(body);
        }

        // Otherwise, parse a left-associative application of atoms
        var lhs = try self.parseAtom();

        while (self.peek()) |c| {
            if (c == ')') break;

            // Standard convention: trailing lambda in argument position (e.g. `1 /1` -> `1 (λ.1)`)
            if (self.consumeLambdaPrefix()) {
                const body = try self.parseExpr();
                const rhs = try self.interp.addLambda(body);
                lhs = try self.interp.addApply(lhs, rhs);
                break;
            }

            const rhs = try self.parseAtom();
            lhs = try self.interp.addApply(lhs, rhs);
        }

        return lhs;
    }

    /// Parses strictly an indivisible atom: a variable index or `(expr)`.
    fn parseAtom(self: *Parser) ParseError!Lambda2.ExprId {
        const c = self.peek() orelse return error.UnexpectedEOF;

        // Parenthesized expression: `(expr)`
        if (c == '(') {
            self.pos += 1;
            const inner = try self.parseExpr();
            if (self.peek() != ')') return error.UnexpectedToken;
            self.pos += 1;
            return inner;
        }

        // 1-based De Bruijn index: `1`, `2`, ...
        if (std.ascii.isDigit(c)) {
            const start = self.pos;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) {
                self.pos += 1;
            }
            const idx = std.fmt.parseInt(u32, self.src[start..self.pos], 10) catch {
                return error.InvalidVariableIndex;
            };
            if (idx == 0) return error.InvalidVariableIndex;
            return try self.interp.addVar(idx);
        }

        return error.UnexpectedToken;
    }
};

test "parse and reduce ((K I) Ω)" {
    var interp = Lambda2.Interpreter.init(std.testing.allocator);
    defer interp.deinit();

    // K = //2, I = /1, Ω = (/(1 1) /(1 1))
    const expr = try Parser.parse(&interp, "((//2 /1) (/(1 1) /(1 1)))");
    const result = try interp.normalize(expr, 1000);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try interp.formatExpr(result, &buf);

    try std.testing.expectEqualStrings("/(/((1 1)))", buf.items);
}

test "verify 2 * 2 = 4" {
    var interp = Lambda2.Interpreter.init(std.testing.allocator);
    defer interp.deinit();

    const two = try Parser.parse(&interp, "//(2 (2 1))");
    const four = try Parser.parse(&interp, "//(2 (2 (2 (2 1))))");
    const mult = try Parser.parse(&interp, "///(3 (2 1))");

    // ((mult two) two)
    const mult_two = try interp.addApply(mult, two);
    const expr = try interp.addApply(mult_two, two);

    const actual = try interp.normalize(expr, 1000);

    var actual_buf: std.ArrayList(u8) = .empty;
    defer actual_buf.deinit(std.testing.allocator);
    try interp.formatExpr(actual, &actual_buf);

    var expected_buf: std.ArrayList(u8) = .empty;
    defer expected_buf.deinit(std.testing.allocator);
    try interp.formatExpr(four, &expected_buf);

    // std.debug.print("{s}\n", .{actual_buf.items});

    try std.testing.expectEqualStrings(expected_buf.items, actual_buf.items);
}
