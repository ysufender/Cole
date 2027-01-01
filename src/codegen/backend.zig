pub const JIR = @import("c/jir.zig");
pub const QBE = @import("qbe/backend.zig");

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

    getNode: *const fn (*anyopaque, u32, *JIR.Node) callconv(.c) bool,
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

pub const BackendHost = struct {
    ctx: *anyopaque,
    allocator: *const Settings.HostAllocator,
    strings: Settings.ExternSlice(Settings.ExternSlice(const u8)),
    _typeName: *const fn (*anyopaque, u32) Settings.ExternSlice(const u8),
    constants: Constant.List,
    functions: Function.List,
    nodes: Node.List.Slice,
    nodeTypes: []const TypeID,
    metadata: Builder.MetadataMap,
    typeToJirMap: collections.HashMap(TypeID, Ptr),
    topLevelAsms: std.ArrayList(defines.StringPtr).Slice,
    keyNodes: []const Ptr,
    data: []const u32,
    allocator: Allocator = undefined,
    context: *const Context,
    indent: u32 = 0,
};

pub const LexerHost = extern struct {
    ctx: *anyopaque,
    allocator: *const Settings.HostAllocator,
    source: Settings.ExternSlice(u8),
    fileName: Settings.ExternSlice(u8),
    ch: u8,
    start: defines.Offset,
    current: defines.Offset,
    end: defines.Offset,
    isAtEnd: *const fn (*anyopaque) callconv(.c) bool,
    peek: *const fn (*anyopaque) callconv(.c) u8,
    advance: *const fn (*anyopaque) callconv(.c) u8,
    match: *const fn (*anyopaque, u8) callconv(.c) bool,
    skipWhitespace: *const fn (*anyopaque) callconv(.c) void,
    getCurrent: *const fn (*anyopaque) callconv(.c) defines.Offset,
    addToken: *const fn (*anyopaque, u8, defines.Offset, defines.Offset) callconv(.c) bool,
    report: *const fn (*anyopaque, Settings.ExternSlice(u8), defines.Offset, defines.Offset) callconv(.c) void,
};
