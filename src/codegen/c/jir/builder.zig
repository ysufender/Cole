const std = @import("std");
const common = @import("../../../core/common.zig");
const defines = @import("../../../core/defines.zig");
const Types = @import("../../../typechecker/type.zig");
const collections = @import("../../../util/collections.zig");

const JIR = @import("../jir.zig");
const Typechecker = @import("../../../typechecker/typechecker.zig");
const MultiArrayList = @import("../../../util/collections.zig").MultiArrayList;
const Allocator = std.mem.Allocator;
const Error = common.CompilerError;
const TypeID = Types.TypeID;
const Declaration = @import("../../../typechecker/resolver.zig").Declaration;
const Comptime = @import("../../../typechecker/comptime.zig");

pub const InternTable = std.hash_map.StringHashMapUnmanaged(u32);
pub const InternArray = std.ArrayList([]const u8);
pub const StringPtr = defines.Offset;
pub const MetadataMap = collections.HashMap(JIR.Ptr, []const JIR.Constant.Ptr);

const Builder = @This();

constants: std.MultiArrayList(JIR.Constant),
typeToJirMap: collections.HashMap(TypeID, JIR.Ptr),
functions: MultiArrayList(JIR.Function),
functionCache: collections.HashMap(JIR.Ptr, JIR.Function.Ptr),
functionDefCache: collections.HashMap(JIR.Function.Ptr, void),
loweredBodies: collections.HashMap(defines.ScopePtr, void),
metadata: MetadataMap,
nodes: JIR.Node.List,
nodeTypes: std.ArrayList(TypeID),
data: std.ArrayList(u32),
allocator: Allocator,
keyNodes: std.ArrayList(JIR.Ptr),
strings: InternTable,
stringList: InternArray,
topLevelAsms: std.ArrayList(defines.StringPtr),
typechecker: *Typechecker,

pub fn init(allocator: Allocator, counts: common.CompilerContext.Counts, typechecker: *Typechecker) Error!Builder {
    var strings = InternTable.empty;
    strings.ensureTotalCapacity(allocator, counts.string + counts.types * 4 + counts.functions)
        catch return Error.AllocatorFailure;

    var funcCache = collections.HashMap(JIR.Ptr, JIR.Function.Ptr).empty;
    funcCache.ensureTotalCapacity(allocator, counts.functions)
        catch return Error.AllocatorFailure;

    var functionDefCache = collections.HashMap(JIR.Function.Ptr, void).empty;
    functionDefCache.ensureTotalCapacity(allocator, counts.functions)
        catch return Error.AllocatorFailure;

    var loweredBodies = collections.HashMap(JIR.Function.Ptr, void).empty;
    loweredBodies.ensureTotalCapacity(allocator, counts.functions)
        catch return Error.AllocatorFailure;

    var metadata = MetadataMap.empty;
    metadata.ensureTotalCapacity(allocator, counts.meta * 3) catch return Error.AllocatorFailure;

    var typeToJirMap = collections.HashMap(TypeID, JIR.Ptr).empty;
    typeToJirMap.ensureTotalCapacity(allocator, counts.types) catch return Error.AllocatorFailure;

    return .{
        .nodes = try JIR.Node.List.init(allocator, counts.statements + counts.expressions),
        .nodeTypes = std.ArrayList(TypeID).initCapacity(allocator, counts.statements + counts.expressions)
            catch return Error.AllocatorFailure,
        .keyNodes = std.ArrayList(JIR.Ptr).initCapacity(allocator, counts.statements + counts.expressions)
            catch return Error.AllocatorFailure,
        .data = std.ArrayList(u32).initCapacity(allocator, (counts.statements + counts.expressions) / 2)
            catch return Error.AllocatorFailure,
        .constants = std.MultiArrayList(JIR.Constant).initCapacity(allocator, counts.bool + counts.float + counts.integer + counts.string)
            catch return Error.AllocatorFailure,
        .functions = try MultiArrayList(JIR.Function).init(allocator, counts.functions),
        .topLevelAsms = try std.ArrayList(defines.StringPtr).initCapacity(allocator, 128),
        .functionCache = funcCache,
        .functionDefCache = functionDefCache,
        .loweredBodies = loweredBodies,
        .strings = strings,
        .allocator = allocator,
        .typechecker = typechecker,
        .typeToJirMap = typeToJirMap,
        .stringList = InternArray.initCapacity(allocator, counts.string + counts.types * 4 + counts.functions)
            catch return Error.AllocatorFailure,
        .metadata = metadata,
    };
}

pub fn build(self: *const Builder, allocator: Allocator) Error!JIR {
    return .{
        .types = try collections.deepCopy(self.typechecker.typeTable.slice(), allocator),
        .typeNames = try collections.deepCopy(self.typechecker.typenameMap, allocator),
        .strings = try collections.deepCopy(self.stringList.items, allocator),
        .constants = try collections.deepCopy(self.constants.slice(), allocator),
        .functions = try collections.deepCopy(self.functions.slice(), allocator),
        .nodes = try collections.deepCopy(self.nodes.slice(), allocator),
        .nodeTypes = try collections.deepCopy(self.nodeTypes.items, allocator),
        .keyNodes = try collections.deepCopy(self.keyNodes.items, allocator),
        .data = try collections.deepCopy(self.data.items, allocator),
        .topLevelAsms = try collections.deepCopy(self.topLevelAsms.items, allocator),
        .context = self.typechecker.context,
        .metadata = self.metadata.clone(allocator) catch return Error.AllocatorFailure,
        .typeToJirMap = self.typeToJirMap.clone(allocator) catch return Error.AllocatorFailure,
    };
}

pub fn addFunction(self: *Builder, function: JIR.Function) Error!JIR.Function.Ptr {
    const ptr =
        if (self.functionCache.get(function.body)) |ptr| ptr 
        else try self.functions.addOne(self.allocator);

    self.functions.set(ptr, function);
    self.functionCache.put(self.allocator, function.body, ptr)
        catch return Error.AllocatorFailure;
    return ptr;
}

pub fn addConstant(self: *Builder, constant: JIR.Constant) Error!JIR.Constant.Ptr {
    const res = self.constants.addOne(self.allocator) catch return Error.AllocatorFailure;
    self.constants.set(res, constant);
    return @intCast(res);
}

pub fn modifyInternedString(self: *Builder, strPtr: defines.StringPtr, new: []const u8) Error!void {
    _ = self.strings.remove(self.stringList.items[strPtr]);
    self.stringList.items[strPtr] = new;
    const gop = self.strings.getOrPut(self.allocator, new) catch return Error.AllocatorFailure;
    if (!gop.found_existing) gop.value_ptr.* = strPtr;
}

pub fn internString(self: *Builder, str: []const u8) Error!defines.StringPtr {
    const res = self.strings.getOrPut(self.allocator, str)
        catch return Error.AllocatorFailure;

    if (res.found_existing) {
        return res.value_ptr.*;
    }
    else {
        res.value_ptr.* = @intCast(self.stringList.items.len);
        self.stringList.append(self.allocator, str)
            catch return Error.AllocatorFailure;
        return @intCast(res.value_ptr.*);
    }
}

pub fn getInternedString(self: *const Builder, index: defines.StringPtr)  []const u8 {
    return self.stringList.items[index];
}

pub fn addMetadata(self: *Builder, node: JIR.Ptr, metadata: []const JIR.Constant.Ptr) Error!void {
    return self.metadata.put(self.allocator, node, metadata);
}

pub fn addKeyNode(self: *Builder, node: JIR.Ptr) Error!void {
    return self.keyNodes.append(self.allocator, node);
}

fn addNode(self: *Builder, nodeType: JIR.Node.Type, value: u32, typeID: TypeID) Error!JIR.Ptr {
    const res = self.nodes.addOne(self.allocator) catch return Error.AllocatorFailure;
    self.nodeTypes.append(self.allocator, typeID) catch return Error.AllocatorFailure;
    self.nodes.set(res, .{
        .type = nodeType,
        .value = value,
    });
    return res;
}

fn nodeTypeOf(self: *const Builder, ptr: JIR.Ptr) TypeID {
    return if (ptr < self.nodeTypes.items.len) self.nodeTypes.items[ptr] else 0;
}

fn constantType(self: *const Builder, constantPtr: JIR.Constant.Ptr) TypeID {
    return switch (self.constants.get(constantPtr)) {
        .Integer => |iv| switch (iv) {
            .i32 => comptime Comptime.Folder.Builtin.Type("i32"),
            .u32 => comptime Comptime.Folder.Builtin.Type("u32"),
            .i8 => comptime Comptime.Folder.Builtin.Type("i8"),
            .u8 => comptime Comptime.Folder.Builtin.Type("u8"),
            .c_int => comptime Comptime.Folder.Builtin.Type("c_int"),
            .c_uint => comptime Comptime.Folder.Builtin.Type("c_uint"),
            .c_char => comptime Comptime.Folder.Builtin.Type("c_char"),
            .c_uchar => comptime Comptime.Folder.Builtin.Type("c_uchar"),
            .c_long => comptime Comptime.Folder.Builtin.Type("c_long"),
            .c_ulong => comptime Comptime.Folder.Builtin.Type("c_ulong"),
            .c_short => comptime Comptime.Folder.Builtin.Type("c_short"),
            .c_ushort => comptime Comptime.Folder.Builtin.Type("c_ushort"),
            .c_size => comptime Comptime.Folder.Builtin.Type("c_size"),
        },
        .Float => |fl| switch (fl) {
            .f32 => comptime Comptime.Folder.Builtin.Type("f32"),
            .f64 => comptime Comptime.Folder.Builtin.Type("f64"),
        },
        .String => |s| if (s.type == .Cole) comptime Comptime.Folder.Builtin.Type("[]u8") else 0,
        .Aggregate => |agg| agg.type,
        .Array => |arr| arr.type,
        .Undefined => |t| t,
        .Type => |t| t,
        .Function, .Void => 0,
    };
}

fn resolveFieldType(self: *const Builder, objType: TypeID, field: StringPtr) TypeID {
    var cur = objType;
    while (true) {
        switch (self.typechecker.typeTable.get(cur)) {
            .Pointer => |ptr| switch (ptr.size) {
                .Slice => {
                    const name = self.getInternedString(field);
                    if (std.mem.eql(u8, name, "ptr")) return ptr.child;
                    if (std.mem.eql(u8, name, "len")) return comptime Comptime.Folder.Builtin.Type("c_size");
                    return 0;
                },
                else => cur = ptr.child,
            },
            .Struct => |s| {
                for (s.fields) |f| {
                    if (f.name == field) return f.valueType;
                }
                return 0;
            },
            .Union => |u| {
                for (u.fields) |f| {
                    if (f.name == field) return f.valueType;
                }
                return 0;
            },
            else => return 0,
        }
    }
}

pub fn variableDef(
    self: *Builder,
    topLevel: bool,
    typeID: TypeID,
    name: defines.StringPtr,
    isUndefined: bool,
    initializer: JIR.Ptr,
    initExpr: ?defines.ExpressionPtr,
) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, @intFromBool(topLevel)) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, name) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, @intFromBool(isUndefined)) catch return Error.AllocatorFailure;
    if (!isUndefined) {
        self.data.append(self.allocator, initializer) catch return Error.AllocatorFailure;
    }

    const res = try self.addNode(.VariableDef, start, typeID);

    if (initExpr) |expr| {
        try self.typechecker.lowerer.addMetadata(res, expr);
    }
    try self.addKeyNode(res);

    return res;
}

pub fn functionDef(self: *Builder, name: defines.StringPtr, function: JIR.Function.Ptr) Error!void {
    if (self.functionDefCache.contains(function)) {
        return;
    }

    self.functionDefCache.putNoClobber(self.allocator, function, {})
        catch return Error.AllocatorFailure;
    self.loweredBodies.putNoClobber(self.allocator, self.functions.get(function).scope, {})
        catch return Error.AllocatorFailure;
    const node = try self.commonBinary(.FunctionDef, name, function, 0);
    try self.typechecker.lowerer.addMetadata(node, self.functions.get(function).expr);
    return self.addKeyNode(node);
}

pub fn typeDef(self: *Builder, typeID: TypeID) Error!JIR.Ptr {
    const typeInfo = self.typechecker.typeTable.get(typeID);

    const res = try self.commonSingle(.TypeDef, 0, typeID);
    try self.addKeyNode(res);

    const typeExpr: ?defines.ExpressionPtr = switch (typeInfo) {
        .Struct => |str| str.expr,
        .Union => |uni| uni.expr,
        .Enum => |enm| enm.expr,
        else => null,
    };

    if (typeExpr) |expr| {
        try self.typechecker.lowerer.addMetadata(res, expr);
    }

    if (!self.typeToJirMap.contains(typeID)) {
        self.typeToJirMap.put(self.allocator, typeID, res)
            catch return Error.AllocatorFailure;
        const mutableType = try self.typechecker.registerType(self.typechecker.makeMutable(self.typechecker.typeTable.get(typeID)));
        self.typeToJirMap.put(self.allocator, mutableType, res)
            catch return Error.AllocatorFailure;
    }

    return res;
}

pub fn @"return"(self: *Builder, withRet: bool, expr: JIR.Ptr) Error!JIR.Ptr {
    const res = try self.commonBinary(.Return, @intFromBool(withRet), expr, 0);
    return res;
}

pub fn assignment(self: *Builder, decl: JIR.Ptr, expr: JIR.Ptr) Error!JIR.Ptr {
    const res = try self.commonBinary(.Assignment, decl, expr, 0);
    return res;
}

pub fn jump(self: *Builder, lbl: StringPtr) Error!JIR.Ptr { return self.commonSingle(.Jump, lbl, 0); }
pub fn cjump(self: *Builder, lbl: StringPtr, cnd: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.JumpIf, lbl, cnd, 0); }
pub fn exit(self: *Builder) Error!JIR.Ptr { return self.commonSingle(.Exit, 0, 0); }

pub fn stmtExpr(self: *Builder, expr: JIR.Ptr, stmts: []const JIR.Ptr) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, expr) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, @intCast(stmts.len)) catch return Error.AllocatorFailure;
    self.data.appendSlice(self.allocator, stmts) catch return Error.AllocatorFailure;

    return self.addNode(.StatementExpr, start, self.nodeTypeOf(expr));
}

pub fn scope(self: *Builder, name: defines.StringPtr, args: []const JIR.Ptr) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, name) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, @intCast(args.len)) catch return Error.AllocatorFailure;
    self.data.appendSlice(self.allocator, args) catch return Error.AllocatorFailure;

    return self.addNode(.Scope, start, 0);
}

pub fn construct(self: *Builder, typeID: TypeID, args: []const JIR.Ptr) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, @intCast(args.len)) catch return Error.AllocatorFailure;
    self.data.appendSlice(self.allocator, args) catch return Error.AllocatorFailure;

    return self.addNode(.Construction, start, typeID);
}

pub fn identifier(self: *Builder, decl: defines.StringPtr, topLevelAndIsParam: u8, valueType: TypeID) Error!JIR.Ptr { return self.commonBinary(.Identifier, decl, topLevelAndIsParam, valueType); }
pub fn inlineCode(self: *Builder, code: defines.StringPtr) Error!JIR.Ptr { return self.commonSingle(.Code, code, 0); }

pub fn discard(self: *Builder, expr: JIR.Ptr) Error!JIR.Ptr { return self.commonSingle(.Discard, expr, self.nodeTypeOf(expr)); }

pub fn reference(self: *Builder, decl: JIR.Ptr) Error!JIR.Ptr { return self.commonSingle(.Reference, decl, 0); }
pub fn literal(self: *Builder, constant: JIR.Constant.Ptr) Error!JIR.Ptr { return self.commonSingle(.Literal, constant, self.constantType(constant)); }
pub fn add(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Add, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn sub(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Sub, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn div(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Div, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn mul(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Mul, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn mod(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Mod, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn lshift(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.LeftShift, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn rshift(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.RightShift, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn label(self: *Builder, name: StringPtr) Error!JIR.Ptr { return self.commonSingle(.Label, name, 0); }
pub fn lesser(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Lesser, lhs, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn lesserEqual(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.LesserEqual, lhs, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn greater(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Greater, lhs, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn greaterEqual(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.GreaterEqual, lhs, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn equal(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Equal, lhs, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn notEqual(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.NotEqual, lhs, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn invert(self: *Builder, expr: JIR.Ptr) Error!JIR.Ptr { return self.commonSingle(.Invert, expr, self.nodeTypeOf(expr)); }
pub fn xor(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.Xor, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn bitwiseOr(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.BitwiseOr, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn bitwiseAnd(self: *Builder, lhs: JIR.Ptr, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonBinary(.BitwiseAnd, lhs, rhs, self.nodeTypeOf(lhs)); }
pub fn not(self: *Builder, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonSingle(.Not, rhs, comptime Comptime.Folder.Builtin.Type("bool")); }
pub fn negate(self: *Builder, rhs: JIR.Ptr) Error!JIR.Ptr { return self.commonSingle(.Negation, rhs, self.nodeTypeOf(rhs)); }

pub fn dot(self: *Builder, object: JIR.Ptr, field: StringPtr, objType: TypeID) Error!JIR.Ptr {
    if (self.typechecker.getFlag(.LValue) or self.nodes.get(object).type == .Identifier) {
        return self.commonTernary(.Dot,
            objType,
            switch (self.typechecker.typeTable.get(objType)) {
                .Pointer => |ptr| switch (ptr.size) {
                    .Slice => object,
                    else => try self.dereference(object, objType),
                },
                else => object,
            },
            field,
            self.resolveFieldType(objType, field),
        );
    }

    const objName = try self.typechecker.folder.generateRandomName(.Obj);
    const objDef = try self.variableDef(false, objType, objName, false, object, null);
    const objIdent = try switch (self.typechecker.typeTable.get(objType)) {
        .Pointer => |ptr| switch (ptr.size) {
            .Slice => self.identifier(objName, 0, objType),
            else => self.dereference(try self.identifier(objName, 0, objType), objType)
        },
        else => self.identifier(objName, 0, objType),
    };

    const access = try self.commonTernary(.Dot, objType, objIdent, field, self.resolveFieldType(objType, field));

    return switch (self.typechecker.typeTable.get(objType)) {
        .Union => self.stmtExpr(access, &.{objDef}),
        else => self.stmtExpr(access, &.{objDef}),
    };
}

pub fn dereference(self: *Builder, expr: JIR.Ptr, typeID: TypeID) Error!JIR.Ptr {
    return self.commonSingle(.Dereference, expr, typeID);
}

pub fn grouping(self: *Builder, args: []const JIR.Ptr) Error!JIR.Ptr {
    std.debug.assert(args.len <= 1);

    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, @intCast(args.len)) catch return Error.AllocatorFailure;
    self.data.appendSlice(self.allocator, args) catch return Error.AllocatorFailure;

    return self.addNode(.Grouping, start, if (args.len > 0) self.nodeTypeOf(args[0]) else 0);
}

pub fn ternary(self: *Builder, cnd: JIR.Ptr, then: JIR.Ptr, otherwise: JIR.Ptr) Error!JIR.Ptr { return self.commonTernary(.Ternary, cnd, then, otherwise, self.nodeTypeOf(then)); }

pub fn call(self: *Builder, returnType: TypeID, stmt: bool, expr: JIR.Ptr, args: []const JIR.Ptr) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, @intFromBool(stmt)) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, expr) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, @intCast(args.len)) catch return Error.AllocatorFailure;
    self.data.appendSlice(self.allocator, args) catch return Error.AllocatorFailure;

    return self.addNode(.Call, start, returnType);
}

fn commonTernary(
    self: *Builder,
    comptime nodeType: JIR.Node.Type,
    first: JIR.Ptr,
    second: JIR.Ptr,
    third: JIR.Ptr,
    typeID: TypeID,
) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, first) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, second) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, third) catch return Error.AllocatorFailure;

    return self.addNode(nodeType, start, typeID);
}

fn commonSingle(
    self: *Builder,
    comptime nodeType: JIR.Node.Type,
    expr: JIR.Ptr,
    typeID: TypeID,
) Error!JIR.Ptr {
    return self.addNode(nodeType, expr, typeID);
}

fn commonBinary(
    self: *Builder,
    comptime nodeType: JIR.Node.Type,
    lhs: JIR.Ptr,
    rhs: JIR.Ptr,
    typeID: TypeID,
) Error!JIR.Ptr {
    const start: u32 = @intCast(self.data.items.len);
    self.data.append(self.allocator, lhs) catch return Error.AllocatorFailure;
    self.data.append(self.allocator, rhs) catch return Error.AllocatorFailure;

    return self.addNode(nodeType, start, typeID);
}
