// @Note this JIR backend is fairly high level,
// it doesn't have low-level info about the stack
// indices etc since it passes all those problems
// to the C compiler. Keep in mind that such thing
// won't be the case for future backends.

const std = @import("std");
const common = @import("../../core/common.zig");
const defines = @import("../../core/defines.zig");
const collections = @import("../../util/collections.zig");
const Types = @import("../../typechecker/type.zig");

const Typechecker = @import("../../typechecker/typechecker.zig");
const Comptime= @import("../../typechecker/comptime.zig");
const MultiArrayList = @import("../../util/collections.zig").MultiArrayList;
const Writer = std.Io.Writer;
const TypeID = Types.TypeID;
const Allocator = std.mem.Allocator;
const Error = common.CompilerError;
const CompilerSettings = common.CompilerSettings;
const Arena = std.heap.ArenaAllocator;
const Context = common.CompilerContext;
const CreateDirError = std.Io.Dir.CreateDirError;
const TypeNameMap = @import("../../typechecker/typechecker.zig").TypeNameMap;

pub const Builder = @import("jir/builder.zig");

pub const InternTable = std.array_hash_map.String(void);
pub const Ptr = defines.Offset;

pub const Node = extern struct {
    pub const List = MultiArrayList(Node);

    pub const Type = enum(u32) {
        TypeDef,
        FunctionDef,
        VariableDef,
        Identifier,
        Assignment,
        Return,
        Scope,
        Exit,
        Reference,
        Dereference,
        Call,
        Literal,
        Add,
        Sub,
        Div,
        Mul,
        LeftShift,
        RightShift,
        Label,
        Dot,
        Grouping,
        Jump,
        JumpIf,
        Lesser,
        LesserEqual,
        Greater,
        GreaterEqual,
        Equal,
        NotEqual,
        Ternary,
        Invert,
        Xor,
        BitwiseOr,
        BitwiseAnd,
        Not,
        Negation,
        Construction,
        Code,
        Mod,
        Discard,
        StatementExpr,
    };

    type: Type,
    value: defines.EitherPtr(Ptr, u32),
};

pub const Constant = union(enum) {
    pub const Ptr = defines.Offset;
    pub const List = std.MultiArrayList(Constant).Slice;

    const ConstantArray = struct {
        type: TypeID,
        data: defines.Range,
    };

    Integer: union(enum) {
        i32: i32,
        u32: u32,
        i8: i8,
        u8: u8,

        c_int: c_int,
        c_uint: c_uint,
        c_char: c_char,
        c_uchar: u8,
        c_long: c_long,
        c_ulong: c_ulong,
        c_short: c_short,
        c_ushort: c_ushort,
        c_size: usize,
    },
    String: struct {
        type: enum {
            C,
            Cole,
        },
        str: defines.StringPtr,
    },
    Float: union(enum) {
        f32: f32,
        f64: f64,
    },
    Aggregate: ConstantArray, 
    Array: ConstantArray,
    Undefined: TypeID,
    Function: defines.StringPtr,
    Type: TypeID,
    Void: void,
};

pub const Function = struct {
    pub const Ptr = defines.Offset;
    pub const List = MultiArrayList(Function).Slice;

    name: defines.StringPtr,
    signature: TypeID,
    args: []const defines.StringPtr,
    defaults: []const ?Comptime.Value.Ptr,
    body: JIR.Ptr,
    source: defines.FilePtr,
    scope: defines.ScopePtr,
    expr: defines.ExpressionPtr,
    position: @import("../../lexer/lexer.zig").Position = .{ .line = 1, .column = 1 },
};

pub const Base = struct {
    types: Typechecker.TypeTable.Slice,
    typeNames: TypeNameMap,
    strings: [][]const u8,
    constants: Constant.List,
    functions: Function.List,
    nodes: Node.List.Slice,
    nodeTypes: []const TypeID,
    keyNodes: []const Ptr,
    data: []const u32,
    topLevelAsms: std.ArrayList(defines.StringPtr).Slice,
    metadata: Builder.MetadataMap,
    typeToJirMap: collections.HashMap(TypeID, Ptr),

    pub fn hasMetadata(
        self: *const Base,
        _value: JIR.Ptr,
        _meta: []const u8,
    ) bool {
        return
            if (self.getMetadata(_value)) |metadata| blk: {
                for (metadata) |meta| {
                    const constant = self.constants.get(meta);
                    switch (constant) {
                        .Aggregate => |agg|
                            if (agg.type == comptime Comptime.Folder.Builtin.Type("__builtin_metadata")) {
                                const enumValue = self.constants.get(agg.data.start).Integer.u32;
                                if (enumValue == Comptime.Folder.Builtin.Metadata(_meta)) break :blk true;
                            },
                        else => { },
                    }
                }

                break :blk false;
            }
            else false;
    }

    pub fn getMetadata(
        self: *const Base,
        value: defines.ExpressionPtr,
    ) ?[]const defines.ExpressionPtr {
        return self.metadata.get(value);
    }
};

const JIR = @This();

cstrings: std.AutoHashMapUnmanaged(TypeID, []const u8) = .empty,
strings: [][]const u8,
types: Typechecker.TypeTable.Slice,
typeNames: TypeNameMap,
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

pub fn dump(self: *const JIR) void {
    common.log.debug("Registered types:", .{});
    for (0..self.types.len) |index| {
        common.log.debug("    {d}: {s}", .{index,  self.strings[self.typeNames.get(@intCast(index)) orelse 0]});
    }

    common.log.debug("Lowered IR:", .{});
    var iterator = self.nodes.iterator();
    while (iterator.next()) |node| {
        common.log.debug("{s}", .{@tagName(node.type)});
    }
}

pub fn base(self: *const JIR) Base {
    return .{
        .types = self.types,
        .typeNames = self.typeNames,
        .strings = self.strings,
        .constants = self.constants,
        .functions = self.functions,
        .nodes = self.nodes,
        .nodeTypes = self.nodeTypes,
        .keyNodes = self.keyNodes,
        .data = self.data,
        .topLevelAsms = self.topLevelAsms,
        .metadata = self.metadata,
        .typeToJirMap = self.typeToJirMap,
    };
}

pub fn hasMetadata(
    self: *const JIR,
    _value: JIR.Ptr,
    _meta: []const u8,
) bool {
    return
        if (self.getMetadata(_value)) |metadata| blk: {
            for (metadata) |meta| {
                const constant = self.constants.get(meta);
                switch (constant) {
                    .Aggregate => |agg|
                        if (agg.type == comptime Comptime.Folder.Builtin.Type("__builtin_metadata")) {
                            const enumValue = self.constants.get(agg.data.start).Integer.u32;
                            if (enumValue == Comptime.Folder.Builtin.Metadata(_meta)) break :blk true;
                        },
                    else => { },
                }
            }

            break :blk false;
        }
        else false;
}

pub fn getMetadata(
    self: *const JIR,
    value: defines.ExpressionPtr,
) ?[]const defines.ExpressionPtr {
    return self.metadata.get(value);
}
