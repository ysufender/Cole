// @TODO: Garbage collecting or something similar
// @Note maybe not

const std = @import("std");
const common = @import("../../core/common.zig");
const defines = @import("../../core/defines.zig");
const collections = @import("../../util/collections.zig");
const escape = @import("../../util/escape.zig");
const types = @import("../type.zig");
const backend = @import("../../codegen/backend.zig");

const assert = std.debug.assert;
const toKey = Resolver.toKey;

const Lexer = @import("../../lexer/lexer.zig");
const Parser = @import("../../parser/parser.zig");
const Typechecker = @import("../typechecker.zig");
const Resolver = @import("../resolver.zig");
const Executer = @import("executer.zig");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Error = common.CompilerError;
const TypeID = types.TypeID;
const TypeInfo = types.TypeInfo;
const JIR = @import("../../codegen/c/jir.zig");
const Comptime = @import("../comptime.zig");

const FlagMap = std.bit_set.IntegerBitSet(8);

pub const FolderCacheKey = u128;

pub const FolderCacheValue = union(enum) {
    Ok: Comptime.Value.Ptr,
    Err: Error,
};

const Cache = collections.HashMap(FolderCacheKey, FolderCacheValue);

const DeclCache = collections.HashMap(u64, Comptime.Value.Ptr);
const Memory = std.ArrayList(Comptime.Value);

pub const BuiltinEntry = struct {
    name: []const u8,
    info: TypeID,
};
pub const BuiltinList = std.ArrayList(BuiltinEntry);

pub const Flags = enum(u3) {
    ComptimeBanned = 0,
    LValue = 1,
    InComptimeCall = 2,
    Volatile = 3,
    StaticPass = 4,

    pub fn flag(flagToGet: Flags) u3 {
        return @intFromEnum(flagToGet);
    }
};

const Folder = @This();

currentInstantiation: ?defines.ScopePtr = null,
scopeTypes: std.AutoHashMapUnmanaged(defines.ScopePtr, TypeID) = .empty,
captures: std.AutoHashMapUnmanaged(defines.ScopePtr, Executer.Scope.Variables) = .empty,
discoveringScope: ?defines.ScopePtr = null,
directFieldType: ?defines.ExpressionPtr = null,

cache: Cache,
declCache: DeclCache,

typechecker: *Typechecker,

arena: Arena,

flags: FlagMap,

memory: Memory,

rng: std.Random.DefaultPrng,

pub fn init(typechecker: *Typechecker, gpa: Allocator) Error!Folder {
    var arena = Arena.init(gpa);
    const allocator = arena.allocator();

    var cache = Cache.empty;
    cache.ensureTotalCapacity(allocator, typechecker.symbols.resolutionMap.count()) catch return Error.AllocatorFailure;

    var declCache = DeclCache.empty;
    declCache.ensureTotalCapacity(allocator, typechecker.symbols.resolutionMap.count()) catch return Error.AllocatorFailure;

    var memory = Memory.initCapacity(allocator, 512) catch return Error.AllocatorFailure;
    memory.appendAssumeCapacity(.{ .Type = Builtin.Type("any") });
    memory.appendAssumeCapacity(.{ .Type = Builtin.Type("__incomplete") });
    memory.appendAssumeCapacity(.{ .Void = { } });

    return .{
        .typechecker = typechecker,
        .cache = cache,
        .declCache = declCache,
        .memory = memory,
        .flags = FlagMap.empty,
        .rng = std.Random.DefaultPrng.init(5315),
        .arena = arena,
    };
}

pub fn attemptEval(self: *Folder, exprPtr: defines.ExpressionPtr, maybeExpected: ?TypeID) ?Comptime.Value.Ptr {
    if (self.typechecker.context.settings.hasFlag("--no-comptime")) {
        return null;
    }

    const prev = self.typechecker.setFlag(.AttemptingEval, true);
    defer _ = self.typechecker.setFlag(.AttemptingEval, prev);
    const cacheable = !(self.getFlag(.Volatile) or self.getFlag(.StaticPass));

    const key = self.prepareKey(self.typechecker.currentFile, exprPtr, self.instKey(), false);

    if (cacheable) if (self.cache.get(key)) |cached| switch (cached) {
        .Err => return null,
        .Ok => {},
    };

    return self.eval(exprPtr, maybeExpected) catch |err| {
        if (cacheable and !self.getFlag(.Volatile) and err != Error.EarlyEval and !self.cache.contains(key)) {
            self.cache.put(self.arena.allocator(), key, .{ .Err = err }) catch {};
        }

        return null;
    };
}

pub fn eval(self: *Folder, exprPtr: defines.ExpressionPtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    const typechecker = self.typechecker;
    const file = typechecker.currentFile;

    const key = self.prepareKey(file, exprPtr, self.instKey(), false);

    const ast = typechecker.context.getAST(file);
    const expr = ast.expressions.get(exprPtr);

    const prevv = self.setFlag(.Volatile, false);
    defer _ = self.setFlag(.Volatile, prevv or self.getFlag(.Volatile));

    const prevcb = self.setFlag(
        .ComptimeBanned,
        expr.type != .Literal
        and (
            self.getFlag(.ComptimeBanned)
        )
    );
    defer _ = self.setFlag(.ComptimeBanned, prevcb);

    if (self.getFlag(.ComptimeBanned) ) {
        self.report("Comptime execution is not possible in this context.", .{});
        return Error.ComptimeNotPossible;
    }

    if (self.cache.get(key)) |cached| {
        switch (cached) {
            .Ok => |val| return val,
            .Err => {},
        }
    }

    const addr = switch (expr.type) {
        .Identifier => addr: {
            self.typechecker.lastToken = expr.value;

            break :addr
                if (expr.value == 0) @intFromEnum(Comptime.Value.Implicit.Type.Any)
                else if (typechecker.symbols.tryGetDecl(.{ .file = file, .expr = exprPtr })) |decl|
                    try self.evalDecl(self.typechecker.instanceDecl(decl), maybeExpected)
                else {
                    self.report("Unable to resolve identifier '{s}'.", .{
                        self.typechecker.context
                            .getTokens(self.typechecker.currentFile)
                            .get(expr.value)
                            .lexeme(self.typechecker.context, self.typechecker.currentFile)
                    });
                    return Error.MissingIdentifier;
                };
        },
        .Call => try self.evalCall(expr.value, maybeExpected, exprPtr),
        .Indexing => try self.evalIndexing(expr.value),
        .Scoping => try self.evalScoping(exprPtr),
        .ExpressionList => try self.evalExpressionList(expr.value, maybeExpected),
        .Literal => try self.evalLiteral(expr.value, maybeExpected),

        .PointerType => try self.evalPtrType(.Single, expr.value),
        .SliceType => try self.evalPtrType(.Slice, expr.value),
        .CPointerType => try self.evalPtrType(.C, expr.value),
        .MutableType => try self.evalMutType(expr.value),
        .ArrayType => try self.evalArrType(expr.value),
        .FunctionType => try self.evalFuncType(exprPtr, expr.value),
        .EnumDefinition => try self.evalEnumType(exprPtr),
        .StructDefinition => try self.evalStructType(exprPtr),
        .UnionDefinition => try self.evalUnionType(exprPtr),
        .TupleDefinition => try self.evalTuple(expr.value),

        .Conditional => try self.evalIfExpression(expr.value, maybeExpected),
        .Switch => try self.evalSwitchExpression(expr.value, maybeExpected),

        .Unary => try self.evalUnary(expr.value, maybeExpected),
        .Binary => try self.evalBinary(expr.value, maybeExpected),

        .Slicing => try self.evalSlicing(expr.value),

        .Mark => try self.evalMark(exprPtr, expr.value, maybeExpected),

        .Dot => try self.evalDot(expr.value, exprPtr),
        
        .FunctionDefinition => try self.evalFunction(exprPtr, expr.value),

        // @Note should be handled with the statements.
        .Assignment => try self.typechecker.executer.executeAssignment(expr.value),
    };

    if (
        self.typechecker.hasMetadata(exprPtr, "@comptime")
        and self.memory.items[addr] != .Function
    ) {
        self.report("Redundant comptime marking in already comptime scope.", .{});
        return Error.RedundantMark;
    }

    try self.cacheValue(key, addr);

    return addr;
}

fn evalFunction(self: *Folder, exprPtr: defines.ExpressionPtr, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const paramsRange = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    const argTypes = self.typechecker.arena.allocator().alloc(TypeID, paramsRange.len())
        catch return Error.AllocatorFailure;
    const argNames = self.typechecker.arena.allocator().alloc(defines.StringPtr, paramsRange.len())
        catch return Error.AllocatorFailure;
    const defaults = self.typechecker.arena.allocator().alloc(?Comptime.Value.Ptr, paramsRange.len())
        catch return Error.AllocatorFailure;

    const returnTypeExpr = ast.extra[extraPtr + 2];
    const bodyPtr = ast.extra[extraPtr + 3];

    var isComptime = self.typechecker.hasMetadata(exprPtr, "@comptime");

    const oldScope = self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = exprPtr,
    }, 0)).?;

    const scope = self.typechecker.symbols.scopes.addOne(self.typechecker.arena.allocator())
        catch return Error.AllocatorFailure;
    self.typechecker.symbols.scopes.set(scope, self.typechecker.symbols.scopes.get(oldScope));

    const prev = self.typechecker.currentScope;
    self.typechecker.currentScope = scope;
    defer self.typechecker.currentScope = prev;

    for (paramsRange.start..paramsRange.end) |paramPtrPtr| {
        const param = ast.signatures.get(ast.extra[paramPtrPtr]);
        const argType = Typechecker.determineExpected(
            self.getValue(try self.expectType(param.type)).Type
        ) orelse res: {
            isComptime = true;
            break :res Builtin.Type("any");
        };

        argTypes[paramPtrPtr - paramsRange.start] = argType;

        defaults[paramPtrPtr - paramsRange.start] =
            if (param.default == 0) null
            else try self.eval(param.default, argType);

        const name = tokens.get(param.name).lexeme(self.typechecker.context, self.typechecker.currentFile);
        argNames[paramPtrPtr - paramsRange.start] = try self.typechecker.builder.internString(name);

        if (self.typechecker.typeTable.get(argType).isComptime(&self.typechecker.typeTable.slice())) {
            isComptime = true;
        }

        if (self.typechecker.typeTable.get(argType).isZeroBit() and !isComptime) {
            self.report("Zero bit-sized parameter '{s}' is not allowed.", .{
                name
            });
            return Error.OperationOnZeroBitSize;
        }

        const declPtr = self.typechecker.symbols.lookup.get(.{
            .name = name,
            .scope = oldScope,
        }).?;
        const decl = self.typechecker.symbols.getDecl(declPtr);

        const newDecl = self.typechecker.symbols.declarations.addOne(self.typechecker.arena.allocator())
            catch return Error.AllocatorFailure;

        self.typechecker.lastToken = decl.token;

        self.typechecker.symbols.declarations.set(newDecl, .{
            .scope = scope,
            .name = try self.typechecker.builder.internString(name),
            .kind = decl.kind,
            .node = decl.node,
            .public = decl.public,
            .token = decl.token,
            .topLevel = decl.topLevel,
            .type = decl.type,
            .parent = decl.parent,
        });

        self.typechecker.symbols.lookup.put(self.typechecker.arena.allocator(), .{
            .scope = scope,
            .name = name
        }, newDecl) catch return Error.AllocatorFailure;
    }

    const returnType =
        if (isComptime) returnTypeExpr
        else blk: {
            const inner = self.typechecker.currentScope;
            self.typechecker.currentScope = prev;
            defer self.typechecker.currentScope = inner;

            break :blk Typechecker.determineExpected(
                self.getValue(try self.expectType(returnTypeExpr)).Type
            ) orelse {
                isComptime = true;
                break :blk returnTypeExpr;
            };
        };

    if (!isComptime and self.typechecker.typeTable.get(returnType).isComptime(&self.typechecker.typeTable.slice())) {
        isComptime = true;
    }

    const lret = self.typechecker.lowerer.lastReturnType;
    defer self.typechecker.lowerer.lastReturnType = lret;
    if (!isComptime) {
        self.typechecker.lowerer.lastReturnType = returnType;
    }

    if (
        self.typechecker.hasMetadata(exprPtr, "@variadic")
        and !self.typechecker.hasMetadata(exprPtr, "@extern")
    ) {
        self.report("Variadic arguments are only accepted for external functions.", .{});
        return Error.NonExternVariadicFunction;
    }

    if (
        self.typechecker.hasMetadata(exprPtr, "@variadic")
        and argTypes.len == 0
    ) {
        self.report("ISO C does not allow variadic arguments without a named parameter.", .{});
        return Error.UnnamedVariadic;
    }

    const functionType = try self.typechecker.registerType(.{
        .Function = .{
            .mutable = false,
            .isComptime = isComptime,
            .argTypes = argTypes,
            .returnType = returnType,
            .variadic = self.typechecker.hasMetadata(exprPtr, "@variadic"),
        },
    });

    if (isComptime) {
        if (self.typechecker.hasMetadata(exprPtr, "@extern")) {
            self.report("Attempt to mark a comptime function as extern.", .{});
            return Error.ExternComptime;
        }
    }

    const functionDef = JIR.Function{
        .signature = functionType,
        .body = bodyPtr,
        .name = try self.generateRandomName(.Function),
        .args = argNames,
        .source = self.typechecker.currentFile,
        .scope = scope,
        .expr = exprPtr,
        .defaults = defaults,
    };

    if (self.getFlag(.InComptimeCall)) try self.captureLocals(scope);

    return self.appendValue(.{
        .Function = functionDef,
    });
}

pub fn determineComptimeReturnTypeDirect(
    self: *Folder,
    returnExpr: defines.ExpressionPtr,
    func: JIR.Function,
    args: []const Comptime.Value.Ptr,
) Error!TypeID {
    var arguments: [64]Comptime.Value = undefined;

    const prev = self.setFlag(.ComptimeBanned, false);
    defer _ = self.setFlag(.ComptimeBanned, prev);

    const prevc = self.setFlag(.InComptimeCall, true);
    defer _ = self.setFlag(.InComptimeCall, prevc);

    const prevv = self.setFlag(.Volatile, true);
    defer _ = self.setFlag(.Volatile, prevv);

    try self.typechecker.executer.stack.push(.{
        .body = &.{},
        .data = .{ .block = {} },
        .kind = .Block,
        .pc = 0,
        .variables = .empty,
    });
    defer _ = self.typechecker.executer.stack.pop();

    for (func.args, 0..) |arg, i| {
        self.typechecker.executer.stack.peek().variables.putNoClobber(
            self.typechecker.executer.arena.allocator(),
            arg,
            args[i],
        ) catch return Error.AllocatorFailure;
        arguments[i] = self.getValue(args[i]);
    }

    const prevs = self.typechecker.currentFile;
    self.typechecker.currentFile = func.source;
    defer self.typechecker.currentFile = prevs;

    const prevt = self.typechecker.lastToken;
    self.typechecker.lastToken = 1;
    defer self.typechecker.lastToken = prevt;

    const prevsc = self.typechecker.currentScope;
    self.typechecker.currentScope = func.scope;
    defer self.typechecker.currentScope = prevsc;

    const prevInst = self.currentInstantiation;
    self.currentInstantiation =
        if (self.captures.contains(func.scope)) func.scope
        else null;
    defer self.currentInstantiation = prevInst;

    const key = Comptime.Executer.ExecutionKey{
        .function =
            if (self.typechecker.folder.captures.contains(func.scope)) func.scope
            else (@as(u64, 1) << 63) | (@as(u64, func.source) << 32) | func.expr,
        .args = arguments[0..args.len],
    };

    const prevk = self.typechecker.executer.lastKey;
    self.typechecker.executer.lastKey = Comptime.Executer.KeyContext.hash(undefined, key);
    defer self.typechecker.executer.lastKey = prevk;

    return self.getValue(try self.expectType(returnExpr)).Type;
}

pub fn determineComptimeReturnType(
    self: *Folder,
    returnExpr: defines.ExpressionPtr,
    functionExpr: defines.ExpressionPtr,
    args: []const defines.ExpressionPtr,
    argTypes: []const TypeID,
) Error!TypeID {
    var arguments: [64]Comptime.Value = undefined;

    const prev = self.setFlag(.ComptimeBanned, false);
    defer _ = self.setFlag(.ComptimeBanned, prev);

    const prevc = self.setFlag(.InComptimeCall, true);
    defer _ = self.setFlag(.InComptimeCall, prevc);

    const prevv = self.setFlag(.Volatile, true);
    defer _ = self.setFlag(.Volatile, prevv);

    const func = self.getValue(try self.eval(functionExpr, null)).Function;

    try self.typechecker.executer.stack.push(.{
        .body = &.{},
        .data = .{ .block = {} },
        .kind = .Block,
        .pc = 0,
        .variables = .empty,
    });
    defer _ = self.typechecker.executer.stack.pop();
    var top = self.typechecker.executer.stack.peek();

    for (func.args, 0..) |arg, i| {
        const v = try self.eval(args[i], argTypes[i]);
        top.variables.putNoClobber(
            self.typechecker.executer.arena.allocator(),
            arg,
            v,
        ) catch return Error.AllocatorFailure;
        arguments[i] = self.getValue(v);
    }

    const prevs = self.typechecker.currentFile;
    self.typechecker.currentFile = func.source;
    defer self.typechecker.currentFile = prevs;

    const prevt = self.typechecker.lastToken;
    self.typechecker.lastToken = 1;
    defer self.typechecker.lastToken = prevt;

    const prevsc = self.typechecker.currentScope;
    self.typechecker.currentScope = func.scope;
    defer self.typechecker.currentScope = prevsc;

    const prevInst = self.currentInstantiation;
    self.currentInstantiation =
        if (self.captures.contains(func.scope)) func.scope
        else null;
    defer self.currentInstantiation = prevInst;

    const key = Comptime.Executer.ExecutionKey{
        .function =
            if (self.typechecker.folder.captures.contains(func.scope)) func.scope
            else (@as(u64, 1) << 63) | (@as(u64, func.source) << 32) | func.expr,
        .args = arguments[0..args.len],
    };

    const prevk = self.typechecker.executer.lastKey;
    self.typechecker.executer.lastKey = Comptime.Executer.KeyContext.hash(undefined, key);
    defer self.typechecker.executer.lastKey = prevk;

    return self.getValue(try self.expectType(returnExpr)).Type;
}

fn evalFieldAccess(self: *Folder, resType: TypeID, on: Comptime.Value.Ptr, name: []const u8) Error!Comptime.Value.Ptr {
    if (std.mem.eql(u8, name, "&")) {
        if (self.getFlag(.InComptimeCall)) {
            return self.appendValue(.{
                .Pointer = .{
                    .Type = resType,
                    .To = on,
                },
            });
        }
        else {
            self.report("Attempt to create pointers in compile-time scope.", .{});
            return Error.ExistentialDilemma;
        }
    }
    else if (std.mem.eql(u8, name, "*")) {
        if (self.getFlag(.InComptimeCall)) {
            return switch (self.getValue(on)) {
                .Pointer => |ptr| ptr.To,
                .Undefined => {
                    self.report("Attempt to dereference an undefined pointer at comptime.", .{});
                    return Error.UseOfUndefinedValue;
                },
                else => common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            };
        }
        else {
            self.report("Attempt to dereference pointers in compile-time scope.", .{});
            return Error.ExistentialDilemma;
        }
    }

    var object = self.getValue(on);
    const member = name;

    switch (object) {
        .Pointer => |ptr|
            if (self.getFlag(.InComptimeCall)) { object = self.getValue(ptr.To); }
            else {
                self.report("Attempt to use pointers in compile-time scope.", .{});
                return Error.ExistentialDilemma;
            },
        .Undefined => {
            self.report("Attempt to access member '{s}' through an undefined pointer at comptime.", .{member});
            return Error.UseOfUndefinedValue;
        },
        else => { },
    }

    return switch (object) {
        .Slice => |slice|
            if (std.mem.eql(u8, member, "len")) self.appendValue(.{ .Int = slice.Size }) 
            else if (std.mem.eql(u8, member, "ptr")) self.appendValue(.{
                .Pointer = .{
                    .Type = resType,
                    .To = slice.To,
                },
            })
            else common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
        .Struct => |str| str.Fields.at(try self.typechecker.fieldIndex(str.Type, try self.typechecker.builder.internString(member))),
        .Union => |uni| {
            const index = try self.typechecker.fieldIndex(uni.Type, try self.typechecker.builder.internString(member));
            const unionType = self.typechecker.typeTable.get(uni.Type).Union;

            // @Beware Union.Tag starts from 0 but the tag field of the union is 
            // at 0 so you should always add 1.
            if (unionType.isTagged and index != uni.Tag + 1) {
                self.report("Attempt to access union field '{s}' while '{s}' is active on type '{s}'.", .{
                    member,
                    self.typechecker.builder.getInternedString(unionType.fields[uni.Tag + 1].name),
                    self.typechecker.builder.getInternedString(unionType.name),
                });
                return Error.UnionLayoutViolation;
            }

            return uni.Value;
        },
        .String => |string|
            if (std.mem.eql(u8, member, "len")) self.appendValue(.{ .Int = @intCast(string.str.len) })
            else if (std.mem.eql(u8, member, "ptr") and self.getFlag(.InComptimeCall)) ptr: {
                const start: Comptime.Value.Ptr = @intCast(self.memory.items.len);
                for (string.str) |c| {
                    _ = try self.appendValue(.{ .Int = c });
                }
                break :ptr self.appendValue(.{
                    .Pointer = .{
                        .Type = resType,
                        .To = start,
                    },
                });
            }
            else {
                self.report("Attempt to create pointers in compile-time scope.", .{});
                return Error.ExistentialDilemma;
            },
        else => {
            self.report("Attempt to access member '{s}' of a value that has no members at comptime.", .{member});
            return Error.ExistentialDilemma;
        },
    };

}

pub fn evalDot(self: *Folder, extraPtr: defines.OpaquePtr, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const resType = try self.typechecker.typecheckDot(extraPtr, expr);

    if (self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = expr,
    }, 0))) |decl| {
        const prevInst = self.currentInstantiation;
        self.currentInstantiation = self.typechecker.symbols.getDecl(decl).scope;
        defer self.currentInstantiation = prevInst;

        const memberCall = self.typechecker.getFlag(.MemberCall);
        defer _ = self.typechecker.setFlag(.MemberCall, memberCall);

        return self.evalDecl(decl, null);
    }

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const memberToken = tokens.get(ast.extra[extraPtr + 1]);

    const objectPtr = try self.eval(ast.extra[extraPtr], null);

    return self.evalFieldAccess(resType, objectPtr, memberToken.lexeme(self.typechecker.context, self.typechecker.currentFile));
}

pub fn evalMark(
    self: *Folder,
    ptr: defines.EitherPtr(defines.ExpressionPtr, defines.StatementPtr),
    extraPtr: defines.OpaquePtr,
    maybeExpected: ?TypeID,
) Error!Comptime.Value.Ptr {
    _ = try self.typechecker.typecheckMark(ptr, extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    if (self.typechecker.hasMetadata(ast.extra[extraPtr + 2], "@comptime")) {
        const exprType = try self.typechecker.typecheckExpression(ast.extra[extraPtr + 2], maybeExpected);

        // @Note force comptime eval when calling said function.
        if (self.typechecker.typeTable.get(exprType) != .Function) {
            self.report("Redundant @comptime mark in already comptime scope.", .{});
            return Error.RedundantMark;
        }
    }
    else if (self.typechecker.hasMetadata(ast.extra[extraPtr + 2], "@noComptime")) {
        const exprType = try self.typechecker.typecheckExpression(ast.extra[extraPtr + 2], maybeExpected);

        // @Note force comptime eval when calling said function.
        if (self.typechecker.typeTable.get(exprType) != .Function) {
            self.report("Comptime evaluation of expression is not possible due to '@noComptime' mark.", .{ });
            return Error.ComptimeNotPossible;
        }
    }

    return self.eval(ast.extra[extraPtr + 2], maybeExpected);
}

pub fn evalSlicing(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const resType = try self.typechecker.typecheckSlicing(extraPtr);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const startIndex = self.getValue(try self.expectDefined(ast.extra[extraPtr + 1], null)).Int;
    const endIndex = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], null)).Int;

    if (startIndex >= self.memory.items.len or endIndex > self.memory.items.len) {
        self.report("Range [{d}..{d}] is outside out the bound of comptime memory.", .{
            startIndex,
            endIndex,
        });
        return Error.OutOfMemory;
    }

    const slice = switch (self.getValue(try self.expectDefined(ast.extra[extraPtr], null))) {
        .Slice => |slice| slice,
        .Pointer => |ptr| (Comptime.Value{
            .Slice = .{
                .Type = resType,
                .Size = @intCast(endIndex - startIndex),
                .To = ptr.To,
            },
        }).Slice,
        .String => |str| {
            if (startIndex >= str.str.len or startIndex < 0) {
                self.report("Invalid slice starting position {d}. Slice length is {d}.", .{
                    startIndex,
                    str.str.len,
                });
                return Error.IndexOutOfBounds;
            }

            if (endIndex > str.str.len or endIndex < 0) {
                self.report("Invalid slice ending position {d}. Slice length is {d}.", .{
                    endIndex,
                    str.str.len,
                });
                return Error.IndexOutOfBounds;
            }

            return self.appendValue(.{
                .String = .{
                    .type = str.type,
                    .str = str.str[@intCast(startIndex)..@intCast(endIndex)],
                },
            });
        },
        else => |t| {
            self.report("Attempt to index {s}.", .{@tagName(t)});
            return Error.IllegalSyntax;
        },
    };

    if (startIndex >= slice.Size or startIndex < 0) {
        self.report("Invalid slice starting position {d}. Slice length is {d}.", .{
            startIndex,
            slice.Size,
        });
        return Error.IndexOutOfBounds;
    }

    if (endIndex > slice.Size or endIndex < 0) {
        self.report("Invalid slice ending position {d}. Slice length is {d}.", .{
            endIndex,
            slice.Size,
        });
        return Error.IndexOutOfBounds;
    }

    return self.appendValue(.{
        .Slice = .{
            .Type = resType,
            .Size = @intCast(endIndex - startIndex),
            .To = @intCast(slice.To + startIndex),
        },
    });
}

pub fn evalBinary(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    _ = try self.typechecker.typecheckBinary(extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const lhsType = try self.typechecker.typecheckExpression(ast.extra[extraPtr], null);

    const operation: Lexer.TokenType = @enumFromInt(ast.extra[extraPtr + 1]);

    switch (operation) {
        .Or, .And => |logic| {
            const isOr = logic == .Or;
            const lhs = self.getValue(try self.expectDefined(ast.extra[extraPtr], lhsType));

            if (lhs.Bool == isOr) {
                return self.appendValue(.{
                    .Bool = lhs.Bool,
                });
            }

            const rhs = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], lhsType));
            return self.appendValue(.{
                .Bool = rhs.Bool,
            });
        },
        .EqualEqual, .BangEqual => |equality| {
            var lhs = self.getValue(try self.expectDefined(ast.extra[extraPtr], lhsType));
            var rhs = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], lhsType));

            if (lhs == .Int and rhs == .Float) {
                const lhsInt = lhs.Int;
                lhs = .{ .Float = @floatFromInt(lhsInt) };
            }
            else if (lhs == .Float and rhs == .Int) {
                const rhsInt = rhs.Int;
                rhs = .{ .Float = @floatFromInt(rhsInt) };
            }


            return self.appendValue(.{
                .Bool =
                    if (equality == .EqualEqual) self.comptimeEq(lhs, rhs)
                    else !self.comptimeEq(lhs, rhs)
            });
        },
        .LeftShift, .RightShift,
        .Pipe, .Xor, .Ampersand => |bitwise| {
            const lhs = self.getValue(try self.expectDefined(ast.extra[extraPtr], lhsType)).Int;
            const rhs = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], lhsType)).Int;

            return self.appendValue(.{
                .Int = switch (bitwise) {
                    .LeftShift => lhs << @intCast(rhs),
                    .RightShift => lhs >> @intCast(rhs),
                    .Pipe => lhs | rhs,
                    .Xor => lhs ^ rhs,
                    .Ampersand => lhs & rhs,
                    else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
                },
            });
        },
        .Greater, .LesserEqual => |comparison| {
            const isGreater = comparison == .Greater;

            var lhs = self.getValue(try self.expectDefined(ast.extra[extraPtr], lhsType));
            var rhs = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], lhsType));

            if (lhs == .Int and rhs == .Float) {
                const lhsInt = lhs.Int;
                lhs = .{ .Float = @floatFromInt(lhsInt) };
            }
            else if (lhs == .Float and rhs == .Int) {
                const rhsInt = rhs.Int;
                rhs = .{ .Float = @floatFromInt(rhsInt) };
            }


            const greater = switch (lhs) {
                .Int => lhs.Int > rhs.Int,
                .Float => lhs.Float > rhs.Float,
                else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            };

            return self.appendValue(.{
                .Bool = if (isGreater) greater else !greater,
            });
        },
        .Lesser, .GreaterEqual => |comparison| {
            const isLesser = comparison == .Lesser;

            var lhs = self.getValue(try self.expectDefined(ast.extra[extraPtr], lhsType));
            var rhs = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], lhsType));

            if (lhs == .Int and rhs == .Float) {
                const lhsInt = lhs.Int;
                lhs = .{ .Float = @floatFromInt(lhsInt) };
            }
            else if (lhs == .Float and rhs == .Int) {
                const rhsInt = rhs.Int;
                rhs = .{ .Float = @floatFromInt(rhsInt) };
            }


            const lesser = switch (lhs) {
                .Int => lhs.Int < rhs.Int,
                .Float => lhs.Float < rhs.Float,
                else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            };

            return self.appendValue(.{
                .Bool = if (isLesser) lesser else !lesser,
            });
        },
        .Plus, .Minus, .Slash, .Star, .Modulo => |arithmetic| {
            var lhs = self.getValue(try self.expectDefined(ast.extra[extraPtr], lhsType));
            var rhs = self.getValue(try self.expectDefined(ast.extra[extraPtr + 2], lhsType));

            if (lhs == .Int and rhs == .Float) {
                const lhsInt = lhs.Int;
                lhs = .{ .Float = @floatFromInt(lhsInt) };
            }
            else if (lhs == .Float and rhs == .Int) {
                const rhsInt = rhs.Int;
                rhs = .{ .Float = @floatFromInt(rhsInt) };
            }


            return self.appendValue(switch (arithmetic) {
                .Plus => switch (lhs) {
                    .Int => .{ .Int = lhs.Int + rhs.Int },
                    .Float => .{ .Float = lhs.Float + rhs.Float },
                    else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
                },
                .Minus => switch (lhs) {
                    .Int => .{ .Int = lhs.Int - rhs.Int },
                    .Float => .{ .Float = lhs.Float - rhs.Float },
                    else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
                },
                .Slash => switch (lhs) {
                    .Int => .{
                        .Int = blk: {
                            if (rhs.Int == 0) {
                                self.report("Division by zero.", .{});
                                return Error.DivisionByZero;
                            }

                            break :blk @divTrunc(lhs.Int, rhs.Int);
                        }
                    },
                    .Float => .{
                        .Float = blk: {
                            if (rhs.Float == 0) {
                                self.report("Division by zero.", .{});
                                return Error.DivisionByZero;
                            }

                            break :blk lhs.Float / rhs.Float;
                        }
                    },
                    else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
                },
                .Modulo => switch (lhs) {
                    .Int => .{ .Int = @rem(lhs.Int, rhs.Int) },
                    .Float => .{ .Float = @rem(lhs.Float, rhs.Float) },
                    else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
                },
                .Star => switch (lhs) {
                    .Int => .{ .Int = lhs.Int * rhs.Int },
                    .Float => .{ .Float = lhs.Float * rhs.Float },
                    else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
                },
                else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            });
        },
        else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    }
}

pub fn evalUnary(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    _ = try self.typechecker.typecheckUnary(extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const operator: Lexer.TokenType = @enumFromInt(ast.extra[extraPtr]);
    const rhsPtr = try self.expectDefined(ast.extra[extraPtr + 1], maybeExpected);
    const rhs = self.getValue(rhsPtr);
    const res = switch (operator) {
        .Minus => switch (rhs) {
            .Float => |float| self.appendValue(.{ .Float = -float }),
            .Int => |int| self.appendValue(.{ .Int = -int }),
            else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
        },
        .Tilde => self.appendValue(.{ .Int = ~rhs.Int }),
        .Bang => self.appendValue(.{ .Bool = !rhs.Bool }),
        else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    };

    return res;
}

fn evalSwitchExpression(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    const resultType = try self.typechecker.typecheckSwitchExpression(extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const varToSwitchOn = try self.expectDefined(ast.extra[extraPtr], null);

    switch (self.getValue(varToSwitchOn)) {
        .Enum => |enm| {
            const cases = defines.Range{
                .start = ast.extra[extraPtr + 1],
                .end = ast.extra[extraPtr + 2],
            };

            var case = cases.start;
            while (case < cases.end) : (case += 4) {
                const fieldExprPtr = ast.extra[case];

                if (fieldExprPtr == 0) {
                    return self.expectDefined(ast.extra[case + 3], resultType);
                }

                const fieldPtr = try self.expectDefined(fieldExprPtr, enm.Type);
                const field = self.getValue(fieldPtr);
                
                if (field.Enum.Value != enm.Value) {
                    continue;
                }

                const captureCount = ast.extra[case + 1];
                if (captureCount > 1) {
                    return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
                }
                else if (captureCount > 0) {
                    const firstCapture = ast.extra[case + 2];

                    const capture = self.typechecker.symbols.findDecl(.{
                        .file = self.typechecker.currentFile,
                        .expr = firstCapture,
                    });
                    
                    self.declCache.put(self.arena.allocator(), (@as(u64, capture) << 32) | self.instKey(), varToSwitchOn)
                        catch return Error.AllocatorFailure;
                }

                return self.expectDefined(ast.extra[case + 3], resultType);
            }

            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        },
        .Union => |uni| {
            const cases = defines.Range{
                .start = ast.extra[extraPtr + 1],
                .end = ast.extra[extraPtr + 2],
            };

            var case = cases.start;
            while (case < cases.end) : (case += 4) {
                const fieldExprPtr = ast.extra[case];

                if (fieldExprPtr == 0) {
                    return self.expectDefined(ast.extra[case + 3], resultType);
                }

                var boundCapture: ?defines.DeclPtr = null;
                defer if (boundCapture) |bound| {
                    _ = self.declCache.remove((@as(u64, bound) << 32) | self.instKey());
                };

                const fieldPtr = try self.expectDefined(fieldExprPtr, self.typechecker.typeTable.get(uni.Type).Union.tag);
                const field = self.getValue(fieldPtr);

                if (field.Enum.Value != uni.Tag) {
                    continue;
                }

                const captureCount = ast.extra[case + 1];
                if (captureCount > 1) {
                    return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
                }
                else if (captureCount > 0) {
                    const firstCapture = ast.extra[case + 2];

                    const capture = self.typechecker.symbols.findDecl(.{
                        .file = self.typechecker.currentFile,
                        .expr = firstCapture,
                    });

                    self.declCache.put(self.arena.allocator(), (@as(u64, capture) << 32) | self.instKey(), uni.Value)
                        catch return Error.AllocatorFailure;
                    boundCapture = capture;
                }

                return self.expectDefined(ast.extra[case + 3], resultType);
            }

            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        },
        else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    }
}

fn evalIfExpression(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    _ = try self.typechecker.typecheckIfExpression(extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const conditional = .{
        .condition = ast.extra[extraPtr],
        .then = ast.extra[extraPtr + 1],
        .otherwise = ast.extra[extraPtr + 2],
    };

    const condition = self.getValue(try self.expectDefined(conditional.condition, Builtin.Type("bool"))).Bool;
    
    return
        if (condition) self.expectDefined(conditional.then, maybeExpected)
        else self.expectDefined(conditional.otherwise, maybeExpected);
}

pub fn instKey(self: *const Folder) u32 {
    return if (self.currentInstantiation) |s| s + 1 else 0;
}

fn captureLocals(self: *Folder, scope: defines.ScopePtr) Error!void {
    const snap = try self.typechecker.executer.snapshot(self.arena.allocator());
    self.captures.put(self.arena.allocator(), scope, snap) catch return Error.AllocatorFailure;
}

// @Note prevents duplication of types
pub fn needsOwnScope(self: *Folder, scope: defines.ScopePtr) bool {
    const scopes = self.typechecker.symbols.scopes;
    var maybeCurrent: ?defines.ScopePtr = scope;
    while (maybeCurrent) |current| {
        if (scopes.items(.kind)[current] == .Block) return true;
        maybeCurrent = scopes.items(.parent)[current];
    }
    return false;
}

fn registerInstance(self: *Folder, scope: defines.ScopePtr, ty: TypeID, ownScope: bool) Error!void {
    self.scopeTypes.put(self.arena.allocator(), scope, ty) catch return Error.AllocatorFailure;
    if (ownScope) try self.captureLocals(scope);
}

fn declInInstance(self: *Folder, declScope: defines.ScopePtr) bool {
    const scopes = self.typechecker.symbols.scopes;
    var maybeCurrent: ?defines.ScopePtr = self.currentInstantiation;
    while (maybeCurrent) |current| {
        if (current == declScope) return true;
        maybeCurrent = scopes.items(.parent)[current];
    }
    return false;
}

fn capturedLocal(self: *Folder, name: defines.StringPtr, declScope: defines.ScopePtr) ?Comptime.Value.Ptr {
    const vars = self.captures.get(self.currentInstantiation orelse return null) orelse return null;
    if (!self.declInInstance(declScope)) return null;
    return vars.get(name);
}

pub fn evalDecl(self: *Folder, declPtr: defines.DeclPtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    var decl = self.typechecker.symbols.declarations.get(declPtr);

    const prevToken = self.typechecker.lastToken;
    const prevFile = self.typechecker.currentFile;
    const prevScope = self.typechecker.currentScope;
    if (decl.kind != .Builtin) {
        self.typechecker.currentScope = decl.scope;
        self.typechecker.currentFile = self.typechecker.modules.modules.items(.dataIndex)[self.typechecker.symbols.scopes.items(.module)[decl.scope]];
        self.typechecker.lastToken = decl.token;
    }
    defer self.typechecker.lastToken = prevToken;
    defer self.typechecker.currentFile = prevFile;
    const prevDiscovering = self.discoveringScope;
    if (self.scopeTypes.contains(decl.scope)) { self.discoveringScope = decl.scope; }
    defer self.discoveringScope = prevDiscovering;
    defer self.typechecker.currentScope = prevScope;
    defer self.typechecker.currentScope = prevScope;

    const prevInstance = self.currentInstantiation;
    if (decl.kind != .Builtin and self.scopeTypes.contains(decl.scope)) {
        self.currentInstantiation = decl.scope;
    }
    defer self.currentInstantiation = prevInstance;

    const sharedFunction =
        decl.kind == .Variable
        and decl.topLevel
        and self.typechecker.symbols.scopes.items(.kind)[decl.scope] == .Module
        and self.typechecker.context.getAST(self.typechecker.currentFile).expressions.items(.type)[decl.node] == .FunctionDefinition;

    const prevInstantiation = self.currentInstantiation;
    const prevComptimeCall = self.getFlag(.InComptimeCall);
    if (sharedFunction) {
        self.currentInstantiation = null;
        _ = self.setFlag(.InComptimeCall, false);
    }
    defer if (sharedFunction) {
        self.currentInstantiation = prevInstantiation;
        _ = self.setFlag(.InComptimeCall, prevComptimeCall);
    };

    const key: defines.StringPtr = switch (decl.kind) {
        .Parameter, .Capture, .Field => blk: {
            const toks = self.typechecker.context.getTokens(self.typechecker.currentFile);
            const lex = toks.get(decl.token).lexeme(self.typechecker.context, self.typechecker.currentFile);
            break :blk try self.typechecker.builder.internString(lex);
        },
        else => decl.name,
    };

    if (self.capturedLocal(key, decl.scope)) |local| {
        return local;
    }
    else if (self.declCache.get((@as(u64, declPtr) << 32) | self.instKey())) |v| {
        if ((!self.getFlag(.InComptimeCall) or decl.kind == .Capture)) {
            if (decl.kind == .Capture) _ = self.setFlag(.Volatile, true);
            return v;
        }
    }

    if (!self.getFlag(.InComptimeCall) and (decl.kind == .Parameter or (decl.kind == .Variable and !decl.topLevel)))
    {
        if (self.capturedLocal(decl.name, decl.scope)) |v| {
            _ = self.setFlag(.Volatile, true);
            return v;
        }
    }

    const res = try switch (decl.kind) {
        .Builtin => try self.evalBuiltin(declPtr, &decl, maybeExpected),
        .Variable => blk: {
            const expected = try self.typechecker.typecheckDecl(declPtr, maybeExpected);

            if (self.typechecker.mutable(expected) and (!self.getFlag(.InComptimeCall) or self.getFlag(.StaticPass))) {
                self.report("Comptime evaluation of mutable variable is not possible.", .{});
                return Error.ComptimeNotPossible;
            }

            switch (self.typechecker.typeTable.get(expected)) {
                .Pointer => if (!self.getFlag(.InComptimeCall)) {
                    self.report("Comptime evaluation of variable of type '{s}' is not possible.", .{
                        try self.typechecker.typeName(self.arena.allocator(), expected),
                    });
                    return Error.ComptimeNotPossible;
                },
                else => { },
            }

            if (self.getFlag(.InComptimeCall) and !decl.topLevel) {
                if (self.typechecker.executer.getVar(key)) |live| {
                    _ = self.setFlag(.Volatile, true);
                    break :blk live;
                }
                if (self.typechecker.mutable(expected)) return Error.ComptimeNotPossible;
            }

            const guardedEntry = if (expected == (comptime Builtin.Type("type"))) self.typechecker.declCache.getPtr(declPtr) else null;
            const prevStatus = if (guardedEntry) |entry| entry.status else .Checked;
            if (guardedEntry) |entry| entry.status = .InProgress;
            defer if (guardedEntry != null) {
                if (self.typechecker.declCache.getPtr(declPtr)) |entry| entry.status = prevStatus;
            };

            const valuePtr =
                if (self.getFlag(.StaticPass) and !decl.topLevel) early: {
                    const prevAttempt = self.typechecker.setFlag(.AttemptingEval, true);
                    defer _ = self.typechecker.setFlag(.AttemptingEval, prevAttempt);

                    break :early self.expectDefined(decl.node, maybeExpected) catch return Error.EarlyEval;
                }
                else try self.expectDefined(decl.node, maybeExpected);

            if (decl.topLevel and self.getValue(valuePtr) == .Function) {
                const func = &self.memory.items[valuePtr].Function;
                const prevs = self.typechecker.currentFile;
                self.typechecker.currentFile = func.source;
                const cond = (self.typechecker.hasMetadata(func.expr, "@extern")
                        or self.typechecker.hasMetadata(func.expr, "@export"));
                self.typechecker.currentFile = prevs;

                const prevt = self.typechecker.lastToken;
                self.typechecker.lastToken = decl.token;
                defer self.typechecker.lastToken = prevt;

                const cur = self.typechecker.builder.getInternedString(func.name);
                if (
                    std.mem.startsWith(u8, cur, "__")
                    and cond
                ) {
                    const tokens = self.typechecker.context.getTokens(self.typechecker.currentFile);
                    const symName = tokens.get(decl.token).lexeme(
                        self.typechecker.context,
                        self.typechecker.currentFile,
                    );
                    try self.typechecker.builder.modifyInternedString(func.name, symName);
                }
            }

            break :blk self.castValue(valuePtr, expected, false);
        },
        .Capture =>
            if (self.getFlag(.InComptimeCall) or self.getFlag(.StaticPass)) {
                if (self.typechecker.executer.getVar(key)) |v| {
                    _ = self.setFlag(.Volatile, true);
                    return v;
                }
                else {
                    if (!self.getFlag(.StaticPass)) {
                        self.report("Failed to evaluate comptime capture '{s}'.", .{
                            self.typechecker.builder.getInternedString(key),
                        });
                    }
                    return Error.EarlyEval;
                }
            }
            else {
                self.report("Attempt to evaluate captured variable in non-comptime scope.", .{});
                return Error.ComptimeNotPossible;
            },
        .Parameter =>
            if (self.getFlag(.InComptimeCall)) {
                const paramType = try self.typechecker.typecheckDecl(declPtr, maybeExpected);
                decl  = self.typechecker.symbols.declarations.get(declPtr);

                if (self.typechecker.executer.getVar(key)) |v| {
                    if (self.typechecker.typeTable.get(paramType).isComptime(&self.typechecker.typeTable.slice())) {
                        self.declCache.put(self.arena.allocator(), (@as(u64, declPtr) << 32) | self.instKey(), v)
                            catch return Error.AllocatorFailure;
                    }
                    else _ = self.setFlag(.Volatile, true);
                    return v;
                }
                else {
                    if (!self.getFlag(.StaticPass)) {
                        self.report("Failed to evaluate comptime parameter '{s}'.", .{
                            self.typechecker.builder.getInternedString(key),
                        });
                    }
                    return Error.EarlyEval;
                }
            }
            else {
                if (self.typechecker.getFlag(.AttemptingEval)) {
                    return Error.EarlyEval;
                }

                self.report("Attempt to evaluate parameter '{s}' in non-comptime scope.", .{
                    self.typechecker.builder.getInternedString(key),
                });
                return Error.ComptimeNotPossible;
            },
        else => |t| {
            self.report("{s} declaration is not implemented.", .{@tagName(t)});
            return common.debug.NotImplemented(self.typechecker.context.log, @src());
        },
    };

    return res;
}

fn evalBuiltinCall(self: *Folder, extraPtr: defines.OpaquePtr, declPtr: defines.DeclPtr, maybeExpected: ?TypeID, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const BI = Resolver.BuiltinIndex;

    _ = try self.typechecker.typecheckBuiltinCall(extraPtr, declPtr, maybeExpected, expr);

    return switch (declPtr) {
        BI("inComptime") => inComptime: {
            if (self.typechecker.getFlag(.AttemptingEval)) return Error.ComptimeNotPossible;

            _ = self.setFlag(.Volatile, true);
            break :inComptime self.appendValue(.{ .Bool = true });
        },
        BI("cast") => self.evalCast(extraPtr, maybeExpected, false),
        BI("unsafeCast") => self.evalCast(extraPtr, maybeExpected, true),
        BI("as") => self.evalTypeForwarding(extraPtr, maybeExpected),
        BI("typeOf") => self.evalTypeOf(extraPtr),
        BI("src") => self.evalSourceInfo(extraPtr),
        BI("typeInfo") => self.evalTypeInfo(extraPtr),
        BI("buildInfo") => self.evalBuildInfo(extraPtr),
        BI("compileError") => self.evalCompileError(extraPtr),
        BI("typeName") => self.evalTypeName(extraPtr),
        BI("sizeOf") => self.evalSizeOf(extraPtr),
        BI("bitSizeOf") => self.evalBitSizeOf(extraPtr),
        BI("alignOf") => self.evalAlignOf(extraPtr),
        BI("getMetadata") => self.evalGetMetadata(extraPtr),
        BI("compileBreak") => {
            @breakpoint();
            return @intFromEnum(Comptime.Value.Implicit.Void);
        },
        BI("unreachable") => {
            self.report("Reached unreachable code.", .{});
            return Error.UnreachableCodePath;
        },
        BI("compileLog") => self.evalCompileLog(extraPtr),
        BI("this") => self.evalThis(extraPtr),
        BI("isComptime") => self.evalIsComptime(extraPtr),
        BI("field") => self.evalField(extraPtr, expr),
        BI("c_array") => self.evalCArrayType(extraPtr),
        BI("newType") => self.evalNewType(extraPtr),
        else => {
            self.report("Builtin '{s}' is not usable in this context.", .{Resolver.builtins[declPtr]});
            return Error.ComptimeNotPossible;
        },
    };
}

fn evalBuiltin(self: *Folder, ptr: defines.DeclPtr, decl: *const Resolver.Declaration, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    const BI = Resolver.BuiltinIndex;

    if (decl.topLevel) {
        const declType = try self.typechecker.typecheckDecl(ptr, maybeExpected);
        return self.expectDefined(decl.node, declType);
    }

    return
        if (Builtin.isBuiltinType(decl.type)) self.appendValue( .{ .Type = decl.type })
        else switch (decl.type) {
            BI("default") =>
                if (Typechecker.determineExpected(maybeExpected)) |expected| {
                    switch (self.typechecker.typeTable.get(expected)) {
                        .Function => {
                            self.report("Can't construct an default value of type '{s}'", .{
                                try self.typechecker.typeName(self.arena.allocator(), expected),
                            });
                            return Error.UndefinedPointerType;
                        },

                        else => { },
                    }

                    return self.constructUndefined(expected);
                }
                else {
                    self.report("Unable to infer the type of default value.", .{});
                    return Error.MissingTypeSpecifier;
                },
            else => {
                self.report("Builtin '{s}' is not suitable in this context.", .{Resolver.builtins[decl.type]});
                return Error.IllegalSyntax;
            },
        };
}

fn evalLiteral(self: *Folder, tokenPtr: defines.TokenPtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    self.typechecker.lastToken = tokenPtr;

    const token = self.typechecker.context.getTokens(self.typechecker.currentFile).get(tokenPtr);
    const lexeme = token.lexeme(self.typechecker.context, self.typechecker.currentFile);
    const value: Comptime.Value = switch (token.type) {
        .True, .False => .{ .Bool = token.type == .True },
        .Float => .{ .Float = std.fmt.parseFloat(f64, lexeme) catch unreachable },
        .Integer => .{ .Int = std.fmt.parseInt(i64, lexeme, 0) catch |err| switch (err) {
            error.Overflow => {
                self.report("Given literal '{s}' is too big for comptime evaluation.", .{lexeme});
                return Error.IntegerOverflow;
            },
            else => {
                self.report("Error while parsing integer literal '{s}'. {s}", .{lexeme, @errorName(err)});
                return Error.InternalError;
            },
        }},
        .String => .{
            .String = .{
                .type =
                    if (maybeExpected) |expected|
                        if (self.typechecker.isCStr(expected)) .C
                        else .Cole
                    else .Cole,
                .str = try self.unescape(lexeme),
            },
        },

        .LiteralPrefix =>
            if (Typechecker.determineExpected(maybeExpected)) |expected|
                if (Builtin.Metadata(lexeme)) |metadata| .{
                    .Enum = .{
                        .Type = expected,
                        .Value = metadata,
                    },
                }
                else switch (self.typechecker.typeTable.get(expected)) {
                    .Enum => |enm|
                    ret: for (enm.fields) |field| {
                        if (std.mem.eql(u8, field.name, lexeme[1..])) {
                            break :ret Comptime.Value{
                                .Enum = .{
                                    .Type = expected,
                                    .Value = field.value,
                                },
                            };
                        }
                    } else {
                        self.report("Couldn't find enumeration '{s}' in '{s}'.", .{
                            lexeme[1..],
                            try self.typechecker.typeName(self.arena.allocator(), expected),
                        });
                        return Error.FieldNotFound;
                    },
                    else => {
                        self.report("Failed to resolve the type of enum literal '{s}'. Context requires type '{s}'.", .{
                            lexeme,
                            try self.typechecker.typeName(self.arena.allocator(), expected),
                        });
                        return Error.TypeMismatch;
                    },
                }
            else {
                self.report("Couldn't infer the type of enum literal '{s}'.", .{
                    lexeme,
                });
                return Error.InferenceError;
            },
        else => |t| {
            self.report("'{s}: {s}' can't be comptime.", .{@tagName(t), lexeme});
            return common.debug.ShouldBeImpossible(undefined, @src());
        },
    };

    const res = try self.appendValue(value);
    const rest = try self.typechecker.typecheckValue(res, null);

    self.typechecker.assertCanCoerce(rest, maybeExpected orelse rest) catch return res;
    return self.castValue(res, maybeExpected orelse rest, false);
}

pub fn unescape(self: *Folder, raw: []const u8) Error![]const u8 {
    return escape.unescape(self.arena.allocator(), raw) catch |err| switch (err) {
        error.OutOfMemory => Error.AllocatorFailure,
        error.UnknownEscape => {
            self.report("Unknown escape sequence in string literal.", .{});
            return Error.InvalidToken;
        },
        error.InvalidHexEscape => {
            self.report("Expected two hex digits in '\\x' escape.", .{});
            return Error.InvalidToken;
        },
    };
}

fn evalPtrType(
    self: *Folder,
    comptime ptrType: @FieldType(types.Pointer, "size"),
    innerType: defines.ExpressionPtr
) Error!Comptime.Value.Ptr {
    const prev = self.typechecker.setFlag(.CanCycle, true);
    defer _ = self.typechecker.setFlag(.CanCycle, prev);
    const inner = self.expectType(innerType) catch |err| switch (err) {
        Error.DependencyCycle => @intFromEnum(Comptime.Value.Implicit.Type.Incomplete),
        else => return err,
    };

    const newType = TypeInfo{
        .Pointer = .{
            .size = ptrType,
            .mutable = false,
            .child = self.getValue(inner).Type,
        },
    };

    return self.appendValue(.{
        .Type = (try self.typechecker.registerType(newType)),
    });
}

fn evalFuncType(self: *Folder, exprPtr: defines.ExpressionPtr, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    // @Must be an expression list
    const argsExpr = ast.expressions.get(ast.extra[extraPtr]);

    const range = defines.Range{
        .start = ast.extra[argsExpr.value],
        .end = ast.extra[argsExpr.value + 1],
    };

    var argTypes = self.arena.allocator().alloc(TypeID, range.len()) catch return Error.AllocatorFailure;
    var isComptime = self.typechecker.hasMetadata(exprPtr, "@comptime");

    var realIndex: u32 = 0;
    for (range.start..range.end) |index| {
        const argType = self.getValue(try self.expectType(ast.extra[@intCast(index)])).Type;

        if (self.typechecker.typeTable.get(argType).isZeroBit() and !isComptime) {
            self.report("Zero bit-sized parameters are not allowed.", .{
            });
            return Error.OperationOnZeroBitSize;
        }

        argTypes[realIndex] = argType;
        realIndex += 1;

        if (self.typechecker.typeTable.get(argType).isComptime(&self.typechecker.typeTable.slice())) {
            isComptime = true;
        }
    }

    const returnType = self.getValue(try self.expectType(ast.extra[extraPtr + 1]));
    const typeID = try self.typechecker.registerType(.{
        .Function = .{
            .mutable = false,
            .isComptime = isComptime,
            .argTypes = argTypes,
            .returnType = returnType.Type,
            .variadic = self.typechecker.hasMetadata(exprPtr, "@variadic")
        },
    });

    return self.appendValue(.{
        .Type = typeID,
    });
}

fn sharedTypeKey(self: *Folder, expr: defines.ExpressionPtr) ?FolderCacheKey {
    const file = self.typechecker.currentFile;
    const scope = self.typechecker.symbols.resolutionMap.get(toKey(.{ .file = file, .expr = expr }, 0)).?;

    if (self.needsOwnScope(scope)) {
        return null;
    }

    return self.prepareKey(file, expr, 0, true);
}

fn evalEnumType(self: *Folder, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const allocator = self.arena.allocator();
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const sharedKey = self.sharedTypeKey(expr);
    if (sharedKey) |key| {
        if (self.cache.get(key)) |cached| {
            if (cached == .Ok) return cached.Ok;
        }
    }

    const extraPtr: defines.OpaquePtr = ast.expressions.items(.value)[expr];

    const fieldRange = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    const defRange = defines.Range{
        .start = ast.extra[extraPtr + 2],
        .end = ast.extra[extraPtr + 3],
    };

    var fields = allocator.alloc(types.EnumField, fieldRange.len()) catch return Error.AllocatorFailure;

    var idx: u32 = 0;
    for (0..fieldRange.len()) |index| {
        defer idx += 1;

        const fieldPtr = ast.extra[fieldRange.at(@intCast(index))];

        const enumField: struct {
            name: defines.TokenPtr,
            isAssigned: u32,
            assignment: defines.ExpressionPtr,
        } = .{
            .name = ast.extra[fieldPtr],
            .isAssigned = ast.extra[fieldPtr + 1],
            .assignment = ast.extra[fieldPtr + 2],
        };

        if (enumField.isAssigned == 1) {
            const value = switch (self.getValue(try self.eval(enumField.assignment, null))) {
                .Int => |i| i,
                else => |val| {
                    self.report("Expected a compile time integer in enumeration assignment. Received '{s}' insteead.", .{
                        try self.typechecker.typeName(undefined, try self.typechecker.typecheckValueDirect(val, null))
                    });
                    return Error.TypeMismatch;
                },
            };

            idx = @intCast(value);
        }

        self.typechecker.lastToken = enumField.name;
        const token = tokens.get(self.typechecker.lastToken);
        const lexeme = token.lexeme(self.typechecker.context, self.typechecker.currentFile);
        fields[index] = .{
            .name = lexeme,
            .value = idx,
        };
    }

    const oldScope = self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = expr,
    }, 0)).?;

    const ownScope =
        self.needsOwnScope(oldScope)
        and (self.getFlag(.InComptimeCall) or self.currentInstantiation != null);

    if (ownScope) {
        const newScope = try self.typechecker.symbols.scopes.addOne(self.typechecker.arena.allocator());
        self.typechecker.symbols.scopes.set(newScope, self.typechecker.symbols.scopes.get(oldScope));
        self.typechecker.currentScope = newScope;
    }

    const scope =
        if (ownScope) self.typechecker.currentScope
        else oldScope;

    const name = try self.generateRandomName(.Enum);
    const newType = TypeInfo{
        .Enum = .{
            .mutable = false,
            .name = name,
            .fields = fields,
            .definitions = try self.handleScopeDecls(oldScope, scope, ast, tokens, defRange),
            .scope = scope,
            .expr = expr,
            .source = self.typechecker.currentFile,
        },
    };

    const res = try self.appendValue(.{
        .Type = try self.typechecker.registerType(newType)
    });

    try self.registerInstance(scope, self.getValue(res).Type, ownScope);

    if (sharedKey) |key| {
        self.cache.put(self.arena.allocator(), key, .{ .Ok = res }) catch return Error.AllocatorFailure;
    }
    
    try self.resolveScopeDecls(oldScope, scope, ast, tokens, defRange, self.getValue(res).Type);

    self.cache.put(
        self.arena.allocator(),
        self.prepareKey(self.typechecker.currentFile, expr, res, false),
        .{ .Ok = res },
    ) catch return Error.AllocatorFailure;
    
    return res;
}

fn evalStructType(self: *Folder, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const deferIncomplete = self.directFieldType == expr;
    const allocator = self.arena.allocator();
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const sharedKey = self.sharedTypeKey(expr);
    if (sharedKey) |key| {
        if (self.cache.get(key)) |cached| {
            if (cached == .Ok) return cached.Ok;
        }
    }

    const extraPtr: defines.OpaquePtr = ast.expressions.items(.value)[expr];

    const fieldRange = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    const defRange = defines.Range{
        .start = ast.extra[extraPtr + 2],
        .end = ast.extra[extraPtr + 3],
    };

    var fields = allocator.alloc(types.FieldInfo, fieldRange.len()) catch return Error.AllocatorFailure;

    for (0..fieldRange.len()) |index| {
        const symbol = ast.signatures.get(ast.extra[fieldRange.at(@intCast(index))]);

        self.typechecker.lastToken = symbol.name;

        const symbolToken = tokens.get(symbol.name);
        const symbolName = symbolToken.lexeme(self.typechecker.context, self.typechecker.currentFile);

        const fieldType = blk: {
            const prevDirect = self.directFieldType;
            self.directFieldType = symbol.type;
            defer self.directFieldType = prevDirect;
            break :blk try self.typechecker.expectType(symbol.type);
        };

        fields[index] = types.FieldInfo{
            .public = symbol.public,
            .name = try self.typechecker.builder.internString(symbolName),
            .valueType = fieldType,
            .isComptime = self.typechecker.typeTable.get(fieldType).isComptime(&self.typechecker.typeTable.slice()),
            .default =
                if (symbol.default == 0) null
                else try self.eval(symbol.default, fieldType),
        };
    }

    const oldScope = self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = expr,
    }, 0)).?;

    const ownScope =
        self.needsOwnScope(oldScope)
        and (self.getFlag(.InComptimeCall) or self.currentInstantiation != null);

    if (ownScope) {
        const newScope = try self.typechecker.symbols.scopes.addOne(self.typechecker.arena.allocator());
        self.typechecker.symbols.scopes.set(newScope, self.typechecker.symbols.scopes.get(oldScope));
        self.typechecker.currentScope = newScope;
    }

    const scope =
        if (ownScope) self.typechecker.currentScope
        else oldScope;

    const name = try self.generateRandomName(.Struct);
    const newType = TypeInfo{
        .Struct = .{
            .mutable = false,
            .name = name,
            .fields = fields,
            .definitions = try self.handleScopeDecls(oldScope, scope, ast, tokens, defRange),
            .scope = scope,
            .expr = expr,
            .isTuple = false,
            .source = self.typechecker.currentFile,
        },
    };

    const typeID = try self.typechecker.registerType(newType);
    const res = try self.appendValue(.{
        .Type = typeID,
    });

    if (!deferIncomplete) {
        for (@constCast(self.typechecker.typeTable.get(typeID).Struct.fields)) |*f| {
            const pv = f.valueType;
            f.valueType = try self.resolveIncomplete(f.valueType, typeID);
            self.typechecker.typeTable.set(pv, self.typechecker.typeTable.get(f.valueType));
        }
    }

    try self.registerInstance(scope, self.getValue(res).Type, ownScope);

    if (sharedKey) |key| {
        self.cache.put(self.arena.allocator(), key, .{ .Ok = res }) catch return Error.AllocatorFailure;
    }

    try self.resolveScopeDecls(oldScope, scope, ast, tokens, defRange, self.getValue(res).Type);

    self.cache.put(
        self.arena.allocator(),
        self.prepareKey(self.typechecker.currentFile, expr, res, false),
        .{ .Ok = res },
    ) catch return Error.AllocatorFailure;
    
    return res;
}

fn evalUnionType(self: *Folder, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const deferIncomplete = self.directFieldType == expr;
    // @Beware manually tagged unions are banned, so some things are hardcoded here.

    const allocator = self.arena.allocator();
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const sharedKey = self.sharedTypeKey(expr);
    if (sharedKey) |key| {
        if (self.cache.get(key)) |cached| {
            if (cached == .Ok) return cached.Ok;
        }
    }

    const extraPtr: defines.OpaquePtr = ast.expressions.items(.value)[expr];

    const tagged = ast.extra[extraPtr] == 1;
    const offset: u32 =
        if (tagged) 2
        else 1;

    const fieldRange = defines.Range{
        .start = ast.extra[extraPtr + offset],
        .end = ast.extra[extraPtr + offset + 1],
    };

    const defRange = defines.Range{
        .start = ast.extra[extraPtr + offset + 2],
        .end = ast.extra[extraPtr + offset + 3],
    };

    var tags = allocator.alloc(types.EnumField, fieldRange.len()) catch return Error.AllocatorFailure;

    for (0..fieldRange.len()) |index| {
        const symbolTokenPtr: defines.TokenPtr = ast.signatures.items(.name)[
            ast.extra[fieldRange.at(@intCast(index))]
        ];

        self.typechecker.lastToken = symbolTokenPtr;

        const symbolToken = tokens.get(symbolTokenPtr);
        const symbolName = symbolToken.lexeme(self.typechecker.context, self.typechecker.currentFile);

        tags[index] = .{
            .name = symbolName,
            .value = @intCast(index),
        };
    }

    const tagType = TypeInfo{
        .Enum = .{
            .mutable = true,
            .name = try self.generateRandomName(.Enum),
            .definitions = &.{},
            .fields = tags,
            .scope = self.typechecker.symbols.findDecl(.{
                .file = self.typechecker.currentFile,
                .expr = expr,
            }),
            .expr = expr,
            .source = self.typechecker.currentFile,
        },
    };

    if (fieldRange.len() <= 1) {
        self.report("Pointless definition of union type with {d} field{s}.", .{
            fieldRange.len(),
            if (fieldRange.len() == 0) "s" else ""
        });
        return Error.PointlessUnionDefinition;
    }

    // @Beware manually tagged unions are not supported so this is fine,
    // however this must be properly handled when they are allowed.
    const tag = try self.typechecker.registerType(tagType);

    var fields = allocator.alloc(types.FieldInfo, fieldRange.len() + @intFromBool(tagged)) catch return Error.AllocatorFailure;

    if (tagged) {
        fields[0] = .{
            .public = false,
            .name = try self.typechecker.builder.internString("tag"),
            .valueType = tag,
            .isComptime = false,
            .default = null,
        };
    }

    for (0..fieldRange.len()) |index| {
        const symbol = ast.signatures.get(ast.extra[fieldRange.at(@intCast(index))]);

        self.typechecker.lastToken = symbol.name;

        const symbolToken = tokens.get(symbol.name);
        const symbolName = symbolToken.lexeme(self.typechecker.context, self.typechecker.currentFile);

        const fieldType = blk: {
            const prevDirect = self.directFieldType;
            self.directFieldType = symbol.type;
            defer self.directFieldType = prevDirect;
            break :blk try self.typechecker.expectType(symbol.type);
        };

        fields[index + @intFromBool(tagged)] = types.FieldInfo{
            .public = symbol.public,
            .name = try self.typechecker.builder.internString(symbolName),
            .valueType = fieldType,
            .isComptime = self.typechecker.typeTable.get(fieldType).isComptime(&self.typechecker.typeTable.slice()),
            .default =
                if (symbol.default == 0) null
                else try self.eval(symbol.default, fieldType),
        };
    }

    const oldScope = self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = expr,
    }, 0)).?;

    const ownScope =
        self.needsOwnScope(oldScope)
        and (self.getFlag(.InComptimeCall) or self.currentInstantiation != null);

    if (ownScope) {
        const newScope = try self.typechecker.symbols.scopes.addOne(self.typechecker.arena.allocator());
        self.typechecker.symbols.scopes.set(newScope, self.typechecker.symbols.scopes.get(oldScope));
        self.typechecker.currentScope = newScope;
    }

    const scope =
        if (ownScope) self.typechecker.currentScope
        else oldScope;

    const name = try self.generateRandomName(.Union);
    const newType = TypeInfo{
        .Union = .{
            .isTagged = tagged,
            .tag = tag,
            .mutable = false,
            .name = name,
            .fields = fields,
            .definitions = try self.handleScopeDecls(oldScope, scope, ast, tokens, defRange),
            .scope = scope,
            .expr = expr,
            .source = self.typechecker.currentFile,
        }
    };

    const typeID = try self.typechecker.registerType(newType);
    const res = try self.appendValue(.{
        .Type = typeID,
    });

    if (!deferIncomplete) {
        for (@constCast(self.typechecker.typeTable.get(typeID).Union.fields)) |*f| {
            const pv = f.valueType;
            f.valueType = try self.resolveIncomplete(f.valueType, typeID);
            self.typechecker.typeTable.set(pv, self.typechecker.typeTable.get(f.valueType));
        }
    }

    try self.registerInstance(scope, self.getValue(res).Type, ownScope);

    if (sharedKey) |key| {
        self.cache.put(self.arena.allocator(), key, .{ .Ok = res }) catch return Error.AllocatorFailure;
    }

    try self.resolveScopeDecls(oldScope, scope, ast, tokens, defRange, self.getValue(res).Type);

    self.cache.put(
        self.arena.allocator(),
        self.prepareKey(self.typechecker.currentFile, expr, res, false),
        .{ .Ok = res },
    ) catch return Error.AllocatorFailure;

    return res;
}

fn evalTuple(self: *Folder, exprListPtr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const tupleType = try self.typechecker.typecheckTupleDefinition(exprListPtr);
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const exprList: defines.OpaquePtr = ast.expressions.items(.value)[exprListPtr];
    return self.evalExpressionList(exprList, tupleType);
}

fn evalCast(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID, unsafe: bool) Error!Comptime.Value.Ptr {
    const targetType = try self.typechecker.typecheckCast(extraPtr, maybeExpected, unsafe);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const thingToCastRange = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (thingToCastRange.len() > 1) {
        self.report("Multi-value type casting is not supported.", .{});
        return Error.MultivalueCast;
    }
    else if (thingToCastRange.len() == 0) {
        self.report("Can't cast void.", .{});
        return Error.CastOfIncastableValue;
    }

    const thingToCast = try self.expectDefined(ast.extra[thingToCastRange.at(0)], null);

    return self.castValue(thingToCast, targetType, false);
}

pub fn evalCArrayType(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 2) {
        self.report("'c_array' expects two expression arguments, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const ptr = try self.expectDefined(ast.extra[args.at(0)], comptime Builtin.Type("comptime_int"));
    const count = switch (self.getValue(ptr)) {
        .Int => |i| i,
        else => {
            self.report("Expected a 'comptime_int' value as size specifier. Got '{s}' instead.", .{
                try self.typechecker.typeName(self.arena.allocator(),
                    try self.typechecker.typecheckValue(ptr, null),
                ),
            });
            return Error.TypeMismatch;
        },
    };
    const child = try self.typechecker.expectType(ast.extra[args.at(1)]);

    return self.appendValue(.{
        .Type = try self.typechecker.registerType(.{
            .Array = .{
                .isCStyle = true,
                .child = child,
                .len = @intCast(count),
                .mutable = false,
            },
        }),
    });
}

pub fn evalField(self: *Folder, extraPtr: defines.OpaquePtr, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const resType = try self.typechecker.typecheckFieldBuiltin(extraPtr, expr);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 2) {
        self.report("'field' expects two expression arguments, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const valueToAccessOn = try self.eval(ast.extra[args.at(0)], null);
    const field = self.getValue(try self.eval(ast.extra[args.at(1)], null)).String.str;
    
    const valueToAccessOnReal = self.getValue(valueToAccessOn);
    if (valueToAccessOnReal == .Type) {
        const typeID = valueToAccessOnReal.Type;
        const typeInfo = self.typechecker.typeTable.get(typeID);
        
        const scope, const baseName = switch (typeInfo) {
            .Struct => |str| .{ str.scope, str.name },
            .Union => |str| .{ str.scope, str.name },
            .Enum => |str| .{ str.scope, str.name },
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        };
        
        const definitionScoped =
            if (std.mem.startsWith(u8, field, self.typechecker.builder.getInternedString(baseName))) field
            else std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{
                self.typechecker.builder.getInternedString(baseName),
                field,
            }) catch return Error.AllocatorFailure;
        
        const decl = self.typechecker.symbols.lookup.get(.{
            .scope = scope,
            .name = definitionScoped,
        }) orelse return common.debug.ShouldBeImpossible(undefined, @src());
        
        return self.evalDecl(decl, resType);
    }

    return self.evalFieldAccess(resType, valueToAccessOn, field);
}

pub fn evalIsComptime(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'this' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const argType = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    return self.appendValue(.{ .Bool =
        if (self.attemptEval(ast.extra[args.at(0)], argType)) |_| true
        else false,
    });
}

pub fn evalThis(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 0) {
        self.report("'this' expects no arguments, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }
    const scopes = self.typechecker.symbols.scopes;
    const current = self.typechecker.currentScope;
    var ty = self.scopeTypes.get(current) orelse blk: {
        const instance = self.discoveringScope orelse break :blk null;
        const sameOrigin =
            scopes.items(.parent)[instance] == scopes.items(.parent)[current]
            and scopes.items(.kind)[instance] == scopes.items(.kind)[current]
            and scopes.items(.module)[instance] == scopes.items(.module)[current];
        break :blk if (sameOrigin) self.scopeTypes.get(instance) else null;
    };
    if (ty == null) {
        if (self.currentInstantiation) |instance| {
            ty = self.scopeTypes.get(instance);
        }
    }
    if (ty == null) {
        var maybeScope: ?defines.ScopePtr = current;
        while (maybeScope) |s| : (maybeScope = scopes.items(.parent)[s]) {
            if (self.scopeTypes.get(s)) |found| {
                ty = found;
                break;
            }
        }
    }
    if (ty == null) {
        if (self.typechecker.getFlag(.CanCycle)) {
            return Error.DependencyCycle;
        }

        self.report("Use of 'this' outside typed scope.", .{});
        return Error.IllegalSyntax;
    }

    return self.appendValue(.{
        .Type = ty.?,
    });
}

pub fn evalCompileLog(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'compileLog' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const message = switch (self.getValue(try self.eval(ast.extra[args.at(0)], null))) {
        .String => |str| str,
        else => |t| {
            self.report("Expected a string message in compile log, received {s}.", .{
                @tagName(t),
            });
            return Error.TypeMismatch;
        },
    };

    common.log.info("COMPILE LOG: {s}", .{message.str});
    const token = self.typechecker.context.getTokens(self.typechecker.currentFile).get(self.typechecker.lastToken);
    const position = token.position(self.typechecker.context, self.typechecker.currentFile);

    common.log.info(".... In {s} {d}:{d}", .{
        self.typechecker.context.getFileName(self.typechecker.currentFile),
        position.line,
        position.column,
    });
    token.printLocationInfo(self.arena.allocator(), self.typechecker.context, self.typechecker.currentFile, position, self.typechecker.callstack.size == 1);
    return @intFromEnum(Comptime.Value.Implicit.Void);
}

pub fn evalGetMetadata(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const metaType = try self.typechecker.typecheckGetMetadata(extraPtr);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    const decl = self.typechecker.symbols.findGetDecl(.{
        .file = self.typechecker.currentFile,
        .expr = ast.extra[args.at(0)],
    });

    const metadata = self.typechecker.getMetadata(decl.node) orelse {
        self.report("This should've been handled in the typechecker.", .{});
        return common.debug.ShouldBeImpossible(undefined, @src());
    };

    return self.appendValue(.{
        .Struct = .{
            .Type = metaType,
            .Fields = .{
                .start = metadata[0],
                .end = metadata[metadata.len - 1] + 1,
            },
        },
    });
}

pub fn evalAlignOf(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'sizeOf' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const t = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    if (self.attemptEval(ast.extra[args.at(0)], t)) |res| blk: {
        return self.appendValue(.{ .Int = switch (self.getValue(res)) {
            .Type => |typeID| try self.typechecker.alignOf(typeID),
            else => break :blk, 
        }});
    }

    return self.appendValue(.{ .Int = try self.typechecker.alignOf(t) });
}

pub fn evalBitSizeOf(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'sizeOf' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const t = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    if (self.attemptEval(ast.extra[args.at(0)], t)) |res| blk: {
        return self.appendValue(.{ .Int = switch (self.getValue(res)) {
            .Type => |typeID| try self.typechecker.sizeOf(typeID),
            else => break :blk, 
        }});
    }

    return self.appendValue(.{ .Int = try self.typechecker.sizeOf(t) });
}

pub fn evalSizeOf(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'sizeOf' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const t = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    if (self.attemptEval(ast.extra[args.at(0)], t)) |res| blk: {
        return self.appendValue(.{ .Int = switch (self.getValue(res)) {
            .Type => |typeID| try self.typechecker.sizeOf(typeID) / @bitSizeOf(c_char),
            else => break :blk, 
        }});
    }

    return self.appendValue(.{ .Int = try self.typechecker.sizeOf(t) / @bitSizeOf(c_char) });
}

pub fn evalNewTuple(self: *Folder, range: defines.Range) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const args = range;

    var fields = self.typechecker.arena.allocator().alloc(types.FieldInfo, args.len())
        catch return Error.AllocatorFailure;

    for (args.start..args.end, 0..) |ptr, idx| {
        const exprPtr = ast.extra[ptr];
        const fieldType = self.getValue(try self.expectType(exprPtr)).Type;

        const name = std.fmt.allocPrint(self.typechecker.arena.allocator(), "_{d}", .{idx})
            catch return Error.AllocatorFailure;

        fields[idx] = .{
            .name = try self.typechecker.builder.internString(name),
            .isComptime = self.typechecker.typeTable.get(fieldType).isComptime(&self.typechecker.typeTable.slice()),
            .public = true,
            .valueType = fieldType,
            .default = null,
        };
    }

    const newType = TypeInfo{
        .Struct = .{
            .name = try self.generateRandomName(.Tuple),
            .fields = fields,
            .definitions = &.{},
            .expr = 0,
            .mutable = false,
            .scope = 0,
            .isTuple = true,
            .source = self.typechecker.currentFile,
        },
    };

    return self.appendValue(.{
        .Type = try self.typechecker.registerType(newType),
    });
}

pub fn evalTypeName(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'typeName' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    return self.appendValue(switch (self.getValue(try self.eval(ast.extra[args.at(0)], null))) {
        .Type => |t| .{
            .String = .{
                .type = .Cole,
                .str = self.typechecker.builder.getInternedString(
                    self.typechecker.typenameMap.get(t) orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                ),
            },
        },
        .Function => |func| .{
            .String = .{
                .type = .Cole,
                .str = self.typechecker.builder.getInternedString(func.name),
            }
        },
        else => {
            self.report("Expected a type expression.", .{});
            return Error.TypeMismatch;
        },
    });
}

pub fn evalCompileError(self: *Folder, extraPtr: defines.OpaquePtr) Error {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'compileError' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const message = switch (self.getValue(try self.eval(ast.extra[args.at(0)], null))) {
        .String => |str| str,
        else => {
            self.report("Expected a string message in compile error.", .{});
            return Error.TypeMismatch;
        },
    };

    self.report("USERSPACE ERROR: {s}", .{message.str});
    return Error.UserspaceError;
}

pub fn evalSourceInfo(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };
    
    if (args.len() != 0) {
        self.report("'src' expects no arguments, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    const typeID = self.typechecker.findType("builtin::SourceInfo")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());

    return self.appendValue(.{
        .Struct = .{
            .Type = typeID,
            .Fields = Fields: {
                const tokens = self.typechecker.context.getTokens(self.typechecker.currentFile);

                const lastToken = self.typechecker.lastToken;
                const position = tokens.get(lastToken).position(self.typechecker.context, self.typechecker.currentFile);

                const start: u32 = @intCast(self.memory.items.len);
                _ = try self.appendValue(.{
                    .String = .{
                        .type = .Cole,
                        .str = self.typechecker.context.filenameMap.items[self.typechecker.currentFile],
                    }
                });
                _ = try self.appendValue(.{ .Int = position.line });
                _ = try self.appendValue(.{ .Int = position.column });

                break :Fields .{
                    .start = start,
                    .end = start + 3,
                };
            },
        }
    });
}

pub fn evalBuildInfo(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };
    
    if (args.len() != 0) {
        self.report("'buildInfo' expects no arguments, received {d}.", .{args.len()});
        return Error.ArgumentCountMismatch;
    }

    const typeID = self.typechecker.findType("builtin::BuildInfo")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());
    const typeInfo = self.typechecker.typeTable.get(typeID).Struct;

    return self.appendValue(.{
        .Struct = .{
            .Type = typeID,
            .Fields = Fields: {
                const start: u32 = @intCast(self.memory.items.len);
                _ = try self.appendValue(.{
                    .Bool = self.typechecker.context.settings.buildInfo.isDebug
                });
                _ = try self.appendValue(.{
                    .Enum = .{
                        .Type = typeInfo.fields[1].valueType,
                        .Value = @intFromEnum(self.typechecker.context.settings.buildInfo.optimization),
                    },
                });
                _ = try self.appendValue(.{
                    .Enum = .{
                        .Type = typeInfo.fields[2].valueType,
                        .Value = @intFromEnum(self.typechecker.context.settings.buildInfo.backend),
                    },
                });
                _ = try self.appendValue(.{
                    .Enum = .{
                        .Type = typeInfo.fields[3].valueType,
                        .Value = @intFromEnum(self.typechecker.context.settings.buildInfo.target),
                    },
                });
                _ = try self.appendValue(.{
                    .Enum = .{
                        .Type = typeInfo.fields[4].valueType,
                        .Value = @intFromEnum(self.typechecker.context.settings.buildInfo.platform),
                    },
                });

                break :Fields .{
                    .start = start,
                    .end = start + 5,
                };
            },
        }
    });

}

pub fn evalTypeInfo(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };
    
    if (args.len() != 1) {
        self.report("'typeInfo' expects a single expression argument, received {d}.", .{args.len()});
        return Error.ArgumentCountMismatch;
    }

    const received = try self.expectType(ast.extra[args.at(0)]);
    const typeID = self.getValue(received).Type;
    const typeToGetInfoOf = self.typechecker.typeTable.get(typeID);
    const typeInfoTag = typeInfoTag: {
        const tags = self.typechecker.typeTable.get(
            self.typechecker.typeTable.get(
                self.typechecker.findType("builtin::TypeInfo").?
            ).Union.tag
        ).Enum.fields;

        const name = @tagName(typeToGetInfoOf);

        for (tags) |tag| {
            if (std.mem.eql(u8, name, tag.name)) {
                break :typeInfoTag tag.value;
            }
        }

        return common.debug.ShouldBeImpossible(undefined, @src());
    };

    const typeInfo = Comptime.Value{
        .Union = .{
            .Type = self.typechecker.findType("builtin::TypeInfo")
                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
            .Tag = typeInfoTag,
            .Value = Value: {
                break :Value try self.appendValue(switch (typeToGetInfoOf) {
                    .Type, .Noreturn,
                    .EnumLiteral, .ComptimeFloat,
                    .ComptimeInt => break :Value @intFromEnum(Comptime.Value.Implicit.Void),

                    .Bool, .Void, .CInt, .CUInt,
                    .CChar, .CUChar, .CLong,
                    .CULong, .CShort, .CUShort, .CSize,
                    .Any => .{ .Bool = typeToGetInfoOf.isMutable() },

                    .Float => |flt| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Float")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = flt.mutable });
                                _ = try self.appendValue(.{ .Int = flt.size });
                                break :range .{ .start = start, .end = start + 2 };
                            },
                        },
                    },

                    .Pointer => |ptr| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Pointer")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const ptrType = self.typechecker.typeTable.get(
                                    self.typechecker.findType("builtin::Pointer")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src())
                                ).Struct;

                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = ptr.mutable });
                                _ = try self.appendValue(.{ .Type = ptr.child });
                                _ = try self.appendValue(.{
                                    .Enum = .{
                                        .Type = ptrType.fields[2].valueType,
                                        .Value = @intFromEnum(ptr.size),
                                    },
                                });
                                break :range .{ .start = start, .end = start + 3 };
                            },
                        },
                    },

                    .Array => |arr| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Array")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = arr.mutable });
                                _ = try self.appendValue(.{ .Type = arr.child });
                                _ = try self.appendValue(.{ .Int = arr.len });
                                break :range .{ .start = start, .end = start + 3 };
                            },
                        },
                    },

                    .Integer => |int| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Integer")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = int.mutable });
                                _ = try self.appendValue(.{ .Int = int.size });
                                _ = try self.appendValue(.{ .Bool = int.signed });
                                break :range .{ .start = start, .end = start + 3 };
                            },
                        },
                    },

                    .Enum => |enm| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Enum")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const fieldsSlice = try self.buildEnumFieldSlice(enm.fields);
                                const defsSlice = try self.buildFieldInfoSlice(enm.definitions);

                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = enm.mutable });
                                _ = try self.appendValue(.{
                                    .String = .{
                                        .type = .Cole,
                                        .str = self.typechecker.builder.getInternedString(enm.name),
                                    },
                                });
                                _ = try self.appendValue(fieldsSlice);
                                _ = try self.appendValue(defsSlice);

                                break :range .{ .start = start, .end = start + 4 };
                            },
                        },
                    },

                    .Function => |func| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Function")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const argSliceType = self.typechecker.findType("[]type")
                                    orelse return common.debug.ShouldBeImpossible(undefined, @src());
                                const sliceStart: u32 = @intCast(self.memory.items.len);
                                for (func.argTypes) |argTypeID| {
                                    _ = try self.appendValue(.{ .Type = argTypeID });
                                }
                                const argsSlice = Comptime.Value{
                                    .Slice = .{
                                        .Type = argSliceType,
                                        .To = sliceStart,
                                        .Size = @intCast(func.argTypes.len),
                                    },
                                };

                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = func.mutable });
                                _ = try self.appendValue(.{ .Bool = func.isComptime });
                                _ = try self.appendValue(.{ .Bool = func.variadic });
                                _ = try self.appendValue(argsSlice);
                                _ = try self.appendValue(.{ .Type = func.returnType });
                                break :range .{ .start = start, .end = start + 5 };
                            },
                        },
                    },

                    .Struct => |str| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Struct")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const fieldsSlice = try self.buildFieldInfoSlice(str.fields);
                                const defsSlice = try self.buildFieldInfoSlice(str.definitions);

                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = str.mutable });
                                _ = try self.appendValue(.{
                                    .String = .{
                                        .type = .Cole,
                                        .str = self.typechecker.builder.getInternedString(str.name),
                                    },
                                });
                                _ = try self.appendValue(fieldsSlice);
                                _ = try self.appendValue(defsSlice);
                                _ = try self.appendValue(.{ .Bool = str.isTuple });
                                break :range .{ .start = start, .end = start + 5 };
                            },
                        },
                    },

                    .Union => |uni| Comptime.Value{
                        .Struct = .{
                            .Type = self.typechecker.findType("builtin::Union")
                                        orelse return common.debug.ShouldBeImpossible(undefined, @src()),
                            .Fields = range: {
                                const fieldsSlice = try self.buildFieldInfoSlice(uni.fields);
                                const defsSlice = try self.buildFieldInfoSlice(uni.definitions);

                                const start: u32 = @intCast(self.memory.items.len);
                                _ = try self.appendValue(.{ .Bool = uni.isTagged });
                                _ = try self.appendValue(.{ .Type = uni.tag });
                                _ = try self.appendValue(.{ .Bool = uni.mutable });
                                _ = try self.appendValue(.{
                                    .String = .{
                                        .type = .Cole,
                                        .str = self.typechecker.builder.getInternedString(uni.name),
                                    },
                                });
                                _ = try self.appendValue(fieldsSlice);
                                _ = try self.appendValue(defsSlice);
                                break :range .{ .start = start, .end = start + 6 };
                            },
                        },
                    },
                });
            },
        },
    };

    return self.appendValue(typeInfo);
}

fn buildFieldInfoValue(self: *Folder, field: types.FieldInfo) Error!Comptime.Value {
    const fieldInfoType = self.typechecker.findType("builtin::FieldInfo")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());

    const defaultType = self.typechecker.typeTable.get(fieldInfoType).Struct.fields[4].valueType;
    const defaultUnion = self.typechecker.typeTable.get(defaultType).Union;
    const defaultTag = self.typechecker.typeTable.get(defaultUnion.tag).Enum;

    const someTag = for (defaultTag.fields) |tag| {
        if (std.mem.eql(u8, tag.name, "Some")) break tag.value;
    } else return common.debug.ShouldBeImpossible(undefined, @src());

    const noneTag = for (defaultTag.fields) |tag| {
        if (std.mem.eql(u8, tag.name, "None")) break tag.value;
    } else return common.debug.ShouldBeImpossible(undefined, @src());

    // Keep the payload pointer outside the contiguous FieldInfo field range.
    const defaultPayload = if (field.default) |value| payload: {
        const payloadIndex = @as(usize, someTag) + @intFromBool(defaultUnion.isTagged);
        const payloadType = defaultUnion.fields[payloadIndex].valueType;
        break :payload try self.appendValue(.{
            .Pointer = .{
                .Type = payloadType,
                .To = value,
            },
        });
    } else null;

    const defaultValue: Comptime.Value = if (defaultPayload) |payload| .{
        .Union = .{
            .Type = defaultType,
            .Tag = someTag,
            .Value = payload,
        },
    } else .{
        .Union = .{
            .Type = defaultType,
            .Tag = noneTag,
            .Value = @intFromEnum(Comptime.Value.Implicit.Void),
        },
    };

    return Comptime.Value{
        .Struct = .{
            .Type = fieldInfoType,
            .Fields = range: {
                const start: u32 = @intCast(self.memory.items.len);
                _ = try self.appendValue(.{ .Bool = field.public });
                _ = try self.appendValue(.{
                    .String = .{
                        .type = .Cole,
                        .str = self.typechecker.builder.getInternedString(field.name),
                    },
                });
                _ = try self.appendValue(.{ .Type = field.valueType });
                _ = try self.appendValue(.{ .Bool = field.isComptime });
                _ = try self.appendValue(defaultValue);
                break :range .{ .start = start, .end = start + 5 };
            },
        },
    };
}

pub fn evalNewType(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    if (args.len() != 1) {
        self.report("'newType' expects a single expression argument, received {d}.", .{args.len()});
        return Error.ArgumentCountMismatch;
    }

    const infoTypeID = self.typechecker.findType("builtin::TypeInfo")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());

    const info = switch (self.getValue(try self.eval(ast.extra[args.at(0)], infoTypeID))) {
        .Union => |uni| uni,
        .Undefined => {
            self.report("'newType' received an undefined 'TypeInfo'.", .{});
            return Error.UseOfUndefinedValue;
        },
        else => {
            self.report("'newType' expects a 'builtin::TypeInfo' value.", .{});
            return Error.TypeMismatch;
        },
    };

    const tagName = for (
        self.typechecker.typeTable.get(self.typechecker.typeTable.get(infoTypeID).Union.tag).Enum.fields
    ) |field| {
        if (field.value == info.Tag) break field.name;
    } else return common.debug.ShouldBeImpossible(undefined, @src());

    const tag = std.meta.stringToEnum(std.meta.Tag(TypeInfo), tagName)
        orelse return common.debug.ShouldBeImpossible(undefined, @src());

    const newType: TypeInfo = switch (tag) {
        inline .ComptimeInt, .ComptimeFloat, .EnumLiteral, .Noreturn, .Type => |t|
            @unionInit(TypeInfo, @tagName(t), {}),

        inline .Bool, .Void, .CInt, .CUInt, .CChar, .CUChar,
        .CLong, .CULong, .CShort, .CUShort, .CSize, .Any => |t|
            @unionInit(TypeInfo, @tagName(t), try self.newTypeBool(self.getValue(info.Value))),

        .Pointer => ptr: {
            const val = self.getValue(info.Value);
            const size = switch (try self.newTypeField(val, 2)) {
                .Enum => |e| std.enums.fromInt(@FieldType(types.Pointer, "size"), e.Value) orelse {
                    self.report("Invalid pointer size tag '{d}'.", .{e.Value});
                    return Error.InvalidEnumeration;
                },
                else => return common.debug.ShouldBeImpossible(undefined, @src()),
            };

            break :ptr .{
                .Pointer = .{
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .child = try self.newTypeTypeID(try self.newTypeField(val, 1)),
                    .size = size,
                },
            };
        },

        .Array => arr: {
            const val = self.getValue(info.Value);
            const len = try self.newTypeInt(try self.newTypeField(val, 2));

            break :arr .{
                .Array = .{
                    .isCStyle = false,
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .child = try self.newTypeTypeID(try self.newTypeField(val, 1)),
                    .len = std.math.cast(u32, len) orelse {
                        self.report("Array length '{d}' is out of the supported range.", .{len});
                        return Error.SizeViolation;
                    },
                },
            };
        },

        .Float => flt: {
            const val = self.getValue(info.Value);
            const size = try self.newTypeInt(try self.newTypeField(val, 1));

            if (size != 32 and size != 64) {
                self.report("Float bit size '{d}' is not supported, expected 32 or 64.", .{size});
                return Error.InvalidSpecifier;
            }

            break :flt .{
                .Float = .{
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .size = @intCast(size),
                },
            };
        },

        .Integer => int: {
            const val = self.getValue(info.Value);
            const size = try self.newTypeInt(try self.newTypeField(val, 1));

            break :int .{
                .Integer = .{
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .size = std.math.cast(u8, size) orelse {
                        self.report("Integer bit size '{d}' is out of the supported range.", .{size});
                        return Error.IntegerOverflow;
                    },
                    .signed = try self.newTypeBool(try self.newTypeField(val, 2)),
                },
            };
        },

        .Function => func: {
            const val = self.getValue(info.Value);

            const argSlice = try self.newTypeSlice(try self.newTypeField(val, 3));
            const argTypes = self.typechecker.arena.allocator().alloc(TypeID, argSlice.Size)
                catch return Error.AllocatorFailure;
            for (argTypes, 0..) |*arg, idx| {
                arg.* = try self.newTypeTypeID(self.getValue(argSlice.at(@intCast(idx))));
            }

            break :func .{
                .Function = .{
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .isComptime = try self.newTypeBool(try self.newTypeField(val, 1)),
                    .variadic = try self.newTypeBool(try self.newTypeField(val, 2)),
                    .argTypes = argTypes,
                    .returnType = try self.newTypeTypeID(try self.newTypeField(val, 4)),
                },
            };
        },

        .Enum => enm: {
            const val = self.getValue(info.Value);

            const definitions = try self.newTypeFieldInfos(try self.newTypeField(val, 3));
            if (definitions.len != 0) return self.newTypeDefinitionsUnsupported();

            break :enm .{
                .Enum = .{
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .name = try self.newTypeName(try self.newTypeField(val, 1), .Enum),
                    .fields = try self.newTypeEnumFields(try self.newTypeField(val, 2)),
                    .definitions = definitions,
                    .scope = 0,
                    .expr = 0,
                    .source = self.typechecker.currentFile,
                },
            };
        },

        .Struct => str: {
            const val = self.getValue(info.Value);

            const definitions = try self.newTypeFieldInfos(try self.newTypeField(val, 3));
            if (definitions.len != 0) return self.newTypeDefinitionsUnsupported();

            break :str .{
                .Struct = .{
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 0)),
                    .name = try self.newTypeName(try self.newTypeField(val, 1), .Struct),
                    .fields = try self.newTypeFieldInfos(try self.newTypeField(val, 2)),
                    .definitions = definitions,
                    .isTuple = try self.newTypeBool(try self.newTypeField(val, 4)),
                    .scope = 0,
                    .expr = 0,
                    .source = self.typechecker.currentFile,
                },
            };
        },

        .Union => uni: {
            const val = self.getValue(info.Value);

            const definitions = try self.newTypeFieldInfos(try self.newTypeField(val, 5));
            if (definitions.len != 0) return self.newTypeDefinitionsUnsupported();

            const isTagged = try self.newTypeBool(try self.newTypeField(val, 0));
            const tagType = try self.newTypeTypeID(try self.newTypeField(val, 1));
            if (self.typechecker.typeTable.get(tagType) != .Enum) {
                self.report("The 'tag' of a union must be an enumeration type.", .{});
                return Error.TypeMismatch;
            }

            const fields = try self.newTypeFieldInfos(try self.newTypeField(val, 4));
            const userFields = fields.len - @intFromBool(isTagged and fields.len != 0);
            if (userFields <= 1) {
                self.report("Pointless definition of union type with {d} field{s}.", .{
                    userFields,
                    if (userFields == 1) "" else "s",
                });
                return Error.PointlessUnionDefinition;
            }

            break :uni .{
                .Union = .{
                    .isTagged = isTagged,
                    .tag = tagType,
                    .mutable = try self.newTypeBool(try self.newTypeField(val, 2)),
                    .name = try self.newTypeName(try self.newTypeField(val, 3), .Union),
                    .fields = fields,
                    .definitions = definitions,
                    .scope = 0,
                    .expr = 0,
                    .source = self.typechecker.currentFile,
                },
            };
        },
    };

    return self.appendValue(.{
        .Type = try self.typechecker.registerType(newType),
    });
}

fn newTypeDefinitionsUnsupported(self: *Folder) Error {
    self.report("'newType' does not support types with definitions.", .{});
    return Error.NotImplemented;
}

fn newTypeField(self: *Folder, value: Comptime.Value, idx: u32) Error!Comptime.Value {
    const field = switch (value) {
        .Struct => |str| self.getValue(str.Fields.at(idx)),
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    if (field == .Undefined) {
        self.report("Use of a default value in 'TypeInfo' passed to 'newType'.", .{});
        return Error.UseOfUndefinedValue;
    }

    return field;
}

fn newTypeBool(self: *Folder, value: Comptime.Value) Error!bool {
    return switch (value) {
        .Bool => |b| b,
        .Undefined => {
            self.report("Use of a default value in 'TypeInfo' passed to 'newType'.", .{});
            return Error.UseOfUndefinedValue;
        },
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

fn newTypeInt(self: *Folder, value: Comptime.Value) Error!i64 {
    _ = self;
    return switch (value) {
        .Int => |i| i,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

fn newTypeTypeID(self: *Folder, value: Comptime.Value) Error!TypeID {
    _ = self;
    return switch (value) {
        .Type => |t| t,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

fn newTypeString(self: *Folder, value: Comptime.Value) Error![]const u8 {
    _ = self;
    return switch (value) {
        .String => |s| s.str,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

fn newTypeSlice(self: *Folder, value: Comptime.Value) Error!@FieldType(Comptime.Value, "Slice") {
    _ = self;
    return switch (value) {
        .Slice => |s| s,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

fn newTypeName(self: *Folder, value: Comptime.Value, comptime mode: @TypeOf(.EnumLiteral)) Error!defines.StringPtr {
    // const name = try self.newTypeString(value);
    // if (name.len == 0) return self.generateRandomName(mode);
    // return self.typechecker.builder.internString(name);
    _ = value;
    return self.generateRandomName(mode);
}

fn newTypeFieldInfos(self: *Folder, value: Comptime.Value) Error![]const types.FieldInfo {
    const slice = try self.newTypeSlice(value);
    const out = self.typechecker.arena.allocator().alloc(types.FieldInfo, slice.Size)
        catch return Error.AllocatorFailure;

    for (out, 0..) |*field, idx| {
        const item = self.getValue(slice.at(@intCast(idx)));
        const valueType = try self.newTypeTypeID(try self.newTypeField(item, 2));

        field.* = .{
            .public = try self.newTypeBool(try self.newTypeField(item, 0)),
            .name = try self.typechecker.builder.internString(
                try self.newTypeString(try self.newTypeField(item, 1))
            ),
            .valueType = valueType,
            .isComptime = self.typechecker.typeTable.get(valueType).isComptime(&self.typechecker.typeTable.slice()),
            .default = try self.newTypeFieldDefault(try self.newTypeField(item, 4)),
        };
    }

    return out;
}

fn newTypeFieldDefault(self: *Folder, value: Comptime.Value) Error!?Comptime.Value.Ptr {
    const default = switch (value) {
        .Union => |unionValue| unionValue,
        .Undefined => {
            self.report("Use of an undefined field default in 'TypeInfo' passed to 'newType'.", .{});
            return Error.UseOfUndefinedValue;
        },
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    const defaultType = self.typechecker.typeTable.get(default.Type).Union;
    const tagType = self.typechecker.typeTable.get(defaultType.tag).Enum;

    const tagName = for (tagType.fields) |tag| {
        if (tag.value == default.Tag) break tag.name;
    } else return common.debug.ShouldBeImpossible(undefined, @src());

    if (std.mem.eql(u8, tagName, "None")) return null;
    if (!std.mem.eql(u8, tagName, "Some")) {
        return common.debug.ShouldBeImpossible(undefined, @src());
    }

    return switch (self.getValue(default.Value)) {
        .Pointer => |pointer| pointer.To,
        .Undefined => {
            self.report("Use of an undefined field-default pointer in 'TypeInfo' passed to 'newType'.", .{});
            return Error.UseOfUndefinedValue;
        },
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
}

fn newTypeEnumFields(self: *Folder, value: Comptime.Value) Error![]const types.EnumField {
    const slice = try self.newTypeSlice(value);
    const out = self.typechecker.arena.allocator().alloc(types.EnumField, slice.Size)
        catch return Error.AllocatorFailure;

    for (out, 0..) |*field, idx| {
        const item = self.getValue(slice.at(@intCast(idx)));
        const raw = try self.newTypeInt(try self.newTypeField(item, 1));

        field.* = .{
            .name = try self.newTypeString(try self.newTypeField(item, 0)),
            .value = std.math.cast(u32, raw) orelse {
                self.report("Enumeration value '{d}' is out of the supported range.", .{raw});
                return Error.IntegerOverflow;
            },
        };
    }

    return out;
}

pub fn evalTypeOf(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };
    
    if (args.len() != 1) {
        self.report("'typeOf' expects a single expression argument, received {d}.", .{
            args.len(),
        });
        return Error.ArgumentCountMismatch;
    }

    return self.appendValue(.{
        .Type = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null),
    });
}

fn evalTypeForwarding(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    _ = try self.typechecker.typecheckTypeForwarding(extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expressionList = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[expressionList],
        .end = ast.extra[expressionList + 1],
    };

    const typeToForward = self.getValue((try self.expectType(ast.extra[args.at(0)]))).Type;
    return self.expectDefined(ast.extra[args.at(1)], typeToForward);
}

fn evalExpressionList(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    const typeToInit = try self.typechecker.typecheckExpressionList(extraPtr, maybeExpected);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const range = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    if (maybeExpected == null and range.len() == 1) {
        return self.expectDefined(ast.extra[range.at(0)], null);
    }

    return self.constructFromList(typeToInit, range);
}

pub fn constructFromList(self: *Folder, typeID: TypeID, _range: defines.Range) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    var range = _range;
    
    if (range.len() == 1) {
        switch (self.typechecker.typeTable.get(typeID)) {
            .Struct, .Union => {
                const single = ast.extra[range.at(0)];
                const probe = self.typechecker.typecheckExpression(single, typeID);

                if (probe) |t| {
                    if (self.typechecker.suitable(typeID, t)) {
                        return self.expectDefined(single, typeID);
                    }
                } else |_| {}
            },
            else => { },
        }
    }

    return ret: switch (self.typechecker.typeTable.get(typeID)) {
        .Void => {
            for (range.start..range.end) |extra| {
                _ = try self.expectDefined(ast.extra[extra], typeID);
            }

            break :ret @intFromEnum(Comptime.Value.Implicit.Void);
        },
        .Enum => self.expectDefined(ast.extra[range.at(0)], typeID),
        .Struct => |str| self.constructStruct(ast, typeID, &str, range),
        .Union => |uni| self.constructUnion(ast, typeID, &uni, range),
        .Array => |arr| {
            while (range.len() != arr.len) {
                // @Beware trusting the typechecker to only allow
                // single item expression lists here.
                const exprPtr = ast.extra[range.at(0)];
                const expr = ast.expressions.get(exprPtr);
                range = switch (expr.type) {
                    .ExpressionList => .{
                        .start = ast.extra[expr.value],
                        .end = ast.extra[expr.value + 1],
                    },
                    else => return self.expectDefined(exprPtr, typeID),
                };
            }

            return self.constructArrayFromList(typeID, arr.child, range);
        },

        .Pointer => |ptr| if (ptr.size == .Slice) slice: {
            if (range.len() == 1) {
                const single = ast.extra[range.at(0)];

                if (self.typechecker.singleItemConverts(single, typeID)) {
                    break :slice self.expectDefined(single, typeID);
                }
            }

            break :slice self.constructSliceFromList(typeID, ptr.child, range);
        } else self.eval(ast.extra[range.at(0)], typeID),

        .Type => {
            return self.evalNewTuple(range);
        },

        .Noreturn, .CChar, .CUChar, .CInt, .CLong,
        .CShort, .CSize, .CUInt, .CULong, .CUShort,
        .Function,
        .Bool, .Float, .Integer,
        .ComptimeInt, .ComptimeFloat => self.expectDefined(ast.extra[range.at(0)], typeID),
        else => common.debug.ShouldBeImpossible(self.typechecker.context.log, @src())
    };
}

fn constructStruct(
    self: *Folder,
    ast: *const Parser.AST,
    typeID: TypeID,
    str: *const types.Struct,
    range: defines.Range,
) Error!Comptime.Value.Ptr {
    const addrs = self.arena.allocator().alloc(Comptime.Value.Ptr, range.len())
        catch return Error.AllocatorFailure;

    for (0..range.len()) |idx| {
        if (ast.extra[range.at(@intCast(idx))] == 0) {
            addrs[idx] = str.fields[idx].default.?;
        }
        else {
            addrs[idx] = try self.eval(
                ast.extra[range.at(@intCast(idx))],
                str.fields[idx].valueType
            );
        }
    }

    const start = self.memory.items.len;
    for (addrs) |addr| {
        _ = try self.appendValue(self.getValue(addr));
    }

    return self.appendValue(.{
        .Struct = .{
            .Type = typeID,
            .Fields = defines.Range{
                .start = @intCast(start),
                .end = @intCast(self.memory.items.len),
            },
        },
    });
}

fn constructUnion(
    self: *Folder,
    ast: *const Parser.AST,
    typeID: TypeID,
    uni: *const types.Union,
    range: defines.Range,
) Error!Comptime.Value.Ptr {
    const tag = self.getValue(try self.eval(ast.extra[range.at(0)], uni.tag)).Enum.Value;
    const fieldType = uni.fields[tag + 1].valueType;
    const value = try self.constructFromList(fieldType, range.subRange(1));

    return self.appendValue(.{
        .Union = .{
            .Type = typeID,
            .Tag = tag,
            .Value = value,
        },
    });
}

fn constructSliceFromList(self: *Folder, arr: TypeID, child: TypeID, range: defines.Range) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const addrs = self.arena.allocator().alloc(Comptime.Value.Ptr, range.len())
        catch return Error.AllocatorFailure;

    for (range.start..range.end, 0..) |ptr, idx| {
        addrs[idx] = try self.eval(ast.extra[ptr], child);
    }

    const address = self.memory.items.len;
    for (addrs) |addr| {
        _ = try self.appendValue(self.getValue(addr));
    }

    return self.appendValue(.{
        .Slice = .{
            .Type = arr,
            .To = @intCast(address),
            .Size = range.len(),
        },
    });

}

fn constructArrayFromList(self: *Folder, arr: TypeID, child: TypeID, range: defines.Range) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const addrs = self.arena.allocator().alloc(Comptime.Value.Ptr, range.len())
        catch return Error.AllocatorFailure;

    for (range.start..range.end, 0..) |ptr, idx| {
        addrs[idx] = try self.eval(ast.extra[ptr], child);
    }

    const address = self.memory.items.len;
    for (addrs) |addr| {
        _ = try self.appendValue(self.getValue(addr));
    }

    return self.appendValue(.{
        .Slice = .{
            .Type = arr,
            .To = @intCast(address),
            .Size = range.len(),
        },
    });
}

fn evalScoping(self: *Folder, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    if (self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = expr,
    }, 0))) |decl| {
        return self.evalDecl(decl, null);
    }

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const extraPtr = ast.expressions.items(.value)[expr];

    _ = try self.typechecker.typecheckScoping(expr);
    const res = self.getValue(try self.expectType(ast.extra[extraPtr])).Type;

    const isAnon = self.typechecker.builder.getInternedString(
        self.typechecker.typenameMap.get(res)
            orelse return common.debug.ShouldBeImpossible(undefined, @src()),
    )[0] == '$';

    const member =
        if (isAnon) tokens.get(ast.extra[extraPtr + 1]).lexeme(self.typechecker.context, ast.tokens)
        else std.fmt.allocPrint(self.arena.allocator(),
            "{s}::{s}", .{
            try self.typechecker.typeName(self.arena.allocator(), res),
            tokens.get(ast.extra[extraPtr + 1]).lexeme(self.typechecker.context, ast.tokens),
        }) catch return Error.AllocatorFailure;

    const scope = switch (self.typechecker.typeTable.get(res)) {
        .Enum => |enm| ret: {
            const lastColon = std.mem.findScalarLast(u8, member, ':');
            const searchFor = if (lastColon) |lc| member[lc+1..] else member;
            if (try self.typechecker.tryGetFieldIndex(res, try self.typechecker.builder.internString(searchFor))) |found| {
                return self.appendValue(.{
                    .Enum = .{
                        .Type = res,
                        .Value = enm.fields[found].value,
                    },
                });
            }

            break :ret enm.scope;
        },
        .Struct => |str| str.scope,
        .Union => |uni| uni.scope,
        else => {
            self.report("Attempt to scope on type '{s}', which contains no scope.", .{
                try self.typechecker.typeName(self.arena.allocator(), res),
            });
            return Error.ScopingOnNonScopedType;
        },
    };

    return self.evalDecl(self.typechecker.symbols.lookup.get(.{
        .scope = scope,
        .name = member,
    }) orelse return common.debug.ShouldBeImpossible(undefined, @src()), null);
}

pub fn evalCall(self: *Folder, extraPtr: defines.OpaquePtr, maybeExpected: ?TypeID, expr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    _ = try self.typechecker.typecheckCall(extraPtr, maybeExpected, expr);

    if (self.typechecker.symbols.resolutionMap.get(toKey(.{
        .file = self.typechecker.currentFile,
        .expr = ast.extra[extraPtr], 
    }, 0))) |builtinPtr| blk: {
        const decl = self.typechecker.symbols.declarations.get(builtinPtr);

        if (decl.kind != .Builtin) {
            break :blk;
        }

        if (Builtin.isBuiltinType(decl.type)) {
            break :blk;
        }

        return self.evalBuiltinCall(extraPtr, decl.type, maybeExpected, expr);
    }

    const calleePtr = ast.extra[extraPtr];

    const member = self.typechecker.memberCallee(calleePtr);

    const maybeFunction =
        if (member != null and !member.?.generic) blk: {
            const decl = member.?.decl;
            const prevInst = self.currentInstantiation;
            self.currentInstantiation = self.typechecker.symbols.getDecl(decl).scope;
            defer self.currentInstantiation = prevInst;

            break :blk self.memory.items[try self.evalDecl(decl, null)];
        }
        else self.memory.items[(try self.expectDefined(calleePtr, null))];

    const function = switch (maybeFunction) {
        .Type => |id| {
            return self.evalExpressionList(
                ast.expressions.items(.value)[ast.extra[extraPtr + 1]],
                id,
            );
        },
        .Function => maybeFunction.Function,
        else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    };

    const prevs = self.typechecker.currentFile;
    self.typechecker.currentFile = function.source;

    const prevt = self.typechecker.lastToken;
    self.typechecker.lastToken = 1;

    if (self.typechecker.hasMetadata(function.expr, "@extern")) {
        self.typechecker.currentFile = prevs;
        self.report("Attempt to comptime execute external function '{s}'", .{
            self.typechecker.builder.getInternedString(function.name),
        });
        return Error.ComptimeNotPossible;
    }

    self.typechecker.currentFile = prevs;
    self.typechecker.lastToken = prevt;

    const signature = self.typechecker.typeTable.get(function.signature).Function;

    const argsListPtr = ast.extra[extraPtr + 1];
    const argsList: defines.OpaquePtr = ast.expressions.items(.value)[argsListPtr];

    const argsRange = defines.Range{
        .start = ast.extra[argsList],
        .end = ast.extra[argsList + 1],
    };

    const offset: usize = if (member != null) 1 else 0;

    var args = self.arena.allocator().alloc(Comptime.Value.Ptr, argsRange.len() + offset)
        catch return Error.AllocatorFailure;

    if (member != null) {
        if (signature.argTypes.len == 0) {
            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        }

        const selfType = signature.argTypes[0];
        const objPtr = member.?.object;
        const objType = try self.typechecker.typecheckExpression(objPtr, null);
        const obj = try self.expectDefined(objPtr, null);

        args[0] = recv: {
            if (self.typechecker.suitable(selfType, objType)) break :recv obj;

            switch (self.typechecker.typeTable.get(objType)) {
                .Pointer => |ptr| if (ptr.size != .Slice and self.typechecker.suitable(selfType, ptr.child)) {
                    switch (self.getValue(obj)) {
                        .Pointer => |p| break :recv p.To,
                        else => { },
                    }
                },
                else => { },
            }

            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        };
    }

    for (argsRange.start..argsRange.end, offset..) |ptr, idx| {
        args[idx] =
            if (ast.extra[@intCast(ptr)] == 0) function.defaults[idx].?
            else try self.eval(ast.extra[@intCast(ptr)], signature.argTypes[idx]);
    }

    const prev = self.setFlag(.InComptimeCall, true);
    defer _ = self.setFlag(.InComptimeCall, prev);

    const prevVolatile = self.setFlag(.Volatile, false);
    defer _ = self.setFlag(.Volatile, prevVolatile);

    return self.typechecker.executer.executeCall(function, args);
}


fn evalIndexing(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    _ = try self.typechecker.typecheckIndexing(extraPtr);

    const lValue = self.getFlag(.LValue);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const slicePtr = try self.expectDefined(ast.extra[extraPtr], null);
    const slice = self.getValue(slicePtr);

    const indexPtr = try self.expectDefined(ast.extra[extraPtr + 1], null);
    const index = self.getValue(indexPtr);

    const size = switch (slice) {
        .Slice => |s| s.Size,
        .String => |s| s.str.len,
        .Pointer => |ptr|
            if (lValue) {
                const ptrType = TypeInfo{
                    .Pointer = .{
                        .mutable = true,
                        .child = self.typechecker.typeTable.get(ptr.Type).Pointer.child,
                        .size = .Single,
                    },
                };
                const ptrTypeID = (try self.typechecker.registerType(ptrType));

                return self.appendValue(.{
                    .Pointer = .{
                        .Type = ptrTypeID,
                        .To = @intCast(ptr.To + index.Int),
                    },
                });
            }
            else return @intCast(ptr.To + index.Int),
        else => {
            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        },
    };

    if (size <= index.Int) {
        self.report("Index out of bounds. Size: {d}, Index: {d}.", .{
            size,
            index.Int,
        });
        return Error.IndexOutOfBounds;
    }

    return
        if (lValue) ret: switch (slice) {
            .String => {
                self.report("Attempt to mutate immutable string literal.", .{});
                break :ret Error.MutabilityViolation;
            },
            .Slice => {
                const ptrType = TypeInfo{
                    .Pointer = .{
                        .mutable = true,
                        .child = self.typechecker.typeTable.get(slice.Slice.Type).Pointer.child,
                        .size = .Single,
                    },
                };
                const ptrTypeID = (try self.typechecker.registerType(ptrType));

                break :ret self.appendValue(.{
                    .Pointer = .{
                        .Type = ptrTypeID,
                        .To = slice.Slice.at(@intCast(index.Int)),
                    },
                });
            },
            else => common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
        }
        else switch (slice) {
            .String => |s| self.appendValue(.{
                .Int = s.str[@intCast(index.Int)],
            }),
            .Slice => slice.Slice.at(@intCast(index.Int)),
            else => common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
        };
}

fn evalMutType(self: *Folder, exprPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const innerType = try self.expectType(exprPtr);
    const inner = self.getValue(innerType);

    if (self.typechecker.canBeMutable(inner.Type)) {
        const typeInfo = self.typechecker.typeTable.get(inner.Type);
        const typeID = try self.typechecker.registerType(self.typechecker.makeMutable(typeInfo));

        return self.appendValue(.{
            .Type = typeID,
        });
    }
    else if (!self.typechecker.getFlag(.CanCycle)) {
        self.report("Redundant 'mut' specifier on already mutable type '{s}'.", .{
            try self.typechecker.typeName(self.typechecker.arena.allocator(), inner.Type)
        });
        return Error.InvalidSpecifier;
    }
    else {
        return innerType;
    }
}

fn evalArrType(self: *Folder, extraPtr: defines.OpaquePtr) Error!Comptime.Value.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const ptr = try self.expectDefined(ast.extra[extraPtr], null);
    const size = switch (self.getValue(ptr)) {
        .Int => |val|
            if (val <= std.math.maxInt(u32)) val
            else {
                self.report(
                    "Given value '{d}' exceeds the maximum supported array size of "
                    ++ "{d}.", .{
                        val,
                        std.math.maxInt(u32),
                    });
                return Error.SizeViolation;
            },
        else => {
            self.report("Expected a 'comptime_int' value as size specifier. Got '{s}' instead.", .{
                try self.typechecker.typeName(self.arena.allocator(),
                    try self.typechecker.typecheckValue(ptr, null),
                ),
            });
            return Error.TypeMismatch;
        },
    };

    const inner = self.getValue(try self.expectType(ast.extra[extraPtr + 1]));

    const newType = TypeInfo{
        .Array = .{
            .len = @intCast(size),
            .mutable = false,
            .child = inner.Type,
            .isCStyle = false,
        },
    };

    return self.appendValue(.{
        .Type = try self.typechecker.registerType(newType),
    });
}

pub fn expectType(self: *Folder, exprPtr: defines.ExpressionPtr) Error!Comptime.Value.Ptr {
    const prev = self.setFlag(.ComptimeBanned, false);
    defer _ = self.setFlag(.ComptimeBanned, prev);

    const valuePtr = try self.eval(exprPtr, Builtin.Type("type"));
    const value = self.getValue(valuePtr);

    return switch (value) {
        .Type => valuePtr,
        else => {
            self.report("Expected a type expression, got '{s}' instead.", .{
                try self.typechecker.typeName(
                    self.arena.allocator(),
                    try self.typechecker.typecheckValue(valuePtr, null)
                )
            });
            return Error.UnexpectedNonTypeExpression;
        }
    };
}

fn expectDefined(self: *Folder, exprPtr: defines.ExpressionPtr, maybeExpected: ?TypeID) Error!Comptime.Value.Ptr {
    const valuePtr = try self.eval(exprPtr, maybeExpected);
    const value = self.getValue(valuePtr);
    return switch (value) {
        .Undefined => {
            self.report("Attempt to perform operations o default value of type '{s}'.", .{
                try self.typechecker.typeName(self.arena.allocator(), try self.typechecker.typecheckValue(valuePtr, null))
            });
            return Error.UseOfUndefinedValue;
        },
        else => valuePtr,
    };
}

pub fn constructUndefined(self: *Folder, valueType: TypeID) Error!Comptime.Value.Ptr {
    return res: switch (self.typechecker.typeTable.get(valueType)) {
        .Type => self.appendValue(.{ .Undefined = valueType }),
        .Void, .Any, .Noreturn, .EnumLiteral => {
            self.report("Given type '{s}' can't be undefined.", .{
                try self.typechecker.typeName(self.arena.allocator(), valueType)
            });
            return Error.IllegalSyntax;
        },
        .Function => self.appendValue(.{ .Undefined = valueType }),
        .Enum => self.appendValue(.{ .Enum = .{ .Type = valueType, .Value = self.typechecker.typeTable.get(valueType).Enum.fields[0].value } }),
        .Bool => self.appendValue(.{ .Bool = false }),
        .CUInt, .CUChar, .CChar, .CLong, .CInt, .CShort, .CSize,
        .CULong, .CUShort, .Integer, .ComptimeInt  => self.appendValue(.{ .Int = 0 }),
        .Float, .ComptimeFloat => self.appendValue(.{ .Float = 0 }),
        .Pointer => |ptr| switch (ptr.size) {
            .Slice => switch (self.typechecker.typeTable.get(ptr.child)) {
                .Integer => |i|
                    if (i.size == 8 and !i.mutable) self.appendValue(.{ .String = .{
                        .type = .Cole,
                        .str = "",
                    }})
                    else self.appendValue(.{ .Undefined = valueType }),
                else => self.appendValue(.{ .Undefined = valueType }),
            },
            else => self.appendValue(.{ .Undefined = valueType }),
        },
        .Array => |arr| {
            const start: u32 = @intCast(self.memory.items.len);
            _ = self.memory.addManyAsSlice(self.arena.allocator(), arr.len)
                catch return Error.AllocatorFailure;

            for (start..start + arr.len) |ptr| {
                const v = self.getValue(try self.constructUndefined(arr.child));
                self.memory.items[ptr] = v;
            }

            break :res self.appendValue(.{
                .Slice = .{
                    .Type = valueType,
                    .Size = @intCast(arr.len),
                    .To = start,
                },
            });
        },
        .Struct => |str| {
            const start: u32 = @intCast(self.memory.items.len);
            _ = self.memory.addManyAsSlice(self.arena.allocator(), str.fields.len)
                catch return Error.AllocatorFailure;

            for (str.fields, 0..) |field, index| {
                const value = if (field.default) |default|
                    self.getValue(default)
                else
                    self.getValue(try self.constructUndefined(field.valueType));

                self.memory.items[start + index] = value;
            }

            break :res self.appendValue(.{
                .Struct = .{
                    .Type = valueType,
                    .Fields = .{
                        .start = start,
                        .end = @intCast(start + str.fields.len),
                    },
                },
            });
        },

        .Union => |uni| {
            const payloadIndex: usize = @intFromBool(uni.isTagged);

            if (uni.fields.len <= payloadIndex) {
                self.report("Cannot construct default value of empty union '{s}'.", .{
                    self.typechecker.builder.getInternedString(uni.name),
                });
                return Error.IllegalSyntax;
            }

            const payloadType = uni.fields[payloadIndex].valueType;

            const payload: Comptime.Value.Ptr = switch (self.typechecker.typeTable.get(payloadType)) {
                .Void => @intFromEnum(Comptime.Value.Implicit.Void),
                else => try self.constructUndefined(payloadType),
            };

            break :res self.appendValue(.{
                .Union = .{
                    .Type = valueType,
                    .Tag = 0,
                    .Value = payload,
                },
            });
        },
    };
}

pub fn generateRandomName(self: *Folder, comptime mode: @TypeOf(.EnumLiteral)) Error!u32 {
    const str = try self.generateRandomNameString(mode);
    return self.typechecker.builder.internString(str);
}

pub fn generateRandomNameString(self: *Folder, comptime mode: @TypeOf(.EnumLiteral)) Error![]u8 {
    const randint = self.rng.next();

    return std.fmt.allocPrint(self.arena.allocator(), "__anon_"++@tagName(mode)++"_{d}", .{
        randint
    }) catch Error.AllocatorFailure;
}

// @Beware, scope declarations must be comptime since they are technically
// top-level declarations.
fn handleScopeDecls(
    self: *Folder,
    scope: defines.ScopePtr,
    newScope: defines.ScopePtr,
    ast: *const Parser.AST,
    tokens: *const Lexer.TokenList.Slice,
    defRange: defines.Range,
) Error![]types.FieldInfo {
    const allocator = self.arena.allocator();

    const defsBuffer = allocator.alloc(types.FieldInfo, defRange.len()) catch return Error.AllocatorFailure;
    var defs = std.ArrayList(types.FieldInfo).initBuffer(defsBuffer);

    for (0..defRange.len()) |defIndex| {
        const defPtr = ast.extra[defRange.at(@intCast(defIndex))];
        const valPtr: defines.OpaquePtr = ast.statements.items(.value)[defPtr];
        const signature = ast.extra[valPtr];
        const sig = ast.signatures.get(signature);
        const symbolToken = tokens.get(sig.name);
        const symbolName = symbolToken.lexeme(self.typechecker.context, self.typechecker.currentFile);

        if (newScope != scope) {
            const declPtr = self.typechecker.symbols.lookup.get(.{
                .scope = scope,
                .name = symbolName,
            }) orelse renamed: {
                const owner = self.scopeTypes.get(scope)
                    orelse return common.debug.ShouldBeImpossible(undefined, @src());
                const ownerName = self.typechecker.builder.getInternedString(switch (self.typechecker.typeTable.get(owner)) {
                    .Struct => |s| s.name,
                    .Union => |u| u.name,
                    .Enum => |e| e.name,
                    else => return common.debug.ShouldBeImpossible(undefined, @src()),
                });
                const key = std.fmt.allocPrint(self.arena.allocator(), "{s}::{s}", .{ ownerName, symbolName })
                    catch return Error.AllocatorFailure;
                break :renamed self.typechecker.symbols.lookup.get(.{ .scope = scope, .name = key })
                    orelse return common.debug.ShouldBeImpossible(undefined, @src());
            };
            const decl = self.typechecker.symbols.getDecl(declPtr);

            const newDecl = try self.typechecker.symbols.declarations.addOne(self.typechecker.arena.allocator());
            self.typechecker.symbols.declarations.set(newDecl, decl);
            self.typechecker.symbols.declarations.items(.scope)[newDecl] = newScope;

            self.typechecker.symbols.lookup.put(self.typechecker.arena.allocator(), .{
                .scope = newScope,
                .name = symbolName,
            }, newDecl) catch return Error.AllocatorFailure;
        }

            
        const newName = try self.typechecker.builder.internString(symbolName);
        defs.appendAssumeCapacity(.{
            .public = sig.public,
            .name = newName,
            .valueType = comptime Builtin.Type("__incomplete"),
            .isComptime = false,
            .default = null,
        });
    }

    return defs.items;
}

fn resolveScopeDecls(
    self: *Folder,
    originalScope: defines.ScopePtr,
    instanceScope: defines.ScopePtr,
    ast: *const Parser.AST,
    tokens: *const Lexer.TokenList.Slice,
    defRange: defines.Range,
    typeID: TypeID,
) Error!void {
    if (!self.getFlag(.InComptimeCall)) return;

    var definitions: []types.FieldInfo = @constCast(switch (self.typechecker.typeTable.get(typeID)) {
        .Struct => |str| str.definitions,
        .Enum => |enm| enm.definitions,
        .Union => |uni| uni.definitions,
        else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    });

    const previousInstantiation = self.currentInstantiation;
    self.currentInstantiation = instanceScope;
    defer self.currentInstantiation = previousInstantiation;

    const previousDiscover = self.discoveringScope;
    self.discoveringScope = instanceScope;
    defer self.discoveringScope = previousDiscover;

    for (0..defRange.len()) |defIndex| {
        const defPtr = ast.extra[defRange.at(@intCast(defIndex))];
        const valPtr: defines.OpaquePtr = ast.statements.items(.value)[defPtr];
        const signature = ast.extra[valPtr];
        const sig = ast.signatures.get(signature);
        const symbolToken = tokens.get(sig.name);
        const symbolName = symbolToken.lexeme(self.typechecker.context, self.typechecker.currentFile);

        const instanceDecl = self.typechecker.symbols.lookup.get(.{
            .scope = instanceScope,
            .name = symbolName,
        });

        const originalDecl = self.typechecker.symbols.lookup.get(.{
            .scope = originalScope,
            .name = symbolName,
        });

        const declPtr = instanceDecl orelse originalDecl orelse
            return common.debug.ShouldBeImpossible(undefined, @src());
        const decl = self.typechecker.symbols.getDecl(declPtr);

        const parentBusy =
            if (decl.parent) |parent|
                if (self.typechecker.declCache.get(parent)) |entry| entry.status == .InProgress
                else false
            else false;

        if (!parentBusy) {
            definitions[defIndex].valueType = try self.typechecker.typecheckDecl(declPtr, null);
        }
    }
}

fn castValue(self: *Folder, valuePtr: Comptime.Value.Ptr, to: TypeID, _: bool) Error!Comptime.Value.Ptr {
    const value = self.getValue(valuePtr);

    if (Typechecker.determineExpected(to) == null) {
        return valuePtr;
    }

    const valueType = try self.typechecker.typecheckValueDirect(value, to);
    self.typechecker.assertCanCoerce(valueType, to) catch |err| {
        self.report("Given value of type {s} can't coerce to '{s}'.", .{
            try self.typechecker.typeName(undefined, valueType),
            try self.typechecker.typeName(undefined, to),
        });
        return err;
    };

    const newValue: Comptime.Value = switch (value) {
        .Pointer => |ptr| .{
            .Pointer = .{
                .Type = to,
                .To = ptr.To,
            },
        },
        .Function => |func| switch (self.typechecker.typeTable.get(to)) {
            .Type => .{ .Type = func.signature },
            .Function => .{
                .Function = .{
                    .args = func.args,
                    .body = func.body,
                    .name = func.name,
                    .signature = to,
                    .source = func.source,
                    .scope = func.scope,
                    .expr = func.expr,
                    .defaults = func.defaults,
                },
            },
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        },
        .Float => |fromFloat|
            if (self.typechecker.isFloat(to)) value
            else .{ .Int = @intFromFloat(fromFloat) },
        .Int => |fromInt| switch (self.typechecker.typeTable.get(to)) {
            .Pointer => .{
                .Pointer = .{
                    .Type = to,
                    .To = @intCast(fromInt),
                },
            },
            .Enum =>
                if (std.math.maxInt(u32) < fromInt) {
                    self.report("Given integer '{d}' is too big to be cast to '{s}'.", .{
                        fromInt,
                        try self.typechecker.typeName(undefined, to),
                    });
                    return Error.SizeMismatch;
                }
                else .{
                .Enum = .{
                    .Type = to,
                    .Value = @intCast(fromInt)
                }
            },
            else =>
                if (self.typechecker.isInt(to)) value
                else .{ .Float = @floatFromInt(fromInt) },
        },
        .Bool => |fromBool| switch (self.typechecker.typeTable.get(to)) {
            .Bool => value,
            else => .{ .Int = @intFromBool(fromBool) },
        },
        .Enum => |fromEnum| .{
            .Enum = .{
                .Type = to,
                .Value = fromEnum.Value,
            },
        },
        .Struct => |fromStruct| Comptime.Value{
            .Struct = .{
                .Type = to,
                .Fields = fromStruct.Fields,
            },
        },
        .Union => |fromUni| Comptime.Value{
            .Union = .{
                .Type = to,
                .Tag = fromUni.Tag,
                .Value = fromUni.Value,
            },
        },
        .Slice => |slice| switch (self.typechecker.typeTable.get(to)) {
            .Pointer => |ptr| switch (ptr.size) {
                .Single, .C => |size| .{
                    .Pointer = .{
                        .Type = self.typechecker.typeMap.getContext(TypeInfo{
                            .Pointer = .{
                                .mutable = self.typechecker.mutable(slice.Type), 
                                .size = size,
                                .child = switch (self.typechecker.typeTable.get(slice.Type)) {
                                    .Pointer => |slicePtr| slicePtr.child,
                                    .Array => |arr| arr.child,
                                    else => return common.debug.ShouldBeImpossible(undefined, @src()),
                                },
                            },
                        }, .{ .typeTable = &self.typechecker.typeTable }).?,
                        .To = slice.To,
                    },
                },
                .Slice => .{
                    .Slice = .{
                        .Size = slice.Size,
                        .To = slice.To,
                        .Type = to,
                    },
                },
            },
            .Array => |arr| .{
                .Slice = .{
                    .Type = to,
                    .Size = arr.len,
                    .To = slice.To,
                },
            },
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        },
        .Undefined => .{
            .Undefined = to, 
        },

        .Type =>
            if (self.typechecker.typeTable.get(to) == .Type) value
            else {
                self.report("Attempt to cast value of type 'type'.", .{});
                return Error.CastOfIncastableValue;
            },

        .String => |str| 
            if (self.typechecker.isCStr(to)) .{
                .String = .{
                    .type = .C,
                    .str = str.str,
                },
            }
            else .{
                .String = .{
                    .type = .Cole,
                    .str = str.str,
                },
            },

        else => {
            self.report("Attempt to cast value of type '{s}.'", .{@tagName(value)});
            return Error.CastOfIncastableValue;
        }
    };

    // @Beware destructive casting
    // self.memory.items[valuePtr] = newValue;
    return self.appendValue(newValue);
}

pub fn comptimeEq(self: *const Folder, lhs: Comptime.Value, rhs: Comptime.Value) bool {
    assert(std.meta.activeTag(lhs) == std.meta.activeTag(rhs));

    return switch (lhs) {
        .Int => lhs.Int == rhs.Int,
        .Float => lhs.Float == rhs.Float,
        .Slice => blk: {
            if (lhs.Slice.Size != rhs.Slice.Size) {
                break :blk false;
            }

            for (0..lhs.Slice.Size) |index| {
                const left = lhs.Slice.at(@intCast(index));
                const right = rhs.Slice.at(@intCast(index));
                if (!self.comptimeEq(self.getValue(left), self.getValue(right))) {
                    return false;
                }
            }

            return true;
        },
        .Enum => {
            assert(lhs.Enum.Type == rhs.Enum.Type);
            return lhs.Enum.Value == rhs.Enum.Value;
        },
        .Bool => lhs.Bool == rhs.Bool,
        .Type => self.typechecker.nominallyIdentical(lhs.Type, rhs.Type),
        .Function => lhs.Function.name == rhs.Function.name,
        .Pointer, .String => false,
        .Void => true,
        .Undefined => self.typechecker.nominallyIdentical(lhs.Undefined, rhs.Undefined),

        // @Bug This part is completely wrong, should compare fields instead.
        .Struct => self.typechecker.nominallyIdentical(lhs.Struct.Type, rhs.Struct.Type),
        .Union => self.typechecker.nominallyIdentical(lhs.Union.Type, rhs.Union.Type),
    };
}

fn report(self: *Folder, comptime fmt: []const u8, args: anytype) void {
    return self.typechecker.report("COMPTIME FOLDER: " ++ fmt, args);
}

pub fn getValue(self: *const Folder, address: defines.Offset) Comptime.Value {
    assert(address <= self.memory.items.len);
    return self.memory.items[address];
}

const VisitSet = struct {
    ids: [64]TypeID = undefined,
    len: usize = 0,

    fn visit(self: *VisitSet, id: TypeID) bool {
        for (self.ids[0..self.len]) |seen| {
            if (seen == id) return true;
        }
        if (self.len == self.ids.len) return true;
        self.ids[self.len] = id;
        self.len += 1;
        return false;
    }
};

pub fn isIncomplete(self: *const Folder, typeID: TypeID) bool {
    var visited: VisitSet = .{};
    return self.isIncompleteImpl(typeID, &visited);
}

fn isIncompleteImpl(self: *const Folder, typeID: TypeID, visited: *VisitSet) bool {
    if (typeID == Builtin.Type("__incomplete")) return true;
    if (visited.visit(typeID)) return false;

    return switch (self.typechecker.typeTable.get(typeID)) {
        .Pointer => |ptr| self.isIncompleteImpl(ptr.child, visited),
        .Array => |arr| self.isIncompleteImpl(arr.child, visited),
        .Struct => |str| self.anyFieldIncomplete(str.fields, visited),
        .Union => |uni| self.anyFieldIncomplete(uni.fields, visited),
        else => false,
    };
}

fn anyFieldIncomplete(self: *const Folder, fields: []const types.FieldInfo, visited: *VisitSet) bool {
    for (fields) |field| {
        if (self.isIncompleteImpl(field.valueType, visited)) return true;
    }
    return false;
}

pub fn resolveIncomplete(self: *Folder, typeID: TypeID, resolvedTo: TypeID) Error!TypeID {
    var visited: VisitSet = .{};
    return self.resolveIncompleteImpl(typeID, resolvedTo, &visited);
}

fn resolveIncompleteImpl(self: *Folder, typeID: TypeID, resolvedTo: TypeID, visited: *VisitSet) Error!TypeID {
    if (typeID == Builtin.Type("__incomplete")) return resolvedTo;
    if (visited.visit(typeID)) return typeID;

    const info = self.typechecker.typeTable.get(typeID);
    switch (info) {
        .Pointer => |ptr| {
            return self.typechecker.registerType(.{
                .Pointer = .{
                    .size = ptr.size,
                    .mutable = ptr.mutable,
                    .child =
                        if (self.isIncomplete(ptr.child)) try self.resolveIncompleteImpl(ptr.child, resolvedTo, visited)
                        else ptr.child,
                },
            });
        },
        .Array => |arr| {
            return self.typechecker.registerType(.{
                .Array = .{
                    .len = arr.len,
                    .mutable = arr.mutable,
                    .child =
                        if (self.isIncomplete(arr.child)) try self.resolveIncompleteImpl(arr.child, resolvedTo, visited)
                        else arr.child,
                    .isCStyle = arr.isCStyle,
                },
            });
        },
        .Struct => |str| {
            try self.resolveFields(str.fields, resolvedTo, visited);
            return typeID;
        },
        .Union => |uni| {
            try self.resolveFields(uni.fields, resolvedTo, visited);
            return typeID;
        },
        else => return typeID,
    }
}

fn resolveFields(self: *Folder, fields: []const types.FieldInfo, resolvedTo: TypeID, visited: *VisitSet) Error!void {
    for (@constCast(fields)) |*field| {
        if (!self.isIncomplete(field.valueType)) continue;
        field.valueType = try self.resolveIncompleteImpl(field.valueType, resolvedTo, visited);
    }
}

fn cacheDecl(self: *Folder, key: defines.DeclPtr, val: Comptime.Value.Ptr) Error!void {
    const value = self.getValue(val);
    switch (value) {
        .Function => |func| if (self.typechecker.typeTable.get(func.signature).Function.isComptime) {
            return;
        },
        .Type => |t| if (self.isIncomplete(t)) {
            return;
        },
        else => { },
    }

    if (!self.getFlag(.InComptimeCall)) {
        self.declCache.put(self.arena.allocator(), (@as(u64, key) << 32) | self.instKey(), val)
            catch return Error.AllocatorFailure;
    }
}
    
fn buildFieldInfoSlice(self: *Folder, fields: []const types.FieldInfo) Error!Comptime.Value {
    const sliceType = self.typechecker.findType("[]builtin::FieldInfo")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());

    const built = self.arena.allocator().alloc(Comptime.Value, fields.len)
        catch return Error.AllocatorFailure;
    for (fields, built) |field, *slot| {
        slot.* = try self.buildFieldInfoValue(field);
    }

    const to: u32 = @intCast(self.memory.items.len);
    for (built) |value| {
        _ = try self.appendValue(value);
    }

    return .{
        .Slice = .{
            .Type = sliceType,
            .To = to,
            .Size = @intCast(fields.len),
        },
    };
}

fn buildEnumFieldSlice(self: *Folder, fields: []const types.EnumField) Error!Comptime.Value {
    const sliceType = self.typechecker.findType("[]builtin::EnumField")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());
    const fieldType = self.typechecker.findType("builtin::EnumField")
        orelse return common.debug.ShouldBeImpossible(undefined, @src());

    const built = self.arena.allocator().alloc(Comptime.Value, fields.len)
        catch return Error.AllocatorFailure;
    for (fields, built) |field, *slot| {
        const start: u32 = @intCast(self.memory.items.len);
        _ = try self.appendValue(.{ .String = .{ .type = .Cole, .str = field.name } });
        _ = try self.appendValue(.{ .Int = field.value });
        slot.* = .{ .Struct = .{ .Type = fieldType, .Fields = .{ .start = start, .end = start + 2 } } };
    }

    const to: u32 = @intCast(self.memory.items.len);
    for (built) |value| {
        _ = try self.appendValue(value);
    }

    return .{
        .Slice = .{
            .Type = sliceType,
            .To = to,
            .Size = @intCast(fields.len),
        },
    };
}

fn cacheValue(self: *Folder, ptr: FolderCacheKey, val: Comptime.Value.Ptr) Error!void {
    if (self.getFlag(.Volatile) or self.getFlag(.StaticPass)) {
        return;
    }

    const value = self.getValue(val);
    switch (value) {
        .Function => |func| if (self.typechecker.typeTable.get(func.signature).Function.isComptime) {
            return;
        },
        .Type => |t| if (self.isIncomplete(t)) {
            return;
        },
        else => { },
    }

    self.cache.put(self.arena.allocator(), ptr, .{ .Ok = val })
        catch return Error.AllocatorFailure;
}

pub fn appendValue(self: *Folder, value: Comptime.Value) Error!Comptime.Value.Ptr {
    const addr = self.memory.items.len;
    self.memory.append(self.arena.allocator(), value)
        catch return Error.AllocatorFailure;
    return @intCast(addr);
}

pub fn setFlag(self: *Folder, comptime flag: Flags, bit: bool) bool {
    defer self.flags.setValue(Flags.flag(flag), bit);
    return self.flags.isSet(Flags.flag(flag));
}

pub fn getFlag(self: *Folder, comptime flag: Flags) bool {
    return self.flags.isSet(Flags.flag(flag));
}

pub fn deinit(self: *Folder) void {
    self.arena.deinit();
}

pub fn dumpMem(self: *const Folder) void {
    if (common.debug.isDebug and self.typechecker.context.settings.hasFlag("--dump-memory")) {
        common.log.debug("MemDump:", .{});
        for (self.memory.items, 0..) |item, addr| {
            common.log.debug("    {d}: {any}{s}", .{
                addr,
                item,
                if (addr == self.memory.items.len - 1) "\n" else "",
            });
        }
    }
}

fn prepareKey(self: *const Folder, file: defines.FilePtr, exprPtr: defines.ExpressionPtr, key: u32, shared: bool) u128 {
    const tmp = if (shared) 0 else self.typechecker.executer.lastKey;

    var hasher = std.hash.Fnv1a_128.init();
    hasher.update(std.mem.asBytes(&file));
    hasher.update(std.mem.asBytes(&exprPtr));
    hasher.update(std.mem.asBytes(&key));
    hasher.update(std.mem.asBytes(&tmp));
    return hasher.final();
}

pub const Builtin = struct {
    pub fn isBuiltinType(typeID: TypeID) bool {
        return typeID <= Builtin.Type("any");
    }

    pub fn TypeName(btype: TypeID) []const u8 {
        if (btype < builtinTypes.len) {
            return builtinTypes[btype].name;
        }
        return builtinTypes.items[btype].name;
    }

    pub fn Type(btype: []const u8) TypeID {
        if (@inComptime()) comptime {
            @setEvalBranchQuota(5000);
            for (builtinTypes, 0..) |item, index| {
                if (std.mem.eql(u8, item.name, btype)) {
                    return index;
                }
            }

            @compileError("Unknown type.");
        };

        for (builtinTypes, 0..) |item, i| {
            if (std.mem.eql(u8, item.name, btype)) {
                return @intCast(i);
            }
        }

        unreachable;
    }

    pub fn Metadata(metadata: []const u8) ?defines.Offset {
        if (@inComptime()) comptime {
            @setEvalBranchQuota(5000);
            for (builtinMetadata, 0..) |item, index| {
                if (std.mem.eql(u8, item, metadata)) {
                    return index;
                }
            }

            @compileError("Unknown metadata.");
        };

        for (builtinMetadata, 0..) |item, index| {
            if (std.mem.eql(u8, item, metadata)) {
                return @intCast(index);
            }
        }
        
        return null;
    }
};

pub const builtinTypes = [_]struct {
    name: []const u8,
    info: TypeInfo,
}{
    // u32
    .{ .name = "u32", .info = .{ .Integer = .{ .mutable = false, .size = 32, .signed = false, } } },
    // i32
    .{ .name = "i32", .info = .{ .Integer = .{ .mutable = false, .size = 32, .signed = true, } } },
    // u8
    .{ .name = "u8", .info = .{ .Integer = .{ .mutable = false, .size = 8, .signed = false, } } },
    // i8
    .{ .name = "i8", .info = .{ .Integer = .{ .mutable = false, .size = 8, .signed = true, } } },
    // bool
    .{ .name = "bool", .info = .{ .Bool = false } },
    // c_int
    .{ .name = "c_int", .info = .{ .CInt = false }, },
    // c_uint
    .{ .name = "c_uint", .info = .{ .CUInt = false }, },
    // c_char
    .{ .name = "c_char", .info = .{ .CChar = false }, },
    // c_uchar
    .{ .name = "c_uchar", .info = .{ .CUChar = false }, },
    .{ .name = "f64", .info = .{ .Float = .{ .mutable = false, .size = 64, } }, },
    // c_long
    .{ .name = "c_long", .info = .{ .CLong = false }, },
    // c_ulong
    .{ .name = "c_ulong", .info = .{ .CULong = false }, },
    // c_short
    .{ .name = "c_short", .info = .{ .CShort = false }, },
    // c_ushort
    .{ .name = "c_ushort", .info = .{ .CUShort = false }, },
    // c_size
    .{ .name = "c_size", .info = .{ .CSize = false }, },
    // usize
    .{ .name = "usize", .info = .{ .Integer = .{ .mutable = false, .size = @bitSizeOf(usize), .signed = false, } } },
    // isize
    .{ .name = "isize", .info = .{ .Integer = .{ .mutable = false, .size = @bitSizeOf(isize), .signed = true, } } },
    .{ .name = "f32", .info = .{ .Float = .{ .mutable = false, .size = 32, } } },
    // void
    .{ .name = "void", .info = .{ .Void = false, } },
    // comptime int
    .{ .name = "comptime_int", .info = .{ .ComptimeInt = { }, } },
    // comptime float
    .{ .name = "comptime_float", .info = .{ .ComptimeFloat = { }, } },
    // type
    .{ .name = "type", .info = .{ .Type = { }, } },
    // noreturn
    .{ .name = "noreturn", .info = .{ .Noreturn = { }, } },
    // enum literal
    .{ .name = "enum_literal", .info = .{ .EnumLiteral = { } } },
    // any
    .{ .name = "any", .info = .{ .Any = false } },

    // mut u32
    .{ .name = "mut u32", .info = .{ .Integer = .{ .mutable = true, .size = 32, .signed = false, } } },
    // mut any
    .{ .name = "mut any", .info = .{ .Any = true } },
    // __incomplete
    .{ .name = "__incomplete", .info = .{ .Struct = .{ .mutable = false, .name = Resolver.BuiltinIndex("any") + 2, .fields = &.{}, .definitions = &.{}, .scope = 0, .isTuple = false, .expr = 0, .source = 0 } } },
    // __builtin_metadata
    .{ .name = "__builtin_metadata", .info = .{ .Enum = .{ .mutable = false, .name = Resolver.BuiltinIndex("any") + 3, .fields = &.{ types.EnumField{ .name = "__placeholder", .value = 0, } }, .definitions = &.{}, .scope = 0, .expr = 0, .source = 0 } } },
    // []u8
    .{ .name = "[]u8", .info = .{ .Pointer = .{ .mutable = false, .child = 2, .size = .Slice, }, } },
};

pub const builtinMetadata = [_][]const u8 {
    "@noComptime",
    "@comptime",
    "@export",
    "@extern",
    "@variadic",
    "@struct",
    "@opaque",
    "@inline",
    "@generic",
    "@align",
};
