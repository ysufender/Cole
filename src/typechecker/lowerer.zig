const std = @import("std");
const common = @import("../core/common.zig");
const backend = @import("../codegen/backend.zig");
const defines = @import("../core/defines.zig");
const types = @import("../typechecker/type.zig");

const Lexer = @import("../lexer/lexer.zig");
const Parser = @import("../parser/parser.zig");
const Typechecker = @import("typechecker.zig");
const TypeID = @import("type.zig").TypeID;
const Comptime = @import("comptime.zig");
const Declaration = @import("resolver.zig").Declaration;
const Stack = @import("../util/stack.zig").Stack;
const JIR = @import("../codegen/c/jir.zig");
const Error = common.CompilerError;
const Resolver = @import("../typechecker/resolver.zig");

const assert = std.debug.assert;
const toKey = Resolver.toKey;

const Scope = u32;

const Lowerer = @This();

typechecker: *Typechecker,
lastLoop: []const u8 = "",
lastLoopDepth: u32 = 0,
lastReturnType: TypeID = Comptime.Folder.Builtin.Type("any"),
scopes: Stack(Scope),
defers: Stack(defines.StatementPtr),

pub fn init(typechecker: *Typechecker) Error!Lowerer {
    return .{
        .typechecker = typechecker,
        .scopes = try Stack(Scope).init(typechecker.arena.allocator(), typechecker.symbols.scopes.len),
        .defers = try Stack(defines.StatementPtr).init(typechecker.arena.allocator(), typechecker.symbols.scopes.len * 8),
    };
}

pub fn topLevelDeclaration(self: *Lowerer, ptr: defines.DeclPtr, decl: *const Declaration) Error!void {
    const status = self.typechecker.declCache.get(ptr)
        orelse return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());

    assert(status.status == .Checked);

    const typeID = status.result;
    const typeInfo = self.typechecker.typeTable.get(typeID);
    switch (typeInfo) {
        .Function => { },
        .Type => {
            const typeDefPtr = self.typechecker.folder.expectType(decl.node)
                catch return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
            const typeDef = self.typechecker.folder.getValue(typeDefPtr).Type;
            const info = self.typechecker.typeTable.get(typeDef);
            if (info == .Union and info.Union.isTagged) {
                _ = try self.typechecker.builder.typeDef(info.Union.tag);
            }
           _ = try self.typechecker.builder.typeDef(typeDef);
        },
        else => {
            const node = try self.expression(decl.node, typeID);
            _ = try self.typechecker.builder.variableDef(
                decl.topLevel,
                typeID,
                decl.name,
                false,
                node,
                decl.node,
            );
        },
    }
}

pub fn addConstant(self: *Lowerer, valuePtr: Comptime.Value.Ptr, ofTypePtr: TypeID) Error!JIR.Constant.Ptr {
    const value = self.typechecker.folder.getValue(valuePtr);
    const ofType = self.typechecker.typeTable.get(ofTypePtr);
    return self.typechecker.builder.addConstant(switch (value) {
        .Int => |val| switch (ofType) {
            .Integer, .ComptimeInt, => switch (try self.typechecker.sizeOf(ofTypePtr)) {
                64 => .{ .Integer = .{
                    .c_long = @intCast(val), // @Beware may cause problems on Windows
                }},
                32 => .{ .Integer = if (ofType.Integer.signed) .{
                    .i32 = @intCast(val),
                } else .{
                    .u32 = @truncate(@as(u64, @bitCast(val))),
                }},
                8 => .{ .Integer = if (ofType.Integer.signed) .{
                    .i8 = @intCast(val),
                } else .{
                    .u8 = @truncate(@as(u64, @bitCast(val))),
                }},
                1 => .{ .Integer = .{
                    .u8 = @intFromBool(ofType.Bool),
                } },
                else => |t| {
                    self.report("Integer with size '{d}' is unsupported.", .{t});
                    return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
                },
            },

            .CInt => .{ .Integer = .{ .c_int = @intCast(val) } },
            .CUInt => .{ .Integer = .{ .c_uint = @truncate(@as(u64, @bitCast(val))) } },
            .CChar => .{ .Integer = .{ .c_char = @intCast(val) } },
            .CUChar => .{ .Integer = .{ .c_uchar = @truncate(@as(u64, @bitCast(val))) } },
            .CLong => .{ .Integer = .{ .c_long = @intCast(val) } },
            .CULong => .{ .Integer = .{ .c_ulong = @truncate(@as(u64, @bitCast(val))) } },
            .CShort => .{ .Integer = .{ .c_short = @intCast(val) } },
            .CUShort => .{ .Integer = .{ .c_ushort = @truncate(@as(u64, @bitCast(val))) } },
            .CSize => .{ .Integer = .{ .c_size = @intCast(val) } },

            .Float => |flt| .{
                .Float = switch (flt.size) {
                    32 => .{ .f32 = @floatFromInt(val) },
                    64 => .{ .f64 = @floatFromInt(val) },
                    else => return common.debug.ShouldBeImpossible(undefined, @src()),
                },
            },
            .ComptimeFloat => .{
                .Float = .{ .f64 = @floatFromInt(val) },
            },

            .Bool => .{
                .Integer = .{ .u8 = @intCast(value.Int) },
            },

            else => |t| {
                self.report("Can't add constant of type '{s}'", .{@tagName(t)});
                return common.debug.ShouldBeImpossible(undefined, @src());
            },
        },

        .Float => |val| .{
            .Float = switch (ofType) {
                .Float => |flt| switch (flt.size) {
                    32 => .{ .f32 = @floatCast(val) },
                    64 => .{ .f64 = val },
                    else => return common.debug.ShouldBeImpossible(undefined, @src()),
                },
                else => .{ .f64 = val },
            },
        },
        .Undefined => |valueType| .{ .Undefined = valueType },
        .Struct => |str| @"struct": {
            const fieldConsts = self.typechecker.builder.allocator.alloc(JIR.Constant.Ptr, str.Fields.len())
                catch return Error.AllocatorFailure;
            for (str.Fields.start..str.Fields.end, 0..) |fieldPtr, i| {
                fieldConsts[i] = try self.addConstant(@intCast(fieldPtr), ofType.Struct.fields[i].valueType);
            }

            const start = self.typechecker.builder.constants.len;
            for (fieldConsts) |c| {
                _ = try self.typechecker.builder.addConstant(self.typechecker.builder.constants.get(c));
            }

            break :@"struct" .{ .Aggregate = .{
                .type = str.Type,
                .data = .{
                    .start = @intCast(start),
                    .end = @intCast(self.typechecker.builder.constants.len),
                },
            }};
        },
        .Enum => |valu| blk: {
            const cval = try self.typechecker.builder.addConstant(.{
                .Integer = .{ .u32 = valu.Value },
            });

            break :blk .{
                .Aggregate = .{
                    .type = valu.Type,
                    .data = .{
                        .start = cval,
                        .end = cval + 1,
                    },
                },
            };
        },
        .Union => |uni| uni: {
            const tagConst = try self.typechecker.builder.addConstant(.{ .Integer = .{ .u32 = uni.Tag } });
            const valueConst = try self.addConstant(uni.Value, ofType.Union.fields[uni.Tag + @intFromBool(ofType.Union.isTagged)].valueType);

            const start = self.typechecker.builder.constants.len;
            _ = try self.typechecker.builder.addConstant(self.typechecker.builder.constants.get(tagConst));
            _ = try self.typechecker.builder.addConstant(self.typechecker.builder.constants.get(valueConst));

            break :uni .{ .Aggregate = .{
                .type = uni.Type,
                .data = .{
                    .start = @intCast(start),
                    .end = @intCast(self.typechecker.builder.constants.len),
                },
            }};
        },
        .String => |string| .{
            .String = .{
                .type = if (string.type == .Cole) .Cole else .C,
                .str = try self.typechecker.builder.internString(string.str),
            },
        },
        .Slice => |slice| slice: {
            const child = switch (ofType) {
                .Array => |arr| arr.child,
                .Pointer => |ptr| ptr.child,
                else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            };

            const elemConsts = self.typechecker.builder.allocator.alloc(JIR.Constant.Ptr, slice.Size)
                catch return Error.AllocatorFailure;
            for (0..slice.Size) |index| {
                elemConsts[index] = try self.addConstant(slice.at(@intCast(index)), child);
            }

            const start = self.typechecker.builder.constants.len;
            for (elemConsts) |c| {
                _ = try self.typechecker.builder.addConstant(self.typechecker.builder.constants.get(c));
            }

            break :slice switch (ofType) {
                .Array => .{ .Array = .{
                    .type = slice.Type,
                    .data = .{
                        .start = @intCast(start),
                        .end = @intCast(start + slice.Size),
                    },
                }},
                .Pointer => |pointer| slicePtr: {
                    const arrayType = try self.typechecker.registerType(.{
                        .Array = .{
                            .mutable = pointer.mutable,
                            .child = pointer.child,
                            .len = slice.Size,
                            .isCStyle = false,
                        },
                    });

                    if (pointer.size != .Slice) {
                        break :slicePtr .{
                            .Aggregate = .{
                                .type = arrayType,
                                .data = .{
                                    .start = @intCast(start),
                                    .end = @intCast(start + slice.Size),
                                },
                            },
                        };
                    }

                    const backing = try self.typechecker.builder.addConstant(.{
                        .Array = .{
                            .type = arrayType,
                            .data = .{
                                .start = @intCast(start),
                                .end = @intCast(start + slice.Size),
                            },
                        },
                    });
                    _ = try self.typechecker.builder.addConstant(.{
                        .Integer = .{ .u32 = @intCast(slice.Size) },
                    });

                    break :slicePtr .{
                        .Aggregate = .{
                            .type = ofTypePtr,
                            .data = .{
                                .start = @intCast(backing),
                                .end = @intCast(backing + 2),
                            },
                        },
                    };
                },
                else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            };
        },

        .Pointer => {
            self.report("Comptime pointers can't live outside the comptime scope.", .{});
            return Error.ExistentialDilemma;
        },

        .Bool => |boolValue| .{ .Integer = .{ .u8 = if (boolValue) 1 else 0 }, },
        .Void => .{ .Void = { } },

        .Function => |func| fnc: {
            try self.typechecker.queueFunction(func);
            break :fnc .{ .Function = func.name };
        },

        .Type => |id| .{ .Type = id },
    });
}

fn withDefers(self: *Lowerer, targetDepth: u32, prefix: ?JIR.Ptr, terminator: JIR.Ptr) Error!JIR.Ptr {
    const deferred = try self.unwindDefers(targetDepth);

    const prefixCount: usize = if (prefix != null) 1 else 0;

    if (deferred.len == 0 and prefixCount == 0) {
        return terminator;
    }

    const statements = self.typechecker.arena.allocator().alloc(
        JIR.Ptr,
        prefixCount + deferred.len + 1,
    ) catch return Error.AllocatorFailure;

    var index: usize = 0;

    if (prefix) |node| {
        statements[index] = node;
        index += 1;
    }

    @memcpy(
        statements[index .. index + deferred.len],
        deferred,
    );

    index += deferred.len;
    statements[index] = terminator;

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.Block),
        statements,
    );
}

fn unwindDefers(self: *Lowerer, targetDepth: u32) Error![]const JIR.Ptr {
    assert(targetDepth <= self.scopes.index);

    var countScopes = self.scopes;
    var count: usize = 0;

    while (countScopes.index > targetDepth) {
        const deferCount = countScopes.pop()
            orelse return common.debug.ShouldBeImpossible(
                self.typechecker.context.log,
                @src(),
            );

        count += @as(usize, deferCount);
    }

    const result = self.typechecker.arena.allocator().alloc(
        JIR.Ptr,
        count,
    ) catch return Error.AllocatorFailure;

    var tmpScopes = self.scopes;
    var tmpDefers = self.defers;

    var index: usize = 0;

    while (tmpScopes.index > targetDepth) {
        const deferCount = tmpScopes.pop()
            orelse return common.debug.ShouldBeImpossible(
                self.typechecker.context.log,
                @src(),
            );

        for (0..deferCount) |_| {
            const stmtPtr = tmpDefers.pop()
                orelse return common.debug.ShouldBeImpossible(
                    self.typechecker.context.log,
                    @src(),
                );

            result[index] = try self.statement(stmtPtr);
            index += 1;
        }
    }

    return result;
}

pub fn statement(self: *Lowerer, statementPtr: defines.StatementPtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const stmt = ast.statements.get(statementPtr);
    const node: JIR.Ptr = switch (stmt.type) {
        .Block => try self.block(stmt.value),
        .Expression =>
            if (ast.expressions.items(.type)[stmt.value] == .Assignment) try self.assignment(ast.expressions.items(.value)[stmt.value])
            else try self.call(true, stmt.value, ast.expressions.get(stmt.value).value, try self.typechecker.typecheckExpression(stmt.value, null)),
        .Conditional => try self.conditional(stmt.value, ast),
        .While => try self.loop(.While, stmt.value, ast),
        .Return => try self.@"return"(stmt.value),
        .Break => try self.@"break"(),
        .Continue => try self.@"continue"(),
        .Discard => try self.typechecker.builder.discard(try self.expressionStmt(stmt.value)),
        .VariableDefinition => try self.variableDef(stmt.value),
        .Import => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),

        .Defer => try self.@"defer"(stmt.value),

        .For => try self.loop(.For, stmt.value, ast),

        .InlineCode => try self.inlineCode(stmt.value),

        .Switch => try self.@"switch"(stmt.value),
    };

    return node;
}

fn @"switch"(self: *Lowerer, extraPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const enumOrUnionType = try self.typechecker.typecheckExpression(ast.extra[extraPtr], null);
    const enumOrUnionExpr = try self.expression(ast.extra[extraPtr], enumOrUnionType);
    const maybeComptimeEnumOrUnionPtr = self.typechecker.folder.attemptEval(ast.extra[extraPtr], enumOrUnionType);

    const maybeComptimeEnumOrUnion =
        if (maybeComptimeEnumOrUnionPtr) |ptr| self.typechecker.folder.getValue(ptr)
        else null;

    var cachedDef: ?JIR.Ptr = null;
    var enumOrUnion = enumOrUnionExpr;
    if (maybeComptimeEnumOrUnion == null) {
        const name = try self.typechecker.folder.generateRandomName(.SwitchValue);
        cachedDef = try self.typechecker.builder.variableDef(false, enumOrUnionType, name, false, enumOrUnionExpr, null);
        enumOrUnion = try self.typechecker.builder.identifier(name, 0, enumOrUnionType);
    }

    const typeInfo = self.typechecker.typeTable.get(enumOrUnionType);
    const tag: struct { type: TypeID, fields: []const types.EnumField } = switch (typeInfo) {
        .Enum => |enm| .{ .type = enumOrUnionType, .fields = enm.fields },
        .Union => |uni| .{ .type = uni.tag, .fields = self.typechecker.typeTable.get(uni.tag).Enum.fields },
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    const switchEnd = try self.typechecker.folder.generateRandomName(.SwitchEnd);

    const caseRange = defines.Range{
        .start = ast.extra[extraPtr + 1],
        .end = ast.extra[extraPtr + 2],
    };

    var ops =
        if (maybeComptimeEnumOrUnion) |_| @constCast(&.{})
        else self.typechecker.arena.allocator().alloc(JIR.Ptr, @divFloor(caseRange.len(), 4) + 2)
            catch return Error.AllocatorFailure;
    var ptrs = ops[@min(1, ops.len)..];
    if (cachedDef) |def| ops[0] = def;

    var idx: u32 = 0;
    while (idx < caseRange.len()) : (idx += 4) {
        const caseIndex = ast.extra[caseRange.at(idx)];

        if (caseIndex == Parser.AnyType) {
            const bodyPtr = ast.extra[caseRange.at(idx + 3)];

            if (maybeComptimeEnumOrUnion) |_| {
                const body = try self.statement(bodyPtr);
                return body;
            }
            else {
                const body = try self.statement(bodyPtr);
                ptrs[@divFloor(idx, 4)] = body;
                continue;
            }
        }

        const caseValue = self.typechecker.folder.getValue(try self.typechecker.folder.eval(caseIndex, tag.type)).Enum.Value;

        const case = try self.expression(caseIndex, tag.type);

        const caseEnd = try self.typechecker.folder.generateRandomName(.CaseEnd);
        const cnd =
            if (typeInfo == .Union) res: {
                const tagFieldName = try self.typechecker.builder.internString("tag");
                const tagField = try self.typechecker.builder.dot(enumOrUnion, tagFieldName, enumOrUnionType);
                break :res try self.typechecker.builder.notEqual(tagField, case);
            }
            else try self.typechecker.builder.notEqual(enumOrUnion, case);

        const caseJump = try self.typechecker.builder.cjump(caseEnd, cnd);

        const hasCapture = ast.extra[caseRange.at(idx + 1)] == 1;
        const bodyPtr = ast.extra[caseRange.at(idx + 3)];

        const switchFull = res: {
            if (hasCapture) {
                const captureExpr = ast.extra[caseRange.at(idx + 2)];

                const captureDeclPtr = self.typechecker.symbols.findDecl(.{
                    .file = self.typechecker.currentFile,
                    .expr = captureExpr,
                });
                const name = self.typechecker.symbols.declarations.items(.name)[captureDeclPtr];

                const caseField = typeInfo.Union.fields[caseValue + 1];

                if (maybeComptimeEnumOrUnion) |val| {
                    switch (val) {
                        .Union => |uni|
                            if (uni.Tag == caseValue) {
                                self.typechecker.folder.declCache.put(self.typechecker.folder.arena.allocator(), (@as(u64, captureDeclPtr) << 32) | self.typechecker.folder.instKey(), uni.Value)
                                    catch return Error.AllocatorFailure;
                                defer _ = self.typechecker.folder.declCache.remove((@as(u64, captureDeclPtr) << 32) | self.typechecker.folder.instKey());
                                return try self.statement(bodyPtr);
                            },

                        .Enum => |enm|
                            if (enm.Value == caseValue) {
                                self.typechecker.folder.declCache.put(self.typechecker.folder.arena.allocator(), (@as(u64, captureDeclPtr) << 32) | self.typechecker.folder.instKey(), maybeComptimeEnumOrUnionPtr.?)
                                    catch return Error.AllocatorFailure;
                                defer _ = self.typechecker.folder.declCache.remove((@as(u64, captureDeclPtr) << 32) | self.typechecker.folder.instKey());
                                return try self.statement(bodyPtr);
                            },

                        else => return common.debug.ShouldBeImpossible(undefined, @src()),
                    }
                    continue;
                }

                const capture = try self.typechecker.builder.variableDef(
                    false,
                    caseField.valueType,
                    name,
                    false,
                    try self.typechecker.builder.dot(enumOrUnion, caseField.name, enumOrUnionType),
                    null,
                );

                const body = try self.statement(bodyPtr);
                const caseEndLbl = try self.typechecker.builder.label(caseEnd);

                break :res try self.typechecker.builder.scope(
                    try self.typechecker.folder.generateRandomName(.Case), &.{
                        caseJump,
                        capture,
                        body,
                        try self.typechecker.builder.jump(switchEnd),
                        caseEndLbl,
                    },
                );
            }
            else {
                if (maybeComptimeEnumOrUnion) |val| {
                    switch (val) {
                        .Union => |uni| if (uni.Tag == caseValue) return try self.statement(bodyPtr),
                        .Enum => |enm| if (enm.Value == caseValue) return try self.statement(bodyPtr),
                        else => return common.debug.ShouldBeImpossible(undefined, @src()),
                    }
                    continue;
                }

                const body = try self.statement(bodyPtr);
                const caseEndLbl = try self.typechecker.builder.label(caseEnd);

                break :res try self.typechecker.builder.scope(
                    try self.typechecker.folder.generateRandomName(.Case), &.{
                        caseJump,
                        body,
                        try self.typechecker.builder.jump(switchEnd),
                        caseEndLbl,
                    },
                );
            }
        };

        ptrs[@divFloor(idx, 4)] = switchFull;
    }

    const switchEndLabel = try self.typechecker.builder.label(switchEnd);
    ptrs[@divFloor(caseRange.len(), 4)] = switchEndLabel;

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.Switch),
        ops,
    );
}

fn inlineCode(self: *Lowerer, exprPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const val = self.typechecker.folder.getValue(try self.typechecker.folder.eval(exprPtr, comptime Comptime.Folder.Builtin.Type("[]u8"))).String;

    const code = try self.typechecker.builder.internString(val.str);

    const res = try self.typechecker.builder.inlineCode(code);

    return res;
}

fn assignment(self: *Lowerer, extraPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const vexpr = ast.extra[extraPtr];
    const rexpr = ast.extra[extraPtr + 1];
    const vt = try self.typechecker.typecheckExpression(vexpr, null);

    const expr = expr: {
        const prevlhs = self.typechecker.setFlag(.LValue, true);
        defer _ = self.typechecker.setFlag(.LValue, prevlhs);

        const prev = self.typechecker.folder.setFlag(.ComptimeBanned, true);
        defer _ = self.typechecker.folder.setFlag(.ComptimeBanned, prev);

        break :expr try self.expression(vexpr, vt);
    };

    const rhs = try self.expression(rexpr, vt);

    const res = try self.typechecker.builder.assignment(expr, rhs);
    return res;
}

fn variableDef(self: *Lowerer, extraPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const declPtr = ast.extra[extraPtr + 2];

    const typeID = try self.typechecker.typecheckDecl(declPtr, null);
    const decl = self.typechecker.symbols.getDecl(declPtr);

    if (typeID == Comptime.Folder.Builtin.Type("type")) {
        const vdef = try self.typechecker.builder.typeDef(
            self.typechecker.folder.getValue(
                try self.typechecker.folder.eval(decl.node, null),
            ).Type,
        );
        return vdef;
    }

    const maybeConstant = self.typechecker.folder.attemptEval(decl.node, typeID);

    const node =
        if (maybeConstant) |someVal|
            try self.typechecker.builder.literal(try self.addConstant(someVal, typeID))
        else
            try self.expression(decl.node, typeID);

    const def = try self.typechecker.builder.variableDef(
        decl.topLevel,
        typeID,
        decl.name,
        if (maybeConstant) |i| self.typechecker.folder.getValue(i) == .Undefined
        else false,
        node,
        decl.node,
    );
    return def;
}

fn @"defer"(self: *Lowerer, stmtPtr: defines.StatementPtr) Error!JIR.Ptr {
    const deferCount = self.scopes.pop() orelse {
        self.report("Defer statement outisde deferrable scope.", .{});
        return Error.DeferOutsideDeferrableScope;
    };
    try self.scopes.push(deferCount + 1);
    try self.defers.push(stmtPtr);
    return 0;
}

fn @"continue"(self: *Lowerer) Error!JIR.Ptr {
    const startLabel = std.fmt.allocPrint(
        self.typechecker.arena.allocator(),
        "{s}_Check",
        .{self.lastLoop},
    ) catch return Error.AllocatorFailure;

    const jump = try self.typechecker.builder.jump(
        try self.typechecker.builder.internString(startLabel),
    );

    return self.withDefers(self.lastLoopDepth, null, jump);
}

fn @"break"(self: *Lowerer) Error!JIR.Ptr {
    const endLabel = std.fmt.allocPrint(
        self.typechecker.arena.allocator(),
        "{s}_End",
        .{self.lastLoop},
    ) catch return Error.AllocatorFailure;

    const jump = try self.typechecker.builder.jump(
        try self.typechecker.builder.internString(endLabel),
    );

    return self.withDefers(self.lastLoopDepth, null, jump);
}

fn rangeForLoop(self: *Lowerer, extraPtr: defines.OpaquePtr, ast: *const Parser.AST) Error!JIR.Ptr {
    const range = defines.Range{
        .start = try self.expression(ast.extra[extraPtr], try self.typechecker.typecheckExpression(ast.extra[extraPtr], null)),
        .end = try self.expression(ast.extra[extraPtr + 2], try self.typechecker.typecheckExpression(ast.extra[extraPtr + 2], null)),
    };

    const rangeStartName = try self.typechecker.folder.generateRandomName(.RangeStart);
    const rangeEndName = try self.typechecker.folder.generateRandomName(.RangeEnd);

    const captureExpr = ast.extra[extraPtr + 3];
    const rangeStartType = try self.typechecker.typecheckExpression(ast.extra[extraPtr + 2], null);
    const rangeStart = try self.typechecker.builder.variableDef(
        false,
        rangeStartType,
        rangeStartName,
        false,
        range.start,
        null
    );
    const rangeStartIdent = try self.typechecker.builder.identifier(rangeStartName, 0, rangeStartType);

    const captureDeclPtr = self.typechecker.symbols.findDecl(.{
        .file = self.typechecker.currentFile,
        .expr = captureExpr,
    });
    const name = self.typechecker.symbols.declarations.items(.name)[captureDeclPtr];

    const capture = try self.typechecker.builder.variableDef(
        false,
        (comptime Comptime.Folder.Builtin.Type("mut u32")),
        name,
        false,
        rangeStartIdent,
        null,
    );
    const captureIdent = try self.typechecker.builder.identifier(name, 0, (comptime Comptime.Folder.Builtin.Type("mut u32")));

    const rangeEndType = try self.typechecker.typecheckExpression(ast.extra[extraPtr + 2], null);
    const rangeEnd = try self.typechecker.builder.variableDef(
        false,
        rangeEndType,
        rangeEndName,
        false,
        range.end,
        null
    );
    const rangeEndIdent = try self.typechecker.builder.identifier(rangeEndName, 0, rangeEndType);

    const loopBase = try self.typechecker.folder.generateRandomNameString(.For);
    const lloop = self.lastLoop;
    self.lastLoop = loopBase;
    defer self.lastLoop = lloop;

    const forStartStr = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}_Start", .{
        loopBase,
    }) catch return Error.AllocatorFailure;

    const forCheckStr = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}_Check", .{
        loopBase,
    }) catch return Error.AllocatorFailure;

    const forEndStr = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}_End", .{
        loopBase,
    }) catch return Error.AllocatorFailure;

    const forStart = try self.typechecker.builder.internString(forStartStr);
    const forCheck = try self.typechecker.builder.internString(forCheckStr);
    const forEnd = try self.typechecker.builder.internString(forEndStr);
    const forStartLabel = try self.typechecker.builder.label(forStart);
    const forCheckLabel = try self.typechecker.builder.label(forCheck);
    const forEndLabel = try self.typechecker.builder.label(forEnd);

    const cnd = try self.typechecker.builder.greaterEqual(captureIdent, rangeEndIdent);
    const cjump = try self.typechecker.builder.cjump(forEnd, cnd);
    const increment = try self.typechecker.builder.assignment(
        captureIdent,
        try self.typechecker.builder.add(
            captureIdent,
            try self.typechecker.builder.literal(
                try self.typechecker.builder.addConstant(.{
                    .Integer = .{ .u8 = 1 },
                }),
            ),
        ),
    );
    const sjump = try self.typechecker.builder.jump(forStart);

    const body = try self.statement(ast.extra[extraPtr + 4]);

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.For), &.{
            rangeStart,
            rangeEnd,
            capture,
            forStartLabel,
            cjump,
            body,
            forCheckLabel,
            increment,
            sjump,
            forEndLabel,
        },
    );
}

fn forLoop(self: *Lowerer, extraPtr: defines.OpaquePtr, ast: *const Parser.AST) Error!JIR.Ptr {
    const prevLoopDepth = self.lastLoopDepth;
    self.lastLoopDepth = self.scopes.index;
    defer self.lastLoopDepth = prevLoopDepth;

    const isRange = ast.extra[extraPtr + 1] == 1;

    // @Note the typechecker already verified that an '@inline' range/iterable is comptime known.
    if (self.typechecker.hasMetadata(ast.extra[extraPtr], "@inline")) {
        return self.inlineForLoop(extraPtr, ast, isRange);
    }

    if (isRange) {
        return self.rangeForLoop(extraPtr, ast);
    }

    const expr = ast.extra[extraPtr];
    const captureExpr = ast.extra[extraPtr + 3];

    const rangeType = try self.typechecker.typecheckExpression(expr, null);
    const rangeName = try self.typechecker.folder.generateRandomName(.RangePtr);
    const range = try self.typechecker.builder.variableDef(
        false,
        rangeType,
        rangeName,
        false,
        try self.expression(expr, rangeType),
        null
    );
    const rangeIdent = try self.typechecker.builder.identifier(rangeName, 0, rangeType);

    const rangePtr = try self.typechecker.builder.dot(
        rangeIdent,
        switch (self.typechecker.typeTable.get(rangeType)) {
            .Pointer => try self.typechecker.builder.internString("ptr"),
            .Array => try self.typechecker.builder.internString("data"),
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        },
        rangeType,
    );
    const rangeLen = switch (self.typechecker.typeTable.get(rangeType)) {
        .Pointer => try self.typechecker.builder.dot(
            rangeIdent,
            try self.typechecker.builder.internString("len"),
            rangeType
        ),
        .Array => |arr| try self.typechecker.builder.literal(
            try self.typechecker.builder.addConstant(.{ .Integer = .{ .u32 = arr.len } }),
        ),
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    const idxName = try self.typechecker.folder.generateRandomName(.RangeIdx);
    const idx = try self.typechecker.builder.variableDef(
        false,
        (comptime Comptime.Folder.Builtin.Type("mut u32")),
        idxName,
        false,
        try self.typechecker.builder.literal(
            try self.typechecker.builder.addConstant(.{ .Integer = .{ .u32 = 0 } }),
        ),
        null,
    );
    const idxIdent = try self.typechecker.builder.identifier(idxName, 0, (comptime Comptime.Folder.Builtin.Type("mut u32")));

    const elementType = switch (self.typechecker.typeTable.get(rangeType)) {
        .Array => |arr| arr.child,
        .Pointer => |ptr| ptr.child,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };
    const byteOffset = try self.elementOffset(idxIdent, elementType);

    const loopBase = try self.typechecker.folder.generateRandomNameString(.For);
    const lloop = self.lastLoop;
    self.lastLoop = loopBase;
    defer self.lastLoop = lloop;

    const forStartStr = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}_Start", .{
        loopBase,
    }) catch return Error.AllocatorFailure;

    const forCheckStr = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}_Check", .{
        loopBase,
    }) catch return Error.AllocatorFailure;

    const forEndStr = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}_End", .{
        loopBase,
    }) catch return Error.AllocatorFailure;

    const forStart = try self.typechecker.builder.internString(forStartStr);
    const forCheck = try self.typechecker.builder.internString(forCheckStr);
    const forEnd = try self.typechecker.builder.internString(forEndStr);
    const forStartLabel = try self.typechecker.builder.label(forStart);
    const forCheckLabel = try self.typechecker.builder.label(forCheck);
    const forEndLabel = try self.typechecker.builder.label(forEnd);

    const captureDeclPtr = self.typechecker.symbols.findDecl(.{
        .file = self.typechecker.currentFile,
        .expr = captureExpr,
    });
    const name = self.typechecker.symbols.declarations.items(.name)[captureDeclPtr];

    const captureType = try self.typechecker.typecheckDecl(captureDeclPtr, null);

    const rangePtrType = try self.typechecker.typecheckFieldAccess(
        rangeType,
        "ptr",
        null,
        expr,
    );

    const capture = try self.typechecker.builder.variableDef(
        false,
        captureType,
        name,
        false,
        if (ast.extra[extraPtr + 5] == 1) try self.typechecker.builder.add(rangePtr, byteOffset)
        else try self.typechecker.builder.dereference(
                try self.typechecker.builder.add(rangePtr, byteOffset),
                rangePtrType,
            ),
        null,
    );

    const cnd = try self.typechecker.builder.greaterEqual(idxIdent, rangeLen);
    const cjump = try self.typechecker.builder.cjump(forEnd, cnd);
    const increment = try self.typechecker.builder.assignment(
        idxIdent,
        try self.typechecker.builder.add(
            idxIdent,
            try self.typechecker.builder.literal(
                try self.typechecker.builder.addConstant(.{
                    .Integer = .{ .u8 = 1 },
                }),
            ),
        ),
    );
    const sjump = try self.typechecker.builder.jump(forStart);

    const body = try self.statement(ast.extra[extraPtr + 4]);

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.For), &.{
            range,
            idx,
            forStartLabel,
            cjump,
            capture,
            body,
            forCheckLabel,
            increment,
            sjump,
            forEndLabel,
        },
    );
}

fn inlineForLoop(self: *Lowerer, extraPtr: defines.OpaquePtr, ast: *const Parser.AST, isRange: bool) Error!JIR.Ptr {
    const captureExpr = ast.extra[extraPtr + 3];
    const bodyPtr = ast.extra[extraPtr + 4];
    const byPointer = !isRange and ast.extra[extraPtr + 5] == 1;

    const captureDeclPtr = self.typechecker.symbols.findDecl(.{
        .file = self.typechecker.currentFile,
        .expr = captureExpr,
    });

    var first: i64 = 0;
    var count: usize = 0;
    var captureType: TypeID = undefined;
    var dataPtr: Comptime.Value.Ptr = undefined;

    const pv = self.typechecker.folder.setFlag(.StaticPass, true);
    defer _ = self.typechecker.folder.setFlag(.StaticPass, pv);

    if (isRange) {
        const startExpr = ast.extra[extraPtr];
        const endExpr = ast.extra[extraPtr + 2];

        const startT = try self.typechecker.typecheckExpression(startExpr, null);
        const endT = try self.typechecker.typecheckExpression(endExpr, null);

        const start = self.typechecker.folder.getValue(try self.typechecker.folder.eval(startExpr, startT));
        const end = self.typechecker.folder.getValue(try self.typechecker.folder.eval(endExpr, endT));

        if (start != .Int or end != .Int) {
            self.report("Inline for loop range must be comptime known integers.", .{});
            return Error.ComptimeNotPossible;
        }

        first = start.Int;
        count = if (end.Int > start.Int) @intCast(end.Int - start.Int) else 0;
        captureType = comptime Comptime.Folder.Builtin.Type("u32");
    }
    else {
        const expr = ast.extra[extraPtr];
        const rangeType = try self.typechecker.typecheckExpression(expr, null);

        dataPtr = dataPtr: switch (self.typechecker.folder.getValue(try self.typechecker.folder.eval(expr, rangeType))) {
            .Slice => |s| s.To,
            .String => |s| {
                const start: Comptime.Value.Ptr = @intCast(self.typechecker.folder.memory.items.len);
                for (s.str) |c| {
                    _ = try self.typechecker.folder.appendValue(.{
                        .Int = c,
                    });
                }
                break :dataPtr start;
            },
            .Pointer => |s| s.To,
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        };

        count = switch (self.typechecker.typeTable.get(rangeType)) {
            .Array => |arr| arr.len,
            .Pointer => blk: {
                const value = self.typechecker.folder.getValue(try self.typechecker.folder.eval(expr, rangeType));
                break :blk switch (value) {
                    .Slice => |slice| slice.Size,
                    .String => |string| string.str.len,
                    else => {
                        self.report("Inline for loop over a slice requires a comptime known slice.", .{});
                        return Error.ComptimeNotPossible;
                    },
                };
            },
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        };

        captureType = try self.typechecker.typecheckDecl(captureDeclPtr, null);
    }

    const prevLoop = self.lastLoop;
    defer self.lastLoop = prevLoop;

    const arena = self.typechecker.arena.allocator();
    const preCount: usize = 0;
    const endCount: usize = if (count == 0) 1 else count;
    const items = arena.alloc(JIR.Ptr, preCount + count + endCount) catch return Error.AllocatorFailure;

    const prevUnroll = self.typechecker.unrollKey;
    defer self.typechecker.unrollKey = prevUnroll;

    for (0..count) |k| {
        var hasher = std.hash.Fnv1a_64.init();
        hasher.update(std.mem.asBytes(&prevUnroll));
        hasher.update(std.mem.asBytes(&captureDeclPtr));
        hasher.update(std.mem.asBytes(&k));
        self.typechecker.unrollKey = hasher.final();

        const base = try self.typechecker.folder.generateRandomNameString(.For);
        const checkName = try self.typechecker.builder.internString(
            std.fmt.allocPrint(arena, "{s}_Check", .{ base }) catch return Error.AllocatorFailure,
        );
        const endName = try self.typechecker.builder.internString(
            std.fmt.allocPrint(arena, "{s}_End", .{ base }) catch return Error.AllocatorFailure,
        );

        const captureValue: Comptime.Value.Ptr = if (isRange) blk: {
            const value = @as(usize, @intCast(first)) + k;
            break :blk try self.typechecker.folder.appendValue(.{
                .Int = @intCast(value),
            });
        }
        else blk: {
            break :blk
                if (byPointer) {
                    self.report("Pointer captures are not allowed in inlined for loops.", .{});
                    return Error.IllegalSyntax;
                }
                else @intCast(dataPtr + k);
        };

        self.typechecker.folder.declCache.put(self.typechecker.folder.arena.allocator(), (@as(u64, captureDeclPtr) << 32) | self.typechecker.folder.instKey(), captureValue)
            catch return Error.AllocatorFailure;
        defer _ = self.typechecker.folder.declCache.remove((@as(u64, captureDeclPtr) << 32) | self.typechecker.folder.instKey());

        {
            const prevl = self.typechecker.setFlag(.InLoop, true);
            defer _ = self.typechecker.setFlag(.InLoop, prevl);

            try self.typechecker.typecheckStatement(bodyPtr, self.lastReturnType);
        }

        self.lastLoop = base;
        const body = try self.statement(bodyPtr);

        items[preCount + k] = try self.typechecker.builder.scope(
            try self.typechecker.folder.generateRandomName(.Block),
            &.{
                body,
                try self.typechecker.builder.label(checkName),
            },
        );
        items[preCount + count + k] = try self.typechecker.builder.label(endName);
    }

    if (count == 0) {
        items[preCount] = try self.typechecker.builder.label(
            try self.typechecker.folder.generateRandomName(.OptimizedLoop),
        );
    }

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.For),
        items,
    );
}

fn loop(
    self: *Lowerer,
    loopType: enum {
        While,
        For,
    },
    extraPtr: defines.OpaquePtr,
    ast: *const Parser.AST,
) Error!JIR.Ptr {
    if (loopType == .For) return self.forLoop(extraPtr, ast);

    const prevLoopDepth = self.lastLoopDepth;
    self.lastLoopDepth = self.scopes.index;
    defer self.lastLoopDepth = prevLoopDepth;

    const loopLabel = try self.typechecker.folder.generateRandomNameString(.Loop);
    const previousLoop = self.lastLoop;
    self.lastLoop = loopLabel;
    defer self.lastLoop = previousLoop;

    const startLabel = try self.typechecker.builder.internString(
        std.fmt.allocPrint(
            self.typechecker.arena.allocator(),
            "{s}_Start", .{
                loopLabel,
            }
        ) catch return Error.AllocatorFailure
    );

    const endLabel = try self.typechecker.builder.internString(
        std.fmt.allocPrint(
            self.typechecker.arena.allocator(),
            "{s}_End", .{
                loopLabel,
            }
        ) catch return Error.AllocatorFailure
    );

    const cndLabel = try self.typechecker.builder.internString(
        std.fmt.allocPrint(
            self.typechecker.arena.allocator(),
            "{s}_Check", .{
                loopLabel,
            }
        ) catch return Error.AllocatorFailure
    );

    const conditionPtr = ast.extra[extraPtr];

    const maybeRes = self.typechecker.folder.attemptEval(conditionPtr, comptime Comptime.Folder.Builtin.Type("bool"));

    if (maybeRes) |res| {
        if (self.typechecker.folder.getValue(res).Bool) {
            var loopData: [5]JIR.Ptr = undefined;

            const bodyPtr = ast.extra[extraPtr + 1];
            self.lastLoopDepth = self.scopes.index;
            const start = try self.typechecker.builder.label(startLabel);
            loopData[0] = start;
            loopData[1] = try self.statement(bodyPtr);
            loopData[2] = try self.typechecker.builder.label(cndLabel);
            loopData[3] = try self.typechecker.builder.jump(startLabel);
            loopData[4] = try self.typechecker.builder.label(endLabel);

            return self.typechecker.builder.scope(
                try self.typechecker.folder.generateRandomName(.Block),
                &loopData,
            );
        }
        else {
            return self.typechecker.builder.label(try self.typechecker.folder.generateRandomName(.OptimizedLoop));
        }
    }

    const cnd = try self.expression(conditionPtr, Comptime.Folder.Builtin.Type("bool"));

    const bodyPtr = ast.extra[extraPtr + 1];
    self.lastLoopDepth = self.scopes.index;

    var loopData: [6]JIR.Ptr = undefined;
    loopData[0] = try self.typechecker.builder.jump(cndLabel);
    loopData[1] = try self.typechecker.builder.label(startLabel);
    loopData[2] = try self.statement(bodyPtr);
    loopData[3] = try self.typechecker.builder.label(cndLabel);
    loopData[4] = try self.typechecker.builder.cjump(startLabel, cnd);
    loopData[5] = try self.typechecker.builder.label(endLabel);

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.Block),
        &loopData,
    );
}

fn conditional(self: *Lowerer, extraPtr: defines.OpaquePtr, ast: *const Parser.AST) Error!JIR.Ptr {
    const conditionExpr = ast.extra[extraPtr];

    const maybeComptimeCondition = self.typechecker.folder.attemptEval(conditionExpr, Comptime.Folder.Builtin.Type("bool"));

    if (maybeComptimeCondition) |comptimeConditionPtr| {
        const comptimeCondition = self.typechecker.folder.getValue(comptimeConditionPtr).Bool;

        if (comptimeCondition) {
            return self.statement(ast.extra[extraPtr + 1]);
        }

        if (ast.extra[extraPtr + 2] == 1) {
            return self.statement(ast.extra[extraPtr + 3]);
        }

        return self.typechecker.builder.label(try self.typechecker.folder.generateRandomName(.OptimizedConditional));
    }

    const elseLabel = try self.typechecker.folder.generateRandomName(.Else);
    const finallyLabel = try self.typechecker.folder.generateRandomName(.Finally);

    const cnd = try self.typechecker.builder.not(try self.expression(conditionExpr, Comptime.Folder.Builtin.Type("bool")));

    const maybeElse =
        if (ast.extra[extraPtr + 2] == 1) ast.extra[extraPtr + 3]
        else null;

    var data: [6]JIR.Ptr = undefined;

    const start = try self.typechecker.builder.cjump(
        if (maybeElse) |_| elseLabel else finallyLabel,
        cnd
    );
    data[0] = start;

    const body = ast.extra[extraPtr + 1];
    data[1] = try self.statement(body);

    data[2] = try self.typechecker.builder.jump(finallyLabel);

    if (maybeElse) |elseBranch| {
        data[3] = try self.typechecker.builder.label(elseLabel);
        data[4] = try self.statement(elseBranch);
        data[5] = try self.typechecker.builder.label(finallyLabel);
    }
    else {
        data[3] = try self.typechecker.builder.label(finallyLabel);
    }

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.Block),
        if (maybeElse) |_| data[0..6] else data[0..4]
    );
}

fn expressionStmt(self: *Lowerer, expr: defines.ExpressionPtr) Error!JIR.Ptr {
    const exprType = self.typechecker.typecheckExpression(expr, null)
        catch return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
    return self.expression(expr, exprType);
}

fn @"return"(self: *Lowerer, _expr: defines.ExpressionPtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const noValue = ast.expressions.get(_expr).value == 0;

    var prefix: ?JIR.Ptr = null;
    var returnValue: JIR.Ptr = 0;
    var hasReturnValue = !noValue;

    if (!noValue) {
        const value = try self.expression(_expr, self.lastReturnType);

        if (self.typechecker.typeTable.get(self.lastReturnType).isZeroBit()) {
            prefix = value;
            hasReturnValue = false;
        } else {
            const name = try self.typechecker.folder.generateRandomName(.Obj);

            prefix = try self.typechecker.builder.variableDef(
                false,
                self.lastReturnType,
                name,
                false,
                value,
                null,
            );

            returnValue = try self.typechecker.builder.identifier(
                name,
                0,
                self.lastReturnType,
            );
        }
    }

    const ret = try self.typechecker.builder.@"return"(
        hasReturnValue,
        returnValue,
    );

    return self.withDefers(0, prefix, ret);
}

fn block(self: *Lowerer, extraPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const statements = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    try self.scopes.push(0);
    _ = self.typechecker.builder.data.addOne(self.typechecker.builder.allocator)
        catch return Error.AllocatorFailure;

    const lowered = self.typechecker.arena.allocator().alloc(
        JIR.Ptr,
        statements.len(),
    ) catch return Error.AllocatorFailure;

    var loweredCount: usize = 0;

    for (statements.start..statements.end) |stmt| {
        const stmtPtr = ast.extra[@intCast(stmt)];
        const node = try self.statement(stmtPtr);

        if (ast.statements.get(stmtPtr).type != .Defer) {
            lowered[loweredCount] = node;
            loweredCount += 1;
        }
    }

    const deferCount = self.scopes.pop() orelse 0;
    const emitDefers = !self.typechecker.getFlag(.CoveredAllPaths);

    const emittedDeferCount: usize =
        if (emitDefers) @intCast(deferCount) else 0;

    const result = self.typechecker.arena.allocator().alloc(
        JIR.Ptr,
        loweredCount + emittedDeferCount,
    ) catch return Error.AllocatorFailure;

    @memcpy(result[0..loweredCount], lowered[0..loweredCount]);

    var resultIndex = loweredCount;

    for (0..deferCount) |_| {
        const stmtPtr = self.defers.pop()
            orelse return common.debug.ShouldBeImpossible(
                self.typechecker.context.log,
                @src(),
            );

        if (emitDefers) {
            result[resultIndex] = try self.statement(stmtPtr);
            resultIndex += 1;
        }
    }

    return self.typechecker.builder.scope(
        try self.typechecker.folder.generateRandomName(.Block),
        result,
    );
}

pub fn expression(self: *Lowerer, exprPtr: defines.ExpressionPtr, ofType: TypeID) Error!JIR.Ptr {
    if (self.typechecker.folder.attemptEval(exprPtr, ofType)) |value| {
        return self.typechecker.builder.literal(try self.addConstant(value, ofType));
    }

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const expr = ast.expressions.get(exprPtr);
    const inner = try switch (expr.type) {
        .Literal => self.literal(exprPtr, ofType),
        .Mark => self.mark(expr.value, ofType),
        .Identifier => self.identifier(exprPtr, ofType),

        .Scoping => self.scoping(expr.value, exprPtr),

        .FunctionDefinition,
        .EnumDefinition, .StructDefinition, .UnionDefinition,
        .FunctionType, .ArrayType,
        .CPointerType, .MutableType, .PointerType,
        .SliceType => common.debug.ShouldBeImpossible(undefined, @src()),

        .Assignment => {
            self.report(
                "Hello, whomever changed the codebase to such a state that "
                ++ "the typechecker is now all screwed up. Due to your ingenius, "
                ++ "the lowerer now treats assignments as expressions, rather than "
                ++ "statements. I won't give you any further information about the "
                ++ "matter. I won't even give a stacktrace for you to debug.",
                .{}
            );
            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        },

        .Binary => self.binary(expr.value, ofType),
        .Unary => self.unary(expr.value, ofType),
        .Conditional => self.conditionalExpr(expr.value, ofType),
        .Dot => self.dot(expr.value),
        .Indexing => self.indexing(expr.value),
        .ExpressionList => self.expressionList(expr.value, ofType),

        .TupleDefinition => self.tuple(expr.value, ofType),

        .Call => self.call(false, exprPtr, expr.value, ofType),

        .Switch => self.switchExpr(expr.value, ofType),

        .Slicing => self.slicing(expr.value, ofType),
    };
    return inner;
}

fn tuple(self: *Lowerer, exprListPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const allocator = self.typechecker.builder.allocator;

    const tupleType = self.typechecker.typeTable.get(ofType).Struct;
    assert(tupleType.isTuple);

    const exprList: defines.OpaquePtr = ast.expressions.items(.value)[exprListPtr];

    const argsRange = defines.Range{
        .start = ast.extra[exprList],
        .end = ast.extra[exprList + 1],
    };

    const args = allocator.alloc(JIR.Ptr, argsRange.len())
        catch return Error.AllocatorFailure;

    for (argsRange.start..argsRange.end, 0..) |ptr, idx| {
        const node = try self.expression(ast.extra[ptr], tupleType.fields[idx].valueType);
        args[idx] = node;
    }

    return self.typechecker.builder.construct(ofType, args);
}

fn scoping(self: *Lowerer, _extraPtr: defines.OpaquePtr, exprPtr: defines.ExpressionPtr) Error!JIR.Ptr {
    const resultType = try self.typechecker.typecheckExpression(exprPtr, null);

    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    var extraPtr = _extraPtr;
    var rightMost: u32 = 0;
    var leftMost: u32 = 0;
    var namespace: []const u8 = "";

    var lhs: defines.ExpressionPtr = undefined;
    while (true) {
        lhs = ast.extra[extraPtr];
        const rhs = ast.extra[extraPtr + 1];

        switch (ast.expressions.get(lhs).type) {
            .Identifier, .Scoping => { },
            else => |t| {
                self.report("Attempt to scope on temporary expression of type '{s}'.", .{
                    @tagName(t),
                });
                return Error.ScopingOnNonScopedType;
            },
        }

        const rtoken = tokens.get(rhs);
        rightMost = rtoken.end;
        leftMost = rtoken.start;

        if (self.typechecker.symbols.resolutionMap.get(toKey(.{
            .expr = lhs,
            .file = ast.tokens,
        }, 0))) |decl| {
            const declType = try self.typechecker.typecheckDecl(decl, null);
            if (declType == comptime Comptime.Folder.Builtin.Type("type")) {
                const prevc = self.typechecker.folder.setFlag(.ComptimeBanned, false);
                const typeID = self.typechecker.folder.getValue(try self.typechecker.folder.evalDecl(decl, declType)).Type;
                _ = self.typechecker.folder.setFlag(.ComptimeBanned, prevc);
                namespace = try self.typechecker.typeName(undefined, typeID);
            }
            else {
                namespace = self.typechecker.builder.getInternedString(self.typechecker.symbols.getDecl(decl).name);
            }
            break;
        }

        extraPtr = ast.expressions.get(lhs).value;
    }

    const member = self.typechecker.context.getFile(ast.tokens)[leftMost..rightMost];

    const qualified = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}__{s}", .{
        namespace,
        member,
    }) catch return Error.AllocatorFailure;

    _ = std.mem.replace(u8, qualified, "::", "__", qualified);

    const id = try self.typechecker.builder.internString(qualified);

    return self.typechecker.builder.identifier(id, 2, resultType);
}

fn slicing(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const sliceable = try self.expression(ast.extra[extraPtr], try self.typechecker.typecheckExpression(ast.extra[extraPtr], null));
    const sliceableType = try self.typechecker.typecheckExpression(ast.extra[extraPtr], null);
    const sliceableInfo = self.typechecker.typeTable.get(sliceableType);

    const data = switch (sliceableInfo) {
        .Array => |arr|
            if (arr.isCStyle) sliceable
            else try self.typechecker.builder.dot(sliceable, try self.typechecker.builder.internString("data"), sliceableType),
        .Pointer => |ptr| switch (ptr.size) {
            .C => sliceable,
            .Slice => try self.typechecker.builder.dot(sliceable, try self.typechecker.builder.internString("ptr"), sliceableType),
            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        },
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    const start = try self.expression(ast.extra[extraPtr + 1], try self.typechecker.typecheckExpression(ast.extra[extraPtr + 1], null));
    const end = try self.expression(ast.extra[extraPtr + 2], try self.typechecker.typecheckExpression(ast.extra[extraPtr + 2], null));

    const length = try self.typechecker.builder.sub(
        end,
        start,
    );

    const elementType = switch (sliceableInfo) {
        .Array => |arr| arr.child,
        .Pointer => |ptr| ptr.child,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    // @GPT
    const byteStart = try self.elementOffset(start, elementType);

    const index = try self.typechecker.builder.add(
        data,
        byteStart,
    );

    const newType = try self.typechecker.registerType(.{ .Pointer =
        if (sliceableInfo == .Array) .{
            .size = .Slice,
            .child = sliceableInfo.Array.child,
            .mutable = self.typechecker.mutable(ofType),
        }
        else .{
            .size = .Slice,
            .child = sliceableInfo.Pointer.child,
            .mutable = self.typechecker.mutable(ofType),
        },
    });

    return self.typechecker.builder.construct(newType, &.{index, length});
}

fn switchExpr(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    var typechecker = self.typechecker;

    const ast = typechecker.context.getAST(self.typechecker.currentFile);

    const enumOrUnionType = try typechecker.typecheckExpression(ast.extra[extraPtr], null);
    const enumOrUnionExpr = try self.expression(ast.extra[extraPtr], enumOrUnionType);
    const maybeComptimeEnumOrUnion =
        if (self.typechecker.folder.attemptEval(ast.extra[extraPtr], enumOrUnionType)) |ptr| self.typechecker.folder.getValue(ptr)
        else null;

    var cachedDef: ?JIR.Ptr = null;
    var enumOrUnion = enumOrUnionExpr;
    if (maybeComptimeEnumOrUnion == null) {
        const name = try typechecker.folder.generateRandomName(.SwitchValue);
        cachedDef = try typechecker.builder.variableDef(false, enumOrUnionType, name, false, enumOrUnionExpr, null);
        enumOrUnion = try typechecker.builder.identifier(name, 0, enumOrUnionType);
    }

    const typeInfo = typechecker.typeTable.get(enumOrUnionType);
    const tag: struct { type: TypeID, fields: []const types.EnumField } = switch (typeInfo) {
        .Enum => |enm| .{ .type = enumOrUnionType, .fields = enm.fields },
        .Union => |uni| .{ .type = uni.tag, .fields = typechecker.typeTable.get(uni.tag).Enum.fields },
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    const caseRange = defines.Range{
        .start = ast.extra[extraPtr + 1],
        .end = ast.extra[extraPtr + 2],
    };
    const numCases = @divFloor(caseRange.len(), 4);

    var ops =
        if (maybeComptimeEnumOrUnion) |_| @constCast(&.{})
        else typechecker.builder.allocator.alloc(JIR.Ptr, numCases + 5)
            catch return Error.AllocatorFailure;
    var ptrs = ops[@min(2, ops.len)..];

    const resName = try typechecker.folder.generateRandomName(.SwitchResult);
    const resIdent = try typechecker.builder.identifier(resName, 0, ofType);

    if (maybeComptimeEnumOrUnion == null) {
        const ti = typechecker.typeTable.get(ofType);
        const newT = try typechecker.registerType(typechecker.makeMutable(ti));
        ops[0] = try typechecker.builder.variableDef(false, newT, resName, true, 0, null);
        ops[1] = cachedDef.?;
    }

    const switchEnd = try typechecker.folder.generateRandomName(.SwitchEnd);

    var slot: usize = 0;

    var idx: u32 = 0;
    while (idx < caseRange.len()) : (idx += 4) {
        const caseIndex = ast.extra[caseRange.at(idx)];
        const caseEnd = try typechecker.folder.generateRandomName(.CaseEnd);

        if (caseIndex == Parser.AnyType) {
            const bodyPtr = ast.extra[caseRange.at(idx + 3)];

            if (maybeComptimeEnumOrUnion) |_| {
                const body = try self.expression(bodyPtr, ofType);
                return body;
            }
            else {
                const body = try self.expression(bodyPtr, ofType);
                const placeholder = try typechecker.builder.label(try typechecker.folder.generateRandomName(.Placeholder));
                const result = try typechecker.builder.assignment(resIdent, body);

                ptrs[slot] = placeholder;
                ptrs[slot + 1] = result;
                ptrs[slot + 2] = try typechecker.builder.jump(switchEnd);
                slot += 3;
                continue;
            }
        }

        const caseValue = typechecker.folder.getValue(try typechecker.folder.eval(caseIndex, tag.type)).Enum.Value;
        const case = try self.expression(caseIndex, tag.type);

        const cnd =
            if (typeInfo == .Union) cnd: {
                const tagFieldName = try typechecker.builder.internString("tag");
                const tagField = try typechecker.builder.dot(enumOrUnion, tagFieldName, enumOrUnionType);
                break :cnd try typechecker.builder.notEqual(tagField, case);
            }
            else try typechecker.builder.notEqual(enumOrUnion, case);

        const caseSkipJump = try typechecker.builder.cjump(caseEnd, cnd);

        const hasCapture = ast.extra[caseRange.at(idx + 1)] == 1;
        const bodyPtr = ast.extra[caseRange.at(idx + 3)];

        const switchFull = switchFull: {
            if (hasCapture) {
                const captureExpr = ast.extra[caseRange.at(idx + 2)];

                const captureDeclPtr = self.typechecker.symbols.findDecl(.{
                    .file = self.typechecker.currentFile,
                    .expr = captureExpr,
                });
                const name = self.typechecker.symbols.declarations.items(.name)[captureDeclPtr];

                const caseField = typeInfo.Union.fields[caseValue + 1];

                const capture = try typechecker.builder.variableDef(
                    false,
                    caseField.valueType,
                    name,
                    false,
                    try typechecker.builder.dot(enumOrUnion, caseField.name, enumOrUnionType),
                    null,
                );

                if (maybeComptimeEnumOrUnion) |val| {
                    switch (val) {
                        .Union => |uni| if (uni.Tag == caseValue) {
                            return try typechecker.builder.stmtExpr(try self.expression(bodyPtr, ofType), &.{capture});
                        },
                        .Enum => |enm| if (enm.Value == caseValue) {
                            return try typechecker.builder.stmtExpr(try self.expression(bodyPtr, ofType), &.{capture});
                        },
                        else => return common.debug.ShouldBeImpossible(undefined, @src()),
                    }
                    continue;
                }

                const body = try self.expression(bodyPtr, ofType);
                const caseEndLbl = try typechecker.builder.label(caseEnd);

                break :switchFull try typechecker.builder.scope(
                    try typechecker.folder.generateRandomName(.Case), &.{
                        caseSkipJump,
                        capture,
                        try typechecker.builder.assignment(resIdent, body),
                        try typechecker.builder.jump(switchEnd),
                        caseEndLbl,
                    },
                );
            }
            else {
                const body = try self.expression(bodyPtr, ofType);

                if (maybeComptimeEnumOrUnion) |val| {
                    switch (val) {
                        .Union => |uni| if (uni.Tag == caseValue) return body,
                        .Enum => |enm| if (enm.Value == caseValue) return body,
                        else => return common.debug.ShouldBeImpossible(undefined, @src()),
                    }
                    continue;
                }

                const caseEndLbl = try typechecker.builder.label(caseEnd);

                break :switchFull try typechecker.builder.scope(
                    try typechecker.folder.generateRandomName(.Case), &.{
                        caseSkipJump,
                        try typechecker.builder.assignment(resIdent, body),
                        try typechecker.builder.jump(switchEnd),
                        caseEndLbl,
                    },
                );
            }
        };

        ptrs[slot] = switchFull;
        slot += 1;
    }

    const switchEndLabel = try typechecker.builder.label(switchEnd);
    ptrs[slot] = switchEndLabel;
    slot += 1;

    return try typechecker.builder.stmtExpr(resIdent, ops[0 .. 2 + slot]);
}

fn call(self: *Lowerer, stmt: bool, exprPtr: defines.ExpressionPtr, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const func = ast.extra[extraPtr];
    const argsListPtr = ast.extra[extraPtr + 1];
    const argsList = ast.expressions.get(argsListPtr);
    const argsRange = defines.Range{
        .start = ast.extra[argsList.value],
        .end = ast.extra[argsList.value + 1],
    };

    if (ast.expressions.items(.type)[func] == .Identifier) blk: {
        if (self.typechecker.symbols.resolutionMap.get(toKey(.{
            .file = self.typechecker.currentFile,
            .expr = func,
        }, 0))) |builtinPtr| {
            const decl = self.typechecker.symbols.declarations.get(builtinPtr);

            if (decl.kind != .Builtin) {
                break :blk;
            }
            if (Comptime.Folder.Builtin.isBuiltinType(decl.type)) {
                break :blk;
            }

            return self.builtinCall(extraPtr, decl.type, ofType);
        }
    }

    const funcType = try self.typechecker.typecheckExpression(func, null);
    _ = self.typechecker.setFlag(.MemberCall, false);
    const fti = self.typechecker.typeTable.get(funcType);

    const member = self.typechecker.memberCallee(func);
    const offset: usize = if (member != null) 1 else 0;

    const args = self.typechecker.builder.allocator.alloc(JIR.Ptr, argsRange.len() + offset)
        catch return Error.AllocatorFailure;

    if (member) |m| {
        const selfType = switch (fti) {
            .Function => |function| if (function.argTypes.len > 0) function.argTypes[0]
                else return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
            else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
        };
        args[0] = try self.memberReceiver(m.dot, selfType);
    }


    for (argsRange.start..argsRange.end, offset..) |ptr, i| {
        const argExpr = ast.extra[@intCast(ptr)];

        const expectedType = switch (fti) {
            .Function => |function|
                if (i >= function.argTypes.len) null
                else function.argTypes[i],
            else => null,
        };

        const argType =
            if (argExpr == 0)
                expectedType orelse return Error.MissingDefaultValue
            else
                try self.typechecker.typecheckExpression(argExpr, expectedType);

        const arg =
            if (argExpr == 0) blk: {
                const function = self.typechecker.folder.getValue(
                    try self.typechecker.folder.eval(func, funcType)
                ).Function;

                const default = function.defaults[i] orelse
                    return Error.MissingDefaultValue;

                break :blk try self.typechecker.builder.literal(
                    try self.addConstant(default, argType)
                );
            }
            else try self.expression(argExpr, argType);

        if (self.typechecker.context.settings.buildInfo.backend == .QBE) {
            if (expectedType) |targetType| {
                if (argType != targetType) {
                    const fromScalar = switch (self.typechecker.typeTable.get(argType)) {
                        .Bool, .Float, .Integer, .CInt, .CUInt,
                        .CChar, .CUChar, .CLong, .CULong,
                        .CShort, .CUShort, .CSize,
                        .ComptimeInt, .ComptimeFloat => true,
                        else => false,
                    };

                    const toScalar = switch (self.typechecker.typeTable.get(targetType)) {
                        .Bool, .Float, .Integer, .CInt, .CUInt,
                        .CChar, .CUChar, .CLong, .CULong,
                        .CShort, .CUShort, .CSize => true,
                        else => false,
                    };

                    if (fromScalar and toScalar) {
                        args[i] = try self.typechecker.builder.construct(
                            targetType,
                            &.{arg},
                        );
                        continue;
                    }
                }
            }
        }

        args[i] = arg;
    }

    return switch (self.typechecker.typeTable.get(funcType)) {
        .Type => blk: {
            const typeID = self.typechecker.folder.getValue(
                try self.typechecker.folder.expectType(func),
            ).Type;
            break :blk self.typechecker.builder.construct(typeID, args);
        },
        .Function => |fnc|
            if (fnc.isComptime) res: {
                const resultingValue = try self.typechecker.folder.eval(exprPtr, ofType);
                const constant = try self.addConstant(resultingValue, ofType);
                break :res self.typechecker.builder.literal(constant);
            }
            else res: {
                const callNode = try self.typechecker.builder.call(
                    fnc.returnType,
                    stmt,
                    if (member != null and !member.?.generic) callee: {
                        const decl = member.?.decl;
                        const prevInst = self.typechecker.folder.currentInstantiation;
                        self.typechecker.folder.currentInstantiation = self.typechecker.symbols.getDecl(decl).scope;
                        defer self.typechecker.folder.currentInstantiation = prevInst;

                        const val = try self.typechecker.folder.evalDecl(decl, funcType);
                        break :callee try self.typechecker.builder.literal(try self.addConstant(val, funcType));
                    }
                    else try self.expression(func, funcType),
                    args
                );

                break :res self.coerceCallResult(callNode, fnc.returnType, ofType);
            },
        else => |t| {
            self.report("Unreachable branch: {s}", .{@tagName(t)});
            return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
        },
    };
}

fn builtinCall(
    self: *Lowerer,
    extraPtr: defines.OpaquePtr,
    declPtr: defines.DeclPtr,
    ofType: TypeID,
) Error!JIR.Ptr {
    const BI = Resolver.BuiltinIndex;
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const exprlst = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[exprlst],
        .end = ast.extra[exprlst + 1],
    };

    return switch (declPtr) {
        BI("inComptime") => self.typechecker.builder.literal(try self.typechecker.builder.addConstant(.{
            .Integer = .{ .u8 = 0 },
        })),
        BI("cast"), BI("unsafeCast") => self.cast(extraPtr, ofType),
        BI("as") =>
            self.expression(ast.extra[args.at(1)], try self.typechecker.expectType(ast.extra[args.at(0)])),
        BI("typeOf") =>
            self.literal(ast.extra[args.at(0)], ofType),
        BI("unreachable") => self.typechecker.builder.inlineCode(try self.typechecker.builder.internString("")),
        BI("typeName") => self.typechecker.builder.literal(
            try self.typechecker.builder.addConstant(.{
                .String = .{
                    .type = .Cole,
                    .str = try self.typechecker.builder.internString(
                        try self.typechecker.typeName(self.typechecker.arena.allocator(),
                            self.typechecker.folder.getValue(
                                try self.typechecker.folder.expectType(ast.extra[args.at(0)])
                            ).Type
                        )
                    )
                }
            })
        ),
        BI("sizeOf") => self.sizeOf(extraPtr, ofType),
        BI("bitSizeOf") => self.bitSizeOf(extraPtr, ofType),
        BI("alignOf") => self.alignOf(extraPtr, ofType),
        BI("compileLog"), BI("compileError") => self.typechecker.builder.label(
            try self.typechecker.folder.generateRandomName(.BuiltinCall),
        ),
        BI("field") => fld: {
            const objExpr = ast.extra[args.at(0)];
            const objType = try self.typechecker.typecheckExpression(objExpr, null);
            const name = name: {
                const prevBan = self.typechecker.folder.setFlag(.ComptimeBanned, false);
                defer _ = self.typechecker.folder.setFlag(.ComptimeBanned, prevBan);
                break :name self.typechecker.folder.getValue(
                    try self.typechecker.folder.eval(ast.extra[args.at(1)], null),
                ).String.str;
            };
            
            if (objType == comptime Comptime.Folder.Builtin.Type("type")) {
                const realObj = try self.typechecker.expectType(objExpr);
                const typeName = switch (self.typechecker.typeTable.get(realObj)) {
                    .Struct => |str| str.name,
                    .Union => |str| str.name,
                    .Enum => |str| str.name,
                    else => return common.debug.ShouldBeImpossible(undefined, @src()),
                };
                
                const qualifiedName =
                    if (std.mem.startsWith(u8, name, self.typechecker.builder.getInternedString(typeName))) name
                    else qualifiedName: {
                         const qnam = std.fmt.allocPrint(self.typechecker.builder.allocator, "{s}::{s}", .{
                            self.typechecker.builder.getInternedString(typeName),
                            name,
                        }) catch return Error.AllocatorFailure;
                        _ = std.mem.replace(u8, qnam, "::", "__", qnam);
                        break :qualifiedName qnam;
                    };
                
                break :fld try self.typechecker.builder.identifier(try self.typechecker.builder.internString(qualifiedName), 2, ofType);
            }
            else {
                break :fld try self.typechecker.builder.dot(
                    try self.expression(objExpr, objType),
                    try self.typechecker.builder.internString(name),
                    objType,
                );
            }
        },
        
        else => common.debug.NotImplemented(self.typechecker.context.log, @src()),
    };
}

fn bitSizeOf(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const exprList = ast.expressions.items(.value)[ast.extra[extraPtr]];
    const args = defines.Range{
        .start = ast.extra[exprList],
        .end = ast.extra[exprList + 1],
    };

    const t = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    if (self.typechecker.folder.attemptEval(ast.extra[args.at(0)], t)) |res| blk: {
        return self.typechecker.builder.literal(
            try self.addConstant(
                try self.typechecker.folder.appendValue(.{ .Int = switch (self.typechecker.folder.getValue(res)) {
                    .Type => |typeID| try self.typechecker.sizeOf(typeID),
                    else => break :blk,
                }}),
                ofType
            ),
        );
    }

    return self.typechecker.builder.literal(
        try self.addConstant(
            try self.typechecker.folder.appendValue(.{ .Int = try self.typechecker.sizeOf(t) }),
            ofType
        ),
    );
}

fn sizeOf(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const exprList = ast.expressions.items(.value)[ast.extra[extraPtr]];
    const args = defines.Range{
        .start = ast.extra[exprList],
        .end = ast.extra[exprList + 1],
    };

    const t = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    if (self.typechecker.folder.attemptEval(ast.extra[args.at(0)], t)) |res| blk: {
        return self.typechecker.builder.literal(
            try self.addConstant(
                try self.typechecker.folder.appendValue(.{ .Int = switch (self.typechecker.folder.getValue(res)) {
                    .Type => |typeID| try self.typechecker.sizeOf(typeID) / @bitSizeOf(c_char),
                    else => break :blk,
                }}),
                ofType
            ),
        );
    }

    return self.typechecker.builder.literal(
        try self.addConstant(
            try self.typechecker.folder.appendValue(.{ .Int = try self.typechecker.sizeOf(t) / @bitSizeOf(c_char) }),
            ofType
        ),
    );
}

fn alignOf(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const exprList = ast.expressions.items(.value)[ast.extra[extraPtr]];
    const args = defines.Range{
        .start = ast.extra[exprList],
        .end = ast.extra[exprList + 1],
    };

    const t = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);

    if (self.typechecker.folder.attemptEval(ast.extra[args.at(0)], t)) |res| blk: {
        return self.typechecker.builder.literal(
            try self.addConstant(
                try self.typechecker.folder.appendValue(.{ .Int = switch (self.typechecker.folder.getValue(res)) {
                    .Type => |typeID| try self.typechecker.alignOf(typeID),
                    else => break :blk,
                }}),
                ofType
            ),
        );
    }

    return self.typechecker.builder.literal(
        try self.addConstant(
            try self.typechecker.folder.appendValue(.{ .Int = try self.typechecker.alignOf(t) }),
            ofType
        ),
    );
}

fn cast(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const exprlst = ast.expressions.items(.value)[ast.extra[extraPtr + 1]];
    const args = defines.Range{
        .start = ast.extra[exprlst],
        .end = ast.extra[exprlst + 1],
    };

    const rtype = try self.typechecker.typecheckExpression(ast.extra[args.at(0)], null);
    const rexpr = try self.expression(ast.extra[args.at(0)], rtype);

    const targetInfo = self.typechecker.typeTable.get(ofType);
    const rtypeInfo = self.typechecker.typeTable.get(rtype);

    const rName = try self.typechecker.folder.generateRandomName(.ThingToCast);
    const rDef = try self.typechecker.builder.variableDef(false, rtype, rName, false, rexpr, null);
    const rIdent = try self.typechecker.builder.identifier(rName, 0, rtype);

    return res: switch (targetInfo) {
        .Pointer => |tptr| switch (rtypeInfo) {
            .Pointer => |rptr|
                if (tptr.size == .Slice and rptr.size == .Slice) {
                    const ptr = try self.typechecker.builder.dot(
                        rIdent,
                        try self.typechecker.builder.internString("ptr"),
                        rtype
                    );

                    const len = try self.typechecker.builder.dot(
                        rIdent,
                        try self.typechecker.builder.internString("len"),
                        rtype
                    );

                    const srcElemSize = try self.typechecker.sizeOf(rptr.child) / 8;
                    const dstElemSize = try self.typechecker.sizeOf(tptr.child) / 8;

                    const newSize = if (srcElemSize == dstElemSize)
                        len
                    else blk: {
                        const itemSize = try self.typechecker.builder.literal(
                            try self.typechecker.builder.addConstant(.{
                                .Integer = .{ .u32 = if (srcElemSize == 0) 1 else srcElemSize },
                            })
                        );
                        const newItemSize = try self.typechecker.builder.literal(
                            try self.typechecker.builder.addConstant(.{
                                .Integer = .{ .u32 = if (dstElemSize == 0) 1 else dstElemSize },
                            })
                        );
                        break :blk try self.typechecker.builder.div(
                            try self.typechecker.builder.mul(len, itemSize),
                            newItemSize,
                        );
                    };

                    break :res self.typechecker.builder.stmtExpr(try self.typechecker.builder.construct(ofType, &.{ptr, newSize}), &.{
                        rDef,
                    });
                }
                else self.typechecker.builder.stmtExpr(try self.typechecker.builder.construct(ofType, &.{rIdent}), &.{
                    rDef,
                }),

            else => return common.debug.ShouldBeImpossible(undefined, @src()),
        },
        else => self.typechecker.builder.stmtExpr(try self.typechecker.builder.construct(ofType, &.{rIdent}), &.{
            rDef,
        }),
    };
}

fn expressionList(self: *Lowerer, extraPtr: defines.OpaquePtr, expected: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const exprs = defines.Range{
        .start = ast.extra[extraPtr],
        .end = ast.extra[extraPtr + 1],
    };

    const exs = self.typechecker.builder.allocator.alloc(JIR.Ptr, exprs.len())
        catch return Error.AllocatorFailure;

    const eti = self.typechecker.typeTable.get(expected);

    const unionStructPayload: ?TypeID = switch (eti) {
        .Union => |uni| blk: {
            if (!uni.isTagged or exprs.len() <= 1) {
                break :blk null;
            }

            const tagExprPtr = ast.extra[@intCast(exprs.start)];

            const tagVal = self.typechecker.folder.attemptEval(
                tagExprPtr,
                uni.fields[0].valueType
            ) orelse break :blk null;

            const tagValue = self.typechecker.folder.getValue(tagVal).Enum.Value;
            const payloadTypeID = uni.fields[1 + tagValue].valueType;

            if (self.typechecker.typeTable.get(payloadTypeID) == .Struct) {
                break :blk payloadTypeID;
            }

            break :blk null;
        },
        else => null,
    };

    const isSliceLiteral = switch (eti) {
        .Pointer => |ptr| ptr.size == .Slice and
            (exprs.len() != 1 or !self.typechecker.singleItemConverts(ast.extra[exprs.start], expected)),
        else => false,
    };

    var unionPayloadIsWhole = false;

    if (unionStructPayload) |payloadTypeID| {
        if (exprs.len() == 2) {
            const payloadExprPtr = ast.extra[@intCast(exprs.start + 1)];

            const maybePayloadType = self.typechecker.typecheckExpression(
                payloadExprPtr,
                payloadTypeID
            ) catch null;

            if (maybePayloadType) |actualType| {
                unionPayloadIsWhole = self.typechecker.suitable(
                    payloadTypeID,
                    actualType
                );
            }
        }
    }

    if (exprs.len() == 1 and switch (eti) { .Struct, .Union, .Enum, .Array => true, else => false }) {
        const innerType = try self.typechecker.typecheckExpression(ast.extra[exprs.start], expected);
        if (self.typechecker.suitable(expected, innerType)) {
            return self.expression(ast.extra[exprs.start], expected);
        }
    }

    for (exprs.start..exprs.end, 0..) |exprPtr, i| {
        const t = try self.typechecker.typecheckExpression(ast.extra[@intCast(exprPtr)], switch (eti) {
            .Array => |arr| arr.child,
            .Struct => |str| str.fields[i].valueType,
            .Union => |uni| blk: {
                if (i > 0) {
                    if (unionStructPayload) |payloadTypeID| {
                        if (unionPayloadIsWhole) {
                            break :blk payloadTypeID;
                        }

                        const payloadTypeInfo = self.typechecker.typeTable.get(payloadTypeID);

                        if (payloadTypeInfo == .Struct) {
                            break :blk payloadTypeInfo.Struct.fields[i - 1].valueType;
                        }
                    }
                }

                break :blk uni.fields[i].valueType;
            },
            .Function => |func| func.argTypes[i],
            .Pointer => |ptr| if (isSliceLiteral) ptr.child else expected,
            else => expected,
        });
        exs[i] = try self.expression(
            if (ast.extra[@intCast(exprPtr)] == 0) eti.Struct.fields[i].default.?
            else ast.extra[@intCast(exprPtr)],
            t
        );
    }

    return switch (eti) {
        .Array, .Struct => self.typechecker.builder.construct(expected, exs),
        .Union => blk: {
            if (unionStructPayload) |payloadTypeID| {
                if (!unionPayloadIsWhole) {
                    const payloadNode = try self.typechecker.builder.construct(
                        payloadTypeID,
                        exs[1..]
                    );

                    break :blk self.typechecker.builder.construct(
                        expected,
                        &.{ exs[0], payloadNode }
                    );
                }
            }

            break :blk self.typechecker.builder.construct(expected, exs);
        },
        .Pointer => |ptr| if (isSliceLiteral)
            self.sliceLiteral(expected, ptr.mutable, ptr.child, exs)
        else
            self.typechecker.builder.grouping(exs),
        else => self.typechecker.builder.grouping(exs),
    };
}

fn sliceLiteral(
    self: *Lowerer,
    sliceType: TypeID,
    mutable: bool,
    child: TypeID,
    elements: []const JIR.Ptr,
) Error!JIR.Ptr {
    if (elements.len == 0) {
        return self.typechecker.builder.literal(
            try self.typechecker.builder.addConstant(.{ .Undefined = sliceType }),
        );
    }

    const arrayType = try self.typechecker.registerType(.{
        .Array = .{
            .mutable = mutable,
            .child = child,
            .len = @intCast(elements.len),
            .isCStyle = false,
        },
    });

    const array = try self.typechecker.builder.construct(arrayType, elements);
    const data = try self.typechecker.builder.dot(
        array,
        try self.typechecker.builder.internString("data"),
        arrayType,
    );
    const len = try self.typechecker.builder.literal(
        try self.typechecker.builder.addConstant(.{ .Integer = .{ .u32 = @intCast(elements.len) } }),
    );

    return self.typechecker.builder.construct(sliceType, &.{ data, len });
}

fn indexing(self: *Lowerer, extraPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const exprPtr = ast.extra[extraPtr];
    const typeID = try self.typechecker.typecheckExpression(exprPtr, null);

    const indexableBaseIdent = try self.expression(exprPtr, typeID);

    const indexable = blk: switch (self.typechecker.typeTable.get(typeID)) {
        .Array => |arr| {
            const prev = self.typechecker.setFlag(.LValue, true);
            defer _ = self.typechecker.setFlag(.LValue, prev);
            break :blk
                if (arr.isCStyle) indexableBaseIdent
                else try self.typechecker.builder.dot(indexableBaseIdent, try self.typechecker.builder.internString("data"), typeID);
        },
        .Pointer => |ptr| switch (ptr.size) {
            .Slice => break :blk try self.typechecker.builder.dot(indexableBaseIdent, try self.typechecker.builder.internString("ptr"), typeID),
            else => try self.expression(exprPtr, typeID),
        },
        else => return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    };

    const indexPtr = ast.extra[extraPtr + 1];
    const indexType = try self.typechecker.typecheckExpression(indexPtr, null);

    const indexedTypeChild = switch (self.typechecker.typeTable.get(typeID)) {
        .Array => |arr| arr.child,
        .Pointer => |ptr| ptr.child,
        else => return common.debug.ShouldBeImpossible(undefined, @src()),
    };

    const indexedTypeChildPtr = try self.typechecker.registerType(.{
        .Pointer = .{
            .mutable = false,
            .child = indexedTypeChild,
            .size = .C,
        },
    });

    const index = index: {
        const rawIndex = try self.expression(indexPtr, indexType);
        const byteOffset = try self.elementOffset(rawIndex, indexedTypeChild);
        break :index byteOffset;
    };

    if (self.typechecker.typeTable.get(typeID) == .Array) {
        return self.typechecker.builder.dereference(
            try self.typechecker.builder.add(indexable, index),
            indexedTypeChildPtr,
        );
    }
    else {
        return self.typechecker.builder.dereference(
            try self.typechecker.builder.stmtExpr(
                try self.typechecker.builder.add(indexable, index),
                &.{
                },
            ),
            indexedTypeChildPtr,
        );
    }
}

fn dot(self: *Lowerer, extraPtr: defines.OpaquePtr) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const tokens = self.typechecker.context.getTokens(ast.tokens);

    const exprPtr = ast.extra[extraPtr];
    const exprType = try self.typechecker.typecheckExpression(exprPtr, null);

    const member = tokens
                    .get(ast.extra[extraPtr + 1])
                    .lexeme(self.typechecker.context, self.typechecker.currentFile);

    const ref = std.mem.eql(u8, member, "&");
    const deref = std.mem.eql(u8, member, "*");

    var obj = obj: {
        const prevl = self.typechecker.setFlag(.LValue, ref or self.typechecker.getFlag(.LValue));
        const prev = self.typechecker.folder.setFlag(.ComptimeBanned, ref or deref);
        defer _ = self.typechecker.folder.setFlag(.ComptimeBanned, prev);
        defer _ = self.typechecker.setFlag(.LValue, prevl);
        break :obj try self.expression(exprPtr, exprType);
    };

    switch (self.typechecker.typeTable.get(exprType)) {
        .Array => |arr|
            if (std.mem.eql(u8, member, "ptr")) {
                if (arr.isCStyle) {
                    return obj;
                }
                else {
                    const data = try self.typechecker.builder.internString("data");
                    return try self.typechecker.builder.dot(obj, data, exprType);
                }
            }
            else if (std.mem.eql(u8, member, "len")) return try self.typechecker.builder.literal(
                try self.typechecker.builder.addConstant(.{ .Integer = .{ .u32 = arr.len } }),
            )
            else if (ref) {
                const len = try self.typechecker.builder.literal(try self.typechecker.builder.addConstant(.{ .Integer = .{ .u32 = arr.len } }));
                const data = try self.typechecker.builder.dot(obj, try self.typechecker.builder.internString("data"), exprType);
                return try self.typechecker.builder.construct(try self.typechecker.sliceOf(exprType), &.{data, len});
            }
            else {
                const data = try self.typechecker.builder.internString("data");
                obj = try self.typechecker.builder.dot(obj, data, exprType);
            },

        .Pointer => |ptr|
            if (ptr.size != .Slice) {
                switch (self.typechecker.typeTable.get(ptr.child)) {
                .Struct, .Union, .Array =>
                    if (ref) { return self.typechecker.builder.reference(obj); }
                    else if (deref) { return self.typechecker.builder.dereference(obj, exprType); },
                else => { },
            }
        },
        else => { },
    }

    return
        if (ref) self.typechecker.builder.reference(obj)
        else if (deref) self.typechecker.builder.dereference(obj, exprType)
        else self.typechecker.builder.dot(obj, try self.typechecker.builder.internString(member), exprType);
}

fn memberReceiver(self: *Lowerer, dotExprPtr: defines.ExpressionPtr, selfType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const objPtr = ast.extra[ast.expressions.get(dotExprPtr).value];
    const objType = try self.typechecker.typecheckExpression(objPtr, null);
    const obj = try self.expression(objPtr, objType);

    if (self.typechecker.suitable(selfType, objType)) {
        return obj;
    }

    switch (self.typechecker.typeTable.get(objType)) {
        .Pointer => |ptr| if (ptr.size != .Slice and self.typechecker.suitable(selfType, ptr.child)) {
            return self.typechecker.builder.dereference(obj, objType);
        },
        else => { },
    }

    return common.debug.ShouldBeImpossible(self.typechecker.context.log, @src());
}

fn conditionalExpr(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const cndPtr = ast.extra[extraPtr];
    const thenPtr = ast.extra[extraPtr + 1];
    const otherPtr = ast.extra[extraPtr + 2];

    if (self.typechecker.folder.attemptEval(cndPtr, comptime Comptime.Folder.Builtin.Type("bool"))) |valPtr| {
        if (self.typechecker.folder.getValue(valPtr).Bool) {
            return self.expression(thenPtr, ofType);
        }
        else {
            return self.expression(otherPtr, ofType);
        }
    }

    const cnd = try self.expression(cndPtr, comptime Comptime.Folder.Builtin.Type("bool"));
    const then = try self.expression(thenPtr, ofType);
    const otherwise = try self.expression(otherPtr, ofType);

    return self.typechecker.builder.ternary(cnd, then, otherwise);
}

fn unary(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);

    const rhs = try self.expression(ast.extra[extraPtr + 1], ofType);

    return switch (@as(Lexer.TokenType, @enumFromInt(ast.extra[extraPtr]))) {
        .Bang => self.typechecker.builder.not(rhs),
        .Minus => self.typechecker.builder.negate(rhs),
        .Tilde => self.typechecker.builder.invert(rhs),
        else => common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    };
}

fn binary(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const op = @as(Lexer.TokenType, @enumFromInt(ast.extra[extraPtr + 1]));

    const operandType = switch (op) {
        .BangEqual, .EqualEqual, .GreaterEqual, .LesserEqual, .Lesser, .Greater =>
            try self.typechecker.typecheckExpression(ast.extra[extraPtr], null),
        .And, .Or => Comptime.Folder.Builtin.Type("bool"),
        else => ofType,
    };

    const lhs = try self.expression(ast.extra[extraPtr], operandType);
    const rhs = try self.expression(ast.extra[extraPtr + 2], operandType);

    return switch (op) {
        .Xor => self.typechecker.builder.xor(lhs, rhs),
        .Minus => self.typechecker.builder.sub(lhs, rhs),
        .Plus => self.typechecker.builder.add(lhs, rhs),
        .Slash => self.typechecker.builder.div(lhs, rhs),
        .Star => self.typechecker.builder.mul(lhs, rhs),
        .BangEqual => self.typechecker.builder.notEqual(lhs, rhs),
        .EqualEqual => self.typechecker.builder.equal(lhs, rhs),
        .GreaterEqual => self.typechecker.builder.greaterEqual(lhs, rhs),
        .LesserEqual => self.typechecker.builder.lesserEqual(lhs, rhs),
        .Lesser => self.typechecker.builder.lesser(lhs, rhs),
        .Greater => self.typechecker.builder.greater(lhs, rhs),
        .LeftShift => self.typechecker.builder.lshift(lhs, rhs),
        .RightShift => self.typechecker.builder.rshift(lhs, rhs),
        .And => self.typechecker.builder.ternary(lhs, rhs, try self.typechecker.builder.literal(try self.typechecker.builder.addConstant(.{ .Integer = .{ .u8 = 0 } }))),
        .Or => self.typechecker.builder.ternary(lhs, try self.typechecker.builder.literal(try self.typechecker.builder.addConstant(.{ .Integer = .{ .u8 = 1 } })), rhs),
        .Pipe => self.typechecker.builder.bitwiseOr(lhs, rhs),
        .Ampersand => self.typechecker.builder.bitwiseAnd(lhs, rhs),
        .Modulo => self.typechecker.builder.mod(lhs, rhs),
        else => common.debug.ShouldBeImpossible(self.typechecker.context.log, @src()),
    };
}

fn identifier(self: *Lowerer, id: defines.ExpressionPtr, ofType: TypeID) Error!JIR.Ptr {
    const declPtr = self.typechecker.instanceDecl(
        self.typechecker.symbols.findDecl(.{ .file = self.typechecker.currentFile, .expr = id })
    );
    const decl = self.typechecker.symbols.getDecl(declPtr);

    if (decl.kind == .Builtin) {
        return self.addConstant(try self.typechecker.folder.evalDecl(declPtr, ofType), ofType);
    }

    const valueType = try self.typechecker.typecheckDecl(declPtr, ofType);
    const ident = try self.typechecker.builder.identifier(
        decl.name,
        @as(u8, if (decl.topLevel) 2 else 0)
        | @as(u8, if (decl.kind == .Parameter) 1 else 0),
        valueType,
    );

    const valueIsNumeric = self.typechecker.isInt(valueType) or self.typechecker.isFloat(valueType);
    const targetIsNumeric = self.typechecker.isInt(ofType) or self.typechecker.isFloat(ofType);

    if (
        valueType != ofType
        and valueIsNumeric
        and targetIsNumeric
        and self.typechecker.suitable(ofType, valueType)
    ) {
        return self.typechecker.builder.construct(ofType, &.{ident});
    }

    return ident;
}

fn mark(self: *Lowerer, extraPtr: defines.OpaquePtr, ofType: TypeID) Error!JIR.Ptr {
    const ast = self.typechecker.context.getAST(self.typechecker.currentFile);
    const expr = try self.expression(ast.extra[extraPtr + 2], ofType);

    try self.addMetadata(expr, ast.extra[extraPtr + 2]);
    return expr;
}

pub fn addMetadata(self: *Lowerer, to: JIR.Ptr, from: defines.ExpressionPtr) Error!void {
    const expressions = self.typechecker.getMetadata(from) orelse &.{};

    const metadata = self.typechecker.arena.allocator().alloc(JIR.Constant.Ptr, expressions.len)
        catch return Error.AllocatorFailure;

    for (expressions, 0..) |valuePtr, idx| {
        const constant = try self.addConstant(
            valuePtr,
            try self.typechecker.typecheckValue(valuePtr, null),
        );
        metadata[idx] = constant;
    }

    try self.typechecker.builder.addMetadata(to, metadata);
}

fn literal(self: *Lowerer, exprPtr: defines.ExpressionPtr, ofType: TypeID) Error!JIR.Ptr {
    const valuePtr = try self.typechecker.folder.eval(exprPtr, null);
    const constant = try self.addConstant(valuePtr, ofType);
    return self.typechecker.builder.literal(constant);
}

fn report(self: *Lowerer, comptime fmt: []const u8, args: anytype) void {
    _ = self.typechecker.setFlag(.AttemptingEval, false);
    return self.typechecker.report("LOWERER: " ++ fmt, args);
}

fn elementOffset(self: *Lowerer, rawIndex: JIR.Ptr, elementType: TypeID) Error!JIR.Ptr {
    if (self.typechecker.context.settings.buildInfo.backend != .QBE) {
        return rawIndex;
    }

    const usizeType = comptime Comptime.Folder.Builtin.Type("usize");

    const sizeBits = try self.typechecker.sizeOf(elementType);
    const strideBytes = (sizeBits + 7) / 8;

    if (strideBytes == 0) return rawIndex;

    const wideIndex = try self.typechecker.builder.construct(
        usizeType,
        &.{rawIndex},
    );

    const strideConstant = try self.typechecker.builder.addConstant(.{
        .Integer = .{
            .c_size = @intCast(strideBytes),
        },
    });

    const stride = try self.typechecker.builder.literal(strideConstant);

    return self.typechecker.builder.mul(wideIndex, stride);
}

fn isScalarType(self: *Lowerer, typeID: TypeID) bool {
    return switch (self.typechecker.typeTable.get(typeID)) {
        .Bool, .Float, .Integer, .CInt, .CUInt,
        .CChar, .CUChar, .CLong, .CULong,
        .CShort, .CUShort, .CSize => true,
        else => false,
    };
}

fn coerceCallResult(self: *Lowerer, node: JIR.Ptr, returnType: TypeID, ofType: TypeID) Error!JIR.Ptr {
    if (self.typechecker.context.settings.buildInfo.backend != .QBE) return node;
    if (returnType == ofType) return node;
    if (!self.isScalarType(returnType) or !self.isScalarType(ofType)) return node;

    return self.typechecker.builder.construct(ofType, &.{node});
}

pub fn handler(self: *Lowerer, comptime name: []const u8, ofType: TypeID) Error!JIR.Ptr {
    const tmpName = try self.typechecker.folder.generateRandomNameString(.PanicHandler);
    var typeName = try self.typechecker.typeName(undefined, ofType);
    if (std.mem.containsAtLeast(u8, typeName, 1, "noreturn")) {
        typeName = "void";
    }

    return self.typechecker.builder.inlineCode(
        try self.typechecker.builder.internString(
            std.fmt.allocPrint(self.typechecker.builder.allocator, "({{{s}__: {s}((long)&&{s}__); *({s}*)(NULL);}});", .{tmpName, name, tmpName, typeName})
                catch return Error.AllocatorFailure
        )
    );
}

