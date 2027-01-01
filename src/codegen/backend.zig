const std = @import("std");
const common = @import("../core/common.zig");
const JIR = @import("c/jir.zig");
const Types = @import("../typechecker/type.zig");

const Error = common.CompilerError;
const Settings = common.CompilerSettings;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const QBE = @import("qbe/backend.zig");

pub const BackendStatus = enum(u32) {
    Pass,
    Handled,
    Err,
};

pub const JirNodeInfo = extern struct {
    type: u32,
    value: u32,
};

pub const JirFunctionInfo = extern struct {
    name: u32,
    signature: u32,
    argsPtr: [*]const u32,
    argsLen: usize,
    body: u32,
    source: u32,
    scope: u32,
    expr: u32,
};

pub const JirConstantKind = enum(u32) {
    Integer,
    String,
    Float,
    Aggregate,
    Array,
    Undefined,
    Function,
    Type,
    Void,
};

pub const JirConstantInfo = extern struct {
    kind: u32,
    subKind: u32,
    u64Val: u64,
    strPtr: u32,
    typeId: u32,
    rangeStart: u32,
    rangeEnd: u32,
};

pub const JirTypeKind = std.meta.Tag(Types.TypeInfo);

pub const JirTypeInfo = extern struct {
    kind: u32,
    subKind: u32,
    childType: u32,
    length: u32,
    namePtr: u32,
};

pub const JirFieldInfo = extern struct {
    namePtr: u32,
    valueType: u32,
    isComptime: bool,
};

pub const JirEnumFieldInfo = extern struct {
    name: Settings.ExternSlice(u8),
    value: u32,
};

pub const BackendHost = extern struct {
    ctx: *anyopaque,
    allocator: *const Settings.HostAllocator,
    outputFile: Settings.ExternSlice(u8),
    workingDir: Settings.ExternSlice(u8),
    backend: Settings.ExternSlice(u8),
    target: u32,
    isDebug: bool,

    nodeCount: u32,
    keyNodeCount: u32,
    dataCount: u32,
    stringCount: u32,
    functionCount: u32,
    constantCount: u32,
    typeCount: u32,
    topLevelAsmCount: u32,

    getNode: *const fn (*anyopaque, u32, *JirNodeInfo) callconv(.c) bool,
    getNodeType: *const fn (*anyopaque, u32, *u32) callconv(.c) bool,
    getKeyNode: *const fn (*anyopaque, u32, *u32) callconv(.c) bool,
    getData: *const fn (*anyopaque, u32, *u32) callconv(.c) bool,
    getString: *const fn (*anyopaque, u32) callconv(.c) Settings.ExternSlice(u8),
    getFunction: *const fn (*anyopaque, u32, *JirFunctionInfo) callconv(.c) bool,
    getConstant: *const fn (*anyopaque, u32, *JirConstantInfo) callconv(.c) bool,
    getTopLevelAsm: *const fn (*anyopaque, u32, *u32) callconv(.c) bool,
    hasMetadata: *const fn (*anyopaque, u32, Settings.ExternSlice(u8)) callconv(.c) bool,

    getType: *const fn (*anyopaque, u32, *JirTypeInfo) callconv(.c) bool,
    getField: *const fn (*anyopaque, u32, u32, *JirFieldInfo) callconv(.c) bool,
    getEnumField: *const fn (*anyopaque, u32, u32, *JirEnumFieldInfo) callconv(.c) bool,
    getFunctionArgType: *const fn (*anyopaque, u32, u32, *u32) callconv(.c) bool,

    openOutput: *const fn (*anyopaque, Settings.ExternSlice(u8)) callconv(.c) bool,
    writeOutput: *const fn (*anyopaque, Settings.ExternSlice(u8)) callconv(.c) bool,
    closeOutput: *const fn (*anyopaque, *Settings.ExternSlice(u8)) callconv(.c) bool,
    report: *const fn (*anyopaque, Settings.ExternSlice(u8)) callconv(.c) void,
};

const HostState = struct {
    ir: *const JIR.Base,
    outDir: Dir,
    allocator: Allocator,
    context: *common.CompilerContext,
    activeFile: ?std.Io.File = null,
    activeName: ?[]const u8 = null,
    activeOffset: u64 = 0,
};

const HostCallbacks = struct {
    fn fromCtx(ctx: *anyopaque) *HostState {
        return @ptrCast(@alignCast(ctx));
    }

    fn getNode(ctx: *anyopaque, idx: u32, out: *JirNodeInfo) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.nodes.len) return false;
        const node = state.ir.nodes.get(idx);
        out.* = .{
            .type = @intFromEnum(node.type),
            .value = node.value,
        };
        return true;
    }

    fn getNodeType(ctx: *anyopaque, idx: u32, out: *u32) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.nodeTypes.len) return false;
        out.* = state.ir.nodeTypes[idx];
        return true;
    }

    fn getKeyNode(ctx: *anyopaque, idx: u32, out: *u32) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.keyNodes.len) return false;
        out.* = state.ir.keyNodes[idx];
        return true;
    }

    fn getData(ctx: *anyopaque, idx: u32, out: *u32) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.data.len) return false;
        out.* = state.ir.data[idx];
        return true;
    }

    fn getString(ctx: *anyopaque, idx: u32) callconv(.c) Settings.ExternSlice(u8) {
        const state = fromCtx(ctx);
        if (idx >= state.ir.strings.len) return Settings.ExternSlice(u8).from("");
        return Settings.ExternSlice(u8).from(state.ir.strings[idx]);
    }

    fn getFunction(ctx: *anyopaque, idx: u32, out: *JirFunctionInfo) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.functions.len) return false;
        const func = state.ir.functions.get(idx);
        out.* = .{
            .name = func.name,
            .signature = func.signature,
            .argsPtr = func.args.ptr,
            .argsLen = func.args.len,
            .body = func.body,
            .source = func.source,
            .scope = func.scope,
            .expr = func.expr,
        };
        return true;
    }

    fn getConstant(ctx: *anyopaque, idx: u32, out: *JirConstantInfo) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.constants.len) return false;
        const c = state.ir.constants.get(idx);
        out.* = switch (c) {
            .Integer => |iv| .{
                .kind = @intFromEnum(JirConstantKind.Integer),
                .subKind = @intFromEnum(iv),
                .u64Val = switch (iv) {
                    .i32 => |v| @as(u64, @bitCast(@as(i64, v))),
                    .u32 => |v| v,
                    .i8 => |v| @as(u64, @bitCast(@as(i64, v))),
                    .u8 => |v| v,
                    .c_int => |v| @as(u64, @bitCast(@as(i64, v))),
                    .c_uint => |v| v,
                    .c_char => |v| @as(u64, @bitCast(@as(i64, v))),
                    .c_uchar => |v| v,
                    .c_long => |v| @as(u64, @bitCast(@as(i64, v))),
                    .c_ulong => |v| v,
                    .c_short => |v| @as(u64, @bitCast(@as(i64, v))),
                    .c_ushort => |v| v,
                    .c_size => |v| v,
                },
                .strPtr = 0,
                .typeId = 0,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
            .String => |s| .{
                .kind = @intFromEnum(JirConstantKind.String),
                .subKind = @intFromEnum(s.type),
                .u64Val = 0,
                .strPtr = s.str,
                .typeId = 0,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
            .Float => |f| .{
                .kind = @intFromEnum(JirConstantKind.Float),
                .subKind = @intFromEnum(f),
                .u64Val = switch (f) {
                    .f32 => |v| @as(u32, @bitCast(v)),
                    .f64 => |v| @bitCast(v),
                },
                .strPtr = 0,
                .typeId = 0,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
            .Aggregate => |agg| .{
                .kind = @intFromEnum(JirConstantKind.Aggregate),
                .subKind = 0,
                .u64Val = 0,
                .strPtr = 0,
                .typeId = agg.type,
                .rangeStart = agg.data.start,
                .rangeEnd = agg.data.end,
            },
            .Array => |arr| .{
                .kind = @intFromEnum(JirConstantKind.Array),
                .subKind = 0,
                .u64Val = 0,
                .strPtr = 0,
                .typeId = arr.type,
                .rangeStart = arr.data.start,
                .rangeEnd = arr.data.end,
            },
            .Undefined => |t| .{
                .kind = @intFromEnum(JirConstantKind.Undefined),
                .subKind = 0,
                .u64Val = 0,
                .strPtr = 0,
                .typeId = t,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
            .Function => |name| .{
                .kind = @intFromEnum(JirConstantKind.Function),
                .subKind = 0,
                .u64Val = 0,
                .strPtr = name,
                .typeId = 0,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
            .Type => |t| .{
                .kind = @intFromEnum(JirConstantKind.Type),
                .subKind = 0,
                .u64Val = 0,
                .strPtr = 0,
                .typeId = t,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
            .Void => .{
                .kind = @intFromEnum(JirConstantKind.Void),
                .subKind = 0,
                .u64Val = 0,
                .strPtr = 0,
                .typeId = 0,
                .rangeStart = 0,
                .rangeEnd = 0,
            },
        };
        return true;
    }

    fn getTopLevelAsm(ctx: *anyopaque, idx: u32, out: *u32) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.topLevelAsms.len) return false;
        out.* = state.ir.topLevelAsms[idx];
        return true;
    }

    fn hasMetadata(ctx: *anyopaque, nodePtr: u32, name: Settings.ExternSlice(u8)) callconv(.c) bool {
        const state = fromCtx(ctx);
        return state.ir.hasMetadata(nodePtr, name.toSlice());
    }

    fn getType(ctx: *anyopaque, idx: u32, out: *JirTypeInfo) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (idx >= state.ir.types.len) return false;
        const t = state.ir.types.get(idx);
        out.* = switch (t) {
            .Struct => |s| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = @intFromBool(s.isTuple), .childType = 0, .length = @intCast(s.fields.len), .namePtr = s.name },
            .Union => |u| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = @intFromBool(u.isTagged), .childType = u.tag, .length = @intCast(u.fields.len), .namePtr = u.name },
            .Enum => |e| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = 0, .childType = 0, .length = @intCast(e.fields.len), .namePtr = e.name },
            .Array => |a| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = @intFromBool(a.isCStyle), .childType = a.child, .length = a.len, .namePtr = 0 },
            .Function => |f| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = @intFromBool(f.variadic), .childType = f.returnType, .length = @intCast(f.argTypes.len), .namePtr = 0 },
            .Pointer => |p| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = @intFromEnum(p.size), .childType = p.child, .length = 0, .namePtr = 0 },
            .Integer => |i| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = i.size, .childType = @intFromBool(i.signed), .length = 0, .namePtr = 0 },
            .Float => |f| .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = f.size, .childType = 0, .length = 0, .namePtr = 0 },
            else => .{ .kind = @intFromEnum(std.meta.activeTag(t)), .subKind = 0, .childType = 0, .length = 0, .namePtr = 0 },
        };
        return true;
    }

    fn getField(ctx: *anyopaque, typeId: u32, fieldIdx: u32, out: *JirFieldInfo) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (typeId >= state.ir.types.len) return false;
        const fields = switch (state.ir.types.get(typeId)) {
            .Struct => |s| s.fields,
            .Union => |u| u.fields,
            else => return false,
        };
        if (fieldIdx >= fields.len) return false;
        const f = fields[fieldIdx];
        out.* = .{
            .namePtr = f.name,
            .valueType = f.valueType,
            .isComptime = f.isComptime,
        };
        return true;
    }

    fn getEnumField(ctx: *anyopaque, typeId: u32, fieldIdx: u32, out: *JirEnumFieldInfo) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (typeId >= state.ir.types.len) return false;
        const fields = switch (state.ir.types.get(typeId)) {
            .Enum => |e| e.fields,
            else => return false,
        };
        if (fieldIdx >= fields.len) return false;
        const f = fields[fieldIdx];
        out.* = .{
            .name = Settings.ExternSlice(u8).from(f.name),
            .value = f.value,
        };
        return true;
    }

    fn getFunctionArgType(ctx: *anyopaque, typeId: u32, argIdx: u32, out: *u32) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (typeId >= state.ir.types.len) return false;
        const argTypes = switch (state.ir.types.get(typeId)) {
            .Function => |f| f.argTypes,
            else => return false,
        };
        if (argIdx >= argTypes.len) return false;
        out.* = argTypes[argIdx];
        return true;
    }

    fn openOutput(ctx: *anyopaque, name: Settings.ExternSlice(u8)) callconv(.c) bool {
        const state = fromCtx(ctx);
        if (state.activeFile) |*f| {
            f.close(state.context.io);
            state.activeFile = null;
        }
        const rel = name.toSlice();
        const duped = state.allocator.dupe(u8, rel) catch return false;
        const file = state.outDir.createFile(state.context.io, duped, .{}) catch return false;
        state.activeFile = file;
        state.activeName = duped;
        state.activeOffset = 0;
        return true;
    }

    fn writeOutput(ctx: *anyopaque, chunk: Settings.ExternSlice(u8)) callconv(.c) bool {
        const state = fromCtx(ctx);
        const file = state.activeFile orelse return false;
        const data = chunk.toSlice();
        file.writePositionalAll(state.context.io, data, state.activeOffset) catch return false;
        state.activeOffset += data.len;
        return true;
    }

    fn closeOutput(ctx: *anyopaque, outPath: *Settings.ExternSlice(u8)) callconv(.c) bool {
        const state = fromCtx(ctx);
        const file = state.activeFile orelse return false;
        const rel = state.activeName orelse return false;
        file.close(state.context.io);
        state.activeFile = null;
        state.activeName = null;
        state.activeOffset = 0;
        const abs = state.outDir.realPathFileAlloc(state.context.io, rel, state.allocator) catch return false;
        outPath.* = Settings.ExternSlice(u8).from(abs);
        return true;
    }

    fn report(_: *anyopaque, msg: Settings.ExternSlice(u8)) callconv(.c) void {
        common.log.err("BACKEND: {s}", .{msg.toSlice()});
    }
};

pub fn runPlugin(ir: JIR.Base, outDir: Dir, allocator: Allocator, context: *common.CompilerContext) Error!?[:0]const u8 {
    var state = HostState{
        .ir = &ir,
        .outDir = outDir,
        .allocator = allocator,
        .context = context,
    };
    var alc = allocator;
    const hostAlloc = Settings.HostAllocator.init(&alc);
    var host = BackendHost{
        .ctx = &state,
        .allocator = &hostAlloc,
        .outputFile = Settings.ExternSlice(u8).from(context.settings.outputFile),
        .workingDir = Settings.ExternSlice(u8).from(context.settings.workingDir),
        .backend = context.settings.buildInfo.backend,
        .target = @intFromEnum(context.settings.buildInfo.target),
        .isDebug = context.settings.buildInfo.isDebug,
        .nodeCount = @intCast(ir.nodes.len),
        .keyNodeCount = @intCast(ir.keyNodes.len),
        .dataCount = @intCast(ir.data.len),
        .stringCount = @intCast(ir.strings.len),
        .functionCount = @intCast(ir.functions.len),
        .constantCount = @intCast(ir.constants.len),
        .typeCount = @intCast(ir.types.len),
        .topLevelAsmCount = @intCast(ir.topLevelAsms.len),
        .getNode = HostCallbacks.getNode,
        .getNodeType = HostCallbacks.getNodeType,
        .getKeyNode = HostCallbacks.getKeyNode,
        .getData = HostCallbacks.getData,
        .getString = HostCallbacks.getString,
        .getFunction = HostCallbacks.getFunction,
        .getConstant = HostCallbacks.getConstant,
        .getTopLevelAsm = HostCallbacks.getTopLevelAsm,
        .hasMetadata = HostCallbacks.hasMetadata,
        .getType = HostCallbacks.getType,
        .getField = HostCallbacks.getField,
        .getEnumField = HostCallbacks.getEnumField,
        .getFunctionArgType = HostCallbacks.getFunctionArgType,
        .openOutput = HostCallbacks.openOutput,
        .writeOutput = HostCallbacks.writeOutput,
        .closeOutput = HostCallbacks.closeOutput,
        .report = HostCallbacks.report,
    };
    defer if (state.activeFile) |*f| f.close(context.io);
    var outPath = Settings.ExternSlice(u8).from("");
    return switch (context.callbacks.backendPlugin(&host, &outPath)) {
        .Pass => null,
        .Handled => blk: {
            const slice = outPath.toSlice();
            const z = allocator.dupeSentinel(u8, slice, 0) catch return Error.AllocatorFailure;
            break :blk z;
        },
        .Err => Error.BackendError,
    };
}
