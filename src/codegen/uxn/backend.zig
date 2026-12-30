const std = @import("std");
const common = @import("../../core/common.zig");
const JIR = @import("../c/jir.zig");

const Error = common.CompilerError;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

const BRK: u8 = 0x00;
const NIP: u8 = 0x03;
const POP2: u8 = 0x22;
const SWP: u8 = 0x04;
const EQU: u8 = 0x08;
const EQU2: u8 = 0x28;
const NEQ2: u8 = 0x29;
const GTH2: u8 = 0x2a;
const LTH2: u8 = 0x2b;
const JMP2: u8 = 0x2c;
const JCN2: u8 = 0x2d;
const JSR2: u8 = 0x2e;
const JMP2r: u8 = 0x6c;
const LDZ2: u8 = 0x30;
const STZ2: u8 = 0x31;
const LDA2: u8 = 0x34;
const STA2: u8 = 0x35;
const DEO: u8 = 0x17;
const ADD2: u8 = 0x38;
const SUB2: u8 = 0x39;
const MUL2: u8 = 0x3a;
const DIV2: u8 = 0x3b;
const AND: u8 = 0x1c;
const AND2: u8 = 0x3c;
const ORA2: u8 = 0x3d;
const EOR2: u8 = 0x3e;
const SFT: u8 = 0x1f;
const SFT2: u8 = 0x3f;
const LIT: u8 = 0x80;
const LIT2: u8 = 0xa0;

const BASE_ADDR: u16 = 0x0100;
const SCRATCH_A: u8 = 0xfc;
const SCRATCH_B: u8 = 0xfe;

const Fixup = struct {
    patchOffset: usize,
    label: []const u8,
};

const StringEntry = struct {
    label: []const u8,
    bytes: []const u8,
};

const Emitter = struct {
    allocator: Allocator,
    ir: *const JIR.Base,
    rom: std.ArrayList(u8) = .empty,
    labels: std.StringHashMapUnmanaged(u16) = .empty,
    fnNames: std.StringHashMapUnmanaged(void) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,
    vars: std.StringHashMapUnmanaged(u8) = .empty,
    strings: std.ArrayList(StringEntry) = .empty,
    nextZp: u8 = 0,
    nextLabelId: u32 = 0,
    currentFn: ?[]const u8 = null,

    fn emitByte(self: *Emitter, b: u8) Error!void {
        self.rom.append(self.allocator, b) catch return Error.AllocatorFailure;
    }

    fn emitShort(self: *Emitter, val: u16) Error!void {
        try self.emitByte(LIT2);
        try self.emitByte(@intCast(val >> 8));
        try self.emitByte(@intCast(val & 0xff));
    }

    fn emitLitByte(self: *Emitter, val: u8) Error!void {
        try self.emitByte(LIT);
        try self.emitByte(val);
    }

    fn emitAddrFixup(self: *Emitter, label: []const u8) Error!void {
        try self.emitByte(LIT2);
        const offset = self.rom.items.len;
        try self.emitByte(0);
        try self.emitByte(0);
        self.fixups.append(self.allocator, .{
            .patchOffset = offset,
            .label = label,
        }) catch return Error.AllocatorFailure;
    }

    fn defineLabel(self: *Emitter, label: []const u8) Error!void {
        const addr: u16 = BASE_ADDR + @as(u16, @intCast(self.rom.items.len));
        self.labels.put(self.allocator, label, addr) catch return Error.AllocatorFailure;
    }

    fn freshLabel(self: *Emitter, prefix: []const u8) Error![]const u8 {
        const id = self.nextLabelId;
        self.nextLabelId += 1;
        return std.fmt.allocPrint(self.allocator, "__{s}_{d}", .{ prefix, id }) catch return Error.AllocatorFailure;
    }

    fn varKey(self: *Emitter, name: []const u8, topLevel: bool) Error![]const u8 {
        if (!topLevel) {
            if (self.currentFn) |fnName| {
                return std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ fnName, name }) catch return Error.AllocatorFailure;
            }
        }
        return name;
    }

    fn getOrAllocVar(self: *Emitter, key: []const u8) Error!u8 {
        if (self.vars.get(key)) |addr| return addr;
        if (self.nextZp >= SCRATCH_A) return Error.BackendError;
        const addr = self.nextZp;
        self.nextZp += 2;
        self.vars.put(self.allocator, key, addr) catch return Error.AllocatorFailure;
        return addr;
    }

    fn lookupVar(self: *Emitter, name: []const u8, isGlobal: bool) Error!u8 {
        if (!isGlobal) {
            if (self.currentFn) |fnName| {
                const scoped = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ fnName, name }) catch return Error.AllocatorFailure;
                if (self.vars.get(scoped)) |addr| return addr;
            }
        }
        return self.getOrAllocVar(name);
    }

    fn internRomString(self: *Emitter, bytes: []const u8) Error![]const u8 {
        const lbl = try self.freshLabel("str");
        self.strings.append(self.allocator, .{
            .label = lbl,
            .bytes = bytes,
        }) catch return Error.AllocatorFailure;
        return lbl;
    }

    fn emitHalt(self: *Emitter) Error!void {
        try self.emitLitByte(0x80);
        try self.emitLitByte(0x0f);
        try self.emitByte(DEO);
        try self.emitByte(BRK);
    }

    fn emitBoolExtend(self: *Emitter) Error!void {
        try self.emitLitByte(0x00);
        try self.emitByte(SWP);
    }

    fn emitNode(self: *Emitter, nodePtr: JIR.Ptr) Error!void {
        if (nodePtr >= self.ir.nodes.len) return;
        const node = self.ir.nodes.get(nodePtr);
        const start = node.value;
        const data = self.ir.data;

        switch (node.type) {
            .TypeDef, .Code => {},
            .FunctionDef => {
                const fnPtr = data[start + 1];
                try self.emitFunction(fnPtr);
            },
            .VariableDef => {
                const topLevel = data[start] != 0;
                const name = self.ir.strings[data[start + 2]];
                const isUndefined = data[start + 3] != 0;
                const key = try self.varKey(name, topLevel);
                const addr = try self.getOrAllocVar(key);
                if (!isUndefined) {
                    const initNode = data[start + 4];
                    try self.emitNode(initNode);
                    try self.emitLitByte(addr);
                    try self.emitByte(STZ2);
                }
            },
            .Identifier => {
                const name = self.ir.strings[data[start]];
                const topLevelAndParam = data[start + 1];
                const isGlobal = (topLevelAndParam & 1) != 0;
                if (self.fnNames.contains(name)) {
                    const fnLabel = std.fmt.allocPrint(self.allocator, "fn_{s}", .{name}) catch return Error.AllocatorFailure;
                    try self.emitAddrFixup(fnLabel);
                } else {
                    const addr = try self.lookupVar(name, isGlobal);
                    try self.emitLitByte(addr);
                    try self.emitByte(LDZ2);
                }
            },
            .Assignment => {
                const lhsPtr = data[start];
                const rhsPtr = data[start + 1];
                const lhs = self.ir.nodes.get(lhsPtr);
                try self.emitNode(rhsPtr);
                switch (lhs.type) {
                    .Identifier => {
                        const lStart = lhs.value;
                        const name = self.ir.strings[data[lStart]];
                        const isGlobal = (data[lStart + 1] & 1) != 0;
                        const addr = try self.lookupVar(name, isGlobal);
                        try self.emitLitByte(addr);
                        try self.emitByte(STZ2);
                    },
                    .Dereference => {
                        try self.emitNode(data[lhs.value]);
                        try self.emitByte(STA2);
                    },
                    else => {
                        try self.emitByte(POP2);
                    },
                }
            },
            .Return => {
                const withRet = data[start] != 0;
                if (withRet) {
                    try self.emitNode(data[start + 1]);
                } else {
                    try self.emitShort(0);
                }
                try self.emitByte(JMP2r);
            },
            .Scope => {
                const count = data[start + 1];
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    try self.emitNode(data[start + 2 + i]);
                }
            },
            .StatementExpr => {
                const expr = data[start];
                const count = data[start + 1];
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    try self.emitNode(data[start + 2 + i]);
                }
                try self.emitNode(expr);
            },
            .Exit => {
                try self.emitHalt();
            },
            .Reference => {
                const target = self.ir.nodes.get(start);
                if (target.type == .Identifier) {
                    const tStart = target.value;
                    const name = self.ir.strings[data[tStart]];
                    const isGlobal = (data[tStart + 1] & 1) != 0;
                    const addr = try self.lookupVar(name, isGlobal);
                    try self.emitShort(addr);
                } else {
                    try self.emitShort(0);
                }
            },
            .Dereference => {
                try self.emitNode(data[start]);
                try self.emitByte(LDA2);
            },
            .Call => {
                const isStmt = data[start + 1] != 0;
                const calleePtr = data[start + 2];
                const argCount = data[start + 3];
                var i: u32 = 0;
                while (i < argCount) : (i += 1) {
                    try self.emitNode(data[start + 4 + i]);
                }
                const callee = self.ir.nodes.get(calleePtr);
                if (callee.type == .Identifier) {
                    const name = self.ir.strings[data[callee.value]];
                    if (self.fnNames.contains(name)) {
                        const fnLabel = std.fmt.allocPrint(self.allocator, "fn_{s}", .{name}) catch return Error.AllocatorFailure;
                        try self.emitAddrFixup(fnLabel);
                    } else {
                        try self.emitNode(calleePtr);
                    }
                } else {
                    try self.emitNode(calleePtr);
                }
                try self.emitByte(JSR2);
                if (isStmt) {
                    try self.emitByte(POP2);
                }
            },
            .Literal => {
                try self.emitConstant(start);
            },
            .Add => try self.emitBinary(start, ADD2),
            .Sub => try self.emitBinary(start, SUB2),
            .Mul => try self.emitBinary(start, MUL2),
            .Div => try self.emitBinary(start, DIV2),
            .Mod => {
                try self.emitNode(data[start]);
                try self.emitNode(data[start + 1]);
                try self.emitLitByte(SCRATCH_B);
                try self.emitByte(STZ2);
                try self.emitLitByte(SCRATCH_A);
                try self.emitByte(STZ2);
                try self.emitLitByte(SCRATCH_A);
                try self.emitByte(LDZ2);
                try self.emitLitByte(SCRATCH_A);
                try self.emitByte(LDZ2);
                try self.emitLitByte(SCRATCH_B);
                try self.emitByte(LDZ2);
                try self.emitByte(DIV2);
                try self.emitLitByte(SCRATCH_B);
                try self.emitByte(LDZ2);
                try self.emitByte(MUL2);
                try self.emitByte(SUB2);
            },
            .LeftShift => {
                try self.emitNode(data[start]);
                try self.emitNode(data[start + 1]);
                try self.emitByte(NIP);
                try self.emitLitByte(0x0f);
                try self.emitByte(AND);
                try self.emitLitByte(0x40);
                try self.emitByte(SFT);
                try self.emitByte(SFT2);
            },
            .RightShift => {
                try self.emitNode(data[start]);
                try self.emitNode(data[start + 1]);
                try self.emitByte(NIP);
                try self.emitLitByte(0x0f);
                try self.emitByte(AND);
                try self.emitByte(SFT2);
            },
            .BitwiseAnd => try self.emitBinary(start, AND2),
            .BitwiseOr => try self.emitBinary(start, ORA2),
            .Xor => try self.emitBinary(start, EOR2),
            .Equal => {
                try self.emitBinary(start, EQU2);
                try self.emitBoolExtend();
            },
            .NotEqual => {
                try self.emitBinary(start, NEQ2);
                try self.emitBoolExtend();
            },
            .Lesser => {
                try self.emitBinary(start, LTH2);
                try self.emitBoolExtend();
            },
            .Greater => {
                try self.emitBinary(start, GTH2);
                try self.emitBoolExtend();
            },
            .LesserEqual => {
                try self.emitBinary(start, GTH2);
                try self.emitLitByte(0x00);
                try self.emitByte(EQU);
                try self.emitBoolExtend();
            },
            .GreaterEqual => {
                try self.emitBinary(start, LTH2);
                try self.emitLitByte(0x00);
                try self.emitByte(EQU);
                try self.emitBoolExtend();
            },
            .Invert => {
                try self.emitNode(start);
                try self.emitShort(0xffff);
                try self.emitByte(EOR2);
            },
            .Not => {
                try self.emitNode(start);
                try self.emitShort(0x0000);
                try self.emitByte(EQU2);
                try self.emitBoolExtend();
            },
            .Negation => {
                try self.emitShort(0x0000);
                try self.emitNode(start);
                try self.emitByte(SUB2);
            },
            .Label => {
                const name = self.ir.strings[start];
                try self.defineLabel(name);
            },
            .Jump => {
                const name = self.ir.strings[start];
                try self.emitAddrFixup(name);
                try self.emitByte(JMP2);
            },
            .JumpIf => {
                const name = self.ir.strings[start];
                const cond = data[start + 1];
                try self.emitNode(cond);
                try self.emitShort(0x0000);
                try self.emitByte(NEQ2);
                try self.emitAddrFixup(name);
                try self.emitByte(JCN2);
            },
            .Ternary => {
                const cond = data[start];
                const thenNode = data[start + 1];
                const elseNode = data[start + 2];
                const thenLbl = try self.freshLabel("then");
                const endLbl = try self.freshLabel("end");
                try self.emitNode(cond);
                try self.emitShort(0x0000);
                try self.emitByte(NEQ2);
                try self.emitAddrFixup(thenLbl);
                try self.emitByte(JCN2);
                try self.emitNode(elseNode);
                try self.emitAddrFixup(endLbl);
                try self.emitByte(JMP2);
                try self.defineLabel(thenLbl);
                try self.emitNode(thenNode);
                try self.defineLabel(endLbl);
            },
            .Grouping => {
                const count = data[start];
                if (count > 0) {
                    try self.emitNode(data[start + 1]);
                }
            },
            .Discard => {
                try self.emitNode(start);
                try self.emitByte(POP2);
            },
            .Dot => {
                try self.emitNode(data[start + 1]);
            },
            .Construction => {
                const count = data[start + 1];
                if (count > 0) {
                    try self.emitNode(data[start + 2]);
                    var i: u32 = 1;
                    while (i < count) : (i += 1) {
                        try self.emitNode(data[start + 2 + i]);
                        try self.emitByte(POP2);
                    }
                } else {
                    try self.emitShort(0);
                }
            },
        }
    }

    fn emitBinary(self: *Emitter, start: u32, opcode: u8) Error!void {
        try self.emitNode(self.ir.data[start]);
        try self.emitNode(self.ir.data[start + 1]);
        try self.emitByte(opcode);
    }

    fn emitConstant(self: *Emitter, constPtr: JIR.Constant.Ptr) Error!void {
        const constant = self.ir.constants.get(constPtr);
        switch (constant) {
            .Integer => |intVal| {
                const val: u16 = switch (intVal) {
                    .i32 => |v| @truncate(@as(u32, @bitCast(v))),
                    .u32 => |v| @truncate(v),
                    .i8 => |v| @bitCast(@as(i16, v)),
                    .u8 => |v| v,
                    .c_int => |v| @truncate(@as(u32, @bitCast(@as(i32, @intCast(v))))),
                    .c_uint => |v| @truncate(v),
                    .c_char => |v| @bitCast(@as(i16, v)),
                    .c_uchar => |v| v,
                    .c_long => |v| @truncate(@as(u64, @bitCast(@as(i64, @intCast(v))))),
                    .c_ulong => |v| @truncate(v),
                    .c_short => |v| @bitCast(@as(i16, @intCast(v))),
                    .c_ushort => |v| @intCast(v),
                    .c_size => |v| @truncate(v),
                };
                try self.emitShort(val);
            },
            .String => |s| {
                const strBytes = self.ir.strings[s.str];
                const lbl = try self.internRomString(strBytes);
                try self.emitAddrFixup(lbl);
            },
            .Function => |namePtr| {
                const name = self.ir.strings[namePtr];
                const fnLabel = std.fmt.allocPrint(self.allocator, "fn_{s}", .{name}) catch return Error.AllocatorFailure;
                try self.emitAddrFixup(fnLabel);
            },
            .Float, .Aggregate, .Array, .Undefined, .Type, .Void => {
                try self.emitShort(0);
            },
        }
    }

    fn emitFunction(self: *Emitter, fnPtr: JIR.Function.Ptr) Error!void {
        const func = self.ir.functions.get(fnPtr);
        const name = self.ir.strings[func.name];
        const fnLabel = std.fmt.allocPrint(self.allocator, "fn_{s}", .{name}) catch return Error.AllocatorFailure;
        try self.defineLabel(fnLabel);

        const prevFn = self.currentFn;
        self.currentFn = name;
        defer self.currentFn = prevFn;

        var idx = func.args.len;
        while (idx > 0) {
            idx -= 1;
            const argName = self.ir.strings[func.args[idx]];
            const key = try self.varKey(argName, false);
            const addr = try self.getOrAllocVar(key);
            try self.emitLitByte(addr);
            try self.emitByte(STZ2);
        }

        try self.emitNode(func.body);
        try self.emitShort(0);
        try self.emitByte(JMP2r);
    }

    fn emitStrings(self: *Emitter) Error!void {
        for (self.strings.items) |entry| {
            try self.defineLabel(entry.label);
            self.rom.appendSlice(self.allocator, entry.bytes) catch return Error.AllocatorFailure;
            try self.emitByte(0);
        }
    }

    fn patchFixups(self: *Emitter) Error!void {
        for (self.fixups.items) |fix| {
            const addr = self.labels.get(fix.label) orelse return Error.BackendError;
            std.mem.writeInt(u16, self.rom.items[fix.patchOffset..][0..2], addr, .big);
        }
    }
};

pub fn compile(ir: JIR.Base, outDir: Dir, allocator: Allocator, context: *common.CompilerContext) Error![:0]const u8 {
    var emitter = Emitter{
        .allocator = allocator,
        .ir = &ir,
    };

    for (0..ir.functions.len) |i| {
        const func = ir.functions.get(@intCast(i));
        const name = ir.strings[func.name];
        emitter.fnNames.put(allocator, name, {}) catch return Error.AllocatorFailure;
    }

    for (ir.keyNodes) |keyNode| {
        const node = ir.nodes.get(keyNode);
        if (node.type == .VariableDef) {
            try emitter.emitNode(keyNode);
        }
    }

    try emitter.emitAddrFixup("fn_main");
    try emitter.emitByte(JSR2);
    try emitter.emitHalt();

    for (0..ir.functions.len) |i| {
        try emitter.emitFunction(@intCast(i));
    }

    if (!emitter.labels.contains("fn_main")) {
        common.log.err("UXN: missing 'main' entry function.", .{});
        return Error.BackendError;
    }

    try emitter.emitStrings();
    emitter.patchFixups() catch {
        common.log.err("UXN: unresolved symbol or label in ROM emission.", .{});
        return Error.BackendError;
    };

    const outputFileName = std.fmt.allocPrint(allocator, "{s}.rom", .{context.settings.outputFile}) catch return Error.AllocatorFailure;
    var outFile = outDir.createFile(context.io, outputFileName, .{}) catch return Error.IOError;
    defer outFile.close(context.io);
    outFile.writePositionalAll(context.io, emitter.rom.items, 0) catch return Error.IOError;

    return outDir.realPathFileAlloc(context.io, outputFileName, allocator) catch return Error.AllocatorFailure;
}
