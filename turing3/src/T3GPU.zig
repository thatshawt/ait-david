const std = @import("std");
const c = @import("vk");

const LambdaShader = @import("LambdaComputeShaderSPIRV.zig");
const Lambda2 = @import("LambdaInterpreter2.zig");

fn check(res: c.VkResult) !void {
    if (res != c.VK_SUCCESS) return error.VulkanError;
}

const ParseError = error{
    UnexpectedEof,
    UnexpectedChar,
    InvalidVarIndex,
    OutOfAstMemory,
};

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    ast: [*]LambdaShader.Expr,
    next_idx: u24 = 0,
    max_nodes: u24,

    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len and std.ascii.isWhitespace(self.src[self.pos])) {
            self.pos += 1;
        }
    }

    fn allocNode(self: *Parser) ParseError!u24 {
        if (self.next_idx >= self.max_nodes) return error.OutOfAstMemory;
        const idx = self.next_idx;
        self.next_idx += 1;
        return idx;
    }

    /// Parses an expression into a pre-allocated slot `target_idx`.
    fn parseInto(self: *Parser, target_idx: u24) ParseError!void {
        self.skipWs();
        if (self.pos >= self.src.len) return error.UnexpectedEof;

        const ch = self.src[self.pos];
        if (ch == '/' or ch == '\\') {
            // Lambda: "/(body)" or "\(body)"
            self.pos += 1;
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != '(') {
                std.debug.print("expected ( from lambda\n", .{});
                return error.UnexpectedChar;
            }
            self.pos += 1; // consume '('

            const body_idx = try self.allocNode();
            self.ast[target_idx] = .{ .tag = 1, .payload = body_idx };
            try self.parseInto(body_idx);

            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                std.debug.print("expected ) from lambda\n", .{});
                return error.UnexpectedChar;
            }
            self.pos += 1; // consume ')'
        } else if (ch == '(') {
            // Application: "(left right)"
            self.pos += 1; // consume '('

            // Allocate left and right consecutively so right == left + 1
            const left_idx = try self.allocNode();
            const right_idx = try self.allocNode();
            self.ast[target_idx] = .{ .tag = 2, .payload = left_idx };

            try self.parseInto(left_idx);
            try self.parseInto(right_idx);

            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                std.debug.print("expected ) from app\n", .{});
                return error.UnexpectedChar;
            }
            self.pos += 1; // consume ')'
        } else if (std.ascii.isDigit(ch)) {
            // Variable: 1-based de Bruijn index -> 0-based payload
            const start = self.pos;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) {
                self.pos += 1;
            }
            const one_based = std.fmt.parseInt(u24, self.src[start..self.pos], 10) catch {
                return error.InvalidVarIndex;
            };
            if (one_based == 0) return error.InvalidVarIndex;

            self.ast[target_idx] = .{ .tag = 0, .payload = one_based - 1 };
        } else {
            std.debug.print("idk\n", .{});
            return error.UnexpectedChar;
        }
    }
};

const ParseError2 = error{
    OutOfAstMemory,
};
const Parser2 = struct {
    const Self = @This();

    interp: *const Lambda2.Interpreter,
    //  = undefined,
    ast: [*]LambdaShader.Expr,
    next_idx: u24 = 0,
    max_nodes: u24,

    fn allocNode(self: *Self) ParseError2!u24 {
        if (self.next_idx >= self.max_nodes) return error.OutOfAstMemory;
        const idx = self.next_idx;
        self.next_idx += 1;
        return idx;
    }

    /// Parses an expression into a pre-allocated slot `target_idx`.
    fn parseInto(self: *Self, target_idx: u24, currentId: Lambda2.ExprId) ParseError2!void {
        const currentExpr = self.interp.nodes.items[currentId];
        switch (currentExpr) {
            .variable => |varExpr| { // Variable: 1-based de Bruijn index -> 0-based payload
                // std.debug.print("{} ", .{varExpr});
                self.ast[target_idx] = .{ .tag = 0, .payload = @as(u24, @intCast(varExpr - 1)) };
            },
            .lambda => |lambdaExpr| { // Lambda: "/(body)" or "\(body)"
                // std.debug.print("/", .{});
                const body_idx = try self.allocNode();
                self.ast[target_idx] = .{ .tag = 1, .payload = body_idx };
                try self.parseInto(body_idx, lambdaExpr);
            },
            .apply => |applyExpr| { // Application: "(left right)"
                // Allocate left and right consecutively so right == left + 1
                const left_idx = try self.allocNode();
                const right_idx = try self.allocNode();
                self.ast[target_idx] = .{ .tag = 2, .payload = left_idx };

                // std.debug.print("( ", .{});
                try self.parseInto(left_idx, applyExpr.func);
                try self.parseInto(right_idx, applyExpr.arg);
                // std.debug.print(" )", .{});
            },
        }
    }
};

/// Loads lambda text into `ast`, returning the root node index (0) and total nodes written.
fn parseLambda(src: []const u8, ast: [*]LambdaShader.Expr, max_nodes: u24) ParseError!struct { root: u24, count: u24 } {
    var parser = Parser{
        .src = src,
        .ast = ast,
        .max_nodes = max_nodes,
    };
    const root = try parser.allocNode();
    try parser.parseInto(root);
    parser.skipWs();
    if (parser.pos != parser.src.len) {
        return error.UnexpectedChar;
    }
    return .{ .root = root, .count = parser.next_idx };
}

/// Loads lambda2 expr into `ast`, returning the root node index (0) and total nodes written.
fn parseLambda2(
    interp: *const Lambda2.Interpreter, //
    exprId: Lambda2.ExprId,
    ast: [*]LambdaShader.Expr,
    max_nodes: u24,
) ParseError2!struct { root: u24, count: u24 } {
    var parser = Parser2{
        .interp = interp,
        .ast = ast,
        .max_nodes = max_nodes,
    };
    const root = try parser.allocNode();
    try parser.parseInto(root, exprId);
    return .{ .root = root, .count = parser.next_idx };
}

fn printLambda(writer: anytype, ast: [*]const LambdaShader.Expr, idx: u32) !void {
    if (idx == LambdaShader.NIL) {
        try writer.print("NIL", .{});
        return;
    }
    const node = ast[idx];
    if (node.payload == 0x00FF_FFFF) {
        try writer.print("NIL", .{});
        return;
    }
    // try writer.print("tag:{} payload:{}\n", .{ node.tag, node.payload });
    switch (node.tag) {
        0 => {
            // Var: convert 0-based de Bruijn index to 1-based ("1", "2", ...)
            try writer.print("{d}", .{node.payload + 1});
        },
        1 => {
            // Lam: "/(body)"
            try writer.writeAll("/");
            try printLambda(writer, ast, node.payload);
            // try writer.writeAll(")");
        },
        2 => {
            // App: "(left right)"
            const left = node.payload;
            const right = node.payload + 1;
            try writer.writeAll("(");
            try printLambda(writer, ast, left);
            try writer.writeAll(" ");
            try printLambda(writer, ast, right);
            try writer.writeAll(")");
        },
        0xFF => {
            const msg = switch (node.payload) {
                1 => "InterpError.OutOfMemory",
                2 => "InterpError.StepLimitExceeded",
                3 => "InterpError.InvalidTag",
                4 => "InterpError.InvalidContinuation",
                5 => "InterpError.OutputOverflow",
                6 => "InterpError.InvalidHeapVal",
                else => "UnknownError",
            };
            try writer.print("err: {s} {}\n", .{ msg, node.payload });
        },
        else => try writer.print("<unknown:{d}:{d}>", .{ node.tag, node.payload }),
    }
}

const InstancePhyDevStruct = struct {
    const Self = @This();

    instance: c.VkInstance, //
    phys_dev: c.VkPhysicalDevice,

    fn deinit(self: *Self) void {
        c.vkDestroyInstance(self.instance, null);
    }
};
fn createVulkanInstanceWithValidationLayers() !InstancePhyDevStruct {
    // 2. Create Vulkan 1.2 Instance with Validation Layers
    const layers = [_][*c]const u8{"VK_LAYER_KHRONOS_validation"};
    const app_info = c.VkApplicationInfo{
        .sType = c.VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .apiVersion = c.VK_API_VERSION_1_2,
    };
    var instance: c.VkInstance = undefined;
    try check(c.vkCreateInstance(&c.VkInstanceCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app_info,
        .enabledLayerCount = 1,
        .ppEnabledLayerNames = &layers,
    }, null, &instance));

    var gpu_count: u32 = 1;
    var phys_dev: c.VkPhysicalDevice = undefined;
    _ = c.vkEnumeratePhysicalDevices(instance, &gpu_count, &phys_dev);
    return .{ .instance = instance, .phys_dev = phys_dev };
}

const DeviceAndQueues = struct {
    const Self = @This();

    compute_qf: u32,
    device: c.VkDevice,
    queue: c.VkQueue,

    fn deinit(self: *Self) void {
        defer c.vkDestroyDevice(self.device, null);
    }
};
fn createDeviceAndQueues(phys_dev: c.VkPhysicalDevice) !DeviceAndQueues {
    // 3. Find Compute Queue Family
    var qf_count: u32 = 0;
    c.vkGetPhysicalDeviceQueueFamilyProperties(phys_dev, &qf_count, null);
    var qf_props: [16]c.VkQueueFamilyProperties = undefined;
    c.vkGetPhysicalDeviceQueueFamilyProperties(phys_dev, &qf_count, &qf_props);

    var compute_qf: u32 = 0;
    for (qf_props[0..qf_count], 0..) |prop, i| {
        if ((prop.queueFlags & c.VK_QUEUE_COMPUTE_BIT) != 0) {
            compute_qf = @intCast(i);
            break;
        }
    }

    // 4. Create Logical Device & Queue (with shaderInt8 and shaderInt16 enabled)
    // const queue_prio: f32 = 1.0;
    // var features12 = c.VkPhysicalDeviceVulkan12Features{
    //     .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
    //     .shaderInt8 = c.VK_TRUE,
    // };
    // const features10 = c.VkPhysicalDeviceFeatures{
    //     .shaderInt16 = c.VK_TRUE,
    // };

    // var device: c.VkDevice = undefined;
    // try check(c.vkCreateDevice(phys_dev, &c.VkDeviceCreateInfo{
    //     .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    //     .pNext = &features12,
    //     .queueCreateInfoCount = 1,
    //     .pQueueCreateInfos = &c.VkDeviceQueueCreateInfo{
    //         .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
    //         .queueFamilyIndex = compute_qf,
    //         .queueCount = 1,
    //         .pQueuePriorities = &queue_prio,
    //     },
    //     .pEnabledFeatures = &features10,
    // }, null, &device));

    const queue_prio: f32 = 1.0;

    var features11 = c.VkPhysicalDeviceVulkan11Features{
        .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
        .variablePointersStorageBuffer = c.VK_TRUE,
    };

    var features12 = c.VkPhysicalDeviceVulkan12Features{
        .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
        .pNext = &features11,
        .shaderInt8 = c.VK_TRUE,
    };

    const features10 = c.VkPhysicalDeviceFeatures{
        .shaderInt16 = c.VK_TRUE,
    };

    var device: c.VkDevice = undefined;
    try check(c.vkCreateDevice(phys_dev, &c.VkDeviceCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .pNext = &features12,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &c.VkDeviceQueueCreateInfo{
            .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = compute_qf,
            .queueCount = 1,
            .pQueuePriorities = &queue_prio,
        },
        .pEnabledFeatures = &features10,
    }, null, &device));

    var queue: c.VkQueue = undefined;
    c.vkGetDeviceQueue(device, compute_qf, 0, &queue);

    return .{ .compute_qf = compute_qf, .device = device, .queue = queue };
}

const MemoryMap = struct {
    const Self = @This();

    device: c.VkDevice,
    memory: c.VkDeviceMemory,
    raw_ptr: ?*anyopaque,
    buffer: c.VkBuffer,

    fn deinit(self: *Self) void {
        defer c.vkDestroyBuffer(self.device, self.buffer, null);
        defer c.vkFreeMemory(self.device, self.memory, null);
    }
};
fn createMemoryMap(phys_dev: c.VkPhysicalDevice, device: c.VkDevice, buf_size: u32) !MemoryMap {
    // 5. Create Shared Host-Visible Buffer (AST: 4KB | Inputs: 256B | Outputs: 256B)
    // const buf_size = LambdaShaderSPIRV.AST_NODES_BUFF_BYTES + LambdaShaderSPIRV.INPUT_NODES_BUFF_BYTES + LambdaShaderSPIRV.OUTPUT_NODES_BUFF_BYTES;
    var buffer: c.VkBuffer = undefined;
    try check(c.vkCreateBuffer(device, &c.VkBufferCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = buf_size,
        .usage = c.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
        .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE,
    }, null, &buffer));

    var mem_reqs: c.VkMemoryRequirements = undefined;
    c.vkGetBufferMemoryRequirements(device, buffer, &mem_reqs);

    var mem_props: c.VkPhysicalDeviceMemoryProperties = undefined;
    c.vkGetPhysicalDeviceMemoryProperties(phys_dev, &mem_props);

    const desired_flags = c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    var mem_type_idx: u32 = 0;
    for (0..mem_props.memoryTypeCount) |i| {
        const idx: u5 = @intCast(i);
        if ((mem_reqs.memoryTypeBits & (@as(u32, 1) << idx)) != 0 and
            (mem_props.memoryTypes[i].propertyFlags & desired_flags) == desired_flags)
        {
            mem_type_idx = @intCast(i);
            break;
        }
    }

    var memory: c.VkDeviceMemory = undefined;
    try check(c.vkAllocateMemory(device, &c.VkMemoryAllocateInfo{
        .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = mem_reqs.size,
        .memoryTypeIndex = mem_type_idx,
    }, null, &memory));

    try check(c.vkBindBufferMemory(device, buffer, memory, 0));

    // 6. Map Memory and Upload Lambda Term: (\x. x) (\y. y)
    var raw_ptr: ?*anyopaque = undefined;
    try check(c.vkMapMemory(device, memory, 0, buf_size, 0, &raw_ptr));
    return .{ .buffer = buffer, .device = device, .memory = memory, .raw_ptr = raw_ptr };
}

const ShaderModule = struct {
    const Self = @This();

    shader_mod: c.VkShaderModule,
    device: c.VkDevice,

    fn deinit(self: *Self) void {
        defer c.vkDestroyShaderModule(self.device, self.shader_mod, null);
    }
};
fn createShaderModule(comptime shaderPath: []const u8, device: c.VkDevice) !ShaderModule {
    // 8. Patch SPIR-V & Create Shader Module
    var shader_mod: c.VkShaderModule = undefined;
    // Load compiled SPIR-V binary embedded by build.zig
    const spv_bytes = @embedFile(shaderPath);
    const raw_words: []const u32 = @as([*]const u32, @ptrCast(@alignCast(spv_bytes.ptr)))[0 .. spv_bytes.len / 4];
    var patched_spv: [raw_words.len]u32 = undefined;
    var word_count: usize = 0;

    // // Copy 5-word SPIR-V header
    @memcpy(patched_spv[0..5], raw_words[0..5]);
    word_count = 5;

    var i: usize = 5;
    while (i < raw_words.len) {
        const inst_len = raw_words[i] >> 16;
        // const opcode = raw_words[i] & 0xFFFF;
        @memcpy(patched_spv[word_count .. word_count + inst_len], raw_words[i .. i + inst_len]);
        word_count += inst_len;

        i += inst_len;
    }

    try check(c.vkCreateShaderModule(device, &c.VkShaderModuleCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = word_count * @sizeOf(u32),
        .pCode = &patched_spv,
        // .pCode = &spv_bytes,
    }, null, &shader_mod));
    return .{ .device = device, .shader_mod = shader_mod };
}

const PipelineAndBindings = struct {
    const Self = @This();
    device: c.VkDevice,
    ds_layout: c.VkDescriptorSetLayout,
    pipe_layout: c.VkPipelineLayout,
    desc_pool: c.VkDescriptorPool,
    desc_set: c.VkDescriptorSet,

    fn deinit(self: *Self) void {
        defer c.vkDestroyDescriptorSetLayout(self.device, self.ds_layout, null);
        defer c.vkDestroyPipelineLayout(self.device, self.pipe_layout, null);
        defer c.vkDestroyDescriptorPool(self.device, self.desc_pool, null);
    }
};
fn createPipelinesAndBindings(device: c.VkDevice, buffer: c.VkBuffer) !PipelineAndBindings {
    // 7. Create Descriptor Set Layout, Pool & Bindings

    //TODO make it so that we define an array of buffers/bindings we want and their sizes and the rest below is determined from that
    //PIPELINE AND BINDINGS
    // {
    const bindings = [_]c.VkDescriptorSetLayoutBinding{
        .{ .binding = 0, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_COMPUTE_BIT },
        .{ .binding = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_COMPUTE_BIT },
        .{ .binding = 2, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_COMPUTE_BIT },
        .{ .binding = 3, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_COMPUTE_BIT },
    };

    var ds_layout: c.VkDescriptorSetLayout = undefined;
    try check(c.vkCreateDescriptorSetLayout(device, &c.VkDescriptorSetLayoutCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = 4,
        .pBindings = &bindings,
    }, null, &ds_layout));

    var pipe_layout: c.VkPipelineLayout = undefined;

    try check(c.vkCreatePipelineLayout(device, &c.VkPipelineLayoutCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = 1,
        .pSetLayouts = &ds_layout,
    }, null, &pipe_layout));

    var desc_pool: c.VkDescriptorPool = undefined;
    try check(c.vkCreateDescriptorPool(device, &c.VkDescriptorPoolCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = 1,
        .poolSizeCount = 1,
        .pPoolSizes = &c.VkDescriptorPoolSize{
            .type = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .descriptorCount = 4,
        },
    }, null, &desc_pool));

    var desc_set: c.VkDescriptorSet = undefined;

    try check(c.vkAllocateDescriptorSets(device, &c.VkDescriptorSetAllocateInfo{
        .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = desc_pool,
        .descriptorSetCount = 1,
        .pSetLayouts = &ds_layout,
    }, &desc_set));

    const buf_infos = [_]c.VkDescriptorBufferInfo{
        .{ .buffer = buffer, .offset = 0, .range = LambdaShader.AST_NODES_BUFF_BYTES },
        .{ .buffer = buffer, .offset = LambdaShader.AST_NODES_BUFF_BYTES, .range = LambdaShader.INPUT_NODES_BUFF_BYTES },
        .{ .buffer = buffer, .offset = LambdaShader.AST_NODES_BUFF_BYTES + LambdaShader.INPUT_NODES_BUFF_BYTES, .range = LambdaShader.OUTPUT_NODES_BUFF_BYTES },
        .{ .buffer = buffer, .offset = LambdaShader.AST_NODES_BUFF_BYTES + LambdaShader.INPUT_NODES_BUFF_BYTES + LambdaShader.OUTPUT_NODES_BUFF_BYTES, .range = LambdaShader.HEAP_BUFF_BYTES },
    };
    const writes = [_]c.VkWriteDescriptorSet{
        .{ .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = desc_set, .dstBinding = 0, .descriptorCount = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &buf_infos[0] },
        .{ .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = desc_set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &buf_infos[1] },
        .{ .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = desc_set, .dstBinding = 2, .descriptorCount = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &buf_infos[2] },
        .{ .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = desc_set, .dstBinding = 3, .descriptorCount = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &buf_infos[3] },
    };
    c.vkUpdateDescriptorSets(device, 4, &writes, 0, null);
    // }

    return .{ .desc_pool = desc_pool, .device = device, .ds_layout = ds_layout, .pipe_layout = pipe_layout, .desc_set = desc_set };
}

fn dispatchAndWaitForModule(
    device: c.VkDevice, //
    compute_qf: u32,
    shader_mod: c.VkShaderModule,
    pipe_layout: c.VkPipelineLayout,
    desc_set: c.VkDescriptorSet,
    queue: c.VkQueue,
) !void {
    // 9. Record & Submit Compute Command Buffer
    // {
    var cmd_pool: c.VkCommandPool = undefined;
    try check(c.vkCreateCommandPool(device, &c.VkCommandPoolCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .queueFamilyIndex = compute_qf,
    }, null, &cmd_pool));
    defer c.vkDestroyCommandPool(device, cmd_pool, null);

    var pipeline: c.VkPipeline = undefined;
    try check(c.vkCreateComputePipelines(device, null, 1, &c.VkComputePipelineCreateInfo{
        .sType = c.VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
        .stage = .{
            .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = c.VK_SHADER_STAGE_COMPUTE_BIT,
            .module = shader_mod,
            .pName = "main",
        },
        .layout = pipe_layout,
    }, null, &pipeline));
    defer c.vkDestroyPipeline(device, pipeline, null);

    var cmd_buf: c.VkCommandBuffer = undefined;
    try check(c.vkAllocateCommandBuffers(device, &c.VkCommandBufferAllocateInfo{
        .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = cmd_pool,
        .level = c.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    }, &cmd_buf));

    try check(c.vkBeginCommandBuffer(cmd_buf, &c.VkCommandBufferBeginInfo{
        .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    }));
    c.vkCmdBindPipeline(cmd_buf, c.VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
    c.vkCmdBindDescriptorSets(cmd_buf, c.VK_PIPELINE_BIND_POINT_COMPUTE, pipe_layout, 0, 1, &desc_set, 0, null);
    c.vkCmdDispatch(cmd_buf, LambdaShader.WORK_GROUPS_PER_DISPATCH, 1, 1);
    try check(c.vkEndCommandBuffer(cmd_buf));

    try check(c.vkQueueSubmit(queue, 1, &c.VkSubmitInfo{
        .sType = c.VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1,
        .pCommandBuffers = &cmd_buf,
    }, null));
    try check(c.vkQueueWaitIdle(queue));
    // }

}

fn dispatchT3LambdaComputeShader(
    // allocator: std.mem.Allocator, //
    interp: *const Lambda2.Interpreter,
    expr: Lambda2.ExprId,
    log_out: *std.Io.Writer,
) !void {
    var instanceAndPhysDev = try createVulkanInstanceWithValidationLayers();
    defer instanceAndPhysDev.deinit();

    const phys_dev = instanceAndPhysDev.phys_dev;

    var deviceAndQueues = try createDeviceAndQueues(phys_dev);
    defer deviceAndQueues.deinit();

    const device = deviceAndQueues.device;
    const compute_qf = deviceAndQueues.compute_qf;
    const queue = deviceAndQueues.queue;

    const buf_size = LambdaShader.AST_NODES_BUFF_BYTES + LambdaShader.INPUT_NODES_BUFF_BYTES + LambdaShader.OUTPUT_NODES_BUFF_BYTES + LambdaShader.HEAP_BUFF_BYTES;
    var memoryMap = try createMemoryMap(phys_dev, device, buf_size);
    defer memoryMap.deinit();

    const raw_ptr = memoryMap.raw_ptr;
    const buffer = memoryMap.buffer;

    const base: [*]u8 = @ptrCast(raw_ptr.?);
    const ast_slice: [*]LambdaShader.Expr = @ptrCast(@alignCast(base));

    const inputs_slice: [*]u32 = @ptrCast(@alignCast(base + LambdaShader.AST_NODES_BUFF_BYTES));
    const outputs_slice: [*]u32 = @ptrCast(@alignCast(base + LambdaShader.AST_NODES_BUFF_BYTES + LambdaShader.INPUT_NODES_BUFF_BYTES));
    // const heap_slice: [LambdaShader.HEAP_BUFF_BYTES]u8 = @ptrCast(@alignCast(base + LambdaShader.AST_NODES_BUFF_BYTES + LambdaShader.INPUT_NODES_BUFF_BYTES + LambdaShader.OUTPUT_NODES_BUFF_BYTES));

    const parsed = try parseLambda2(interp, expr, ast_slice, LambdaShader.AST_NODES_PER_DISPATCH);

    // Initialize the work items
    for (0..LambdaShader.TOTAL_WORK_ITEMS) |tid| {
        const tidu32: u32 = @intCast(tid);
        if (tid % 4 == 0) {
            inputs_slice[0] = parsed.root;
        } else {
            inputs_slice[tid] = LambdaShader.NIL; // Safe identity lambda (\x. x)
            outputs_slice[tidu32 * LambdaShader.OUT_NODES_PER_WORKITEM] = LambdaShader.NIL;
        }
    }

    var pipelineAndBindings = try createPipelinesAndBindings(device, buffer);
    defer pipelineAndBindings.deinit();

    const pipe_layout = pipelineAndBindings.pipe_layout;
    const desc_set = pipelineAndBindings.desc_set;

    var shaderMod = try createShaderModule("lambda_spv", device);
    defer shaderMod.deinit();
    const shader_mod = shaderMod.shader_mod;

    // run the shader
    try dispatchAndWaitForModule(device, compute_qf, shader_mod, pipe_layout, desc_set, queue);

    // 10. Read Back GPU Output
    for (0..LambdaShader.TOTAL_WORK_ITEMS) |i| {
        try log_out.print("{}\n", .{i});
        try log_out.writeAll("Input AST: ");
        try printLambda(log_out, ast_slice, inputs_slice[i]);
        try log_out.writeAll("\n");
        try log_out.flush();

        // After GPU execution completes:
        const iu32: u32 = @intCast(i);
        const outputSliceExprs: [*]const LambdaShader.Expr = @ptrCast(outputs_slice);
        try log_out.writeAll("Output AST: ");
        try printLambda(log_out, outputSliceExprs, iu32 * LambdaShader.OUT_NODES_PER_WORKITEM);
        try log_out.writeAll("\n\n");
        try log_out.flush();
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    var out_buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const log_out = &stdout_writer.interface;

    const ack_fn = "(/((1 (//((1 2) (2 (//(2 1)))))) (///(2 ((3 2) 1)))))";
    const one = "//(2 1)";
    const three = "//(2 (2 (2 1)))";
    // const two = "//(2 (2 1))";

    var interp = try Lambda2.Interpreter.init(allocator);
    defer interp.deinit();

    const program = "(" ++ ack_fn ++ " (" ++ three ++ ")) (" ++ one ++ ")"; // should equal 13
    // const program = "(((///(3 (2 1))) (//(2 (2 1)))) (//(2 (2 1))))"; // 2 times 2 = 4

    const expr = try Lambda2.parse(&interp, program);

    // TODO make this accept an array of expressions so it does them in parallel
    try dispatchT3LambdaComputeShader(&interp, expr, log_out);
}
