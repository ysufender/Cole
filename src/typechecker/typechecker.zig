const std = @import("std");
const common = @import("../core/common.zig");
const defines = @import("../core/defines.zig");
const collections = @import("../util/collections.zig");
const functional = @import("../util/functional.zig");
const Types = @import("type.zig");
const backend = @import("../codegen/backend.zig");

const Lowerer = @import("lowerer.zig");
const Parser = @import("../parser/parser.zig");
const Comptime = @import("comptime.zig");
const Resolver = @import("resolver.zig");
const ModuleList = @import("../parser/prepass.zig").ModuleList;
const Lexer = @import("../lexer/lexer.zig");
const TypeInfo = Types.TypeInfo;
const TypeID = Types.TypeID;
const MultiArrayList = std.MultiArrayList;
const Error = common.CompilerError;
const Context = common.CompilerContext;
const Arena = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const Callstack = collections.StaticRingStack(defines.DeclPtr, defines.callstackLimit);
const FlagMap = std.bit_set.IntegerBitSet(9);

const BuiltinIndex = Resolver.BuiltinIndex;
const deepCopy = collections.deepCopy;
const assert = std.debug.assert;
const eql = std.meta.eql;
const toKey = Resolver.toKey;

pub const TypeTable = MultiArrayList(TypeInfo);
pub const TypeMap = std.HashMapUnmanaged(TypeInfo, TypeID, TypeInfoHasher, 75);
pub const TypeNameMap = collections.HashMap(TypeID, defines.StringPtr);
pub const MetadataMap = collections.HashMap(u128, []const Comptime.Value.Ptr);

const DeclCache = collections.HashMap(defines.DeclPtr, TypecheckStatus);
const ExprCache = collections.HashMap(u128, struct { TypeID, FlagMap });
const AnonFuncList = collections.MultiArrayList(JIR.Function);
const AnonQueue = collections.HashMap(defines.ScopePtr, void);
const AnonTypeList = std.ArrayList(TypeID);
const BodyKey = u128;
const BodyMap = collections.HashMap(BodyKey, void);

const TypeInfoHasher = struct {
    typeTable: *TypeTable,

    pub fn hash(self: TypeInfoHasher, key: TypeInfo) u64 {
        var hasher = std.hash.Fnv1a_64.init();
        return key.hash(self.typeTable, &hasher);
    }

    pub fn eql(self: TypeInfoHasher, a: TypeInfo, b: TypeInfo) bool {
        return a.eql(b, self.typeTable);
    }
};

pub const Flags = enum(u8) {
    ConcreteValue = 0,
    LValue = 1,
    AttemptingEval = 2,
    CanCycle = 3,
    CoveredAllPaths = 4,
    InLoop = 5,
    InDefer = 6,
    MemberCall = 7,
    FieldAccess = 8,

    pub fn flag(flagToGet: Flags) u8 {
        return @intFromEnum(flagToGet);
    }
};

const TypecheckStatus = struct {
    status: enum(u32) {
        Checked,
        InProgress,
        NotChecked,
    },

    result: TypeID,
};

const JIR = @import("../codegen/c/jir.zig");

const Typechecker = @This();

arena: Arena,
context: *Context,
modules: *const ModuleList,
symbols: *Resolver.Resolution,

typeTable: TypeTable,
typeMap: TypeMap,
anonTypes: AnonTypeList,
declCache: DeclCache,
exprCache: ExprCache,
unrollKey: u64 = 0,

anonFunctions: AnonFuncList,
anonQueued: AnonQueue,

typecheckedBodies: BodyMap,

metadata: MetadataMap,

folder: Comptime.Folder,
executer: Comptime.Executer,

currentFile: defines.FilePtr,
currentScope: defines.ScopePtr,
lastToken: defines.TokenPtr,
callstack: Callstack,
flags: FlagMap,

builder: @import("../codegen/c/jir.zig").Builder,
lowerer: Lowerer,
typenameMap: TypeNameMap,

pub fn init(
    gpa: Allocator,
    context: *Context,
    modules: *const ModuleList,
    symbolTable: *Resolver.Resolution
) Error!Typechecker {
    var arena = Arena.init(gpa);
    const allocator = arena.allocator();

    const counts = context.counts;
    const typeCount = counts.types * 3 + @as(u32, @intCast(Comptime.Folder.builtinTypes.len));

    var typeTable = TypeTable{};
    typeTable.ensureTotalCapacity(allocator, 50 + typeCount + @as(u32, @intCast(Comptime.Folder.builtinTypes.len)))
        catch return Error.AllocatorFailure;
    var typeMap = TypeMap.empty;
    var metadata = MetadataMap.empty;
    var lookup = DeclCache.empty;
    var typenameMap = TypeNameMap.empty;
    var exprCache = ExprCache.empty;
    var anonQueued = AnonQueue.empty;
    var bodyMap = BodyMap.empty;

    typenameMap.ensureTotalCapacity(allocator, 50 + typeCount + @as(u32, @intCast(Comptime.Folder.builtinTypes.len))) catch return Error.AllocatorFailure;
    typeMap.ensureTotalCapacityContext(allocator, 50 + typeCount + @as(u32, @intCast(Comptime.Folder.builtinTypes.len)), .{ .typeTable = &typeTable }) catch return Error.AllocatorFailure;
    lookup.ensureTotalCapacity(allocator, symbolTable.declarations.len) catch return Error.AllocatorFailure;
    metadata.ensureTotalCapacity(allocator, counts.meta * 3) catch return Error.AllocatorFailure;
    exprCache.ensureTotalCapacity(allocator, symbolTable.resolutionMap.count()) catch return Error.AllocatorFailure;
    anonQueued.ensureTotalCapacity(allocator, counts.functions) catch return Error.AllocatorFailure;
    bodyMap.ensureTotalCapacity(allocator, counts.functions) catch return Error.AllocatorFailure;

    return .{
        .context = context,
        .modules = modules,
        .typeTable = typeTable,
        .typeMap = typeMap,
        .metadata = metadata,
        .declCache = lookup,
        .exprCache = exprCache,
        .flags = FlagMap.empty,
        .folder = undefined,
        .executer = undefined,
        .builder = undefined,
        .lowerer = undefined,
        .typecheckedBodies = bodyMap,
        .symbols = symbolTable,
        .currentFile = 0,
        .currentScope = 0,
        .lastToken = 0,
        .callstack = .{},
        .typenameMap = typenameMap,
        .arena = arena,
        .anonFunctions = try AnonFuncList.init(allocator, counts.functions),
        .anonTypes = AnonTypeList.initCapacity(allocator, typeCount * 2)
            catch return Error.AllocatorFailure,
        .anonQueued = .empty,
    };
}

pub fn deinit(self: *Typechecker) void {
    self.arena.deinit();
}

pub fn typecheck(self: *Typechecker, allocator: Allocator) Error!JIR {
    if (self.context.settings.buildInfo.target == .Executable and !self.modules.getItem("root", .symbolPtrs).contains("main")) {
        self.report("Couldn't find an entry point in the root module.", .{});
        return Error.MissingDefinition;
    }

    self.builder = try JIR.Builder.init(self.arena.child_allocator, self.context.counts, self);
    self.folder = try Comptime.Folder.init(self, allocator);
    self.executer = try Comptime.Executer.init(self, allocator);
    self.lowerer = try Lowerer.init(self);

    inline for (Comptime.Folder.builtinTypes, 0..) |builtin, id| {
        self.typeTable.appendAssumeCapacity(builtin.info);
        self.typeMap.putAssumeCapacityNoClobberContext(builtin.info, @intCast(id), .{ .typeTable = &self.typeTable });
        self.typenameMap.putAssumeCapacityNoClobber(
            id,
            try self.builder.internString(builtin.name),
        );
    }

    const entryPointID = comptime Comptime.Folder.Builtin.Type("[]u8") + 1;
    const complexBuiltinTypes = [_]TypeInfo{
        // entry_point
        .{ .Function = .{
            .mutable = false,
            .isComptime = false,
            .variadic = false,
            .argTypes = &.{ entryPointID + 1 },
            .returnType = comptime Comptime.Folder.Builtin.Type("i32"),
        }},

        // [][]u8
        .{ .Pointer = .{
            .size = .Slice,
            .child = comptime Comptime.Folder.Builtin.Type("[]u8"),
            .mutable = false,
        }}
    };
    const complexBuiltinNames = [_][]const u8{
        "*fn ([][]u8) -> i32",
        "[][]u8",
    };

    inline for (complexBuiltinTypes, 0..) |builtin, id| {
        const typeID = self.typeTable.len;
        self.typeTable.appendAssumeCapacity(builtin);
        self.typeMap.putAssumeCapacityNoClobberContext(builtin, @intCast(id + entryPointID), .{ .typeTable = &self.typeTable });
        self.typenameMap.putAssumeCapacityNoClobber(
            @intCast(typeID),
            try self.builder.internString(complexBuiltinNames[id])
        );
    }

    defer self.arena.deinit();
    defer self.folder.deinit();

    // @Note detect all top-level asms, they are not like imports.
    if (false) // @Note was for the C backend, might use later
    {
        var iter = self.modules.modules.iterator();
        while (iter.next()) |module| {
            const ast = self.context.getAST(module.dataIndex);

            for (ast.statementMask) |_stmt| {
                const stmt = ast.statements.get(_stmt);
                if (stmt.type != .InlineCode) {
                    continue;
                }

                self.currentFile = module.dataIndex;
                self.lastToken = 1;

                const scode = self.folder.getValue(try self.folder.eval(stmt.value, comptime Comptime.Folder.Builtin.Type("[]u8"))).String.str;
                const code = try self.builder.internString(scode);
                self.builder.topLevelAsms.append(self.builder.allocator, code)
                    catch return Error.AllocatorFailure;
            }
        }
    }

    if (self.context.settings.buildInfo.target == .Executable) {
        // @TODO:                                             This part is not really nice, fix it.
        const mainPtr = self.symbols.lookup.get(.{ .scope = self.modules.modules.len - 1, .name = "main" }).?;
        const mainDecl = self.symbols.getDecl(mainPtr);

        if (mainDecl.public) {
            self.report("Expected entry point 'main' to be private.", .{});
            return Error.PublicEntryPoint;
        }

        const mainType = try self.typecheckDecl(mainPtr, entryPointID);
        self.clearFlags();
        if (mainType != entryPointID) {
            const main = self.symbols.getDecl(mainPtr);
            self.lastToken = main.token;
            self.report("Unexpected type of entry point 'main'. Expected '{s}', received '{s}'", .{
                try self.typeName(allocator, entryPointID),
                try self.typeName(allocator, mainType),
            });
            return Error.TypeMismatch;
        }
    }
    else {
        var miter = self.modules.modules.iterator();
        while (miter.next()) |module| {
            const ast = self.context.getAST(module.dataIndex);
            self.currentFile = module.dataIndex;

            for (ast.statementMask) |id| {
                const varDef = ast.statements.get(id);

                if (varDef.type != .VariableDefinition) {
                    continue;
                }

                const signature = ast.signatures.get(ast.extra[varDef.value]);
                const exprPtr = ast.extra[varDef.value + 1];
                const expected = try self.expectType(signature.type);

                _ = try self.typecheckExpression(exprPtr, expected);
                if (!self.hasMetadata(exprPtr, "@export")) {
                    continue;
                }

                const declPtr = ast.extra[varDef.value + 2];
                _ = try self.typecheckDecl(declPtr, expected);
            }
        }
    }

    var i: usize = 0;
    while (i < self.anonFunctions.len) : (i += 1) {
        const func = self.anonFunctions.get(@intCast(i));
        try self.lowerFunction(func, null);
        self.clearFlags();
    }

    return self.builder.build(allocator);
}

pub fn typecheckStatement(self: *Typechecker, statementPtr: defines.StatementPtr, expected: TypeID) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const stmt = ast.statements.get(statementPtr);
    return switch (stmt.type) {
        .Block => self.typecheckBlock(stmt.value, expected),
        .Expression => self.typecheckExpressionStatement(stmt.value),
        .Conditional => self.typecheckIfStatement(stmt.value, expected),
        .Return => self.typecheckReturn(stmt.value, expected),
        .Discard => self.typecheckDiscard(stmt.value),
        .Switch => self.typecheckSwitchStatement(stmt.value, expected),
        .For => self.typecheckFor(stmt.value, expected),
        .While => self.typecheckWhileStatement(stmt.value, expected),
        .Break, .Continue => self.typecheckLoopControl(stmt.value),
        .Import => common.debug.ShouldBeImpossible(self.context.log, @src()),
        .Defer => self.typecheckDefer(stmt.value),
        .VariableDefinition => try self.typecheckVarDefStatement(stmt.value),
        .InlineCode => try self.typecheckInlineCode(stmt.value),
    };
}

fn typecheckInlineCode(self: *Typechecker, exprPtr: defines.ExpressionPtr) Error!void {
    _ = try self.folder.eval(exprPtr, comptime Comptime.Folder.Builtin.Type("[]u8"));
}

fn typecheckVariableDef(self: *Typechecker, decl: *const Resolver.Declaration) Error!TypeID {
    const expected = try self.expectType(decl.type);

    const initializer =
        if (decl.topLevel or expected == comptime Comptime.Folder.Builtin.Type("type"))
            try self.typecheckValue(try self.folder.eval(decl.node, expected), expected)
        else
            try self.typecheckExpression(decl.node, expected);

    const res =
        if (self.suitable(expected, initializer))
            try self.coerce(expected, initializer)
        else  {
            self.report(
                "Mismatching initializer type in variable definition."
                ++ " Expected '{s}', received '{s}'.", .{
                try self.typeName(self.arena.allocator(), expected),
                try self.typeName(self.arena.allocator(), initializer),
            });
            return Error.TypeMismatch;
        };

    blk: switch (self.typeTable.get(initializer)) {
        .Type => {
            const newType = self.folder.getValue(try self.folder.eval(decl.node, expected)).Type;
            const typeInfo = self.typeTable.get(newType);

            inline for (.{ self.folder.currentInstantiation, self.folder.discoveringScope }) |maybeInst| {
                if (maybeInst) |inst| {
                    if (self.folder.scopeTypes.get(inst)) |owner| {
                        if (owner == newType) break :blk;
                    }
                }
            }

            const prevName = switch (typeInfo) {
                .Struct => |str| self.builder.getInternedString(str.name),
                .Union => |uni| self.builder.getInternedString(uni.name),
                .Enum => |enm| self.builder.getInternedString(enm.name),
                else => break :blk,
            };

            if (!std.mem.startsWith(u8, prevName, "__")) {
                break :blk;
            }

            const ast = self.context.getAST(self.currentFile);
            const typeScope = switch (typeInfo) {
                .Struct => |str| str.scope,
                .Union => |uni| uni.scope,
                .Enum => |enm| enm.scope,
                else => break :blk,
            };
            var maybeScope: ?defines.ScopePtr = decl.scope;
            while (maybeScope) |s| {
                if (s == typeScope) break :blk;
                maybeScope = self.symbols.scopes.items(.parent)[s];
            }
            const tokens = self.context.getTokens(ast.tokens);

            const symName = tokens.get(decl.token).lexeme(self.context, self.currentFile);

            const namespace =
                if (decl.topLevel) self.modules.modules.get(self.symbols.scopes.items(.module)[decl.scope]).name
                else (try self.folder.generateRandomNameString(.Type))[2..];

            const newName =
                if (self.hasMetadata(decl.node, "@extern") and decl.topLevel) symName
                else if (!decl.topLevel) namespace
                else std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{
                    namespace,
                    symName,
                }) catch return Error.AllocatorFailure;
            const new = try self.builder.internString(newName);

            self.typeTable.set(newType, switch (typeInfo) {
                .Struct => |str| .{
                    .Struct = .{
                        .mutable = str.mutable,
                        .name = new,
                        .fields = str.fields,
                        .definitions = str.definitions,
                        .expr = str.expr,
                        .scope = str.scope,
                        .isTuple = str.isTuple,
                        .source = str.source,
                    },
                },

                .Enum => |enm| .{
                    .Enum = .{
                        .mutable = enm.mutable,
                        .name = new,
                        .definitions = enm.definitions,
                        .fields = enm.fields,
                        .expr = enm.expr,
                        .scope = enm.scope,
                        .source = enm.source,
                    },
                },

                .Union => |uni| TypeInfo{
                    .Union = .{
                        .name = new,
                        .isTagged = uni.isTagged,
                        .tag = uni.tag,
                        .mutable = uni.mutable,
                        .definitions = uni.definitions,
                        .fields = uni.fields,
                        .expr = uni.expr,
                        .scope = uni.scope,
                        .source = uni.source,
                    },
                },

                else => break :blk,
            });

            self.typenameMap.put(self.arena.allocator(), newType, new)
                catch return Error.AllocatorFailure;

            var defs: []Types.FieldInfo, const scope = switch (self.typeTable.get(newType)) {
                .Struct => |str| .{ @constCast(str.definitions), str.scope },
                .Enum => |str| .{ @constCast(str.definitions), str.scope },
                .Union => |str| .{ @constCast(str.definitions), str.scope },
                else => return common.debug.ShouldBeImpossible(self.context.log, @src()),
            };

            for (defs, 0..) |def, idx| {
                var defName = self.builder.getInternedString(def.name);
                const i = std.mem.findScalarLast(u8, defName, ':') orelse 0;
                defName = defName[(if (i == 0) 0 else i + 1)..];

                const nname = std.fmt.allocPrint(self.arena.allocator(),
                    "{s}::{s}", .{
                        newName,
                        defName,
                }) catch return Error.AllocatorFailure;

                const nnname = try self.builder.internString(nname);
                defs[idx] = Types.FieldInfo{
                    .name = nnname,
                    .valueType = def.valueType,
                    .public = def.public,
                    .isComptime = def.isComptime,
                    .default = def.default,
                };

                const rres = self.symbols.lookup.fetchRemove(.{
                    .scope = scope,
                    .name = self.builder.getInternedString(def.name),
                }) orelse return common.debug.ShouldBeImpossible(self.context.log, @src());

                self.symbols.lookup.putAssumeCapacityNoClobber(.{
                    .scope = scope,
                    .name = nname,
                }, rres.value);

                self.symbols.declarations.items(.name)[rres.value] = nnname;
                self.symbols.declarations.items(.renamed)[rres.value] = true;
            }

            for (defs) |def| {
                if (self.typeTable.get(def.valueType) == .Function) { 
                    const rres = self.symbols.lookup.get(.{
                        .scope = scope,
                        .name = self.builder.getInternedString(def.name),
                    }) orelse return common.debug.ShouldBeImpossible(self.context.log, @src());

                    const prevInst = self.folder.currentInstantiation;
                    self.folder.currentInstantiation = scope;
                    defer self.folder.currentInstantiation = prevInst;

                    const funcPtr = self.folder.evalDecl(rres, def.valueType) catch continue;
                    const func = &self.folder.memory.items[funcPtr].Function;
                    if (!std.mem.startsWith(u8, self.builder.getInternedString(func.name), "__")) {
                        continue;
                    }
                    try self.builder.modifyInternedString(func.name, self.builder.getInternedString(def.name));
                    func.name = def.name;

                    self.folder.declCache.put(self.folder.arena.allocator(), (@as(u64, rres) << 32) | self.folder.instKey(), funcPtr)
                        catch return Error.AllocatorFailure;
                }
            }
        },
        .Function => {
            const val = try self.folder.eval(decl.node, expected);
            const func = &self.folder.memory.items[val].Function;
            const prevName = self.builder.getInternedString(func.name);
            if (!std.mem.startsWith(u8, prevName, "__")) {
                break :blk;
            }

            switch (self.symbols.scopes.items(.kind)[decl.scope]) {
                .Struct, .Enum, .Union => break :blk,
                else => {},
            }

            const ast = self.context.getAST(self.currentFile);
            const tokens = self.context.getTokens(ast.tokens);

            const symName = tokens.get(decl.token).lexeme(self.context, self.currentFile);
            const namespace =
                if (decl.topLevel) self.modules.modules.get(self.symbols.scopes.items(.module)[decl.scope]).name
                else try self.folder.generateRandomNameString(.Function);

                const keepName = keep: {
                    const prevFile = self.currentFile;
                    self.currentFile = func.source;
                    defer self.currentFile = prevFile;

                    break :keep
                        self.hasMetadata(func.expr, "@export")
                        or self.hasMetadata(func.expr, "@extern")
                        and decl.topLevel;
                };

                const newName = if (keepName) symName
                    else if (!decl.topLevel) namespace
                    else std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{
                        namespace,
                        symName,
                    }) catch return Error.AllocatorFailure;

            if (std.mem.eql(u8, namespace, "root") and std.mem.eql(u8, newName, "main")) {
                self.report("Main function can't be exported.", .{});
                return Error.ExportOfMainFunction;
            }
            else if (!decl.public and meta: {
                const prevf = self.currentFile;
                self.currentFile = func.source;
                defer self.currentFile = prevf;
                break :meta self.hasMetadata(func.expr, "@export");
            }) {
                self.report("Attempt to export private function '{s}'", .{
                    newName,
                });
                return Error.ExportOfPrivateFunction;
            }

            try self.builder.modifyInternedString(func.name, newName);
        },
        else => { },
    }

    return res;
}

fn typecheckVarDefStatement(self: *Typechecker, extraPtr: defines.OpaquePtr) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const signature = ast.signatures.get(ast.extra[extraPtr]);

    const decl = ast.extra[extraPtr + 2];
    _ = try self.typecheckDecl(decl, try self.expectType(signature.type));
}

fn typecheckDefer(self: *Typechecker, stmtPtr: defines.StatementPtr) Error!void {
    if (self.getFlag(.InDefer)) {
        self.report("Defer statements can't have defer statements inside them.", .{});
        return Error.DeferOutsideDeferrableScope;
    }

    const prevDefer = self.setFlag(.InDefer, true);
    const prevCovered = self.setFlag(.CoveredAllPaths, false);
    const prevLoop = self.setFlag(.InLoop, false);

    defer {
        _ = self.setFlag(.CoveredAllPaths, prevCovered);
        _ = self.setFlag(.InDefer, prevDefer);
        _ = self.setFlag(.InLoop, prevLoop);
    }

    try self.typecheckStatement(stmtPtr, comptime Comptime.Folder.Builtin.Type("void"));
}

fn typecheckLoopControl(self: *Typechecker, _: defines.OpaquePtr) Error!void {
    if (!self.getFlag(.InLoop)) {
        self.report("Loop control statement outside loop body.", .{});
        return Error.LoopControlOutsideLoopScope;
    }
}

fn typecheckFor(self: *Typechecker, extraPtr: defines.OpaquePtr, expected: TypeID) Error!void {
    const ast = self.context.getAST(self.currentFile);
    defer _ = self.setFlag(.CoveredAllPaths, false);

    const isRange = ast.extra[extraPtr + 1] == 1;

    if (isRange) {
        const range = defines.Range{
            .start = ast.extra[extraPtr],
            .end = ast.extra[extraPtr + 2],
        };

        const captureExpr = ast.extra[extraPtr + 3];
        const body = ast.extra[extraPtr + 4];

        const rstartT = try self.typecheckExpression(range.start, null);
        if (!self.isInt(rstartT)) {
            self.report("Expected an integer type for range expression, received '{s}'.", .{
                try self.typeName(self.arena.allocator(), rstartT),
            });
            return Error.NonIntegerRange;
        }

        const rendT = try self.typecheckExpression(range.end, null);
        if (!self.isInt(rendT)) {
            self.report("Expected an integer type for range expression, received '{s}'.", .{
                try self.typeName(self.arena.allocator(), rendT),
            });
            return Error.NonIntegerRange;
        }

        if (self.hasMetadata(range.start, "@inline")) {
            _ = try self.folder.eval(range.start, rstartT);
            _ = try self.folder.eval(range.end, rendT);
        }

        const captureDecl = self.symbols.findDecl(.{
            .file = self.currentFile,
            .expr = captureExpr,
        });
        _ = try self.declareCapture(captureDecl, comptime Comptime.Folder.Builtin.Type("u32"));

        const prev = self.setFlag(.InLoop, true);
        defer _ = self.setFlag(.InLoop, prev);

        if (!self.hasMetadata(range.start, "@inline")) {
            try self.typecheckStatement(body, expected);
        }
    }
    else {
        const loopExpr = ast.extra[extraPtr];

        const captureExpr = ast.extra[extraPtr + 3];
        const body = ast.extra[extraPtr + 4];

        const exprT = try self.typecheckExpression(loopExpr, null);

        if (self.hasMetadata(loopExpr, "@inline")) {
            _ = try self.folder.eval(loopExpr, exprT);
        }

        const exprInfo = self.typeTable.get(exprT);
        const innerCaptureType = switch (exprInfo) {
            .Array => |arr| arr.child,
            .Pointer => |ptr| switch (ptr.size) {
                .Slice => ptr.child,
                else => {
                    self.report("Attempt to loop over non-ranged pointer type '{s}'", .{
                        try self.typeName(undefined, exprT),
                    });
                    return Error.LoopOverNonRange;
                },
            },
            else => {
                self.report("Attempt to loop over non-ranged type '{s}'", .{
                    try self.typeName(undefined, exprT),
                });
                return Error.LoopOverNonRange;
            },
        };

        const captureType =
            if (ast.extra[extraPtr + 5] == 1)
                try self.registerType(.{
                    .Pointer = .{
                        .size = .Single,
                        .child = innerCaptureType,
                        .mutable = false,
                    },
                })
            else innerCaptureType;

        const captureDecl = self.symbols.findDecl(.{
            .file = self.currentFile,
            .expr = captureExpr,
        });
        _ = try self.declareCapture(captureDecl, captureType);

        const prev = self.setFlag(.InLoop, true);
        defer _ = self.setFlag(.InLoop, prev);

        if (!self.hasMetadata(loopExpr, "@inline")) {
            try self.typecheckStatement(body, expected);
        }
    }
}

fn typecheckWhileStatement(self: *Typechecker, extraPtr: defines.OpaquePtr, expected: TypeID) Error!void {
    const ast = self.context.getAST(self.currentFile);

    defer _ = self.setFlag(.CoveredAllPaths, false);

    const conditionPtr = ast.extra[extraPtr];
    const bodyPtr = ast.extra[extraPtr + 1];

    const condition = try self.typecheckExpression(conditionPtr, comptime Comptime.Folder.Builtin.Type("bool"));
    if (!self.suitable(comptime Comptime.Folder.Builtin.Type("bool"), condition)) {
        self.report("Expected a boolean for condition.", .{});
        return Error.TypeMismatch;
    }

    if (self.folder.attemptEval(conditionPtr, comptime Comptime.Folder.Builtin.Type("bool"))) |_cnd| {
        const cnd = self.folder.getValue(_cnd).Bool;

        if (cnd) {
            const prev = self.setFlag(.InLoop, true);
            defer _ = self.setFlag(.InLoop, prev);
            try self.typecheckStatement(bodyPtr, expected);
        }

        return;
    }

    const prev = self.setFlag(.InLoop, true);
    defer _ = self.setFlag(.InLoop, prev);
    try self.typecheckStatement(bodyPtr, expected);
}

pub fn typecheckSwitchStatement(self: *Typechecker, extraPtr: defines.OpaquePtr, expected: TypeID) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const item = ast.extra[extraPtr];
    const itemTypeID = try self.typecheckExpression(item, null);
    const itemType = self.typeTable.get(itemTypeID);

    switch (itemType) {
        .Enum => { },
        .Union => |uni| if (!uni.isTagged) {
            self.report("Can't switch on untagged union type '{s}'", .{
                try self.typeName(self.arena.allocator(), itemTypeID),
            });
            return Error.SwitchOnPlainUnion;
        },
        else => {
            self.report("Can't switch on value of type '{s}'", .{
                try self.typeName(self.arena.allocator(), itemTypeID),
            });
            return Error.SwitchOnNonSwitchableValue;
        },
    }

    const range = defines.Range{
        .start = ast.extra[extraPtr + 1],
        .end = ast.extra[extraPtr + 2],
    };

    const comptimeItem = self.folder.attemptEval(item, itemTypeID);

    return switch (itemType) {
        .Enum => |enm| self.typecheckSwitchStatementOnEnum(ast, itemTypeID, &enm, range, expected, comptimeItem),
        .Union => |uni| self.typecheckSwitchStatementOnUnion(ast, itemTypeID, &uni, range, expected, comptimeItem),
        else => return common.debug.ShouldBeImpossible(self.context.log, @src()),
    };
}

fn typecheckSwitchStatementOnUnion(
    self: *Typechecker,
    ast: *const Parser.AST,
    itemTypeID: TypeID,
    uni: *const Types.Union,
    range: defines.Range,
    expected: TypeID,
    comptimeItem: ?Comptime.Value.Ptr,
) Error!void {
    // @Beware Hardcoded field size, must be kept in sync with parser.(union|struct|enum)Definition
    var fieldBuffer: [512]u32 = undefined;
    var bufferAllocator = std.heap.FixedBufferAllocator.init(@ptrCast(&fieldBuffer));

    const tag = self.typeTable.get(uni.tag).Enum;

    var fieldMap = std.DynamicBitSet.initEmpty(bufferAllocator.allocator(), tag.fields.len)
        catch return common.debug.ShouldBeImpossible(self.context.log, @src());

    const liveTag: ?u32 = if (comptimeItem) |p| switch (self.folder.getValue(p)) {
        .Union => |u| @intCast(u.Tag),
        else => null,
    } else null;
    var liveMatched = false;

    var case = range.start;
    while (case < range.end) : (case += 4) {
        if (fieldMap.count() == fieldMap.capacity()) {
            self.report("Unreachable switch case.", .{ });
            return Error.UnreachableCodePath;
        }

        var labelIdx: ?usize = null;
        const caseLabel = ast.extra[case];
        const fieldName = 
            if (caseLabel == 0) blk: {
                fieldMap.setRangeValue(.{
                    .start = 0,
                    .end = fieldMap.capacity(),
                }, true);

                break :blk "else";
            }
            else blk: {
                const fieldPtr = try self.folder.eval(caseLabel, uni.tag);
                const field = self.folder.getValue(fieldPtr);

                const enumeration = switch (field) {
                    .Enum => |caseEnum| caseEnum.Value,
                    else => {
                        self.report("Expected a comptime enum for switch case label, received '{s}' instead.", .{
                            try self.typeName(self.arena.allocator(), try self.typecheckValue(fieldPtr, itemTypeID)),
                        });
                        return Error.InvalidSwitchCase;
                    }
                };

                if (fieldMap.isSet(enumeration)) {
                    self.report("Duplicate switch case '{s}'.", .{
                        tag.fields[enumeration].name,
                    });
                    return Error.DuplicateSwitchCase;
                }

                fieldMap.set(enumeration);
                labelIdx = enumeration;
                break :blk tag.fields[enumeration].name;
            };

        if (liveTag) |lt| {
            const live = if (labelIdx) |l| l == lt else !liveMatched;
            if (!live) continue;
            liveMatched = true;
        }

        const prev = self.currentScope;
        defer self.currentScope = prev;

        const hasCapture = ast.extra[case + 1] == 1;
        if (hasCapture)
        {
            const firstCapture = ast.extra[case + 2];

            const captureDecl = self.symbols.findDecl(.{
                .file = self.currentFile,
                .expr = firstCapture,
            });

            const field = try self.builder.internString(fieldName);
            const captureType = uni.fields[
                self.fieldIndex(itemTypeID, field)
                    catch return common.debug.ShouldBeImpossible(self.context.log, @src())
            ].valueType;

            _ = try self.declareCapture(captureDecl, captureType);

            if (comptimeItem) |p| switch (self.folder.getValue(p)) {
                .Union => |u| self.folder.declCache.put(self.folder.arena.allocator(), (@as(u64, captureDecl) << 32) | self.folder.instKey(), u.Value)
                    catch return Error.AllocatorFailure,
                else => {},
            };
        }
        defer if (hasCapture and comptimeItem != null) {
            _ = self.folder.declCache.remove((@as(u64, self.symbols.findDecl(.{
                .file = self.currentFile,
                .expr = ast.extra[case + 2],
            })) << 32) | self.folder.instKey());
        };

        const prevc = self.setFlag(.CoveredAllPaths, false);
        try self.typecheckStatement(ast.extra[case + 3], expected);
        const branchCovered = self.getFlag(.CoveredAllPaths);
        _ = self.setFlag(.CoveredAllPaths, prevc and branchCovered);
    }

    if (fieldMap.count() != fieldMap.capacity()) {
        common.log.err("Missing union fields:", .{});

        var iterator = fieldMap.iterator(.{
            .direction = .forward,
            .kind = .unset,
        });
        while (iterator.next()) |field| {
            const fieldName = tag.fields[field];
            common.log.err(".... {s}", .{
                fieldName.name,
            });
        }

        self.report("In switch expression.", .{});
        return Error.UnhandledSwitchCases;
    }
}

fn typecheckSwitchStatementOnEnum(
    self: *Typechecker,
    ast: *const Parser.AST,
    itemTypeID: TypeID,
    enm: *const Types.Enum,
    range: defines.Range,
    expected: TypeID,
    comptimeItem: ?Comptime.Value.Ptr,
) Error!void {
    // @Beware Hardcoded field size, must be kept in sync with parser.(union|struct|enum)Definition
    var fieldBuffer: [512]u32 = undefined;
    var bufferAllocator = std.heap.FixedBufferAllocator.init(@ptrCast(&fieldBuffer));

    var fieldMap = std.DynamicBitSet.initEmpty(bufferAllocator.allocator(), enm.fields.len)
        catch return common.debug.ShouldBeImpossible(self.context.log, @src());

    const liveTag: ?u32 = if (comptimeItem) |p| switch (self.folder.getValue(p)) {
        .Enum => |e| @intCast(e.Value),
        else => null,
    } else null;
    var liveMatched = false;

    var case = range.start;
    while (case < range.end) : (case += 4) {
        if (fieldMap.count() == fieldMap.capacity()) {
            self.report("Unreachable switch case.", .{ });
            return Error.UnreachableCodePath;
        }

        var labelIdx: ?usize = null;
        const caseLabel = ast.extra[case];
        if (caseLabel == 0) {
            fieldMap.setRangeValue(.{
                .start = 0,
                .end = fieldMap.capacity(),
            }, true);
        }
        else {
            const fieldPtr = try self.folder.eval(caseLabel, itemTypeID);
            const field = self.folder.getValue(fieldPtr);

            const enumeration = switch (field) {
                .Enum => |caseEnum| caseEnum.Value,
                else => {
                    self.report("Expected a comptime enum for switch case label, received '{s}' instead.", .{
                        try self.typeName(self.arena.allocator(), try self.typecheckValue(fieldPtr, itemTypeID)),
                    });
                    return Error.InvalidSwitchCase;
                }
            };

            if (fieldMap.isSet(enumeration)) {
                self.report("Duplicate switch case '{s}'.", .{
                    enm.fields[enumeration].name,
                });
                return Error.DuplicateSwitchCase;
            }

            fieldMap.set(enumeration);
            labelIdx = enumeration;
        }

        if (liveTag) |lt| {
            const live = if (labelIdx) |l| l == lt else !liveMatched;
            if (!live) continue;
            liveMatched = true;
        }

        const hasCapture = ast.extra[case + 1] == 1;
        if (hasCapture) {
            const capture = ast.extra[case + 2];

            const captureDecl = self.symbols.findDecl(.{
                .file = self.currentFile,
                .expr = capture,
            });

            _ = try self.declareCapture(captureDecl, itemTypeID);
        }

        const prevc = self.setFlag(.CoveredAllPaths, false);
        try self.typecheckStatement(ast.extra[case + 3], expected);
        const branchCovered = self.getFlag(.CoveredAllPaths);
        _ = self.setFlag(.CoveredAllPaths, prevc and branchCovered);
    }

    if (fieldMap.count() != fieldMap.capacity()) {
        common.log.err("Missing enum fields:", .{});

        var iterator = fieldMap.iterator(.{
            .direction = .forward,
            .kind = .unset,
        });
        while (iterator.next()) |field| {
            const fieldName = enm.fields[field];
            common.log.err(".... {s}", .{
                fieldName.name,
            });
        }

        self.report("In switch expression.", .{});
        return Error.UnhandledSwitchCases;
    }
}

fn typecheckDiscard(self: *Typechecker, exprPtr: defines.ExpressionPtr) Error!void {
    _ = try self.typecheckExpression(exprPtr, null);
}

fn typecheckReturn(self: *Typechecker, exprPtr: defines.ExpressionPtr, expected: TypeID) Error!void {
    if (self.getFlag(.InDefer)) {
        self.report("Return statements in defer statements are not allowed.", .{});
        return Error.DeferOutsideDeferrableScope;
    }

    const returnType =
        if (exprPtr != 0) try self.typecheckExpression(exprPtr, expected)
        else comptime Comptime.Folder.Builtin.Type("void");

    if (!self.suitable(expected, returnType)) {
        self.report("Unsuitable return type, expected '{s}', received '{s}'", .{
            try self.typeName(self.arena.allocator(), expected),
            try self.typeName(self.arena.allocator(), returnType),
        });
        return Error.ReturnTypeMismatch;
    }

    _ = self.setFlag(.CoveredAllPaths, true);
}

fn typecheckIfStatement(self: *Typechecker, extraPtr: defines.OpaquePtr, expected: TypeID) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const conditionExpr = ast.extra[extraPtr];
    const body = ast.extra[extraPtr + 1];
    const maybeOtherwise =
        if (ast.extra[extraPtr + 2] == 1) ast.extra[extraPtr + 3]
        else null;

    const conditionType = try self.typecheckExpression(conditionExpr, comptime Comptime.Folder.Builtin.Type("bool"));
    if (!self.suitable(comptime Comptime.Folder.Builtin.Type("bool"), conditionType)) {
        self.report("Expected a boolean for condition.", .{});
        return Error.TypeMismatch;
    }

    if (self.folder.attemptEval(conditionExpr, comptime Comptime.Folder.Builtin.Type("bool"))) |_cnd| {
        const cnd = self.folder.getValue(_cnd).Bool;

        if (cnd) {
            try self.typecheckStatement(body, expected);
        }
        else {
            _ = self.setFlag(.CoveredAllPaths, false);
            const coveredElse =
                if (maybeOtherwise) |otherwise| blk: {
                    try self.typecheckStatement(otherwise, expected);
                    break :blk self.getFlag(.CoveredAllPaths);
                }
                else false;
            _ = self.setFlag(.CoveredAllPaths, coveredElse);
        }

        return;
    }

    try self.typecheckStatement(body, expected);
    const coveredIf = self.setFlag(.CoveredAllPaths, false);

    const coveredElse =
        if (maybeOtherwise) |otherwise| blk: {
            try self.typecheckStatement(otherwise, expected);
            break :blk self.getFlag(.CoveredAllPaths);
        }
        else false;
    _ = self.setFlag(.CoveredAllPaths, coveredIf and coveredElse);
}

fn typecheckAssignment(self: *Typechecker, extraPtr: defines.OpaquePtr) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const expr = ast.extra[extraPtr];
    const rhs = ast.extra[extraPtr + 1];

    const vtype = try self.typecheckExpression(expr, null);

    if (!self.getFlag(.ConcreteValue)) {
        self.report("Expected a concrete value for assignment.", .{});
        return Error.AssignationOfNonConcreteValue;
    }

    if (ast.expressions.get(expr).type == .Indexing) {
        const indexable = ast.extra[ast.expressions.get(expr).value];
        const indexableType = try self.typecheckExpression(indexable, null);

        if (
            false
            and self.typeTable.get(indexableType) == .Array
            and !self.mutable(indexableType)
        ) {
            self.report("Attempt to modify non-mutable value of type '{s}'.", .{
                self.builder.getInternedString(self.typenameMap.get(indexableType).?), 
            });
            return Error.MutabilityViolation;
        }
    }

    if (!self.mutable(vtype)) {
        self.report("Attempt to modify non-mutable value of type '{s}'.", .{
            self.builder.getInternedString(self.typenameMap.get(vtype).?), 
        });
        return Error.MutabilityViolation;
    }

    const rtype = try self.typecheckExpression(rhs, vtype);

    if (!self.suitable(vtype, rtype)) {
        self.report("Can't assign value of type '{s}' to value of type '{s}'.", .{
            try self.typeName(self.arena.allocator(), vtype),
            try self.typeName(self.arena.allocator(), rtype),
        });
        return Error.TypeMismatch;
    }
}

fn typecheckExpressionStatement(self: *Typechecker, exprPtr: defines.OpaquePtr) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const expression = ast.expressions.get(exprPtr);

    if (expression.type == .Assignment) {
        return self.typecheckAssignment(expression.value);
    }

    const resultType = try self.typecheckExpression(exprPtr, null);

    if (resultType == comptime Comptime.Folder.Builtin.Type("noreturn")) {
        _ = self.setFlag(.CoveredAllPaths, true);
        return;
    }

    if (!self.typeTable.get(resultType).isZeroBit()) {
        self.report("Unhandled return value of type '{s}', consider using an explicit discard '_' instead.", .{
            try self.typeName(self.arena.allocator(), resultType),
        });
        return Error.UnhandledReturnValue;
    }
}

fn typecheckBlock(self: *Typechecker, extraPtr: defines.OpaquePtr, expected: TypeID) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const innerRange = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    for (innerRange.start..innerRange.end) |index| {
        if (self.getFlag(.CoveredAllPaths)) {
            self.report("Unreachable code detected.", .{});
            return Error.UnreachableCodePath;
        }

        try self.typecheckStatement(ast.extra[index], expected);
    }
}

pub fn typecheckField(self: *Typechecker, decl: *const Resolver.Declaration) Error!TypeID {
    return self.expectType(decl.type);
}

pub fn typecheckParameter(self: *Typechecker, decl: *const Resolver.Declaration, _: defines.DeclPtr) Error!TypeID {
    return self.expectType(decl.type);
}

pub fn typecheckExpression(self: *Typechecker, expressionPtr: defines.ExpressionPtr, _maybeExpected: ?TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const key = Resolver.ResolutionKey{
        .file = self.currentFile,
        .expr = expressionPtr,
    };

    var hasher = std.hash.Fnv1a_64.init();
    const instKey = self.folder.instKey();
    hasher.update(std.mem.asBytes(&self.executer.lastKey));
    hasher.update(std.mem.asBytes(&instKey));
    hasher.update(std.mem.asBytes(&self.unrollKey));
    const unique = hasher.final();

    // const cacheKey: u128 = (@as(u128, key.file) << 64) | (@as(u128, key.expr) << 32) | self.folder.instKey();
    const cacheKey = toKey(key, unique);

    if (self.exprCache.get(cacheKey)) |tuple| {
        const attempting = self.getFlag(.AttemptingEval);
        const inLoop = self.getFlag(.InLoop);
        const inDefer = self.getFlag(.InDefer);
        const lvalue = self.getFlag(.LValue);
        const covered = self.getFlag(.CoveredAllPaths);

        self.flags = tuple.@"1";

        _ = self.setFlag(.AttemptingEval, attempting);
        _ = self.setFlag(.InLoop, inLoop);
        _ = self.setFlag(.InDefer, inDefer);
        _ = self.setFlag(.LValue, lvalue);
        _ = self.setFlag(.CoveredAllPaths, covered);

        return tuple.@"0";
    }

    const maybeExpected =
        if (_maybeExpected) |ex| ex
        else comptime Comptime.Folder.Builtin.Type("any");

    const expr = ast.expressions.get(expressionPtr);

    var typeID =
        if (self.hasMetadata(expressionPtr, "@comptime"))
            try self.typecheckValue(try self.folder.eval(expressionPtr, maybeExpected), maybeExpected)
        // @Note all literals, types and functions should be handled here.
        else if (self.folder.attemptEval(expressionPtr, maybeExpected)) |result|
            try self.typecheckValue(result, maybeExpected)
        else typeID: switch (expr.type) {
            .Identifier => {
                self.lastToken = expr.value;
                const decl = self.instanceDecl(self.symbols.findDecl(.{ .file = self.currentFile, .expr = expressionPtr }));
                const discoveredType = try self.typecheckDecl(decl, maybeExpected);
                break :typeID discoveredType;
            },
            .Indexing => try self.typecheckIndexing(expr.value),
            .Call => try self.typecheckCall(expr.value, maybeExpected, expressionPtr),
            .Scoping => try self.typecheckScoping(expressionPtr),
            .ExpressionList => try self.typecheckExpressionList(expr.value, maybeExpected),

            .Literal,
            .ArrayType, .CPointerType, .FunctionType,
            .MutableType, .PointerType, .SliceType, 
            .EnumDefinition, .UnionDefinition, .StructDefinition,
            .FunctionDefinition => try self.typecheckValue(try self.folder.eval(expressionPtr, maybeExpected), maybeExpected),

            .Conditional => try self.typecheckIfExpression(expr.value, maybeExpected),
            .Switch => try self.typecheckSwitchExpression(expr.value, maybeExpected),

            .Unary => try self.typecheckUnary(expr.value, maybeExpected),
            .Binary => try self.typecheckBinary(expr.value, maybeExpected),

            .Slicing => try self.typecheckSlicing(expr.value),

            .Mark => try self.typecheckMark(expressionPtr, expr.value, maybeExpected),

            .Dot => try self.typecheckDot(expr.value, expressionPtr),

            .Assignment => |t| {
                self.report("Expected an expression, received '{s}' instead.", .{
                    @tagName(t),
                });
                return Error.IllegalSyntax;
            },

            .TupleDefinition => try self.typecheckTupleDefinition(expr.value),
        };

    _ = self.setFlag(.ConcreteValue, switch (expr.type) {
        .Identifier, .Indexing, .Scoping, .Dot => true,
        else => self.getFlag(.FieldAccess),
    });

    const expected = determineExpected(maybeExpected);
    if (self.suitable(expected orelse typeID, typeID)) {
        typeID = try self.coerce(expected orelse typeID, typeID);
    }

    self.exprCache.put(self.arena.allocator(), cacheKey, .{typeID, self.flags})
        catch return Error.AllocatorFailure;

    return typeID;
}

pub fn typecheckTupleDefinition(self: *Typechecker, exprListPtr: defines.OpaquePtr) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);
    const allocator = self.arena.allocator();

    const exprList: defines.OpaquePtr = ast.expressions.items(.value)[exprListPtr];

    const range = defines.Range{
        .start = ast.extra[exprList],
        .end = ast.extra[exprList + 1],
    };

    var fields = allocator.alloc(Types.FieldInfo, range.len())
        catch return Error.AllocatorFailure;

    for (range.start..range.end, 0..) |ptr, idx| {
        const exprPtr = ast.extra[ptr];
        const fieldType = try self.typecheckExpression(exprPtr, null);

        const name = std.fmt.allocPrint(allocator, "_{d}", .{idx})
            catch return Error.AllocatorFailure;

        fields[idx] = .{
            .name = try self.builder.internString(name),
            .isComptime = self.typeTable.get(fieldType).isComptime(&self.typeTable.slice()),
            .public = true,
            .valueType = fieldType,
            .default = null,
        };
    }

    const newType = TypeInfo{
        .Struct = .{
            .name = try self.folder.generateRandomName(.Tuple),
            .fields = fields,
            .definitions = &.{},
            .expr = 0,
            .mutable = false,
            .scope = 0,
            .isTuple = true,
            .source = self.currentFile,
        },
    };

    return self.registerType(newType);
}

pub fn typecheckIfExpression(self: *Typechecker, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const conditional = .{
        .condition = ast.extra[extraPtr],
        .then = ast.extra[extraPtr + 1],
        .otherwise = ast.extra[extraPtr + 2],
    };

    const condition = try self.typecheckExpression(conditional.condition, comptime Comptime.Folder.Builtin.Type("bool"));
    if (!self.suitable(comptime Comptime.Folder.Builtin.Type("bool"), condition)) {
        self.report("Expected a boolean for condition.", .{});
        return Error.TypeMismatch;
    }

    if (self.folder.attemptEval(conditional.condition, comptime Comptime.Folder.Builtin.Type("bool"))) |valPtr| {
        if (self.folder.getValue(valPtr).Bool) {
            return self.typecheckExpression(conditional.then, maybeExpected);
        }
        else {
            return self.typecheckExpression(conditional.otherwise, maybeExpected);
        }
    }

    const thenBranch = try self.typecheckExpression(conditional.then, maybeExpected);
    const elseBranch = try self.typecheckExpression(conditional.otherwise, maybeExpected);

    if (!self.suitable(thenBranch, elseBranch)) {
        self.report("Diverging result types '{s}' and '{s}' in conditional expression.", .{
            try self.typeName(self.arena.allocator(), thenBranch),
            try self.typeName(self.arena.allocator(), elseBranch),
        });
        return Error.DivergingBranches;
    }

    return self.coerce(thenBranch, elseBranch) catch common.debug.ShouldBeImpossible(self.context.log, @src());
}

pub fn typecheckValue(self: *Typechecker, val: Comptime.Value.Ptr, maybeExpected: ?TypeID) Error!TypeID {
    return self.typecheckValueDirect(self.folder.getValue(val), maybeExpected);
}

pub fn typecheckValueDirect(self: *Typechecker, val: Comptime.Value, maybeExpected: ?TypeID) Error!TypeID {
    const expected = determineExpected(maybeExpected) orelse
        if (false) {
            self.report("Expected a known target type for comptime typechecking.", .{});
            return Error.InferenceError;
        }
        else comptime Comptime.Folder.Builtin.Type("any");

    const valType = switch (val) {
        .Int => comptime Comptime.Folder.Builtin.Type("comptime_int"),
        .Float => comptime Comptime.Folder.Builtin.Type("comptime_float"),
        .Bool => comptime Comptime.Folder.Builtin.Type("bool"),
        .Enum => |enumeration| enumeration.Type,
        .Union => |uni| uni.Type,
        .Struct => |str| str.Type,
        .Type => comptime Comptime.Folder.Builtin.Type("type"),
        .Pointer => |ptr| ptr.Type,
        .Function => |func| func.signature,
        .Void => comptime Comptime.Folder.Builtin.Type("void"),
        .Undefined => |undef| undef,
        .Slice => |slice| slice.Type,
        .String => |str|
            if (str.type == .Cole) comptime Comptime.Folder.Builtin.Type("[]u8")
            else try self.registerType(.{
                .Pointer = .{
                    .mutable = false,
                    .child = comptime Comptime.Folder.Builtin.Type("c_char"),
                    .size = .C,
                }
            }),
    };

    return self.coerce(expected, valType);
}

pub fn typecheckExpressionList(self: *Typechecker, extra: defines.OpaquePtr, _maybeExpected: ?TypeID) Error!TypeID {
    const maybeExpected = determineExpected(_maybeExpected);
    const ast = self.context.getAST(self.currentFile);

    const range = defines.Range{
        .start = ast.extra[extra],
        .end = ast.extra[extra + 1],
    };

    if (
        range.len() == 0
        and (
            (maybeExpected orelse (comptime Comptime.Folder.Builtin.Type("void"))) == (comptime Comptime.Folder.Builtin.Type("void"))
        )
    ) {
        return comptime Comptime.Folder.Builtin.Type("void");
    }

    const expected =
        if (maybeExpected) |expected|
            if (range.len() == 1) switch (self.typeTable.get(expected)) {
                .Type, .Struct, .Enum, .Union, .Array => return self.typecheckExpressionListRange(range, expected),
                .Pointer => |ptr| return
                    if (ptr.size == .Slice and !self.singleItemConverts(ast.extra[range.at(0)], expected))
                        self.typecheckExpressionListRange(range, expected)
                    else
                        self.typecheckExpression(ast.extra[range.at(0)], expected),
                else => return self.typecheckExpression(ast.extra[range.at(0)], expected),
            }
            else expected
        else if (range.len() == 1) return self.typecheckExpression(ast.extra[range.at(0)], maybeExpected)
        else {
            self.report("Couldn't infer the type of expression list.", .{});
            return Error.InferenceError;
        };

    return self.typecheckExpressionListRange(range, expected);
}

pub fn singleItemConverts(self: *Typechecker, item: defines.ExpressionPtr, sliceType: TypeID) bool {
    const itemType = self.typecheckExpression(item, sliceType) catch return false;
    return self.suitable(sliceType, itemType);
}

pub fn typecheckExpressionListRange(self: *Typechecker, range: defines.Range, expected: TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    if (range.len() == 1) switch (self.typeTable.get(expected)) {
        .Struct, .Union, .Array => {
            const innerType = self.typecheckExpression(ast.extra[range.at(0)], expected) catch |err| switch (err) {
                Error.TypeMismatch => try self.typecheckExpression(ast.extra[range.at(0)], null),
                else => return err,
            };
            if (self.suitable(expected, innerType)) return expected;
        },
        else => {},
    };

    switch (self.typeTable.get(expected)) {
        .Enum => |enm| try self.typecheckEnumInitialization(ast, &enm, range, expected),
        .Struct => |str| try self.typecheckStructInitialization(ast, &str, range),
        .Union => |uni| try self.typecheckUnionInitialization(ast, &uni, range),
        .Array => |arr| try self.typecheckArrayInitialization(ast, &arr, range),
        .Pointer => |ptr| {
            if (range.len() != 1 and ptr.size != .Slice) {
                self.report("Can't initialize '{s}' with {d} values.", .{
                    try self.typeName(self.arena.allocator(), expected),
                    range.len(),
                });
                return Error.InitializerCountMismatch;
            }
            else if (ptr.size == .Slice) {
                try self.typecheckSliceInitialization(ast, &ptr, range);
            }
            else {
                _ = try self.typecheckExpression(ast.extra[range.at(0)], expected);
            }
        },
        .Void => try self.typecheckGeneralInitialization(ast, expected, range),
        .Type => {
            if (range.len() == 1) {
                try self.typecheckGeneralInitialization(ast, expected, range);
                return expected;
            }
            else {
                for (range.start..range.end) |ptr| {
                    _ = try self.expectType(ast.extra[ptr]);
                }
            }
        },
        .Noreturn,
        .Function,
        .Bool, .Float, .Integer,
        .ComptimeInt, .ComptimeFloat => {
            if (range.len() != 1) {
                self.report("Can't initialize '{s}' with {d} values.", .{
                    try self.typeName(self.arena.allocator(), expected),
                    range.len(),
                });
                return Error.InitializerCountMismatch;
            }

            try self.typecheckGeneralInitialization(ast, expected, range);
        },
        else => return common.debug.ShouldBeImpossible(self.context.log, @src()),
    }

    return expected;
}

fn typecheckGeneralInitialization(self: *Typechecker, ast: *const Parser.AST, expected: TypeID, range: defines.Range) Error!void {
    for (range.start..range.end) |extraPtr| {
        const elem = try self.typecheckExpression(ast.extra[extraPtr], expected);

        if (self.suitable(expected, elem)) {
            continue;
        }

        self.report("Mismatching types in initialization. Expected '{s}', received '{s}'.", .{
            try self.typeName(self.arena.allocator(), expected),
            try self.typeName(self.arena.allocator(), elem),
        });
        return Error.TypeMismatch;
    }
}

fn typecheckEnumInitialization(self: *Typechecker, ast: *const Parser.AST, enm: *const Types.Enum, range: defines.Range, expected: TypeID) Error!void {
    if (range.len() != 1) {
        self.report("Expected an enum literal in enum initialization, received '{d}' expressions instead.", .{
            range.len(),
        });
        return Error.ArgumentCountMismatch;
    }
    else {
        const rhs = try self.typecheckExpression(ast.extra[range.at(0)], expected);

        if (!self.suitable(expected, rhs)) {
            self.report("Expected an initializer of type '{s}', recieved '{s}' instead.", .{
                self.builder.getInternedString(enm.name),
                try self.typeName(self.arena.allocator(), rhs),
            });
            return Error.TypeMismatch;
        }

        _ = try self.coerce(expected, rhs);
    }
}

fn typecheckStructInitialization(self: *Typechecker, ast: *const Parser.AST, str: *const Types.Struct, range: defines.Range) Error!void {
    if (str.fields.len != range.len()) {
        self.report("Type '{s}' expects {d} initializer{s}, received {d}.", .{
            self.builder.getInternedString(str.name),
            str.fields.len,
            if (str.fields.len > 1 or str.fields.len == 0) "s" else "",
            range.len(),
        });
        return Error.InitializerCountMismatch;
    }

    for (str.fields, 0..) |field, index| {
        // @Note Discard token, use default field value if present
        const initializerType =
            if (ast.extra[range.at(@intCast(index))] == 0) initializerType: {
                if (field.default != null) {
                    break :initializerType field.valueType;
                }

                self.report("Attempt to use default value in initialization for field '{s}' with no default value.", .{
                    self.builder.getInternedString(field.name),
                });
                return Error.MissingDefaultValue;
            }
            else initializerType: {
                break :initializerType
                    if (field.isComptime) try self.typecheckValue(try self.folder.eval(
                        ast.extra[range.at(@intCast(index))],
                        field.valueType,
                    ), field.valueType)
                    else try self.typecheckExpression(
                        ast.extra[range.at(@intCast(index))],
                        field.valueType,
                    );
            };

        if (self.suitable(field.valueType, initializerType)) {
            continue;
        }

        self.report("'{s}::{s}' expected an initializer of type '{s}'. Received '{s}'.", .{
            self.builder.getInternedString(str.name),
            self.builder.getInternedString(field.name),
            try self.typeName(self.arena.allocator(), field.valueType),
            try self.typeName(self.arena.allocator(), initializerType),
        });
        return Error.TypeMismatch;
    }
}

fn typecheckSliceInitialization(self: *Typechecker, ast: *const Parser.AST, arr: *const Types.Pointer, range: defines.Range) Error!void {
    for (0..range.len()) |index| {
        const item = try self.typecheckExpression(ast.extra[range.at(@intCast(index))], arr.child);

        if (self.suitable(arr.child, item)) {
            continue;
        }

        self.report(
            "Mismatching element types in slice initialization."
            ++ " Expected '{s}', received '{s}' (at index {d})", .{
            try self.typeName(self.arena.allocator(), arr.child),
            try self.typeName(self.arena.allocator(), item),
            index,
        });
        return Error.TypeMismatch;
    }
}

fn typecheckArrayInitialization(self: *Typechecker, ast: *const Parser.AST, arr: *const Types.Array, range: defines.Range) Error!void {
    if (arr.len != range.len()) {
        self.report("Mismatching element counts in array initialization. Expected {d}, received {d}.", .{
            arr.len,
            range.len(),
        });
        return Error.InitializerCountMismatch;
    }

    for (0..arr.len) |index| {
        const item = try self.typecheckExpression(ast.extra[range.at(@intCast(index))], arr.child);

        if (self.suitable(arr.child, item)) {
            continue;
        }

        self.report(
            "Mismatching element types in array initialization."
            ++ " Expected '{s}', received '{s}' (at index {d})", .{
            try self.typeName(self.arena.allocator(), arr.child),
            try self.typeName(self.arena.allocator(), item),
            index,
        });
        return Error.TypeMismatch;
    }
}

fn typecheckUnionInitialization(self: *Typechecker, ast: *const Parser.AST, uni: *const Types.Union, range: defines.Range) Error!void {
    if (range.len() != 2) {
        self.report("Expected a field enum and payload in union initialization.", .{ });
        return Error.InitializerCountMismatch;
    }

    const ptr = try self.folder.eval(ast.extra[range.at(0)], uni.tag);
    const findex = switch (self.folder.getValue(ptr)) {
        .Enum => |enm| blk: {
            if (enm.Type != uni.tag) {
                self.report("Expected field enum of type '{s}', received '{s}' instead.", .{
                    try self.typeName(self.arena.allocator(), uni.tag),
                    try self.typeName(self.arena.allocator(), enm.Type),
                });
                return Error.TypeMismatch;
            }

            break :blk @as(u32, if (uni.isTagged) 1 else 0) + enm.Value;
        },
        else => {
            self.report("Expected field enum of type '{s}', received '{s}' instead.", .{
                try self.typeName(self.arena.allocator(), uni.tag),
                try self.typeName(self.arena.allocator(),
                    try self.typecheckValue(ptr, null)
                ),
            });
            return Error.TypeMismatch;
        }
    };

    const field = uni.fields[findex];
    if (ast.extra[range.at(1)] == 0) {
        if (field.default == null) {
            self.report("Attempt to use default value in initialization for field '{s}' with no default value.", .{
                self.builder.getInternedString(field.name),
            });
            return Error.MissingDefaultValue;
        }
    }
    else {
        _ = try self.typecheckExpression(ast.extra[range.at(1)], field.valueType);
    }

    if (field.isComptime) {
        _ = try self.folder.constructFromList(
            field.valueType,
            range.subRange(1),
        );
    }
}

pub fn typecheckScoping(self: *Typechecker, expr: defines.ExpressionPtr) Error!TypeID {
    if (self.symbols.resolutionMap.get(toKey(.{
        .file = self.currentFile,
        .expr = expr,
    }, 0))) |decl| {
        if (self.folder.currentInstantiation == null) {
            return self.typecheckDecl(decl, null);
        }

        if (self.symbols.scopes.items(.kind)[self.symbols.getDecl(decl).scope] == .Module) {
            const prevInstantiation = self.folder.currentInstantiation;
            self.folder.currentInstantiation = null;
            defer self.folder.currentInstantiation = prevInstantiation;

            const prevComptimeCall = self.folder.setFlag(.InComptimeCall, false);
            defer _ = self.folder.setFlag(.InComptimeCall, prevComptimeCall);

            return self.typecheckDecl(decl, null);
        }
    }

    const ast = self.context.getAST(self.currentFile);
    const tokens = self.context.getTokens(ast.tokens);

    const extraPtr: defines.OpaquePtr = ast.expressions.items(.value)[expr];

    switch (ast.expressions.get(ast.extra[extraPtr]).type) {
        .Identifier, .Scoping => { },
        else => |t| {
            self.report("Attempt to scope on temporary expression of type '{s}'.", .{
                @tagName(t),
            });
            return Error.ScopingOnNonScopedType;
        },
    }

    const lhsTypeID = try self.expectType(ast.extra[extraPtr]);
    const lhsType = self.typeTable.get(lhsTypeID);

    var member = tokens.get(ast.extra[extraPtr + 1]).lexeme(self.context, self.currentFile);
    member = std.fmt.allocPrint(self.arena.allocator(),
        "{s}::{s}", .{
            self.builder.getInternedString(switch (lhsType) {
                .Struct => |str| str.name,
                .Union => |str| str.name,
                .Enum => |str| str.name,
                else => return common.debug.NotImplemented(self.context.log, @src()),
            }),
            member
    }) catch return Error.AllocatorFailure;

    var defs: []const Types.FieldInfo = undefined;
    var scope: defines.ScopePtr = undefined;
    switch (lhsType) {
        .Enum => |enm| {
            for (enm.fields) |field| {
                const lastColon = std.mem.findScalarLast(u8, member, ':');
                const searchFor = if (lastColon) |lc| member[lc+1..] else member;
                if (std.mem.eql(u8, field.name, searchFor)) {
                    return lhsTypeID;
                }
            }

            defs = enm.definitions;
            scope = enm.scope;
        },
        .Struct => |str| {
            defs = str.definitions;
            scope = str.scope;
        },
        .Union => |uni| {
            defs = uni.definitions;
            scope = uni.scope;
        },
        else => return common.debug.NotImplemented(self.context.log, @src()),
    }

    const index = try self.definitionIndex(lhsTypeID, try self.builder.internString(member), false);

    return self.discoverScopeDef(lhsTypeID, &defs[index], scope, expr);
}

pub fn discoverScopeDef(
    self: *Typechecker,
    from: TypeID,
    member: *const Types.FieldInfo,
    scope: defines.ScopePtr,
    expr: defines.ExpressionPtr
) Error!TypeID {
    if (!member.public and !self.symbols.canAccess(self.currentScope, scope)) {
        self.report("{s} is inaccessible due to its visibility level.", .{
            self.builder.getInternedString(member.name),
        });
        return Error.AccessSpecifierMismatch;
    }
    
    const decl = self.symbols.lookup.get(.{
        .scope = scope,
        .name = self.builder.getInternedString(member.name),
    }) orelse return common.debug.ShouldBeImpossible(self.context.log, @src());

    self.symbols.resolutionMap.put(self.arena.allocator(), toKey(.{
        .file = self.currentFile,
        .expr = expr,
    }, 0), decl) catch return Error.AllocatorFailure;

    if (
        member.valueType != (comptime Comptime.Folder.Builtin.Type("__incomplete"))
        and self.folder.getFlag(.InComptimeCall)
    ) {
        return member.valueType;
    }

    const prevs = self.currentScope;
    self.currentScope = scope;
    defer self.currentScope = prevs;

    const previ = self.folder.currentInstantiation;
    self.folder.currentInstantiation = scope;
    defer self.folder.currentInstantiation = previ;

    const prevDiscovering = self.folder.discoveringScope;
    self.folder.discoveringScope = scope;
    defer self.folder.discoveringScope = prevDiscovering;

    const discoveredType = try self.typecheckDecl(decl, null);

    const memberIndex = try self.definitionIndex(from, member.name, false);

    assert(self.symbols.getDecl(decl).public or self.currentScope == self.symbols.getDecl(decl).scope);

    switch (self.typeTable.get(from)) {
        .Enum => |enm| {
            var defs: []Types.FieldInfo = @constCast(enm.definitions);
            defs[memberIndex].valueType = discoveredType;

            self.typeTable.set(from, .{
                .Enum = .{
                    .name = enm.name,
                    .definitions = defs,
                    .scope = enm.scope,
                    .fields = enm.fields,
                    .expr = enm.expr,
                    .mutable = enm.mutable,
                    .source = enm.source,
                },
            });
        },
        .Struct => |str| {
            var defs: []Types.FieldInfo = @constCast(str.definitions);
            defs[memberIndex].valueType = discoveredType;

            self.typeTable.set(from, .{
                .Struct = .{
                    .name = str.name,
                    .definitions = defs,
                    .scope = str.scope,
                    .fields = str.fields,
                    .expr = str.expr,
                    .mutable = str.mutable,
                    .isTuple = str.isTuple,
                    .source = str.source,
                },
            });
        },
        .Union => |uni| {
            var defs: []Types.FieldInfo = @constCast(uni.definitions);
            defs[memberIndex].valueType = discoveredType;

            self.typeTable.set(from, .{
                .Union = .{
                    .isTagged = uni.isTagged,
                    .tag = uni.tag,
                    .name = uni.name,
                    .definitions = defs,
                    .scope = uni.scope,
                    .fields = uni.fields,
                    .expr = uni.expr,
                    .mutable = uni.mutable,
                    .source = uni.source,
                },
            });
        },
        else => return common.debug.ShouldBeImpossible(self.context.log, @src()),
    }

    return discoveredType;
}

pub fn typecheckCall(self: *Typechecker, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID, _expr: defines.ExpressionPtr) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    if (self.symbols.resolutionMap.get(toKey(.{
        .file = self.currentFile,
        .expr = ast.extra[extraPtr], 
    }, 0))) |builtinPtr| blk: {
        const decl = self.symbols.declarations.get(builtinPtr);

        if (decl.kind != .Builtin) {
            break :blk;
        }

        if (Comptime.Folder.Builtin.isBuiltinType(decl.type)) {
            break :blk;
        }

        return self.typecheckBuiltinCall(extraPtr, decl.type, maybeExpected, _expr);
    }

    const lhsType = try self.typecheckExpression(ast.extra[extraPtr], null);
    const maybeFunction = self.typeTable.get(lhsType);
    const func = switch (maybeFunction) {
        .Type => {
            const typeToInit = try self.expectType(ast.extra[extraPtr]);

            return self.typecheckExpressionList(
                ast.expressions.items(.value)[ast.extra[extraPtr + 1]],
                switch (self.typeTable.get(typeToInit)) {
                    .Noreturn, .Any,
                    .Function, .EnumLiteral => {
                        self.report("Given type '{s}' is not initializable.", .{
                            try self.typeName(self.arena.allocator(), typeToInit),
                        });
                        return Error.TypeIsNotConstructible;
                    },
                    .Pointer => |ptr| switch (ptr.size) {
                        .Single => {
                            self.report("Given type '{s}' is not initializable.", .{
                                try self.typeName(self.arena.allocator(), typeToInit),
                            });
                            return Error.TypeIsNotConstructible;
                        },
                        else => typeToInit,
                    },
                    else => typeToInit,
                },
            );
        },
        .Function => |func| func,
        else => {
            self.report("Attempt to call non-function type '{s}'.", .{
                try self.typeName(self.arena.allocator(), lhsType),
            });
            return Error.TypeIsNotCallable;
        },
    };

    const exprList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = ast.extra[
        ast.extra[exprList]
        ..
        ast.extra[exprList + 1]
    ];

    const member = self.memberCallee(ast.extra[extraPtr]);

    const flagged = self.setFlag(.MemberCall, false);
    const start: u32 =
        if (flagged or member != null) 1
        else 0;

    if (member != null and member.?.generic) {
        const m = member.?;
        const declName = self.builder.getInternedString(self.symbols.getDecl(m.decl).name);

        if (func.argTypes.len == 0) {
            self.report("Attempt to call non-member function '{s}'.", .{ declName });
            return Error.IllegalSyntax;
        }

        const selfType = func.argTypes[0];
        const objType = try self.typecheckExpression(m.object, null);
        const fits =
            self.suitable(selfType, objType)
            or switch (self.typeTable.get(objType)) {
                .Pointer => |ptr| ptr.size != .Slice and self.suitable(selfType, ptr.child),
                else => false,
            };

        if (!fits) {
            self.report("Argument type mismatch in member function call to generic member function '{s}': expected '{s}', received '{s}'.", .{
                declName,
                try self.typeName(self.arena.allocator(), selfType),
                try self.typeName(self.arena.allocator(), objType),
            });
            return Error.TypeMismatch;
        }
    }

    const paramTypes = func.argTypes[@min(start, func.argTypes.len)..];
    const checked = @min(args.len, paramTypes.len);

    for (paramTypes[0..checked], args[0..checked], start..) |argType, expr, index| {
        const exprType =
            if (expr == 0) exprType: {
                const mfunc = self.folder.attemptEval(ast.extra[extraPtr], lhsType);

                if (mfunc) |f| {
                    const rfunc = self.folder.getValue(f).Function;
                    if (rfunc.defaults[index]) |_| {
                        break :exprType argType;
                    }
                    else {
                        self.report("Attempt to use default argument in function call, when no default value is provided for parameter '{s}'.", .{
                            self.builder.getInternedString(rfunc.args[index]),
                        });
                        return Error.MissingDefaultValue;
                    }
                }
                else {
                    self.report("Attempt to use default argument values on indirect function call.", .{});
                    return Error.MissingDefaultValue;
                }
            }
            else try self.typecheckExpression(expr, argType);

        self.assertCanCoerce(argType, exprType) catch {
            self.report(
                "Argument type mismatch in function call."
                ++ " In argument {d}: expected {s}, received {s}", .{
                index,
                try self.typeName(self.arena.allocator(), argType),
                try self.typeName(self.arena.allocator(), exprType),
            });
            return Error.TypeMismatch;
        };
    }
    if (args.len != func.argTypes.len - start and !func.variadic) {
        self.report("Mismatching argument counts in function call. Expected {d}, received {d}.", .{
            func.argTypes.len,
            args.len,
        });
        return Error.ArgumentCountMismatch;
    }

    const returnType = 
        if (func.isComptime) try self.folder.determineComptimeReturnType(func.returnType, ast.extra[extraPtr], args, func.argTypes)
        else func.returnType;

    if (returnType == comptime Comptime.Folder.Builtin.Type("noreturn")) {
        _ = self.setFlag(.CoveredAllPaths, true);
    }

    return returnType;
}

pub fn typecheckBuiltinCall(self: *Typechecker, extraPtr: defines.ExpressionPtr, declPtr: defines.DeclPtr, maybeExpected: ?TypeID, expr: defines.ExpressionPtr) Error!TypeID {
    const BI = Resolver.BuiltinIndex;

    const ast = self.context.getAST(self.currentFile);

    const funcToken = ast.expressions.get(ast.extra[extraPtr]).value;
    self.lastToken = funcToken;

    self.callstack.push(declPtr);
    defer _ = self.callstack.pop();

    return switch (declPtr) {
        BI("inComptime") => comptime Comptime.Folder.Builtin.Type("bool"),
        BI("cast") => self.typecheckCast(extraPtr, maybeExpected, false),
        BI("unsafeCast") => self.typecheckCast(extraPtr, maybeExpected, true),
        BI("as") => self.typecheckTypeForwarding(extraPtr, maybeExpected),
        BI("typeOf") => comptime Comptime.Folder.Builtin.Type("type"),
        BI("src") => {
            const infoDecl = self.symbols.lookup.get(.{
                .scope = 0, // @Note builtin is hardcoded to be zero
                .name = "builtin::SourceInfo",
            }) orelse self.symbols.lookup.get(.{
                .scope = 0, // @Note builtin is hardcoded to be zero
                .name = "SourceInfo",
            }) orelse return common.debug.ShouldBeImpossible(undefined, @src());

            const builtinInfo = try self.folder.evalDecl(infoDecl, comptime Comptime.Folder.Builtin.Type("type"));
            return builtinInfo;
        },
        BI("typeInfo") => {
            const infoDecl = self.symbols.lookup.get(.{
                .scope = 0, // @Note builtin is hardcoded to be zero
                .name = "builtin::TypeInfo",
            }) orelse self.symbols.lookup.get(.{
                .scope = 0, // @Note builtin is hardcoded to be zero
                .name = "TypeInfo",
            }) orelse return common.debug.ShouldBeImpossible(undefined, @src());

            _ = try self.typecheckDecl(infoDecl, comptime Comptime.Folder.Builtin.Type("type"));
            return self.folder.getValue(try self.folder.evalDecl(infoDecl, comptime Comptime.Folder.Builtin.Type("type"))).Type;
        },
        BI("buildInfo") => {
            const infoDecl = self.symbols.lookup.get(.{
                .scope = 0, // @Note builtin is hardcoded to be zero
                .name = "builtin::BuildInfo",
            }) orelse self.symbols.lookup.get(.{
                .scope = 0, // @Note builtin is hardcoded to be zero
                .name = "BuildInfo",
            }) orelse return common.debug.ShouldBeImpossible(undefined, @src());

            _ = try self.typecheckDecl(infoDecl, comptime Comptime.Folder.Builtin.Type("type"));
            return self.folder.getValue(try self.folder.evalDecl(infoDecl, comptime Comptime.Folder.Builtin.Type("type"))).Type;
        },
        BI("getMetadata") => self.typecheckGetMetadata(extraPtr),
        BI("compileError") => comptime Comptime.Folder.Builtin.Type("noreturn"),
        BI("sizeOf") => return comptime Comptime.Folder.Builtin.Type("u32"),
        BI("bitSizeOf") => return comptime Comptime.Folder.Builtin.Type("u32"),
        BI("alignOf") => return comptime Comptime.Folder.Builtin.Type("u32"),
        BI("typeName") => return comptime Comptime.Folder.Builtin.Type("[]u8"),
        BI("compileBreak") => return comptime Comptime.Folder.Builtin.Type("void"),
        BI("compileLog") => return comptime Comptime.Folder.Builtin.Type("void"),
        BI("unreachable") => return comptime Comptime.Folder.Builtin.Type("noreturn"),
        BI("this") => comptime Comptime.Folder.Builtin.Type("type"),
        BI("isComptime") => comptime Comptime.Folder.Builtin.Type("bool"),
        BI("field") => self.typecheckFieldBuiltin(extraPtr,  expr),
        BI("c_array") => comptime Comptime.Folder.Builtin.Type("type"),
        BI("newType") => comptime Comptime.Folder.Builtin.Type("type"),
        else => {
            self.report("Builtin '{s}' is not usable in this context.", .{Resolver.builtins[declPtr]});
            return Error.ComptimeNotPossible;
        },
    };
}

pub fn typecheckFieldBuiltin(self: *Typechecker, extraPtr: defines.OpaquePtr, exprPtr: defines.ExpressionPtr) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);
    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 2) {
        self.report("'getMetadata' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const from = try self.typecheckExpression(ast.extra[args.at(0)], null);
    const field = field: {
        const prev = self.folder.setFlag(.ComptimeBanned, false);
        defer _ = self.folder.setFlag(.ComptimeBanned, prev);

        break :field switch (self.folder.getValue(try self.folder.eval(ast.extra[args.at(1)], comptime Comptime.Folder.Builtin.Type("[]u8")))) {
            .String => |str| str.str,
            else => {
                self.report("Expected a compile-time string.", .{});
                return Error.TypeMismatch;
            },
        };
    };
    
    defer _ = self.setFlag(.FieldAccess, true);
    defer _ = self.setFlag(.ConcreteValue, true);
    
    if (from == comptime Comptime.Folder.Builtin.Type("type")) {
        const fromType = try self.expectType(ast.extra[args.at(0)]);
        const fromTypeInfo = self.typeTable.get(fromType);
        const name, const defs, const scope = switch (fromTypeInfo) {
            .Union => |uni| .{ uni.name, uni.definitions, uni.scope },
            .Struct => |uni| .{ uni.name, uni.definitions, uni.scope },
            .Enum => |uni| .{ uni.name, uni.definitions, uni.scope },
            else => {
                self.report("Definition access can only be used on scoped types, received '{s}' instead.", .{
                    try self.typeName(undefined, fromType),
                });
                return Error.IllegalSyntax;
            },
        };
        
        const defIndex = try self.definitionIndex(fromType, try self.builder.internString(field), !std.mem.startsWith(u8, field, self.builder.getInternedString(name)));
        
        const definition = &defs[defIndex];
        return self.discoverScopeDef(
            fromType,
            definition,
            scope,
            exprPtr,
        );
    }
    
    return self.typecheckFieldAccess(from, field, null, exprPtr);
}

pub fn typecheckGetMetadata(self: *Typechecker, extraPtr: defines.OpaquePtr) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);
    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'getMetadata' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }
    else if (ast.expressions.get(ast.extra[args.at(0)]).type != .Identifier) {
        self.report("'getMetadata' expects an identifier as first param, received '{s}'.", .{
            @tagName(ast.expressions.get(ast.extra[args.at(0)]).type),
        });
        return Error.ArgumentCountMismatch;
    }

    const decl = self.symbols.findGetDecl(.{
        .file = self.currentFile,
        .expr = ast.extra[args.at(0)],
    });

    if (decl.kind != .Variable) {
        self.report("Attempt to get metadata from a non-variable definition of type '{s}'.", .{
            @tagName(decl.kind),
        });
        return Error.MetadataOfNonVariable;
    }

    common.log.warn(self.context.log, "'getMetadata' can only get one-layered metadata.", .{});

    const metadata = self.getMetadata(decl.node);

    if (metadata) |meta| {
        var fields = self.arena.allocator().alloc(Types.FieldInfo, meta.len)
            catch return Error.AllocatorFailure;

        for (meta, 0..) |data, idx| {
            const dataType = try self.typecheckValue(data, null);

            const name = std.fmt.allocPrint(self.arena.allocator(), "_{d}", .{idx})
                catch return Error.AllocatorFailure;

            fields[idx] = .{
                .name = try self.builder.internString(name),
                .isComptime = self.typeTable.get(dataType).isComptime(&self.typeTable.slice()),
                .public = true,
                .valueType = dataType,
                .default = null,
            };
        }

        return self.registerType(.{
            .Struct = .{
                .name = try self.folder.generateRandomName(.Metadata),
                .fields = fields,
                .definitions = &.{},
                .expr = 0,
                .mutable = false,
                .scope = 0,
                .isTuple = true,
                .source = self.currentFile
            }
        });
    }
    else {
        self.report("Given definition '{s}' does not have any metadata attached to it.", .{
            self.builder.getInternedString(decl.name),
        });
        return Error.MissngMetadata;
    }
}

pub fn typecheckCast(self: *Typechecker, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID, unsafe: bool) Error!TypeID {
    const targetType =
        if (determineExpected(maybeExpected)) |target| target
        else {
            self.report("Casting requires a known target type.", .{});
            return Error.InferenceError;
        };

    const ast = self.context.getAST(self.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const thingToCastRange = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (thingToCastRange.len() > 1) {
        self.report("Multi-value type casting is not supported.", .{});
        return Error.NotImplemented;
    }
    else if (thingToCastRange.len() == 0) {
        self.report("Can't cast void.", .{});
        return Error.CastOfIncastableValue;
    }

    const thingToCastType = try self.typecheckExpression(ast.extra[thingToCastRange.at(0)], null);

    self.assertCastable(thingToCastType, targetType, unsafe) catch |err| {
        const rargs = .{
            try self.typeName(self.arena.allocator(), thingToCastType),
            try self.typeName(self.arena.allocator(), targetType),
        };

        switch (err) {
            Error.IncompatibleTypes => self.report("Given type '{s}' can't be cast to '{s}'.", rargs),
            Error.SizeMismatch => self.report("Type '{s}' is too big for being cast to '{s}'.", rargs),
            Error.MutabilityViolation => self.report("Cast from '{s}' to '{s}' ignores mutability specifiers.", rargs),
            Error.PointerSizeMismatch => self.report("Illegal cast from unknown sized '{s}' to sized '{s}'.", rargs),
            Error.StructuralMismatch => self.report("Illegal cast from structurally incompatible '{s}' to '{s}'", rargs),
            Error.MismatchingSliceChildType => self.report("Cast from slice type '{s}' to '{s}' will alter the length of the slice. Use 'unsafeCast' instead.", rargs),
            Error.InferenceError => self.report("Illegal cast from '{s}' to unknown type '{s}'.", rargs),
            Error.RedundantCast => self.report("Redundant cast from type '{s}' to '{s}'.", rargs),
            Error.CastOfIncastableValue => self.report("Attempt to cast uncastable value of type '{s}' to '{s}'.", rargs),
            else => return err,
        }

        return err;
    };

    return targetType;
}

pub fn typecheckTypeForwarding(self: *Typechecker, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 2) {
        self.report("Expected 2 arguments, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const typeToForward = try self.expectType(ast.extra[args.at(0)]);

    if (determineExpected(maybeExpected)) |expected| {
        if (self.suitable(typeToForward, expected)) {
            self.report("Reduntant type forwarding in already inferable context.", .{ });
            return Error.RedundantTypeForwarding;
        }
    }

    const res = try self.typecheckExpression(ast.extra[args.at(1)], typeToForward);
    if (!self.suitable(typeToForward, res)) {
        self.report("Expected en expression of type '{s}' here.", .{
            try self.typeName(self.arena.allocator(), typeToForward),
        });
        return Error.TypeMismatch;
    }

    return typeToForward;
}

pub fn typecheckIndexing(self: *Typechecker, extraPtr: defines.OpaquePtr) Error!TypeID {
    const lValue = self.getFlag(.LValue);

    const ast = self.context.getAST(self.currentFile);

    const maybeIndexableId = try self.typecheckExpression(ast.extra[extraPtr], null);

    // @Note if trying to form an lvalue, maybeIndexable must be a concrete value.
    if (!self.getFlag(.ConcreteValue) and self.getFlag(.LValue)) {
        self.report("Attempt to form an lvalue by indexing a non-concrete value.", .{ });
        return Error.UnexpectedRValue;
    }

    const maybeIndexable = self.typeTable.get(maybeIndexableId);
    _ = switch (maybeIndexable) {
        .Array => |arr| arr.child,
        .Pointer => |ptr| switch (ptr.size) {
            .Slice, .C => ptr.child,
            else => {
                self.report("Attempt to index a singular pointer '{s}'.", .{
                    try self.typeName(self.arena.allocator(), maybeIndexableId),
                });
                return Error.IndexingOfNonIndexableValue;
            },
        },
        else => {
            self.report("Attempt to index non-indexable value of type '{s}'.", .{
                try self.typeName(self.arena.allocator(), maybeIndexableId),
            });
            return Error.IndexingOfNonIndexableValue;
        },
    };

    const maybeIndexPtr = try self.typecheckExpression(ast.extra[extraPtr + 1], null);
    if (!self.isInt(maybeIndexPtr)) {
        self.report("Expected an integer type for indexing, received '{s}'.", .{
            try self.typeName(self.arena.allocator(), maybeIndexPtr),
        });
        return Error.NonIntegerIndex;
    }

    switch (maybeIndexable) {
        .Array => |arr| if (self.folder.attemptEval(ast.extra[extraPtr + 1], null)) |_index| {
            const index = self.folder.getValue(_index).Int;
            if (arr.len <= index) {
                self.report("Index out of bounds. Size: {d}, Index: {d}.", .{
                    arr.len,
                    index
                });
                return Error.IndexOutOfBounds;
            }
        },
        else => { },
    }

    return
        if (lValue) blk: {
            const child = switch (maybeIndexable) {
                .Array => |arr| arr.child,
                .Pointer => |ptr| ptr.child,
                else => break :blk common.debug.ShouldBeImpossible(self.context.log, @src()),
            };

            const newPointer = TypeInfo{
                .Pointer = .{
                    .mutable = true,
                    .child = child,
                    .size = .Single,
                },
            };

            break :blk self.registerType(newPointer);
        }
        else switch (maybeIndexable) {
            .Array => |arr| arr.child,
            .Pointer => |ptr| ptr.child,
            else => common.debug.ShouldBeImpossible(self.context.log, @src()),
        };
}

pub fn instanceDecl(self: *Typechecker, declPtr: defines.DeclPtr) defines.DeclPtr {
    const scope = self.folder.currentInstantiation orelse return declPtr;
    const inst = self.folder.scopeTypes.get(scope) orelse return declPtr;

    const decl = self.symbols.getDecl(declPtr);

    switch (self.symbols.scopes.items(.kind)[decl.scope]) {
        .Struct, .Enum, .Union => {},
        else => return declPtr,
    }

    const ast = self.context.getAST(self.currentFile);

    if (decl.scope == scope) return declPtr;

    const tokens = self.context.getTokens(ast.tokens);
    const name = tokens.get(decl.token).lexeme(self.context, self.currentFile);
    const tname = self.builder.getInternedString(switch (self.typeTable.get(inst)) {
        .Struct => |s| s.name, .Union => |u| u.name, .Enum => |e| e.name,
        else => return declPtr,
    });
    const key = std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{ tname, name }) catch return declPtr;

    const found = self.symbols.lookup.get(.{ .scope = scope, .name = key }) orelse
        self.symbols.lookup.get(.{ .scope = scope, .name = name }) orelse return declPtr;
    return if (self.symbols.getDecl(found).node == decl.node) found else declPtr;
}

pub fn queueFunction(self: *Typechecker, func: JIR.Function) Error!void {
    if (self.typeTable.get(func.signature).Function.isComptime) return;
    if (self.builder.loweredBodies.contains(func.scope)) return;

    const gop = self.anonQueued.getOrPut(self.arena.allocator(), func.scope)
        catch return Error.AllocatorFailure;
    if (gop.found_existing) return;

    self.anonFunctions.append(self.arena.allocator(), func) catch return Error.AllocatorFailure;
}

pub fn lowerFunction(self: *Typechecker, function: JIR.Function, token: ?defines.TokenPtr) Error!void {
    var func = function;

    const sign = self.typeTable.get(func.signature).Function;
    const returnType = sign.returnType;

    if (self.folder.getFlag(.InComptimeCall) or sign.isComptime) return;
    if (self.builder.loweredBodies.contains(func.scope)) return;

    const prevs = self.currentFile;
    self.currentFile = func.source;
    defer self.currentFile = prevs;

    const prevt = self.lastToken;
    self.lastToken = 1;
    defer self.lastToken = prevt;

    const prevInst = self.folder.currentInstantiation;
    if (self.folder.captures.contains(func.scope))
        self.folder.currentInstantiation = func.scope;
    defer self.folder.currentInstantiation = prevInst;

    if (!self.hasMetadata(func.expr, "@extern") and !self.typecheckedBodies.contains((@as(u128, func.source) << 64) | (@as(u128, func.body) << 32) | self.folder.instKey())) {
        const pc = self.setFlag(.CoveredAllPaths, false);
        defer _ = self.setFlag(.CoveredAllPaths, pc);

        try self.typecheckStatement(func.body, returnType);
        if (!(
            self.typeTable.get(returnType).isZeroBit()
            or self.getFlag(.CoveredAllPaths)
        )) {
            self.report("Function with return type '{s}' does not return a value in all code paths.", .{
                try self.typeName(self.arena.allocator(), returnType),
            });
            return Error.UncoveredCodePath;
        }

        self.typecheckedBodies.put(self.arena.allocator(), (@as(u128, func.source) << 64) | (@as(u128, func.body) << 32) | self.folder.instKey(), {})
            catch return Error.AllocatorFailure;
    }

    const prt = self.lowerer.lastReturnType;
    self.lowerer.lastReturnType = returnType;
    defer self.lowerer.lastReturnType = prt;

    func.body = try self.lowerer.statement(func.body);
    if (token) |t| {
        const tokens = self.context.getTokens(self.currentFile);
        func.position = tokens.get(t).position(self.context, self.currentFile);
    }

    const fun = try self.builder.addFunction(func);
    try self.builder.functionDef(func.name, fun);
}

pub fn typecheckDecl(self: *Typechecker, declPtr: defines.DeclPtr, maybeExpected: ?TypeID) Error!TypeID {
    var decl = self.symbols.declarations.get(declPtr);

    if (decl.kind == .Builtin) {
        return if (Comptime.Folder.Builtin.isBuiltinType(decl.type)) comptime Comptime.Folder.Builtin.Type("type")
        else switch (decl.type) {
            BuiltinIndex("default") => blk: {
                const expected =
                    if (determineExpected(maybeExpected)) |expected| expected
                    else {
                        self.report("Unable to resolve the type of default value.", .{});
                        return Error.MissingTypeSpecifier;
                    };

                switch (self.typeTable.get(expected)) {
                    .Function => {
                        self.report("Can't construct an default value of type '{s}'", .{
                            try self.typeName(self.arena.allocator(), expected),
                        });
                        return Error.UndefinedPointerType;
                    },

                    else => break :blk expected,
                }
            },
            else => {
                self.report("Builtin '{s}' is not implemented.", .{Resolver.builtins[decl.type]});
                return Error.NotImplemented;
            },
        };
    }

    self.callstack.push(declPtr);
    defer _ = self.callstack.pop();

    const allocator = self.arena.allocator();

    const prevToken = self.lastToken;
    const prevFile = self.currentFile;
    const prevScope = self.currentScope;
    const prevInst = self.folder.currentInstantiation;
    const prevDiscovering = self.folder.discoveringScope;
    if (self.folder.scopeTypes.contains(decl.scope)) {
        self.folder.currentInstantiation = decl.scope;
        self.folder.discoveringScope = decl.scope;
    }
    self.currentFile = self.modules.modules.items(.dataIndex)[self.symbols.scopes.items(.module)[decl.scope]];
    self.lastToken = decl.token;
    self.currentScope = decl.scope;
    defer self.lastToken = prevToken;
    defer self.currentFile = prevFile;
    defer self.currentScope = prevScope;
    defer self.folder.currentInstantiation = prevInst;
    defer self.folder.discoveringScope = prevDiscovering;

    const isPresent = self.declCache.getOrPut(allocator, declPtr) catch return Error.AllocatorFailure;

    if (isPresent.found_existing) {
        switch (isPresent.value_ptr.status) {
            .Checked => {
                if (isPresent.value_ptr.result != comptime Comptime.Folder.Builtin.Type("__incomplete")) {
                    return isPresent.value_ptr.result;
                }
            },
            .InProgress => {
                if (!self.getFlag(.CanCycle)) {
                    self.report("Dependency cycle detected. '{s}' depends on itself.", .{
                        self.builder.getInternedString(decl.name),
                    });
                }
                return Error.DependencyCycle;
            },
            .NotChecked => {
                if (
                    decl.kind == .Capture
                    and isPresent.value_ptr.result != comptime Comptime.Folder.Builtin.Type("__incomplete")
                ) {
                    return isPresent.value_ptr.result;
                }
            },
        }
    }

    const tokens = self.context.getTokens(self.currentFile);
    const symName = tokens.get(decl.token).lexeme(self.context, self.currentFile);

    self.symbols.declarations.set(declPtr, .{
        .type = decl.type,
        .scope = decl.scope,
        .node = decl.node,
        .kind = decl.kind,
        .token = decl.token,
        .topLevel = decl.topLevel,
        .public = decl.public,
        .parent = decl.parent,
        .name = res: {
            if (decl.renamed) {
                break :res decl.name;
            }

            if (decl.kind != .Variable) {
                break :res try self.builder.internString(symName);
            }

            const namespace =
                // @Note parent will rename this decl later anyway.
                if (decl.topLevel) self.modules.modules.get(self.symbols.scopes.items(.module)[decl.scope]).name
                else null;

            const newName =
                if (self.hasMetadata(decl.node, "@extern")) symName
                else std.fmt.allocPrint(self.arena.allocator(), "{s}{s}{s}", .{
                    namespace orelse "",
                    if (namespace) |_| "::" else "",
                    symName,
                }) catch return Error.AllocatorFailure;
            const new = try self.builder.internString(newName);

            break :res new;
        },
        .renamed = decl.renamed,
    });
    decl = self.symbols.declarations.get(declPtr);

    isPresent.value_ptr.* = .{
        .status = .InProgress,
        .result = comptime Comptime.Folder.Builtin.Type("__incomplete"),
    };
    errdefer isPresent.value_ptr.status = .NotChecked;

    // @Note the type of a declaration can't depend on how it is being used.
    // Otherwise an lvalue use site leaks the LValue flag into the initializer,
    // and indexing there yields a pointer to the element.
    const prevLValue = self.setFlag(.LValue, false);
    defer _ = self.setFlag(.LValue, prevLValue);

    const declType = try switch (decl.kind) {
        .Variable => self.typecheckVariableDef(&decl),
        .Namespace => {
            self.report("Operations on namespaces are not allowed.", .{});
            return Error.NamespaceAsValue;
        },
        .Capture => determineExpected(maybeExpected) orelse {
            self.report("Failed to infer the type of capture '{s}'", .{self.builder.getInternedString(decl.name)});
            return Error.InferenceError;
        },
        .Builtin => return common.debug.ShouldBeImpossible(self.context.log, @src()),
        .Parameter => self.typecheckParameter(&decl, declPtr),
        .Field => self.typecheckField(&decl),
    };

    if (self.hasMetadata(decl.node, "@extern")) {
        const name = try self.builder.internString(symName);

        self.symbols.declarations.items(.name)[declPtr] = name;
        decl.name = name;
    }

    // @Note preventing the caching of declarations when inside a comptime call.
    // Since they'll get their own declarations and scopes, it is fine.
    const instanceDependent =
        self.folder.getFlag(.InComptimeCall)
        or decl.kind == .Parameter
        or decl.kind == .Capture
        or (self.unrollKey != 0 and !decl.topLevel)
        or (
            self.folder.currentInstantiation != null
            and !decl.topLevel
        );

    const finalStatus: @TypeOf(isPresent.value_ptr.status) = if (instanceDependent) .NotChecked else .Checked;

    const guardFinalizing = declType == (comptime Comptime.Folder.Builtin.Type("type")) and decl.kind == .Variable;

    isPresent.value_ptr.* = .{
        .status = if (guardFinalizing) .InProgress else finalStatus,
        .result = declType,
    };

    if (if (decl.kind == .Variable) self.folder.attemptEval(decl.node, declType) else null) |val| fi: {
        const func = switch (self.folder.memory.items[val]) {
            .Function => |f| f,
            else => break :fi,
        };

        try self.nameMemberFunction(&decl, func.name);
        try self.lowerFunction(func, decl.token);
    }

    if (declType == (comptime Comptime.Folder.Builtin.Type("type")) and decl.kind == .Variable) {
        const typeID = self.folder.getValue(try self.folder.eval(decl.node, declType)).Type;
        self.declCache.getPtr(declPtr).?.status = finalStatus;
        const node = self.typeTable.get(typeID);

        const fields: []Types.FieldInfo = @constCast(switch (node) {
            .Struct => |str| str.fields,
            .Union => |uni| uni.fields,
            else => &.{},
        });

        for (fields) |*f| {
            const pv = f.valueType;
            f.valueType = try self.folder.resolveIncomplete(f.valueType, typeID);
            self.typeTable.set(pv, self.typeTable.get(f.valueType));
        }
    }

    if (decl.topLevel and !self.folder.getFlag(.InComptimeCall)) {
        decl = self.symbols.declarations.get(declPtr);
        try self.lowerer.topLevelDeclaration(isPresent.key_ptr.*, &decl);
    }

    return declType;
}

fn nameMemberFunction(self: *Typechecker, decl: *const Resolver.Declaration, name: defines.StringPtr) Error!void {
    switch (self.symbols.scopes.items(.kind)[decl.scope]) {
        .Struct, .Enum, .Union => {},
        else => return,
    }
    if (!std.mem.startsWith(u8, self.builder.getInternedString(name), "__")) return;
    if (self.hasMetadata(decl.node, "@extern")) return;

    const owner = self.folder.scopeTypes.get(decl.scope) orelse return;
    const ownerName = self.builder.getInternedString(switch (self.typeTable.get(owner)) {
        .Struct => |str| str.name,
        .Enum => |enm| enm.name,
        .Union => |uni| uni.name,
        else => return,
    });
    if (std.mem.startsWith(u8, ownerName, "__")) return;

    const tokens = self.context.getTokens(self.currentFile);
    const memberName = tokens.get(decl.token).lexeme(self.context, self.currentFile);
    const full = std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{ ownerName, memberName })
        catch return Error.AllocatorFailure;
        
    try self.builder.modifyInternedString(name, full);
}

pub fn typecheckFieldAccess(self: *Typechecker, on: TypeID, field: []const u8, parent: ?TypeID, expr: defines.ExpressionPtr) Error!TypeID {
    const objectType = self.typeTable.get(on); 
    
    switch (objectType) {
        .Pointer => |ptr| if (ptr.size == .Slice) {
            if (std.mem.eql(u8, field, "len")) {
                return comptime Comptime.Folder.Builtin.Type("u32");
            }
            else if (std.mem.eql(u8, field, "ptr")) {
                return self.registerType(.{
                    .Pointer = .{
                        .size = .C,
                        .mutable = ptr.mutable,
                        .child = ptr.child,
                    },
                });
            }
        },
        .Array => |arr| {
            if (std.mem.eql(u8, field, "len")) {
                return comptime Comptime.Folder.Builtin.Type("u32");
            }
            else if (std.mem.eql(u8, field, "ptr")) {
                return self.registerType(.{
                    .Pointer = .{
                        .size = .C,
                        .mutable = arr.mutable,
                        .child = arr.child,
                    },
                });
            }
        },
        else => { },
    }

    const member = try self.builder.internString(field);

    const fields = switch (objectType) {
        .Union => |uni| uni.fields,
        .Struct => |str| str.fields,
        .Pointer => |ptr| switch (ptr.size) {
            .Single, .C => switch (self.typeTable.get(ptr.child)) {
                .Struct, .Union => return self.typecheckFieldAccess(ptr.child, field, on, expr),
                .Pointer => |childPtr| switch (childPtr.size) {
                    .Slice => 
                        if (std.mem.eql(u8, field, "len")) {
                            return comptime Comptime.Folder.Builtin.Type("u32");
                        }
                        else if (std.mem.eql(u8, field, "ptr")) {
                            return self.registerType(.{
                                .Pointer = .{
                                    .size = .C,
                                    .mutable = childPtr.mutable,
                                    .child = childPtr.child,
                                },
                            });
                        }
                        else {
                            self.report("Couldn't find field '{s}' in type '{s}'.", .{
                                field,
                                try self.typeName(self.arena.allocator(), on),
                            });
                            return Error.FieldNotFound;
                        },
                    else => {
                        self.report("Couldn't find field '{s}' in type '{s}'.", .{
                            field,
                            try self.typeName(self.arena.allocator(), on),
                        });
                        return Error.FieldNotFound;
                    },
                },
                .Array => |arr| 
                    if (std.mem.eql(u8, field, "len")) {
                        return comptime Comptime.Folder.Builtin.Type("u32");
                    }
                    else if (std.mem.eql(u8, field, "ptr")) {
                        return self.registerType(.{
                            .Pointer = .{
                                .size = .C,
                                .mutable = arr.mutable,
                                .child = arr.child,
                            },
                        });
                    }
                    else {
                        self.report("Couldn't find field '{s}' in type '{s}'.", .{
                            field,
                            try self.typeName(self.arena.allocator(), on),
                        });
                        return Error.FieldNotFound;
                    },
                else => {
                    self.report("Couldn't find field '{s}' in type '{s}'.", .{
                        field,
                        try self.typeName(self.arena.allocator(), on),
                    });
                    return Error.FieldNotFound;
                },

            },
            else => {
                self.report("Couldn't find field '{s}' in type '{s}'.", .{
                    field,
                    try self.typeName(self.arena.allocator(), on),
                });
                return Error.FieldNotFound;
            },
        },
        else => {
            self.report("Couldn't find field '{s}' in type '{s}'.", .{
                field,
                try self.typeName(self.arena.allocator(), on),
            });
            return Error.FieldNotFound;
        },
    };

    const index = (try self.tryGetFieldIndex(on, member))
        orelse return self.typecheckMemberAccess(on, member, parent, expr);
    return fields[index].valueType;
}

pub const MemberCallee = struct {
    decl: defines.DeclPtr,
    dot: defines.ExpressionPtr,
    object: defines.ExpressionPtr,
    generic: bool,
};

pub fn isGenericMember(self: *Typechecker, declPtr: defines.DeclPtr) bool {
    const decl = self.symbols.getDecl(declPtr);

    const prevFile = self.currentFile;
    self.currentFile = self.modules.modules.items(.dataIndex)[self.symbols.scopes.items(.module)[decl.scope]];
    defer self.currentFile = prevFile;

    const prevt = self.lastToken;
    self.lastToken = 1;
    defer self.lastToken = prevt;

    return self.hasMetadata(decl.node, "@generic");
}

pub fn memberCallee(self: *Typechecker, callee: defines.ExpressionPtr) ?MemberCallee {
    const ast = self.context.getAST(self.currentFile);

    var dot = callee;
    const viaCall = ast.expressions.items(.type)[dot] == .Call;
    if (viaCall) dot = ast.extra[ast.expressions.items(.value)[dot]];

    if (ast.expressions.items(.type)[dot] != .Dot) return null;

    const decl = self.symbols.resolutionMap.get(toKey(.{
        .file = self.currentFile,
        .expr = dot,
    }, 0)) orelse return null;

    const generic = self.isGenericMember(decl);
    if (generic != viaCall) return null;

    return .{
        .decl = decl,
        .dot = dot,
        .object = ast.extra[ast.expressions.items(.value)[dot]],
        .generic = generic,
    };
}

pub fn typecheckMemberAccess(self: *Typechecker, on: TypeID, member: defines.StringPtr, parent: ?TypeID, expr: defines.ExpressionPtr) Error!TypeID {
    const objectType = self.typeTable.get(on);

    const definitions, const scope = switch (objectType) {
        .Struct => |str| .{ str.definitions, str.scope },
        .Union => |str| .{ str.definitions, str.scope },
        .Enum => |str| .{ str.definitions, str.scope },
        else => {
            self.report("Attempt to access member functions on non-aggregate type '{s}'", .{
                try self.typeName(undefined, on),
            });
            return Error.MissingDefinition;
        }
    };

    const index = try self.definitionIndex(on, member, true);
    const def = definitions[index];
    const defType = try self.discoverScopeDef(on, &def, scope, expr);
    const defTypeInfo = self.typeTable.get(defType);

    const generic =
        if (self.symbols.lookup.get(.{ .scope = scope, .name = self.builder.getInternedString(def.name) })) |decl|
            self.isGenericMember(decl)
        else false;

    if (defTypeInfo != .Function) {
        self.report("Attempt to access non member function definition '{s}' of type '{s}'. Use scoping instead.", .{
            self.builder.getInternedString(def.name),
            try self.typeName(undefined, on),
        });
        return Error.IllegalSyntax;
    }
    else if (generic) {
        return defType;
    }
    else if (defTypeInfo.Function.argTypes.len == 0) {
        self.report("Attempt to call non-member function '{s}' of type '{s}'.", .{
            self.builder.getInternedString(def.name),
            try self.typeName(undefined, on),
        });
        return Error.IllegalSyntax;
    }
    else if (
        !self.suitable(defTypeInfo.Function.argTypes[0], on)
        and !self.suitable(defTypeInfo.Function.argTypes[0], parent orelse on)
    )
    {
        self.report("Argument type mismatch in member function call to member function '{s}' of type '{s}': expected '{s}', received '{s}'.", .{
            self.builder.getInternedString(def.name),
            try self.typeName(undefined, on),
            try self.typeName(undefined, defTypeInfo.Function.argTypes[0]),
            try self.typeName(undefined, parent orelse on),
        });
        return Error.TypeMismatch;
    }

    _ = self.setFlag(.MemberCall, true);
    return defType;
}

pub fn typecheckDot(self: *Typechecker, extraPtr: defines.OpaquePtr, expr: defines.ExpressionPtr) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);
    const tokens = self.context.getTokens(ast.tokens);

    const objectExprPtr = ast.extra[extraPtr];
    const memberPtr = ast.extra[extraPtr + 1];

    const memberToken = tokens.get(memberPtr);

    switch (memberToken.type) {
        .Ampersand => {
            const prevBan = self.folder.setFlag(.ComptimeBanned, ast.expressions.get(objectExprPtr).type == .Identifier);
            defer _ = self.folder.setFlag(.ComptimeBanned, prevBan);

            const objectTypeID = try self.typecheckExpression(objectExprPtr, null);

            if (!self.getFlag(.ConcreteValue)) {
                self.report("Attempt to take the address of non-concrete value.", .{ });
                return Error.AddressOfTemporaryValue;
            }

            // @Beware Must be kept in sync with the ConcreteValue check.
            // Hence we assume lhs is something that we can take the address of.
            return self.registerType(.{
                .Pointer = .{
                    .size = .Single,
                    .mutable = self.mutable(objectTypeID),
                    .child = objectTypeID,
                },
            });
        },
        .Star => {
            const objectTypeID = try self.typecheckExpression(objectExprPtr, null);

            switch (self.typeTable.get(objectTypeID)) {
                .Pointer => |ptr| switch (ptr.size) {
                    .Single, .C => return ptr.child,
                    else => {
                        self.report("Attempt to dereference a slice of type '{s}', use indexing or access the pointer value instead.", .{
                            try self.typeName(self.arena.allocator(), objectTypeID),
                        });
                        return Error.DereferenceOfSliceType;
                    }
                },
                else => {
                    self.report("Attempt to dereference a non-pointer value of type '{s}'", .{
                        try self.typeName(self.arena.allocator(), objectTypeID),
                    });
                    return Error.DereferenceOfNonPointerValue;
                }
            }
        },
        else => { },
    }

    const objectTypeID = try self.typecheckExpression(objectExprPtr, null);

    const memberName = memberToken.lexeme(self.context, ast.tokens);

    return self.typecheckFieldAccess(objectTypeID, memberName, null, expr);
}

pub fn applyMark(self: *Typechecker, ptr: defines.ExpressionPtr, extraPtr: defines.OpaquePtr) Error!void {
    const ast = self.context.getAST(self.currentFile);

    const marks = defines.Range{
        .start = ast.extra[extraPtr], 
        .end = ast.extra[extraPtr + 1], 
    };

    const metadata =
        if (self.getMetadata(ptr)) |meta| @constCast(meta)
        else self.arena.allocator().alloc(Comptime.Value.Ptr, marks.len())
            catch return Error.AllocatorFailure;

    for (0..marks.len()) |index| {
        const meta = self.folder.attemptEval(
            ast.extra[marks.at(@intCast(index))],
            comptime Comptime.Folder.Builtin.Type("__builtin_metadata")
        );

        metadata[index] = if (meta) |m| m else try self.folder.eval(ast.extra[marks.at(@intCast(index))], null);
    }

    const marked = ast.extra[extraPtr + 2];
    try self.setMetadata(marked, metadata);
    try self.setMetadata(ptr, metadata);
}

pub fn typecheckMark(
    self: *Typechecker,
    ptr: defines.ExpressionPtr,
    extraPtr: defines.OpaquePtr,
    maybeExpected: ?TypeID
) Error!TypeID {
    try self.applyMark(ptr, extraPtr);
    const ast = self.context.getAST(self.currentFile);
    const marked = ast.extra[extraPtr + 2];
    return self.typecheckExpression(marked, maybeExpected);
}

pub fn typecheckSlicing(self: *Typechecker, extraPtr: defines.OpaquePtr) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const maybeSliceableType = try self.typecheckExpression(ast.extra[extraPtr], null);
    const maybeSliceable = self.typeTable.get(maybeSliceableType);
    const resultType = switch (maybeSliceable) {
        .Array => |arr|
            if (arr.isCStyle) {
                self.report("Attempt to slice c-style array.", .{});
                return Error.IllegalSlicing;
            }
            else try self.registerType(.{
            .Pointer = .{
                .size = .Slice,
                .mutable = arr.mutable,
                .child = arr.child,
            },
        }),
        .Pointer => |ptr| switch (ptr.size) {
            .Slice => maybeSliceableType,
            .C => self.registerType(.{
                .Pointer = .{
                    .size = .Slice,
                    .mutable = ptr.mutable,
                    .child = ptr.child,
                },
            }),
            .Single => {
                self.report("Attempt to slice a singular pointer '{s}'.", .{
                    try self.typeName(self.arena.allocator(), maybeSliceableType),
                });
                return Error.SlicingOfNonSliceableValue;
            },
        },
        else => {
            self.report("Attempt to slice a non-sliceable value of type '{s}'.", .{
                try self.typeName(self.arena.allocator(), maybeSliceableType),
            });
            return Error.SlicingOfNonSliceableValue;
        },
    };

    const startType = try self.typecheckExpression(ast.extra[extraPtr + 1], null);
    if (!self.isInt(startType)) {
        self.report("Expected an integer value for slicing start index, received '{s}'.", .{
            try self.typeName(self.arena.allocator(), startType),
        });
        return Error.NonIntegerIndex;
    }

    const endType = try self.typecheckExpression(ast.extra[extraPtr + 2], null);
    if (!self.isInt(endType)) {
        self.report("Expected an integer value for slicing end index, received '{s}'.", .{
            try self.typeName(self.arena.allocator(), endType),
        });
        return Error.NonIntegerIndex;
    }

    if (self.folder.attemptEval(ast.extra[extraPtr + 1], startType)) |startPtr| {
        if (self.folder.attemptEval(ast.extra[extraPtr + 2], endType)) |endPtr| {
            const startIndex = self.folder.getValue(startPtr).Int;
            const endIndex = self.folder.getValue(endPtr).Int;
            if (startIndex > endIndex) {
                self.report("Ill-formed slicing, start index {d} is bigger than end index {d}", .{
                    startIndex,
                    endIndex,
                });
                return Error.IllegalSlicing;
            }
        }
    }

    return resultType;
}

pub fn typecheckBinary(self: *Typechecker, extraPtr: defines.OpaquePtr, _: ?TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const operator: Lexer.TokenType = @enumFromInt(ast.extra[extraPtr + 1]);

    const lhs = try self.typecheckExpression(ast.extra[extraPtr], null);
    const rhs = try self.typecheckExpression(ast.extra[extraPtr + 2], lhs);

    return res: switch (operator) {
        .Or, .And => {
            const lhsType = self.typeTable.items(.tags)[lhs];
            const rhsType = self.typeTable.items(.tags)[rhs];

            if (lhsType != .Bool or rhsType != .Bool) {
                self.report("Incompatible types in logic operation. Expected 'bool' on both, received '{s}' and '{s}'", .{
                    try self.typeName(self.arena.allocator(), lhs),
                    try self.typeName(self.arena.allocator(), rhs),
                });
                return Error.LogicOnNonBooleanType;
            }

            break :res lhs;
        },
        .EqualEqual, .BangEqual => {
            self.assertComparable(lhs, rhs) catch {
                self.report("Attempt to compare non-comparable types '{s}' and '{s}'.", .{
                    try self.typeName(self.arena.allocator(), lhs),
                    try self.typeName(self.arena.allocator(), rhs),
                });
                break :res Error.ComparisonOnNonComparableType;
            };
            break :res comptime Comptime.Folder.Builtin.Type("bool");
        },
        .Pipe, .Xor, .Ampersand => {
            if (!self.isInt(lhs)) {
                self.report("Attempt to use unsupported type '{s}' on the left hand side of bitwise operation.", .{
                    try self.typeName(self.arena.allocator(), lhs),
                });
                break :res Error.BitwiseOnUnsupportedType;
            }

            if (!self.isInt(rhs)) {
                self.report("Attempt to use unsupported type '{s}' on the left hand side of bitwise operation.", .{
                    try self.typeName(self.arena.allocator(), rhs),
                });
                break :res Error.BitwiseOnUnsupportedType;
            }

            break :res self.coerce(lhs, rhs);
        },
        .LeftShift, .RightShift => {
            if (!self.isInt(lhs)) {
                self.report("Attempt to use unsupported type '{s}' on the left hand side of bitwise operation.", .{
                    try self.typeName(self.arena.allocator(), lhs),
                });
                break :res Error.BitwiseOnUnsupportedType;
            }

            if (!self.isInt(rhs)) {
                self.report("Attempt to use unsupported type '{s}' on the right hand side of bitwise operation.", .{
                    try self.typeName(self.arena.allocator(), rhs),
                });
                break :res Error.BitwiseOnUnsupportedType;
            }

            break :res lhs;
        },
        .Lesser, .LesserEqual, .Greater, .GreaterEqual => {
            if (!(self.isInt(lhs) or self.isFloat(lhs))) {
                self.report("Non-numeric type '{s}' on the left hand side of arithmetic comparison.", .{
                    try self.typeName(self.arena.allocator(), lhs),
                });
                break :res Error.ArithmeticOnNonNumericType;
            }

            if (!(self.isInt(rhs) or self.isFloat(rhs))) {
                self.report("Non-numeric type '{s}' on the right hand side of arithmetic comparison.", .{
                    try self.typeName(self.arena.allocator(), rhs),
                });
                break :res Error.ArithmeticOnNonNumericType;
            }

            break :res comptime Comptime.Folder.Builtin.Type("bool");
        },
        .Modulo => {
            if (!self.isInt(lhs)) {
                self.report("Non-integer type '{s}' on the left hand side of modulo operation.", .{
                    try self.typeName(self.arena.allocator(), lhs),
                });
                break :res Error.ArithmeticOnNonNumericType;
            }

            if (!self.isInt(rhs)) {
                self.report("Non-integer type '{s}' on the right hand side of modulo operation.", .{
                    try self.typeName(self.arena.allocator(), rhs),
                });
                break :res Error.ArithmeticOnNonNumericType;
            }

            break :res self.coerce(lhs, rhs);
        },
        .Plus, .Minus, .Slash, .Star => {
            // @Important TODO: allow pointer arithmetic on C style pointers.

            if (!(self.isInt(lhs) or self.isFloat(lhs))) {
                self.report("Non-numeric type '{s}' on the left hand side of arithmetic operation.", .{
                    try self.typeName(self.arena.allocator(), lhs),
                });
                break :res Error.ArithmeticOnNonNumericType;
            }

            if (!(self.isInt(rhs) or self.isFloat(rhs))) {
                self.report("Non-numeric type '{s}' on the right hand side of arithmetic operation.", .{
                    try self.typeName(self.arena.allocator(), rhs),
                });
                break :res Error.ArithmeticOnNonNumericType;
            }

            break :res self.coerce(lhs, rhs);
        },

        else => common.debug.ShouldBeImpossible(self.context.log, @src()),
    };
}

pub fn typecheckUnary(self: *Typechecker, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const token: Lexer.TokenType = @enumFromInt(ast.extra[extraPtr]);
    const rhsType = try self.typecheckExpression(ast.extra[extraPtr + 1], maybeExpected);
    const rhs = self.typeTable.get(rhsType);

    return switch (token) {
        .Minus => switch (rhs) {
            .ComptimeFloat, .Float, .ComptimeInt => rhsType,
            else =>
                if (self.isInt(rhsType))
                    if (!self.isSigned(rhsType)) {
                        self.report("Negation of unsigned integer type '{s}' is not allowed.", .{
                            try self.typeName(self.arena.allocator(), rhsType),
                        });
                        return Error.NegationOfUnsigned;
                    }
                    else if (try self.sizeOf(rhsType) == 0) {
                        self.report("Pointless negation of zero-sized integer type '{s}'.", .{
                            try self.typeName(self.arena.allocator(), rhsType),
                        });
                        return Error.OperationOnZeroBitSize;
                    }
                    else rhsType
                else {
                    self.report("Attempt to negate non-numeric type '{s}'.", .{
                        try self.typeName(self.arena.allocator(), rhsType),
                    });
                    return Error.ArithmeticOnNonNumericType;
                },
        },
        .Bang => switch (rhs) {
            .Bool => rhsType,
            else => {
                self.report("Attempt to use logical not '!' operator on non-boolean type '{s}'.", .{
                    try self.typeName(self.arena.allocator(), rhsType),
                });
                return Error.LogicOnNonBooleanType;
            },
        },
        .Tilde =>
            if (self.isInt(rhsType)) rhsType
            else {
                self.report("Attempt to use bitwise not '~' operator on non-numeric type '{s}'.", .{
                    try self.typeName(self.arena.allocator(), rhsType),
                });
                return Error.BitwiseOnUnsupportedType;
            },
        else => common.debug.ShouldBeImpossible(self.context.log, @src()),
    };
}

pub fn typecheckSwitchExpression(self: *Typechecker, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!TypeID {
    const ast = self.context.getAST(self.currentFile);

    const item = ast.extra[extraPtr];
    const itemTypeID = try self.typecheckExpression(item, null);
    const itemType = self.typeTable.get(itemTypeID);

    switch (itemType) {
        .Enum => { },
        .Union => |uni| if (!uni.isTagged) {
            self.report("Can't switch on untagged union type '{s}'.", .{
                try self.typeName(self.arena.allocator(), itemTypeID),
            });
            return Error.SwitchOnPlainUnion;
        },
        else => {
            self.report("Can't switch on value of type '{s}'.", .{
                try self.typeName(self.arena.allocator(), itemTypeID),
            });
            return Error.SwitchOnNonSwitchableValue;
        }
    }

    const range = defines.Range{
        .start = ast.extra[extraPtr + 1],
        .end = ast.extra[extraPtr + 2],
    };

    const comptimeItem = self.folder.attemptEval(item, itemTypeID);

    return switch (itemType) {
        .Enum => |enm| self.typecheckSwitchOnEnum(ast, itemTypeID, &enm, range, maybeExpected, comptimeItem),
        .Union => |uni| self.typecheckSwitchOnUnion(ast, itemTypeID, &uni, range, maybeExpected, comptimeItem),
        else => return common.debug.ShouldBeImpossible(self.context.log, @src()),
    };
}

fn typecheckSwitchOnUnion(
    self: *Typechecker,
    ast: *const Parser.AST,
    itemTypeID: TypeID,
    uni: *const Types.Union,
    range: defines.Range,
    maybeExpected: ?TypeID,
    comptimeItem: ?Comptime.Value.Ptr,
) Error!TypeID {
    // @Beware Hardcoded field size, must be kept in sync with parser.(union|struct|enum)Definition
    var fieldBuffer: [512]u32 = undefined;
    var bufferAllocator = std.heap.FixedBufferAllocator.init(@ptrCast(&fieldBuffer));

    const tag = self.typeTable.get(uni.tag).Enum;

    var fieldMap = std.DynamicBitSet.initEmpty(bufferAllocator.allocator(), tag.fields.len)
        catch return common.debug.ShouldBeImpossible(self.context.log, @src());

    const liveTag: ?u32 = if (comptimeItem) |p| switch (self.folder.getValue(p)) {
        .Union => |u| @intCast(u.Tag),
        else => null,
    } else null;
    var liveMatched = false;

    var expected: ?TypeID = determineExpected(maybeExpected);
    var case = range.start;
    while (case < range.end) : (case += 4) {
        if (fieldMap.count() == fieldMap.capacity()) {
            self.report("Unreachable switch case.", .{ });
            return Error.UnreachableCodePath;
        }

        var labelIdx: ?usize = null;
        const caseLabel = ast.extra[case];
        const fieldName = 
            if (caseLabel == 0) blk: {
                fieldMap.setRangeValue(.{
                    .start = 0,
                    .end = fieldMap.capacity(),
                }, true);

                break :blk "else";
            }
            else blk: {
                const fieldPtr = try self.folder.eval(caseLabel, uni.tag);
                const field = self.folder.getValue(fieldPtr);

                const enumeration = switch (field) {
                    .Enum => |caseEnum| caseEnum.Value,
                    else => {
                        self.report("Expected a comptime enum for switch case label, received '{s}' instead.", .{
                            try self.typeName(self.arena.allocator(), try self.typecheckValue(fieldPtr, itemTypeID)),
                        });
                        return Error.InvalidSwitchCase;
                    }
                };

                if (fieldMap.isSet(enumeration)) {
                    self.report("Duplicate switch case '{s}'.", .{
                        tag.fields[enumeration].name,
                    });
                    return Error.DuplicateSwitchCase;
                }

                fieldMap.set(enumeration);
                labelIdx = enumeration;
                break :blk tag.fields[enumeration].name;
            };

        if (liveTag) |lt| {
            const live = if (labelIdx) |l| l == lt else !liveMatched;
            if (!live) continue;
            liveMatched = true;
        }

        const prev = self.currentScope;
        defer self.currentScope = prev;

        const hasCapture = ast.extra[case + 1] == 1;
        if (hasCapture)
        {
            const firstCapture = ast.extra[case + 2];

            const captureDecl = self.symbols.findDecl(.{
                .file = self.currentFile,
                .expr = firstCapture,
            });

            const field = try self.builder.internString(fieldName);
            const captureType = uni.fields[
                self.fieldIndex(itemTypeID, field)
                    catch return common.debug.ShouldBeImpossible(self.context.log, @src())
            ].valueType;

            _ = try self.declareCapture(captureDecl, captureType);

            if (comptimeItem) |p| switch (self.folder.getValue(p)) {
                .Union => |u| self.folder.declCache.put(self.folder.arena.allocator(), (@as(u64, captureDecl) << 32) | self.folder.instKey(), u.Value)
                    catch return Error.AllocatorFailure,
                else => {},
            };
        }
        defer if (hasCapture and comptimeItem != null) {
            _ = self.folder.declCache.remove((@as(u64, self.symbols.findDecl(.{
                .file = self.currentFile,
                .expr = ast.extra[case + 2],
            })) << 32) | self.folder.instKey());
        };

        const prevc = self.setFlag(.CoveredAllPaths, false);
        const branchType = try self.typecheckExpression(ast.extra[case + 3], expected);
        const armCovered = self.getFlag(.CoveredAllPaths);
        _ = self.setFlag(.CoveredAllPaths, prevc and armCovered);
        expected = expected orelse branchType;

        if (!self.suitable(expected.?, branchType)) {
            self.report(
                "Diverging result types '{s}' and '{s}' in switch expression case '{s}'.", .{
                try self.typeName(self.arena.allocator(), expected.?),
                try self.typeName(self.arena.allocator(), branchType),
                fieldName,
            });
            return Error.DivergingBranches;
        }
    }

    if (fieldMap.count() != fieldMap.capacity()) {
        common.log.err("Missing union fields:", .{});

        var iterator = fieldMap.iterator(.{
            .direction = .forward,
            .kind = .unset,
        });
        while (iterator.next()) |field| {
            const fieldName = tag.fields[field];
            common.log.err(".... {s}", .{
                fieldName.name,
            });
        }

        self.report("In switch expression.", .{});
        return Error.UnhandledSwitchCases;
    }

    return expected orelse common.debug.ShouldBeImpossible(self.context.log, @src());
}

fn typecheckSwitchOnEnum(
    self: *Typechecker,
    ast: *const Parser.AST,
    itemTypeID: TypeID,
    enm: *const Types.Enum,
    range: defines.Range,
    maybeExpected: ?TypeID,
    comptimeItem: ?Comptime.Value.Ptr,
) Error!TypeID {
    // @Beware Hardcoded field size, must be kept in sync with parser.(union|struct|enum)Definition
    var fieldBuffer: [512]u32 = undefined;
    var bufferAllocator = std.heap.FixedBufferAllocator.init(@ptrCast(&fieldBuffer));

    var fieldMap = std.DynamicBitSet.initEmpty(bufferAllocator.allocator(), enm.fields.len)
        catch return common.debug.ShouldBeImpossible(self.context.log, @src());

    const liveTag: ?u32 = if (comptimeItem) |p| switch (self.folder.getValue(p)) {
        .Enum => |e| @intCast(e.Value),
        else => null,
    } else null;
    var liveMatched = false;

    var expected: ?TypeID = determineExpected(maybeExpected);
    var case = range.start;
    while (case < range.end) : (case += 4) {
        if (fieldMap.count() == fieldMap.capacity()) {
            self.report("Unreachable switch case.", .{ });
            return Error.UnreachableCodePath;
        }

        var labelIdx: ?usize = null;
        const caseLabel = ast.extra[case];
        const field = 
            if (caseLabel == 0) blk: {
                fieldMap.setRangeValue(.{
                    .start = 0,
                    .end = fieldMap.capacity(),
                }, true);

                break :blk "else";
            }
            else blk: {
                const fieldPtr = try self.folder.eval(caseLabel, itemTypeID);
                const field = self.folder.getValue(fieldPtr);

                const enumeration = switch (field) {
                    .Enum => |caseEnum| caseEnum.Value,
                    else => {
                        self.report("Expected a comptime enum for switch case label, received '{s}' instead.", .{
                            try self.typeName(self.arena.allocator(), try self.typecheckValue(fieldPtr, itemTypeID)),
                        });
                        return Error.InvalidSwitchCase;
                    }
                };

                if (fieldMap.isSet(enumeration)) {
                    self.report("Duplicate switch case '{s}'.", .{
                        enm.fields[enumeration].name,
                    });
                    return Error.DuplicateSwitchCase;
                }

                fieldMap.set(enumeration);
                labelIdx = enumeration;
                break :blk enm.fields[enumeration].name;
            };

        if (liveTag) |lt| {
            const live = if (labelIdx) |l| l == lt else !liveMatched;
            if (!live) continue;
            liveMatched = true;
        }

        const hasCapture = ast.extra[case + 1] == 1;
        if (hasCapture) {
            const firstCapture = ast.extra[case + 2];

            const captureDecl = self.symbols.findDecl(.{
                .file = self.currentFile,
                .expr = firstCapture,
            });

            _ = try self.declareCapture(captureDecl, itemTypeID);
        }

        const prevc = self.setFlag(.CoveredAllPaths, false);
        const branchType = try self.typecheckExpression(ast.extra[case + 3], expected);
        const armCovered = self.getFlag(.CoveredAllPaths);
        _ = self.setFlag(.CoveredAllPaths, prevc and armCovered);
        expected = expected orelse branchType;

        if (!self.suitable(expected.?, branchType)) {
            self.report(
                "Diverging result types '{s}' and '{s}' in switch expression case '{s}'.", .{
                try self.typeName(self.arena.allocator(), expected.?),
                try self.typeName(self.arena.allocator(), branchType),
                field,
            });
            return Error.DivergingBranches;
        }
    }

    if (fieldMap.count() != fieldMap.capacity()) {
        common.log.err("Missing enum fields:", .{});

        var iterator = fieldMap.iterator(.{
            .direction = .forward,
            .kind = .unset,
        });
        while (iterator.next()) |field| {
            const fieldName = enm.fields[field];
            common.log.err(".... {s}", .{
                fieldName.name,
            });
        }

        self.report("In switch expression.", .{});
        return Error.UnhandledSwitchCases;
    }

    return expected orelse common.debug.ShouldBeImpossible(self.context.log, @src());
}

pub fn registerType(self: *Typechecker, _newType: TypeInfo) Error!TypeID {
    var newType = _newType;

    // @Beware trying to cache-esque
    const name = res: switch (newType) {
        .Struct => |str| break :res str.name,
        .Union => |uni| break :res uni.name,
        .Enum => |enm| break :res enm.name,
        else => null,
    };

    // @Note Dedup anon types
    const anonymous = if (name) |n| std.mem.startsWith(u8, self.builder.getInternedString(n), "__") else false;
    if (anonymous) {
        const expr, const newMut = switch (newType) {
            .Struct => |str| .{ str.expr, str.mutable },
            .Union => |uni| .{ uni.expr, uni.mutable },
            .Enum => |enm| .{ enm.expr, enm.mutable },
            else => unreachable,
        };

        for (self.anonTypes.items) |candidate| {
            const info = self.typeTable.get(candidate);
            if (std.meta.activeTag(info) != std.meta.activeTag(newType)) continue;

            const candidateName, const candidateExpr, const candidateMutable = switch (info) {
                .Struct => |str| .{ str.name, str.expr, str.mutable },
                .Union => |uni| .{ uni.name, uni.expr, uni.mutable },
                .Enum => |enm| .{ enm.name, enm.expr, enm.mutable },
                else => unreachable,
            };

            if (candidateExpr != expr) {
                continue;
            }
            if (!std.mem.startsWith(u8, self.builder.getInternedString(candidateName), "__")) {
                continue;
            }
            if (self.assertStructurallyIdenticalValue(info, newType)) |_| {
                if (newMut == candidateMutable) {
                    return candidate;
                }
            } else |_| { }
        }
    }

    const isPresent = self.typeMap.getOrPutContext(self.arena.allocator(), newType, .{ .typeTable = &self.typeTable })
        catch return Error.AllocatorFailure;

    if (!isPresent.found_existing) {
        const typeID = try self.typeTable.addOne(self.arena.allocator());
        if (anonymous) self.anonTypes.append(self.arena.allocator(), @intCast(typeID)) catch return Error.AllocatorFailure;
        isPresent.value_ptr.* = @intCast(typeID);

        switch (newType) {
            .Struct => {
                newType.Struct.name = name orelse newType.Struct.name;
            },
            .Union => {
                newType.Union.name = name orelse newType.Union.name;
            },
            .Enum => {
                newType.Enum.name = name orelse newType.Enum.name;
            },
            else => { },
        }

        self.typeTable.set(typeID, newType);

        _ = try self.typeName(self.arena.allocator(), isPresent.value_ptr.*); // force intern type name

    }

    return isPresent.value_ptr.*;
}

pub fn report(self: *Typechecker, comptime fmt: []const u8, args: anytype) void {
    if (self.getFlag(.AttemptingEval)) {
        return;
    }

    common.log.err(fmt, args);

    const token = self.context.getTokens(self.currentFile).get(self.lastToken);
    const position = token.position(self.context, self.currentFile);

    common.log.err(".... In {s} {d}:{d}", .{
        self.context.getFileName(self.currentFile),
        position.line,
        position.column,
    });
    token.printLocation(self.arena.allocator(), self.context, self.currentFile, position, self.callstack.size == 1);
    self.dumpCallStack();
}

pub fn dumpCallStack(self: *Typechecker) void {
    _ = self.callstack.pop();
    while (self.callstack.pop()) |declPtr| {
        const lastDecl = self.symbols.getDecl(declPtr);
        const modulePtr = self.symbols.scopes.get(lastDecl.scope).module;
        const module = self.modules.modules.get(modulePtr);
        const token = self.context.getTokens(module.dataIndex).get(lastDecl.token);
        const position = token.position(self.context, module.dataIndex);
        common.log.err("........ Required from '{s} {d}:{d}'", .{
            self.context.getFileName(module.dataIndex),
            position.line,
            position.column,
        });
        token.printLocation(self.arena.allocator(), self.context, module.dataIndex, position, self.callstack.empty());
    }
}

pub fn assertCastable(self: *Typechecker, from: TypeID, to: TypeID, unsafe: bool) Error!void {
    blk: {
        self.assertCanCoerce(to, from) catch {
            break :blk;
        };
        return;
    }

    const fromType = self.typeTable.get(from);
    const toType = self.typeTable.get(to);

    switch (to) {
        comptime Comptime.Folder.Builtin.Type("any"),
        comptime Comptime.Folder.Builtin.Type("mut any") => return Error.InferenceError,
        else => { },
    }

    if (from == to) {
        return Error.RedundantCast;
    }

    switch (fromType) {
        .Enum => switch (toType) {
            .Enum => try self.assertStructurallyIdentical(from, to),
            .Integer => |int| {
                try functional.throwIf(int.size < 32, Error.IncompatibleTypes);
            },
            else => try functional.throwIf(!self.isInt(to), Error.IncompatibleTypes),
        },
        .CChar, .CUChar, .CUInt, .CInt, .CLong, .CShort, .CUShort, .CULong, .CSize => switch (toType) {
            .Integer => |toInt| try functional.throwIf(
                if (unsafe) !self.isInt(to) and !self.isCPtr(to)
                else toInt.size < try self.sizeOf(to),
                Error.SizeMismatch
            ),
            else => try functional.throwIf(
                !self.isInt(to)
                and !self.isFloat(to)
                and toType != .Bool
                and toType != .Enum,
                Error.IncompatibleTypes
            ),
        },
        .Union, .Struct => try self.assertStructurallyIdentical(from, to),
        .Bool => switch (toType) {
            .Integer => |int| try functional.throwIf(int.size <= 0, Error.SizeMismatch),
            else => try functional.throwIf(!self.isInt(to), Error.IncompatibleTypes)
        },
        .ComptimeInt => try functional.throwIf(
            !self.isInt(to)
            and !self.isFloat(to)
            and !(unsafe and self.isCPtr(to))
            and toType != .Enum, Error.IncompatibleTypes),
        .ComptimeFloat => try functional.throwIf(!self.isFloat(to) and !self.isInt(to), Error.IncompatibleTypes),
        .Integer => |fromInt| switch (toType) {
            .Integer => |toInt| try functional.throwIf(
                if (unsafe) !self.isInt(to) and !self.isCPtr(to)
                else !toInt.canContain(fromInt),
                Error.SizeMismatch
            ),
            .Enum => try functional.throwIf(fromInt.size > 32, Error.IncompatibleTypes),
            else => try functional.throwIf(!self.isInt(to) and !self.isFloat(to) and toType != .Enum, Error.IncompatibleTypes)
        },
        .Float => try functional.throwIf(!self.isInt(to) and !self.isFloat(to), Error.IncompatibleTypes),
        .Pointer => |fromPtr| switch (toType) {
            .Pointer => |toPtr| {
                try self.assertCastablePtr(fromPtr, toPtr, unsafe);
                // try functional.throwIf((toPtr.mutable and !fromPtr.mutable) and !unsafe, Error.MutabilityViolation);
            },
            else => try functional.throwIf(!unsafe or !self.isInt(to), Error.IncompatibleTypes),
        },
        .Function => switch (toType) {
            .Function, .Type => { },
            else => return Error.IncompatibleTypes,
        },
        .Any, .Type,
        .Noreturn, .Array,
        .Void, .EnumLiteral => return Error.CastOfIncastableValue,
    }
}

pub fn castable(self: *Typechecker, from: TypeID, to: TypeID, unsafe: bool) bool {
    self.assertCastable(from, to, unsafe) catch return false;
    return true;
}

pub fn assertCastablePtr(self: *Typechecker, this: Types.Pointer, that: Types.Pointer, unsafe: bool) Error!void {
    switch (this.size) {
        .Slice => try functional.throwIf(!unsafe and that.size == .Slice and try self.sizeOf(this.child) != try self.sizeOf(that.child), Error.MismatchingSliceChildType),
        .Single => try functional.throwIf(!unsafe and that.size == .Slice, Error.PointerSizeMismatch),
        .C => try functional.throwIf(!unsafe and that.size == .Slice, Error.PointerSizeMismatch),
    }

    try functional.throwIf(!self.mutable(this.child) and self.mutable(that.child) and !unsafe, Error.MutabilityViolation);
}

pub fn assertStructurallyIdenticalValue(self: *const Typechecker, fromType: TypeInfo, toType: TypeInfo) Error!void {
    if (std.meta.activeTag(fromType) != std.meta.activeTag(toType)) {
        return Error.IncompatibleTypes;
    }

    switch (fromType) {
        .Struct => |fromStruct| {
            if (fromStruct.fields.len != toType.Struct.fields.len) {
                return Error.StructuralMismatch;
            }

            for (fromStruct.fields, toType.Struct.fields) |fromField, toField| {
                if (!fromField.eql(toField, self)) {
                    return Error.StructuralMismatch;
                }
            }
        },
        .Union => |fromUnion| {
            const toUnion = toType.Union;
            if (fromUnion.isTagged != toUnion.isTagged) {
                return Error.StructuralMismatch;
            }

            if (fromUnion.fields.len != toUnion.fields.len) {
                return Error.StructuralMismatch;
            }

            for (fromUnion.fields, toUnion.fields) |fromField, toField| {
                if (!fromField.eql(toField, self)) {
                    return Error.StructuralMismatch;
                }
            }
        },
        .Enum => |fromEnum| {
            const toEnum = toType.Enum;

            if (fromEnum.fields.len != toEnum.fields.len) {
                return Error.StructuralMismatch;
            }

            for (fromEnum.fields, toEnum.fields) |fromField, toField| {
                if (!std.mem.eql(u8, fromField.name, toField.name) or fromField.value != toField.value) {
                    return Error.StructuralMismatch;
                }
            }
        },
        else => return common.debug.ShouldBeImpossible(self.context.log, @src()),
    }

}

/// Assert that 'this' is structurally identical to 'this'
/// Does no mutability check
pub fn assertStructurallyIdentical(self: *const Typechecker, this: TypeID, that: TypeID) Error!void {
    const fromType = self.typeTable.get(this);
    const toType = self.typeTable.get(that);
    return self.assertStructurallyIdenticalValue(fromType, toType);
}

/// Check if 'this' is structurally identical to 'that'
pub fn structurallyIdentical(self: *const Typechecker, this: TypeID, that: TypeID) bool {
    self.assertStructurallyIdentical(this, that) catch return false;
    return true;
}

/// Check if 'this' is nominally identical to 'that'
pub fn nominallyIdentical(self: *const Typechecker, this: TypeID, that: TypeID) bool {
    if (this == that) return true;

    const ta = self.typeTable.get(this);
    const tb = self.typeTable.get(that);

    if (std.meta.activeTag(ta) != std.meta.activeTag(tb)) {
        return false;
    }

    return switch (ta) {
        .Struct => |s|
            if (std.mem.startsWith(u8, self.builder.getInternedString(s.name), "__")) self.structurallyIdentical(this, that)
            else if (std.mem.startsWith(u8, self.builder.getInternedString(tb.Struct.name), "__")) return self.structurallyIdentical(this, that)
            else s.name == tb.Struct.name,
        .Union => |s|
            if (std.mem.startsWith(u8, self.builder.getInternedString(s.name), "__")) self.structurallyIdentical(this, that)
            else if (std.mem.startsWith(u8, self.builder.getInternedString(tb.Union.name), "__")) return self.structurallyIdentical(this, that)
            else s.name == tb.Union.name,
        .Enum => |s|
            if (std.mem.startsWith(u8, self.builder.getInternedString(s.name), "__")) self.structurallyIdentical(this, that)
            else if (std.mem.startsWith(u8, self.builder.getInternedString(tb.Enum.name), "__")) return self.structurallyIdentical(this, that)
            else s.name == tb.Enum.name,
        .Array => |arr|
            arr.len == tb.Array.len
            and self.nominallyIdentical(arr.child, tb.Array.child),
        .Pointer => |ptr|
            (
                ptr.size == tb.Pointer.size
                or ptr.size == .C
                or tb.Pointer.size == .C
            ) and self.nominallyIdentical(ptr.child, tb.Pointer.child),
        .Function => |f| blk: {
            const g = tb.Function;
            if (
                f.argTypes.len != g.argTypes.len
                or f.variadic != g.variadic
                or f.isComptime != g.isComptime
            ) break :blk false;

            for (f.argTypes, g.argTypes) |x, y| {
                if (!self.nominallyIdentical(x, y)) break :blk false;
            }

            break :blk self.nominallyIdentical(f.returnType, g.returnType);
        },
        .Integer => |int| int.size == tb.Integer.size and int.signed == tb.Integer.signed,
        else => true,
    };
}

/// Check if 'this' can be assigned to 'that'
pub fn suitable(self: *Typechecker, this: TypeID, that: TypeID) bool {
    self.assertCanCoerce(this, that) catch return false;
    return true;
}

/// Assert that 'that' can coerce to 'this'
pub fn assertCanCoerce(self: *Typechecker, this: TypeID, that: TypeID) Error!void {
    const thisType = self.typeTable.get(this);
    const thatType = self.typeTable.get(that);

    const thisAny = std.meta.activeTag(thisType) == .Any;
    const thatAny = std.meta.activeTag(thatType) == .Any;

    if (thisAny and thatAny) {
        return Error.InferenceError;
    }
    else if (thisAny or thatAny) {
        return;
    }

    return switch (thatType) {
        .Noreturn => { },
        .ComptimeInt => functional.throwIf(!self.isInt(this) and !self.isFloat(this), Error.TypeMismatch),
        .ComptimeFloat => functional.throwIf(!self.isFloat(this), Error.TypeMismatch),
        .Float => functional.throwIf(!self.isFloat(this), Error.TypeMismatch),
        .Integer => |itype| switch (thisType) {
            .Integer => |i2type| functional.throwIf(itype.size > i2type.size, Error.TypeMismatch),
            .Float => { },
            else => functional.throwIf(!self.isInt(this), Error.TypeMismatch),
        },
        .Pointer => |fromPtr| switch (thisType) {
            .Pointer => |toPtr| {
                if (fromPtr.size != toPtr.size) {
                    if (fromPtr.size != .C and toPtr.size != .C) {
                        return Error.SizeViolation;
                    }
                }

                if (self.nominallyIdentical(fromPtr.child, toPtr.child)) {
                    return;
                }

                if (self.mutable(toPtr.child) and !self.mutable(fromPtr.child)) {
                    return Error.MutabilityViolation;
                }

                const toMut = try self.registerType(self.makeMutable(self.typeTable.get(toPtr.child)));
                const fromMut = try self.registerType(self.makeMutable(self.typeTable.get(fromPtr.child)));

                if (self.nominallyIdentical(toMut, fromMut)) {
                    return;
                }

                return Error.TypeMismatch;
            },
            else => return Error.TypeMismatch,
        },
        else => switch (thisType) {
            .Noreturn => { },
            .ComptimeInt, .Integer => functional.throwIf(!self.isInt(that) and !self.isFloat(that), Error.TypeMismatch),
            .ComptimeFloat, .Float => functional.throwIf(!self.isFloat(that) and !self.isInt(that), Error.TypeMismatch),
            .Struct, .Union, .Enum => {
                try functional.throwIf(std.meta.activeTag(thisType) != std.meta.activeTag(thatType), Error.TypeMismatch);
                try functional.throwIf(!self.nominallyIdentical(this, that), Error.TypeMismatch);
            },
            .Function => |f1| {
                try functional.throwIf(std.meta.activeTag(thisType) != std.meta.activeTag(thatType), Error.TypeMismatch);
                try functional.throwIf(!std.mem.eql(u32, f1.argTypes, thatType.Function.argTypes), Error.TypeMismatch);
                try functional.throwIf(f1.returnType != thatType.Function.returnType, Error.TypeMismatch);
            },
            .Array => {
                try functional.throwIf(std.meta.activeTag(thatType) != .Array, Error.TypeMismatch);
                try functional.throwIf(!self.nominallyIdentical(this, that), Error.TypeMismatch);
                try functional.throwIf(thisType.Array.isCStyle != thatType.Array.isCStyle, Error.TypeMismatch);
            },
            else => try functional.throwIf(!self.nominallyIdentical(this, that), Error.TypeMismatch),
            // else => functional.throwIf(std.meta.activeTag(thisType) != std.meta.activeTag(thatType), Error.TypeMismatch),
        },
    };
}

pub fn assertComparable(self: *const Typechecker, this: TypeID, that: TypeID) Error!void {
    const thisType = self.typeTable.get(this);
    const thatType = self.typeTable.get(that);

    if (thisType == .Type and thatType == .Type) {
        return;
    }

    if (thisType.isZeroBit() or thatType.isZeroBit()) {
        return Error.OperationOnZeroBitSize;
    }

    if (self.isInt(this) and self.isInt(that)) {
        return;
    }

    if (self.isFloat(this) and self.isFloat(that)) {
        return;
    }

    try switch (thisType) {
        .Enum => |thisEnm| switch (thatType) {
            .Enum => |thatEnm|
                if (thisEnm.name == thatEnm.name) { }
                else Error.ComparisonOnIncompatibleTypes,
            else => Error.ComparisonOnIncompatibleTypes,
        },
        .Bool, .Type => functional.throwIf(std.meta.activeTag(thatType) != std.meta.activeTag(thisType), Error.ComparisonOnIncompatibleTypes),
        .EnumLiteral => { }, // @Maybe TODO: do not allow this
        .Pointer => |ptr| functional.throwIf(ptr.size == .Slice, Error.ComparisonOnNonComparableType),
        else => Error.ComparisonOnNonComparableType,
    };
}

pub fn comparable(self: *const Typechecker, this: TypeID, that: TypeID) bool {
    self.assertComparable(this, that) catch return false;
    return true;
}

pub fn isSigned(self: *const Typechecker, maybeSigned: TypeID) bool {
    return
        if (self.isFloat(maybeSigned)) true
        else if (self.isInt(maybeSigned)) switch (self.typeTable.get(maybeSigned)) {
            .CUShort, .CULong, .CUInt, .CUChar, .CSize => false,
            .CShort, .CLong, .CInt, .CChar, .ComptimeInt => true,
            .Integer => |int| int.signed,
            else => false,
        }
        else false;
}

pub fn isInt(self: *const Typechecker, maybeInt: TypeID) bool {
    return switch (self.typeTable.get(maybeInt)) {
        .ComptimeInt, .Integer, .CUChar, .CChar, .CInt, .CUInt, .CULong, .CLong, .CShort, .CUShort, .CSize => true,
        else => false,
    };
}

pub fn isFloat(self: *const Typechecker, maybeFloat: TypeID) bool {
    return switch (self.typeTable.get(maybeFloat)) {
        .ComptimeFloat, .Float => true,
        else => false,
    };
}

pub fn isCPtr(self: *const Typechecker, maybeCPtr: TypeID) bool {
    return switch (self.typeTable.get(maybeCPtr)) {
        .Pointer => |ptr| switch (ptr.size) {
            .C => true,
            else => false,
        },
        else => false,
    };
}

pub fn isCStr(self: *const Typechecker, maybeCStr: TypeID) bool {
    const info = self.typeTable.get(maybeCStr);

    return switch (info) {
        .Pointer => |ptr| switch (ptr.size) {
            .C => self.typeTable.get(ptr.child) == .CChar,
            else => false,
        },
        else => false,
    };
}

pub fn assignable(self: *const Typechecker, this: TypeID, that: TypeID) bool {
    return
        if (!self.mutable(this)) false
        else self.suitable(this, that);
}

pub fn switchable(self: *const Typechecker, this: TypeID) bool {
    return self.maybeSwitchable(this) != null;
}

pub fn maybeSwitchable(self: *const Typechecker, this: TypeID) ?TypeInfo {
    const info = self.typeTable.get(this);
    return switch (info) {
        .Enum => info,
        .Union => |uni| if (uni.isTagged) info else null,
        else => null,
    };
}

/// Assumes Typechecker.suitable has already been called for 'this' and 'that'
/// Checks which of 'this' or 'that' is more suitable in general.
pub fn coerce(self: *Typechecker, this: TypeID, that: TypeID) Error!TypeID {
    self.assertCanCoerce(this, that) catch |err| {
        self.report("Failed to infer type, '{s}' can't coerce to '{s}'.", .{
            try self.typeName(self.arena.allocator(), that),
            try self.typeName(self.arena.allocator(), this),
        });
        return err;
    };

    const thisType = self.typeTable.get(this);
    const thatType = self.typeTable.get(that);

    if (thisType == .Any and thatType == .Any) {
        self.report("Failed to infer type in unknown context ('any' and 'any').", .{});
        return Error.InferenceError;
    }
    else if (thisType == .Any) {
        if (thisType.Any) {
            return self.registerType(self.makeMutable(thatType));
        }
        else return that;
    }
    else if (thatType == .Any) {
        return this;
    }

    return switch (thatType) {
        .Noreturn => that,
        .ComptimeInt =>
            if (self.isFloat(that)) that
            else this,
        .ComptimeFloat =>
            if (self.isInt(that)) that
            else this,
        .Pointer => this,
        else => switch (thisType) {
            .Integer => switch (thatType) {
                .Integer =>
                    if (thatType.Integer.size > thisType.Integer.size) that
                    else this,
                else => this,
            },
            .Noreturn => that,
            else => this,
        },
    };
}

pub fn expectType(self: *Typechecker, exprPtr: defines.ExpressionPtr) Error!TypeID {
    return
        if (self.folder.expectType(exprPtr)) |val| self.folder.getValue(val).Type 
        else |err| err;
}

pub fn mutable(self: *const Typechecker, typeID: TypeID) bool {
    return self.typeTable.get(typeID).isMutable();
}

pub fn canBeMutable(self: *const Typechecker, typeID: TypeID) bool {
    return switch (self.typeTable.get(typeID)) {
        .Type, .ComptimeFloat, .EnumLiteral, .ComptimeInt,
        .Noreturn => false,
        .Void => true,
        else => !self.mutable(typeID),
    };
}

pub fn getMutable(self: *Typechecker, id: TypeID) Error!TypeID {
    const immut = self.typeTable.get(id);
    const mut = self.makeMutable(immut);
    return self.registerType(mut);
}

pub fn makeMutable(_: *const Typechecker, info: TypeInfo) TypeInfo {
    return switch (info) {
        .Any => .{ .Any = true },
        .Bool => .{ .Bool = true },
        .Float => |flt| .{ .Float = .{ .mutable = true, .size = flt.size } },
        .Struct => |str| .{
            .Struct = .{
                .mutable = true,
                .name = str.name,
                .fields = str.fields,
                .definitions = str.definitions,
                .scope = str.scope,
                .expr = str.expr,
                .isTuple = str.isTuple,
                .source = str.source,
            },
        },
        .Union => |uni| .{
            .Union = .{
                .mutable = true,
                .isTagged = uni.isTagged,
                .tag = uni.tag,
                .name = uni.name,
                .fields = uni.fields,
                .definitions = uni.definitions,
                .scope = uni.scope,
                .expr = uni.expr,
                .source = uni.source,
            },
        },
        .Enum => |enm| .{
            .Enum = .{
                .mutable = true,
                .name = enm.name,
                .fields = enm.fields,
                .definitions = enm.definitions,
                .scope = enm.scope,
                .expr = enm.expr,
                .source = enm.source,
            },
        },
        .Pointer => |ptr| .{
            .Pointer = .{
                .mutable = true,
                .child = ptr.child,
                .size = ptr.size,
            }
        },
        .Array => |arr| .{
            .Array = .{
                .mutable = true,
                .child = arr.child,
                .len = arr.len,
                .isCStyle = arr.isCStyle,
            },
        },
        .Function => |func| .{
            .Function = .{
                .mutable = true,
                .isComptime = func.isComptime,
                .argTypes = func.argTypes,
                .returnType = func.returnType,
                .variadic = func.variadic,
            },
        },
        .Integer => |int| .{
            .Integer = .{
                .mutable = true,
                .size = int.size,
                .signed = int.signed,
            },
        },
        .ComptimeFloat => .{ .Float = .{ .mutable = true, .size = 64 } },
        .ComptimeInt => .{
            .Integer = .{
                .mutable = true,
                .size = 32,
                .signed = true,
            },
        },
        .CInt => .{ .CInt = true },
        .CUInt => .{ .CUInt = true },
        .CChar => .{ .CChar = true },
        .CUChar => .{ .CUChar = true },
        .CLong => .{ .CLong = true },
        .CULong => .{ .CULong = true },
        .CShort => .{ .CShort = true },
        .CUShort => .{ .CUShort = true },
        .CSize => .{ .CSize = true },
        .Void => .{ .Void = true },
        else => unreachable,
    };
}

/// Assumes 'of' is an array type.
pub fn sliceOf(self: *Typechecker, of: TypeID) Error!u32 {
    const info = self.typeTable.get(of);
    return switch (info) {
        .Array => |arr| self.registerType(.{
            .Pointer = .{
                .mutable = arr.mutable,
                .size = .Slice,
                .child = arr.child,
            },
        }),

        .Pointer => |ptr| self.registerType(.{
            .Pointer = .{
                .mutable = ptr.mutable,
                .size = .Slice,
                .child = ptr.child,
            },
        }),

        else => common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

/// In bits
pub fn sizeOf(self: *Typechecker, of: TypeID) Error!u32 {
    return ret: switch (self.typeTable.get(of)) {
        .CSize => @bitSizeOf(usize),
        .CUShort, .CShort => @bitSizeOf(c_ushort),
        .CULong, .CLong => @bitSizeOf(c_ulong),
        .CChar, .CUChar => @bitSizeOf(c_char),
        .CInt, .CUInt => @bitSizeOf(c_uint),
        .Pointer => |ptr| switch (ptr.size) {
            .Slice => @bitSizeOf(*void) + @bitSizeOf(u32) + @abs(@bitSizeOf(*void) - @bitSizeOf(u32)),
            .Single, .C => @bitSizeOf(*void),
        },
        .Function => @bitSizeOf(@TypeOf(&sizeOf)),
        .Enum => @bitSizeOf(u32),
        .Float => |flt| flt.size,
        .ComptimeFloat => @bitSizeOf(f64),
        .Integer => |int| int.size,
        .Bool => @bitSizeOf(c_char),
        .Void, .Noreturn, .EnumLiteral, .Type, .Any => 0,
        .Array => |arr| arr.len * try self.sizeOf(arr.child),
        .ComptimeInt => @bitSizeOf(i64),
        .Struct => |str| {
            {
                const prevs = self.currentFile;
                self.currentFile = str.source;
                defer self.currentFile = prevs;

                const prevt = self.lastToken;
                self.lastToken = 1;
                defer self.lastToken = prevt;

                if (!str.isTuple and str.expr != 0) {
                    if (self.metadataIndex(str.expr, "@opaque")) |index| {
                        const meta = self.getMetadata(str.expr).?;

                        if (index + 1 >= meta.len) {
                            self.report("Expected size specifier after '@opaque' mark.", .{});
                            return Error.MissingAlignment;
                        }

                        switch (self.folder.getValue(meta[index + 1])) {
                            .Int => |size| return @intCast(size * @bitSizeOf(u8)),
                            else => {
                                self.report("Expected an integer value as size.", .{});
                                return Error.TypeMismatch;
                            }
                        }
                    }
                }
            }

            var size: u32 = 0;
            var max_align: u32 = 8;
            for (str.fields) |field| {
                const fieldSize = try self.sizeOf(field.valueType);
                const fieldAlign = try self.alignOf(field.valueType) * 8;
                size = (size + fieldAlign - 1) & ~(fieldAlign - 1);
                size += fieldSize;
                max_align = @max(max_align, fieldAlign);
            }
            size = (size + max_align - 1) & ~(max_align - 1);
            break :ret size;
        },
        .Union => |uni| {
            var max_size: u32 = 0;
            var max_align: u32 = 8;

            const payloadFields = if (uni.isTagged) uni.fields[1..] else uni.fields;
            for (payloadFields) |field| {
                const fieldSize = try self.sizeOf(field.valueType);
                const fieldAlign = try self.alignOf(field.valueType) * 8;
                max_size = @max(max_size, (fieldSize + fieldAlign - 1) & ~(fieldAlign - 1));
                max_align = @max(max_align, fieldAlign);
            }
            if (uni.isTagged) {
                const tagSize: u32 = @bitSizeOf(u32);
                const tagAlign: u32 = @alignOf(u32) * 8;
                max_align = @max(max_align, tagAlign);
                const payload_offset = (tagSize + max_align - 1) & ~(max_align - 1);
                const total = payload_offset + max_size;
                break :ret (total + max_align - 1) & ~(max_align - 1);
            } else {
                break :ret (max_size + max_align - 1) & ~(max_align - 1);
            }
        },
    };
}

pub fn alignOf(self: *Typechecker, of: TypeID) Error!u32 {
    return switch (self.typeTable.get(of)) {
        .CSize => @alignOf(usize),
        .CUShort, .CShort => @alignOf(c_ushort),
        .CULong, .CLong => @alignOf(c_ulong),
        .CChar, .CUChar => @alignOf(c_char),
        .CInt, .CUInt => @alignOf(c_uint),
        .Pointer => @alignOf(*void),
        .Function => @alignOf(@TypeOf(&alignOf)),
        .Enum => @alignOf(u32),
        .Float => |flt| flt.size / 8,
        .ComptimeFloat => @alignOf(f64),
        .Integer => |int| int.size / 8, // assuming int.size is in bits
        .Bool => @alignOf(bool),
        .Void, .Noreturn, .EnumLiteral, .Type, .Any => 1,
        .Array => |arr| try self.alignOf(arr.child),
        .ComptimeInt => @alignOf(i64),
        .Struct => |str| {
            const prevs = self.currentFile;
            self.currentFile = str.source;
            defer self.currentFile = prevs;

            const prevt = self.lastToken;
            self.lastToken = 1;
            defer self.lastToken = prevt;

            if (!str.isTuple and str.expr != 0) {
                if (self.metadataIndex(str.expr, "@align")) |index| {
                    const meta = self.getMetadata(str.expr).?;

                    if (index + 1 >= meta.len) {
                        self.report("Expected an alignment after '@align' mark.", .{});
                        return Error.MissingAlignment;
                    }

                    switch (self.folder.getValue(meta[index + 1])) {
                        .Int => |alignment| {
                            const logalign = @log2(@as(f32, @floatFromInt(alignment)));

                            if (logalign - @as(@TypeOf(logalign), @floatFromInt(@as(u32, @intFromFloat(logalign)))) != 0) {
                                self.report("Alignment must be a power of two.", .{});
                                return Error.InvalidAlignment;
                            }

                            return @intCast(alignment);
                        },
                        else => {
                            self.report("Expected an integer value as alignment.", .{});
                            return Error.TypeMismatch;
                        }
                    }
                }
                else if (self.hasMetadata(str.expr, "@opaque")) {
                    self.report("Opaque type definition requires an explicit alignment. Use '@align' to specify the alignment.", .{});
                    return Error.MissingAlignment;
                }
            }

            var max_align: u32 = 1;
            for (str.fields) |field| {
                max_align = @max(max_align, try self.alignOf(field.valueType));
            }
            return max_align;
        },
        .Union => |uni| {
            var max_align: u32 = 1;
            for (uni.fields) |field| {
                max_align = @max(max_align, try self.alignOf(field.valueType));
            }
            if (uni.isTagged) max_align = @max(max_align, @alignOf(u32));
            return max_align;
        },
    };
}

pub fn tryGetDefinitionIndex(self: *Typechecker, from: TypeID, memberNamePtr: defines.StringPtr, shorthand: bool) Error!?defines.Offset {
    const baseName = self.builder.getInternedString(switch (self.typeTable.get(from)) {
        .Struct => |str| str.name,
        .Union => |uni| uni.name,
        .Enum => |enm| enm.name,
        else => {
            self.report("Definition index can only be used for structs, enums and unions. Received '{s}' instead.", .{
                try self.typeName(self.arena.allocator(), from),
            });
            return Error.IllegalSyntax;
        },
    });

    const isAnon =
        baseName[0] == '$'
        or std.mem.startsWith(u8, baseName, "__anon_");

    const member =
        if (isAnon) member: {
            const memberName = self.builder.getInternedString(memberNamePtr);
            const lastPtr = if (std.mem.lastIndexOfScalar(u8, memberName, ':')) |idx| idx + 1 else 0;
            break :member memberName[lastPtr..];
        }
        else if (shorthand) std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{
            baseName,
            self.builder.getInternedString(memberNamePtr),
        }) catch return Error.AllocatorFailure
        else self.builder.getInternedString(memberNamePtr);

    const decls = switch (self.typeTable.get(from)) {
        .Enum => |enm| enm.definitions,
        .Struct => |str| str.definitions,
        .Union => |uni| uni.definitions,
        else => {
            self.report("Definition index can only be used for structs, enums and unions. Received '{s}' instead.", .{
                try self.typeName(self.arena.allocator(), from),
            });
            return Error.IllegalSyntax;
        },
    };

    for (decls, 0..) |decl, index| {
        if (std.mem.eql(u8, self.builder.getInternedString(decl.name), member)) {
            return @intCast(index);
        }
    }

    return null;
}

pub fn definitionIndex(self: *Typechecker, from: TypeID, member: defines.StringPtr, shorthand: bool) Error!defines.Offset {
    if (try self.tryGetDefinitionIndex(from, member, shorthand)) |found| {
        return found;
    }

    self.report("Couldn't find definition '{s}' in type '{s}'.", .{
        self.builder.getInternedString(member),
        try self.typeName(self.arena.allocator(), from),
    });
    return Error.MissingDefinition;
}

pub fn tryGetFieldIndex(self: *Typechecker, from: TypeID, fieldNamePtr: defines.StringPtr) Error!?defines.Offset {
    const fieldName = self.builder.getInternedString(fieldNamePtr);
    const fields = switch (self.typeTable.get(from)) {
        .Struct => |str| fields: {
            const prevs = self.currentFile;
            self.currentFile = str.source;
            defer self.currentFile = prevs;

            const prevt = self.lastToken;
            self.lastToken = 1;
            defer self.lastToken = prevt;

            // @TODO Think about a better design
            //if (
            //    !str.isTuple
            //    and str.expr != 0
            //    and self.currentScope != str.scope
            //    and self.hasMetadata(str.expr, "@opaque")) {
            //    self.report("Attempt to access the fields of opaque type '{s}'.", .{
            //        self.builder.getInternedString(str.name),
            //    });
            //    return Error.FieldAccessOnOpaqueType;
            //}

            break :fields str.fields;
        },
        .Union => |uni| uni.fields,
        .Enum => |enm| blk: {
            for (enm.fields, 0..) |field, index| {
                if (std.mem.eql(u8, field.name, fieldName)) {
                    return @intCast(index);
                }
            }

            break :blk &.{};
        },
        else => {
            self.report("Given type '{s}' contains no fields.", .{
                try self.typeName(self.arena.allocator(), from),
            });
            return Error.FieldNotFound;
        },
    };

    for (fields, 0..) |field, index| {
        if (field.name == fieldNamePtr) {
            return @intCast(index);
        }
    }

    return null;
}

pub fn fieldIndex(self: *Typechecker, from: TypeID, fieldNamePtr: defines.StringPtr) Error!defines.Offset {
    if (try self.tryGetFieldIndex(from, fieldNamePtr)) |found| {
        return found;
    }

    self.report("Couldn't find field '{s}' in type '{s}'.", .{
        self.builder.getInternedString(fieldNamePtr),
        try self.typeName(self.arena.allocator(), from),
    });
    return Error.MissingField;
}

pub fn findType(self: *Typechecker, name: []const u8) ?TypeID {
    for (0..self.typeTable.len) |idx| {
        const tn = self.typeName(undefined, @intCast(idx))
            catch unreachable;
        if (std.mem.eql(u8, tn, name)) {
            return @intCast(idx);
        }
    }

    return null;
}


pub fn typeName(self: *Typechecker, allocator: Allocator, typeID: TypeID) Error![]const u8 {
    const aggregateName = struct {
        fn get(this: *Typechecker, alc: Allocator, tid: TypeID) Error![]const u8 {
            const prefix = if (this.mutable(tid)) "mut " else "";

            const name = switch (this.typeTable.get(tid)) {
                .Struct => |str| this.builder.getInternedString(str.name),
                .Union => |uni| this.builder.getInternedString(uni.name),
                .Enum => |enu| this.builder.getInternedString(enu.name),
                else => unreachable,
            };

            return std.fmt.allocPrint(alc, "{s}{s}", .{
                prefix,
                name,
            }) catch return Error.AllocatorFailure;
        }
    }.get;

    if (self.typenameMap.get(typeID)) |namePtr| {
        return self.builder.getInternedString(namePtr);
    }

    const res: []const u8 = switch (self.typeTable.get(typeID)) {
        .CUShort => "c_ushort",
        .CShort => "c_short",
        .CULong => "c_ulong",
        .CLong => "c_long",
        .CUInt => "c_uint",
        .CInt => "c_int",
        .CUChar => "c_uchar",
        .CChar => "c_char",
        .CSize => "c_size",

        .Pointer => |ptr| blk: {
            const child = try self.typeName(allocator, ptr.child);

            const mut = if (ptr.mutable) "mut " else "";
            const prefix = switch (ptr.size) {
                .Slice => "[]",
                .Single => "*",
                .C => "[@c]",
            };

            break :blk std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
                mut,
                prefix,
                child,
            }) catch return Error.AllocatorFailure;
        },

        .Array => |arr| blk: {
            const child = try self.typeName(allocator, arr.child);
            const prefix = if (arr.mutable) "mut " else "";

            if (arr.isCStyle) {
                break :blk std.fmt.allocPrint(allocator, "{s}c_array({d}, {s})", .{
                    prefix,
                    arr.len,
                    child,
                }) catch return Error.AllocatorFailure;
            }

            break :blk std.fmt.allocPrint(allocator, "{s}[{d}]{s}", .{
                prefix,
                arr.len,
                child,
            }) catch return Error.AllocatorFailure;
        },

        .Struct, .Union, .Enum => try aggregateName(self, allocator, typeID),

        .Function => |func| blk: {
            var name: []const u8 = if (func.mutable) "mut *fn (" else "*fn (";

            for (func.argTypes, 0..) |argType, index| {
                name = std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
                    name,
                    try self.typeName(allocator, argType),
                    if (index == func.argTypes.len - 1) "" else ", ",
                }) catch return Error.AllocatorFailure;
            }

            break :blk std.fmt.allocPrint(allocator, "{s}) -> {s}", .{
                name,
                if (func.isComptime)
                    "dependent"
                else
                    try self.typeName(allocator, func.returnType),
            }) catch return Error.AllocatorFailure;
        },

        .EnumLiteral => "enum_literal",
        .ComptimeFloat => "comptime_float",
        .ComptimeInt => "comptime_int",
        .Type => "type",
        .Any => "any",
        .Bool => "bool",
        .Float => |flt| blk: {
            const mut = if (flt.mutable) "mut " else "";

            break :blk std.fmt.allocPrint(allocator, "{s}f{d}", .{
                mut,
                flt.size,
            }) catch return Error.AllocatorFailure;
        },
        .Noreturn => "noreturn",
        .Void => "void",

        .Integer => |int| blk: {
            const mut = if (int.mutable) "mut " else "";
            const sign = if (int.signed) "i" else "u";
            const size = std.fmt.allocPrint(allocator, "{d}", .{
                int.size,
            }) catch return Error.AllocatorFailure;

            break :blk std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
                mut,
                sign,
                size,
            }) catch return Error.AllocatorFailure;
        },
    };

    const namePtr = try self.builder.internString(res);

    self.typenameMap.putNoClobber(
        allocator,
        typeID,
        namePtr,
    ) catch unreachable;

    return res;
}


pub fn determineExpected(maybeExpected: ?TypeID) ?TypeID {
    return
        if (maybeExpected) |expected|
            if (
                expected == (comptime Comptime.Folder.Builtin.Type("any"))
                or expected == (comptime Comptime.Folder.Builtin.Type("mut any"))
            ) null
            else expected
        else null;
}

pub fn setFlag(self: *Typechecker, comptime flag: Flags, bit: bool) bool {
    defer self.flags.setValue(Flags.flag(flag), bit);
    return self.flags.isSet(Flags.flag(flag));
}

pub fn getFlag(self: *Typechecker, comptime flag: Flags) bool {
    return self.flags.isSet(Flags.flag(flag));
}

fn clearFlags(self: *Typechecker) void {
    const complement = self.flags.complement();
    self.flags.toggleAll();
    self.flags = self.flags.xorWith(complement);
}

pub fn setMetadata(
    self: *Typechecker,
    element: defines.ExpressionPtr,
    metadata: []const Comptime.Value.Ptr,
) Error!void {
    return self.metadata.put(self.arena.allocator(), toKey(.{
        .file = self.currentFile,
        .expr = element,
    }, 0), metadata) catch Error.AllocatorFailure;
}

pub fn getMetadata(
    self: *const Typechecker,
    value: defines.ExpressionPtr,
) ?[]const Comptime.Value.Ptr{
    return self.metadata.get(toKey(.{
        .file = self.currentFile,
        .expr = value,
    }, 0));
}


pub fn metadataIndex(
    self: *const Typechecker,
    _value: defines.ExpressionPtr,
    _meta: []const u8,
) ?u32 {
    const ast = self.context.getAST(self.currentFile);

    const value = blk: {
        const expr = ast.expressions.get(_value);

        break :blk
            if (expr.type == .Mark) ast.extra[expr.value + 2]
            else _value;
    };

    return
        if (self.getMetadata(value)) |metadata| blk: {
            for (metadata, 0..) |meta, i| {
                const meval = self.folder.getValue(meta);

                switch (meval) {
                    .Enum => |enm|
                        if (
                            enm.Type == (comptime Comptime.Folder.Builtin.Type("__builtin_metadata"))
                            and enm.Value == Comptime.Folder.Builtin.Metadata(_meta)
                        ) break :blk @intCast(i),

                    else => { },
                }
            }

            break :blk null;
        }
        else null;
}

pub fn hasMetadata(
    self: *const Typechecker,
    _value: defines.ExpressionPtr,
    _meta: []const u8,
) bool {
    const ast = self.context.getAST(self.currentFile);

    const value = blk: {
        const expr = ast.expressions.get(_value);

        break :blk
            if (expr.type == .Mark) ast.extra[expr.value + 2]
            else _value;
    };

    return
        if (self.getMetadata(value)) |metadata| blk: {
            for (metadata) |meta| {
                const meval = self.folder.getValue(meta);

                switch (meval) {
                    .Enum => |enm|
                        if (
                            enm.Type == (comptime Comptime.Folder.Builtin.Type("__builtin_metadata"))
                            and enm.Value == Comptime.Folder.Builtin.Metadata(_meta)
                        ) break :blk true,

                    else => { },
                }
            }

            break :blk false;
        }
        else false;
}

fn declareCapture(self: *Typechecker, declPtr: defines.DeclPtr, ty: TypeID) Error!TypeID {
    if (self.declCache.getPtr(declPtr)) |entry| {
        if (entry.status == .NotChecked) {
            entry.result = comptime Comptime.Folder.Builtin.Type("__incomplete");
        }
    }

    return self.typecheckDecl(declPtr, ty);
}

fn unwrapMark(self: *Typechecker, exprPtr: defines.ExpressionPtr) defines.ExpressionPtr {
    const ast = self.context.getAST(self.currentFile);
    var e = exprPtr;
    while (ast.expressions.items(.type)[e] == .Mark) {
        e = ast.extra[ast.expressions.items(.value)[e] + 2];
    }
    return e;
}

