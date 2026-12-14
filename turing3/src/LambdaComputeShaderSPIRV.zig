const std = @import("std");
const builtin = @import("builtin");

pub const NIL: u32 = 0xFFFF_FFFF;
const FREE_VAR_BIT: u32 = 0x8000_0000;

// 1. Hardware wavefront size for AMD RX 580 (GCN / Polaris)
pub const LOCAL_SIZE_X = 64;

// 2. Number of workgroups dispatched from the host
pub const WORK_GROUPS_PER_DISPATCH = 10;
pub const TOTAL_WORK_ITEMS = LOCAL_SIZE_X * WORK_GROUPS_PER_DISPATCH;

// 3. Scale your buffer capacities by TOTAL_WORK_ITEMS instead of just 64
pub const AST_NODES_PER_DISPATCH = 1024;
pub const INPUT_NODES_PER_DISPATCH = TOTAL_WORK_ITEMS;
pub const OUT_NODES_PER_WORKITEM = 1024 * 4;
pub const HEAP_BUFF_PER_WORKITEM = 1024 * 16; // Keep an eye on total VRAM usage!

pub const AST_NODES_BUFF_BYTES = AST_NODES_PER_DISPATCH * @sizeOf(Expr);
pub const INPUT_NODES_BUFF_BYTES = INPUT_NODES_PER_DISPATCH * @sizeOf(Expr);
pub const OUTPUT_NODES_BUFF_BYTES = TOTAL_WORK_ITEMS * OUT_NODES_PER_WORKITEM * @sizeOf(Expr);
pub const HEAP_BUFF_BYTES = HEAP_BUFF_PER_WORKITEM * TOTAL_WORK_ITEMS;

const AstBuf = extern struct { data: [AST_NODES_BUFF_BYTES / 4]u32 };
const IoBuf = extern struct { data: [INPUT_NODES_PER_DISPATCH / 4]u32 };
// Expanded output buffer so each thread can emit reduced AST nodes (index 0 of slice = root)
const OutHeapBuf = extern struct { data: [OUTPUT_NODES_BUFF_BYTES / 4]u32 };
const HeapBuf = extern struct { data: [HEAP_BUFF_BYTES / 4]u32 };

const ast = @extern(*addrspace(.storage_buffer) AstBuf, .{
    .name = "ast",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
});
const inputs = @extern(*addrspace(.storage_buffer) IoBuf, .{
    .name = "inputs",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
});
const outputs = @extern(*addrspace(.storage_buffer) OutHeapBuf, .{
    .name = "outputs",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 2 } },
});
const heap = @extern(*addrspace(.storage_buffer) HeapBuf, .{
    .name = "heap",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 3 } },
});

const is_spirv = switch (builtin.cpu.arch) {
    .spirv32, .spirv64 => true,
    else => false,
};

pub const InterpError = error{
    OutOfMemory, //
    StepLimitExceeded,
    InvalidTag,
    InvalidContinuation,
    OutputOverflow,
    InvalidHeapVal,
};

fn loadError(id: u32, err: InterpError) void {
    const code: u32 = switch (err) {
        InterpError.OutOfMemory => 1,
        InterpError.StepLimitExceeded => 2,
        InterpError.InvalidTag => 3,
        InterpError.InvalidContinuation => 4,
        InterpError.OutputOverflow => 5,
        InterpError.InvalidHeapVal => 6,
    };
    outputs.data[id * OUT_NODES_PER_WORKITEM] = packExpr(0xFF, code);
}

pub fn isError(id: u32) bool {
    const expr: Expr = outputs.data[id];
    return expr.tag == 0xFF;
}

comptime {
    if (is_spirv) {
        _ = struct {
            export fn main() callconv(.{ .spirv_kernel = .{ .x = LOCAL_SIZE_X, .y = 1, .z = 1 } }) void {
                const id: u32 = @workGroupId(0) * LOCAL_SIZE_X + @workItemId(0);
                shaderMain(id) catch |err| {
                    loadError(id, err);
                };
            }
        };
    }
}

// Tags: 0 = VAR (de Bruijn index), 1 = LAM (payload = body idx), 2 = APP (payload = lhs idx, payload+1 = rhs idx)
pub const Expr = packed struct(u32) {
    payload: u24,
    tag: u8,
};

fn packExpr(tag: u32, payload: u32) u32 {
    return (tag << 24) | (payload & 0x00FF_FFFF);
}

const TAG_VAR: u8 = 0;
const TAG_LAM: u8 = 1;
const TAG_APP: u8 = 2;

// Value kinds stored in environments & intermediate normal-form trees on the heap
const VAL_CLOSURE: u32 = 0; // Unevaluated thunk: (ast_idx, env_ptr)
const VAL_VAR: u32 = 1; // Neutral bound/free variable at de Bruijn level `data0`
const VAL_LAM: u32 = 2; // Reduced normal-form lambda: body is HeapVal at `data0`
const VAL_APP: u32 = 3; // Reduced normal-form neutral app: lhs HeapVal `data0`, rhs HeapVal `data1`

const HeapVal = extern struct {
    kind: u32,
    ast_idx: u32, // Original AST index (used by VAL_CLOSURE and VAL_LAM when applied)
    data0: u32, // VAL_CLOSURE: env_ptr | VAL_VAR: level | VAL_LAM: body_val | VAL_APP: lhs_val
    data1: u32, // VAL_APP: rhs_val | otherwise: NIL
};

const EnvNode = extern struct {
    val: u32, // Byte offset of HeapVal in heap.data
    next: u32, // Byte offset of next EnvNode in heap.data (or NIL)
};

// Continuation stack frames for Strong Call-by-Name (KN)
const CONT_ARG: u32 = 0; // Pending argument thunk on spine: data0 = HeapVal (VAL_CLOSURE)
const CONT_LAM: u32 = 1; // Descending under a lambda: data0 = saved depth
const CONT_APP_RHS: u32 = 2; // Reducing RHS of a neutral app: data0 = reduced LHS HeapVal, data1 = RHS thunk HeapVal
const CONT_UPDATE: u32 = 3; // Memoizes a closed thunk in-place once reduced

const Cont = extern struct {
    tag: u32,
    data0: u32,
    data1: u32,
    next: u32,
};

const SerialFrame = extern struct {
    val_ptr: u32, // Byte offset of HeapVal in heap.data
    depth: u32, // Current binder depth for converting de Bruijn levels -> indices
    out_slot: u32, // Target index in outputs.data
    next: u32,
};

const BumpAllocator = struct {
    base_word: u32,
    capacity_words: u32,
    offset_words: u32 = 0,

    pub fn create(self: *BumpAllocator, comptime T: type, value: T) error{OutOfMemory}!u32 {
        const words_needed: u32 = @sizeOf(T) / 4;
        if (self.offset_words + words_needed > self.capacity_words) return error.OutOfMemory;

        const abs_word = self.base_word + self.offset_words;
        self.offset_words += words_needed;
        self.write(T, abs_word, value);
        return abs_word;
    }

    pub fn write(self: *const BumpAllocator, comptime T: type, abs_word: u32, value: T) void {
        _ = self;
        switch (T) {
            HeapVal => {
                heap.data[abs_word + 0] = value.kind;
                heap.data[abs_word + 1] = value.ast_idx;
                heap.data[abs_word + 2] = value.data0;
                heap.data[abs_word + 3] = value.data1;
            },
            EnvNode => {
                heap.data[abs_word + 0] = value.val;
                heap.data[abs_word + 1] = value.next;
            },
            Cont => {
                heap.data[abs_word + 0] = value.tag;
                heap.data[abs_word + 1] = value.data0;
                heap.data[abs_word + 2] = value.data1;
                heap.data[abs_word + 3] = value.next;
            },
            SerialFrame => {
                heap.data[abs_word + 0] = value.val_ptr;
                heap.data[abs_word + 1] = value.depth;
                heap.data[abs_word + 2] = value.out_slot;
                heap.data[abs_word + 3] = value.next;
            },
            else => @compileError("Unsupported type for BumpAllocator.write"),
        }
    }

    pub fn read(self: *const BumpAllocator, comptime T: type, abs_word: u32) T {
        _ = self;
        return switch (T) {
            HeapVal => .{
                .kind = heap.data[abs_word + 0],
                .ast_idx = heap.data[abs_word + 1],
                .data0 = heap.data[abs_word + 2],
                .data1 = heap.data[abs_word + 3],
            },
            EnvNode => .{
                .val = heap.data[abs_word + 0],
                .next = heap.data[abs_word + 1],
            },
            Cont => .{
                .tag = heap.data[abs_word + 0],
                .data0 = heap.data[abs_word + 1],
                .data1 = heap.data[abs_word + 2],
                .next = heap.data[abs_word + 3],
            },
            SerialFrame => .{
                .val_ptr = heap.data[abs_word + 0],
                .depth = heap.data[abs_word + 1],
                .out_slot = heap.data[abs_word + 2],
                .next = heap.data[abs_word + 3],
            },
            else => @compileError("Unsupported type for BumpAllocator.read"),
        };
    }
};

fn readAst(idx: u32) Expr {
    return @bitCast(ast.data[idx]);
}

fn exprTag(word: u32) u32 {
    return (word >> 24) & 0xFF;
}

fn exprPayload(word: u32) u32 {
    return word & 0x00FF_FFFF;
}

fn lookupEnv(bump: *const BumpAllocator, env_head: u32, index: u32) ?u32 {
    var curr = env_head;
    var i: u32 = 0;
    while (curr != NIL) : (i += 1) {
        const node = bump.read(EnvNode, curr);
        if (i == index) return node.val;
        curr = node.next;
    }
    return null;
}

pub fn shaderMain(id: u32) InterpError!void {
    if (id >= TOTAL_WORK_ITEMS) return;

    const HEAP_WORDS_PER_WORKITEM: u32 = HEAP_BUFF_PER_WORKITEM / 4;

    var bump: BumpAllocator = .{
        .base_word = id * HEAP_WORDS_PER_WORKITEM,
        .capacity_words = HEAP_WORDS_PER_WORKITEM,
    };

    // Note: Make sure IoBuf is `[INPUT_NODES_PER_DISPATCH]u32`
    const root_ast_idx = inputs.data[id];
    const out_base: u32 = id * OUT_NODES_PER_WORKITEM;

    if (root_ast_idx == NIL or root_ast_idx >= AST_NODES_PER_DISPATCH) {
        outputs.data[out_base] = NIL;
        return;
    }

    // =========================================================================
    // PHASE 1: Strong Call-by-Name (Normal-Order) Reduction
    // =========================================================================
    var mode_eval: bool = true; // true = evaluating (term, env), false = returning `result_val`
    var term: u32 = root_ast_idx;
    var env: u32 = NIL;
    var depth: u32 = 0;
    var kont: u32 = NIL;
    var result_val: u32 = NIL;

    const MAX_STEPS: u32 = 100_000 * 10;
    var steps: u32 = 0;

    while (steps < MAX_STEPS) : (steps += 1) {
        if (mode_eval) {
            // const expr = readAst(term);
            const expr_word = ast.data[term];
            switch (exprTag(expr_word)) {
                TAG_APP => {
                    // Normal order: push RHS as an unevaluated thunk, evaluate LHS first
                    const lhs_idx: u32 = exprPayload(expr_word);
                    const rhs_idx: u32 = lhs_idx + 1;

                    const arg_thunk = try bump.create(HeapVal, .{
                        .kind = VAL_CLOSURE,
                        .ast_idx = rhs_idx,
                        .data0 = env,
                        .data1 = NIL,
                    });
                    kont = try bump.create(Cont, .{
                        .tag = CONT_ARG,
                        .data0 = arg_thunk,
                        .data1 = NIL,
                        .next = kont,
                    });
                    term = lhs_idx;
                },
                TAG_LAM => {
                    // Check if there is an argument waiting on top of the stack
                    if (kont != NIL) {
                        const top = bump.read(Cont, kont);
                        if (top.tag == CONT_ARG) {
                            // Beta-reduction: pop argument thunk into env without evaluating it!
                            kont = top.next;
                            env = try bump.create(EnvNode, .{
                                .val = top.data0,
                                .next = env,
                            });
                            // term = expr.payload; // Descend into lambda body
                            term = exprPayload(expr_word);
                            continue;
                        }
                    }

                    // No argument on stack: reduce under the lambda!
                    // Bind a fresh neutral variable at current de Bruijn `depth`
                    const bound_var = try bump.create(HeapVal, .{
                        .kind = VAL_VAR,
                        .ast_idx = NIL,
                        .data0 = depth,
                        .data1 = NIL,
                    });
                    env = try bump.create(EnvNode, .{
                        .val = bound_var,
                        .next = env,
                    });
                    kont = try bump.create(Cont, .{
                        .tag = CONT_LAM,
                        .data0 = depth,
                        .data1 = NIL,
                        .next = kont,
                    });
                    depth += 1;
                    // term = expr.payload;
                    term = exprPayload(expr_word);
                },
                TAG_VAR => {
                    const db_idx: u32 = exprPayload(expr_word);
                    if (lookupEnv(&bump, env, db_idx)) |val_ptr| {
                        const val = bump.read(HeapVal, val_ptr);
                        if (val.kind == VAL_CLOSURE) {
                            if (val.data0 == NIL) { // Closed thunk (env == NIL)
                                kont = try bump.create(Cont, .{
                                    .tag = CONT_UPDATE,
                                    .data0 = val_ptr,
                                    .data1 = kont, // Save outer continuation stack
                                    .next = NIL,
                                });
                            }
                            term = val.ast_idx;
                            env = val.data0;
                        } else if (val.kind == VAL_LAM and kont != NIL) {
                            // Check if this memoized lambda is being applied to an argument on `kont`
                            const top = bump.read(Cont, kont);
                            if (top.tag == CONT_ARG) {
                                term = val.ast_idx;
                                env = NIL;
                            } else {
                                result_val = val_ptr;
                                mode_eval = false;
                            }
                        } else {
                            result_val = val_ptr;
                            mode_eval = false;
                        }
                    } else {
                        const shifted = if (db_idx >= depth) db_idx - depth else 0;
                        const free_idx = shifted | FREE_VAR_BIT;
                        result_val = try bump.create(HeapVal, .{
                            .kind = VAL_VAR,
                            .ast_idx = NIL,
                            .data0 = free_idx,
                            .data1 = NIL,
                        });
                        mode_eval = false;
                    }
                },

                else => return error.InvalidTag,
            }
        } else {
            // Returning a normal-form `result_val` to the continuation stack
            if (kont == NIL) break; // Full beta-normal form reached!

            const top = bump.read(Cont, kont);
            kont = top.next;

            switch (top.tag) {
                CONT_LAM => {
                    // Finished reducing lambda body; wrap `result_val` in VAL_LAM
                    depth = top.data0;
                    result_val = try bump.create(HeapVal, .{
                        .kind = VAL_LAM,
                        .ast_idx = NIL,
                        .data0 = result_val,
                        .data1 = NIL,
                    });
                },
                CONT_ARG => {
                    // `result_val` is neutral (not a lambda), so we must also reduce
                    // the pending argument thunk `top.data0` to normal form!
                    const arg_thunk = bump.read(HeapVal, top.data0);
                    kont = try bump.create(Cont, .{
                        .tag = CONT_APP_RHS,
                        .data0 = result_val, // Save reduced neutral LHS
                        .data1 = NIL,
                        .next = kont,
                    });
                    // term = arg_thunk.data0;
                    // env = arg_thunk.data1;
                    term = arg_thunk.ast_idx;
                    env = arg_thunk.data0;

                    mode_eval = true;
                },
                CONT_APP_RHS => {
                    // `top.data0` is reduced LHS, `result_val` is reduced RHS
                    result_val = try bump.create(HeapVal, .{
                        .kind = VAL_APP,
                        .ast_idx = NIL,
                        .data0 = top.data0,
                        .data1 = result_val,
                    });
                },
                CONT_UPDATE => {
                    const orig = bump.read(HeapVal, top.data0);
                    var reduced = bump.read(HeapVal, result_val);
                    reduced.ast_idx = orig.ast_idx; // Preserve original LAM ast_idx for future applications!
                    bump.write(HeapVal, top.data0, reduced);

                    // Restore outer continuation stack
                    kont = top.data1;

                    // If outer stack has a pending argument and `reduced` is a lambda, apply it now!
                    if (reduced.kind == VAL_LAM and kont != NIL) {
                        const outer_top = bump.read(Cont, kont);
                        if (outer_top.tag == CONT_ARG) {
                            term = orig.ast_idx;
                            env = NIL;
                            mode_eval = true;
                        }
                    }
                },

                else => return error.InvalidContinuation,
            }
        }
    }

    if (steps >= MAX_STEPS) return error.StepLimitExceeded;

    // =========================================================================
    // PHASE 2: Serialize Normal-Form `HeapVal` Tree into `outputs.data`
    // =========================================================================
    var out_cursor: u32 = 1;
    var ser_stack: u32 = try bump.create(SerialFrame, .{
        .val_ptr = result_val,
        .depth = 0,
        .out_slot = out_base,
        .next = NIL,
    });
    while (ser_stack != NIL) {
        const frame = bump.read(SerialFrame, ser_stack);
        ser_stack = frame.next;
        const val = bump.read(HeapVal, frame.val_ptr);
        switch (val.kind) {
            VAL_VAR => {
                if ((val.data0 & FREE_VAR_BIT) != 0) {
                    // Original free variable: shift by current serialization depth
                    const raw_free = val.data0 & ~FREE_VAR_BIT;
                    const shifted_free = (raw_free + frame.depth) | FREE_VAR_BIT;
                    outputs.data[frame.out_slot] = packExpr(TAG_VAR, shifted_free);
                } else {
                    // Convert de Bruijn level (val.data0) back to de Bruijn index
                    const db_index = frame.depth - 1 - val.data0;
                    outputs.data[frame.out_slot] = packExpr(TAG_VAR, db_index);
                }
            },
            VAL_LAM => {
                if (out_cursor >= OUT_NODES_PER_WORKITEM) return error.OutputOverflow;
                const body_rel_idx = out_cursor;
                out_cursor += 1;
                outputs.data[frame.out_slot] = packExpr(TAG_LAM, body_rel_idx);
                ser_stack = try bump.create(SerialFrame, .{
                    .val_ptr = val.data0,
                    .depth = frame.depth + 1,
                    .out_slot = out_base + body_rel_idx,
                    .next = ser_stack,
                });
            },
            VAL_APP => {
                if (out_cursor + 1 >= OUT_NODES_PER_WORKITEM) return error.OutputOverflow;
                const lhs_rel_idx = out_cursor;
                const rhs_rel_idx = out_cursor + 1;
                out_cursor += 2;
                outputs.data[frame.out_slot] = packExpr(TAG_APP, lhs_rel_idx);
                ser_stack = try bump.create(SerialFrame, .{
                    .val_ptr = val.data1,
                    .depth = frame.depth,
                    .out_slot = out_base + rhs_rel_idx,
                    .next = ser_stack,
                });
                ser_stack = try bump.create(SerialFrame, .{
                    .val_ptr = val.data0,
                    .depth = frame.depth,
                    .out_slot = out_base + lhs_rel_idx,
                    .next = ser_stack,
                });
            },
            else => return error.InvalidHeapVal,
        }
    }
}
