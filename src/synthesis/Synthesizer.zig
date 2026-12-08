const std = @import("std");
const types = @import("../syntax/types.zig");

const Synthesizer = @This();

const VarPathElem = usize;
const VarPathBuilder = std.ArrayList(VarPathElem);
const VarPath = []VarPathElem;
const VarMapInner = std.array_hash_map.ArrayHashMap(
    VarPath,
    types.Type,
    struct {
        pub const hash = std.array_hash_map.getAutoHashStratFn(VarPath, @This(), std.hash.Strategy.DeepRecursive);
        pub const eql = std.array_hash_map.getAutoEqlFn(VarPath, @This());
    },
    false,
);
const VarMap = std.array_hash_map.String(*VarMapInner);

allocator: std.mem.Allocator,
initial_indent: usize,
indent_text: []const u8,
newline_text: []const u8,

import_section: Section,
macro_section: Section,
alias_section: Section,
extern_section: Section,
type_decl_section: Section,
fn_decl_section: Section,
type_defn_section: Section,
global_var_section: Section,
fn_defn_section: Section,
lambda_section: Section,
export_section: Section,

lambda_ctr: usize = 0,
named_types_defns: std.array_hash_map.String([]types.VarDecl) = .empty,
generic_history: std.array_hash_map.String(void) = .empty,
exported_symbols: std.array_hash_map.String(void) = .empty,

scope_variables: std.array_hash_map.String(void) = .empty,

const Section = struct {
    synth: *const Synthesizer,
    name: []const u8,
    content: std.ArrayList(u8) = .empty,

    fn init(synth: *const Synthesizer, name: []const u8) error{OutOfMemory}!Section {
        var section = Section{
            .synth = synth,
            .name = name,
        };
        try section.append("// BEGIN SECTION: {s}{s}", .{ name, synth.newline_text }, 0);
        return section;
    }

    fn append(self: *@This(), comptime fmt: []const u8, args: anytype, indent: usize) error{OutOfMemory}!void {
        for (0..self.synth.initial_indent + indent) |_| try self.content.appendSlice(self.synth.allocator, self.synth.indent_text);
        try self.content.print(self.synth.allocator, fmt, args);
    }

    fn beginSnapshot(self: *@This()) usize {
        return self.content.items.len;
    }

    fn endSnapshot(self: *@This(), snapshot: usize) []const u8 {
        return self.content.items[snapshot..];
    }

    fn synthesize(self: *@This(), writer: *std.Io.Writer) error{ OutOfMemory, WriteFailed }!void {
        try self.append("// END SECTION: {s}{s}{s}", .{ self.name, self.synth.newline_text, self.synth.newline_text }, 0);
        try writer.writeAll(self.content.items);
    }
};

const ScopeInfo = struct {
    is_macro: bool,
    num_scopes: usize = 0,
    last_is_loop: bool = false,
    is_coroutine: bool,
    vars: *std.array_hash_map.String(void),

    fn inc(self: *const @This(), is_loop: bool) ScopeInfo {
        return .{
            .is_macro = self.is_macro,
            .num_scopes = self.num_scopes + 1,
            .last_is_loop = is_loop,
            .is_coroutine = self.is_coroutine,
            .vars = self.vars,
        };
    }
};

pub fn init(allocator: std.mem.Allocator, initialIndent: usize, indentText: []const u8, newLineText: []const u8) error{OutOfMemory}!*Synthesizer {
    const synth = try allocator.create(Synthesizer);
    synth.* = .{
        .allocator = allocator,
        .initial_indent = initialIndent,
        .indent_text = indentText,
        .newline_text = newLineText,

        .import_section = try Section.init(synth, "Imports"),
        .macro_section = try Section.init(synth, "Macros"),
        .extern_section = try Section.init(synth, "Externs"),
        .alias_section = try Section.init(synth, "Aliases"),
        .type_decl_section = try Section.init(synth, "Type Declarations"),
        .fn_decl_section = try Section.init(synth, "Function Declarations"),
        .type_defn_section = try Section.init(synth, "Type Definitions"),
        .global_var_section = try Section.init(synth, "Global Variables"),
        .fn_defn_section = try Section.init(synth, "Function Definitions"),
        .lambda_section = try Section.init(synth, "Lambdas"),
        .export_section = try Section.init(synth, "Exports"),
    };
    return synth;
}

pub fn synthesize(self: *@This(), writer: *std.Io.Writer, ast: *const types.AbstractSyntaxTree) error{ OutOfMemory, WriteFailed }!void {
    for (ast.items) |*item| {
        switch (item.*) {
            .export_stmt => |*value| {
                for (value.symbols) |symbol| {
                    try self.export_section.append("// {s}{s}", .{ symbol, self.newline_text }, 1);
                    try self.exported_symbols.put(self.allocator, symbol, {});
                }
            },
            else => {},
        }
    }
    for (ast.items) |*item| {
        try self.synthesizeTopItem(item, 1);
    }
    try self.import_section.synthesize(writer);
    try self.macro_section.synthesize(writer);
    try self.extern_section.synthesize(writer);
    try self.alias_section.synthesize(writer);
    try self.type_decl_section.synthesize(writer);
    try self.fn_decl_section.synthesize(writer);
    try self.type_defn_section.synthesize(writer);
    try self.global_var_section.synthesize(writer);
    try self.fn_defn_section.synthesize(writer);
    try self.lambda_section.synthesize(writer);
    try self.export_section.synthesize(writer);
}

fn synthesizeTopItem(self: *@This(), item: *const types.TopItem, indent: usize) error{OutOfMemory}!void {
    switch (item.*) {
        .type_defn => |*value| try self.synthesizeTypeDefn(value, indent),
        .alias_stmt => |*value| {
            const comp_args = try std.mem.join(self.allocator, ", ", value.name.comp_args);
            try self.alias_section.append("#define {s}$$Decl({s}) ", .{ value.name.name, comp_args }, 1);
            try self.synthesizeType(&value.type, &self.alias_section);
            try self.alias_section.append("{s}", .{self.newline_text}, 0);
            try self.alias_section.append("#define {s}$$Defn({s}) ", .{ value.name.name, comp_args }, 1);
            try self.synthesizeType(&value.type, &self.alias_section);
            try self.alias_section.append("{s}", .{self.newline_text}, 0);
        },
        .export_stmt => {},
        .fn_decl => |*value| {
            try self.extern_section.append("extern ", .{}, indent);
            try self.synthesizeFnSig(&value.sig, value.name, &self.extern_section);
            try self.extern_section.append(";{s}", .{self.newline_text}, 0);
        },
        .fn_defn => |*value| try self.synthesizeFnDefn(value, false),
        .import_stmt => |*value| {
            for (value.path) |p| {
                try self.import_section.append("#include \"{s}.h\"{s}", .{ p, self.newline_text }, indent);
            }
        },
        .macro_defn => |*value| {
            switch (value.kind) {
                .smacro => {},
                .cmacro => {
                    try self.macro_section.append("#define {s}$$CMacro({s}) {s}{s}", .{
                        value.name,
                        try std.mem.join(self.allocator, ", ", value.args),
                        value.body,
                        self.newline_text,
                    }, indent);
                },
            }
        },
        .var_decl => |*value| {
            const section = if (value.is_extern) &self.extern_section else &self.global_var_section;
            const is_static = !self.exported_symbols.contains(value.var_decl.name);
            try section.append("", .{}, indent);
            if (is_static) {
                try section.append("static ", .{}, 0);
            }
            if (value.is_extern) {
                try section.append("extern ", .{}, indent);
            }
            try self.synthesizeType(&value.var_decl.type, section);
            try section.append(" {s};{s}", .{ value.var_decl.name, self.newline_text }, 0);
        },
        .var_defn => |*value| {
            try self.global_var_section.append("", .{}, 1);
            try self.synthesizeVarDefn(value, &self.global_var_section);
            try self.global_var_section.append(";{s}", .{self.newline_text}, 0);
        },
    }
}

fn synthesizeTypeDefn(self: *@This(), defn: *const types.TypeDefn, indent: usize) error{OutOfMemory}!void {
    switch (defn.*) {
        .@"struct" => |*value| try self.synthesizeStructOrUnionDefn("struct", value, indent),
        .@"union" => |*value| try self.synthesizeStructOrUnionDefn("union", value, indent),
        .@"enum" => |*value| {
            try self.type_defn_section.append("typedef enum", .{}, indent);
            var enum_type: ?types.IntType = null;
            for (value.members) |*member| {
                if (member.value) |*expr| {
                    switch (try self.getExprType(expr)) {
                        .int => |*member_int_type| {
                            if (enum_type) |*enum_type_value| {
                                enum_type = matchIntTypes(enum_type_value.*, member_int_type.*);
                            } else {
                                enum_type = member_int_type.*;
                            }
                        },
                        else => {},
                    }
                }
            }
            if (enum_type) |*enum_type_value| {
                try self.type_defn_section.append(" : ", .{}, 0);
                try self.synthesizeInt(enum_type_value, &self.type_defn_section);
            }
            try self.type_defn_section.append(" {{{s}", .{self.newline_text}, indent);
            for (value.members, 0..) |*member, i| {
                try self.type_defn_section.append("{s}", .{member.name}, indent + 1);
                if (member.value) |*member_value| {
                    try self.type_defn_section.append(" = ", .{}, 0);
                    try self.synthesizeExpr(member_value, &self.type_defn_section);
                }
                if (i < value.members.len - 1) {
                    try self.type_defn_section.append(",", .{}, 0);
                }
                try self.type_defn_section.append("{s}", .{self.newline_text}, 0);
            }
            try self.type_defn_section.append("}} {s};{s}", .{ value.tag, self.newline_text }, indent);
        },
    }
}

fn createParameterizedName(self: *@This(), base_name: []const u8, comp_args: []const []const u8) error{OutOfMemory}![]const u8 {
    const prepended = try std.mem.concat(
        self.allocator,
        []const u8,
        &.{ &.{base_name}, comp_args },
    );
    return try std.mem.join(self.allocator, "##", prepended);
}

fn synthesizeStructOrUnionDefn(self: *@This(), comptime kind: []const u8, defn: anytype, indent: usize) error{OutOfMemory}!void {
    const is_macro = defn.tag.comp_args.len > 0;
    const defn_indent: usize = if (is_macro) 0 else indent;
    const decl_section = if (is_macro) &self.macro_section else &self.type_decl_section;
    const defn_section = if (is_macro) &self.macro_section else &self.type_defn_section;

    const comp_args = try std.mem.join(self.allocator, ", ", defn.tag.comp_args);
    const param_name = try self.createParameterizedName(defn.tag.name, defn.tag.comp_args);

    if (is_macro) {
        try decl_section.append("#define {s}$$Decl({s}) ", .{ defn.tag.name, comp_args }, 0);
    }
    try decl_section.append("typedef " ++ kind ++ " {s} {s};{s}", .{ param_name, param_name, self.newline_text }, indent);

    if (is_macro) {
        try defn_section.append("#define {s}$$Defn({s}) ", .{ defn.tag.name, comp_args }, 0);
    }
    try defn_section.append("typedef " ++ kind ++ " {s} {{{s}", .{ defn.tag.name, self.newline_text }, indent);
    for (defn.members) |*member| {
        try self.type_defn_section.append("", .{}, defn_indent + 1);
        try self.synthesizeType(&member.type, &self.type_defn_section);
        try self.type_defn_section.append(" {s};", .{member.name}, 0);
        if (is_macro) {
            try defn_section.append("\\", .{}, 0);
        }
        try self.type_defn_section.append("{s}", .{self.newline_text}, 0);
    }
    try defn_section.append("}} {s};{s}", .{ param_name, self.newline_text }, defn_indent);

    try self.named_types_defns.put(self.allocator, defn.tag.name, defn.members);
}

fn synthesizeFnSig(self: *@This(), sig: *const types.FnSig, name: []const u8, section: *Section) error{OutOfMemory}!void {
    try self.synthesizeType(if (sig.ret_type) |ret_type| ret_type else &.void, section);
    try section.append(" {s}(", .{name}, 0);
    for (sig.args, 0..) |*a, i| {
        if (i > 0) {
            try section.append(", ", .{}, 0);
        }
        try self.synthesizeType(&a.type, section);
        try section.append(" {s}", .{a.name}, 0);
    }
    if (sig.variadic) {
        if (sig.args.len > 0) {
            try section.append(", ", .{}, 0);
        }
        try section.append("...", .{}, 0);
    }
    try section.append(")", .{}, 0);
}

fn synthesizeType(self: *@This(), @"type": *const types.Type, section: *Section) error{OutOfMemory}!void {
    switch (@"type".*) {
        .int => |*int_type| try self.synthesizeInt(int_type, section),
        .float => try section.append("float", .{}, 0),
        .double => try section.append("double", .{}, 0),
        .void => try section.append("void", .{}, 0),
        .bool => try section.append("bool", .{}, 0),
        .named => |*type_ref| {
            const snapshot = section.beginSnapshot();
            try section.append("{s}", .{type_ref.name}, 0);
            for (type_ref.comp_args) |*t| {
                try section.append("$", .{}, 0);
                try self.synthesizeType(t, section);
            }
            const type_name = section.endSnapshot(snapshot);
            if (!self.generic_history.contains(type_name)) {
                try self.type_decl_section.append("{s}$$Decl(", .{type_ref.name}, 0);
                try self.type_defn_section.append("{s}$$Defn(", .{type_ref.name}, 0);
                for (type_ref.comp_args, 0..) |*t, i| {
                    if (i > 0) {
                        try section.append(", ", .{}, 0);
                    }
                    try self.synthesizeType(t, section);
                }
                try self.type_decl_section.append(")", .{}, 0);
                try self.type_defn_section.append(")", .{}, 0);
                try self.generic_history.put(self.allocator, type_name, {});
            }
        },
        .pointer => |*ptr_type| {
            try section.append("typeof(", .{}, 0);
            switch (ptr_type.*) {
                .@"fn" => |*@"fn"| {
                    try section.append("{s}", .{@"fn".fn_name}, 0);
                    for (@"fn".comp_args) |*a| {
                        try section.append("$", .{}, 0);
                        try self.synthesizeType(a, section);
                    }
                    try section.append("$$State", .{}, 0);
                },
                .type => |t| {
                    try self.synthesizeType(t, section);
                },
            }
            try section.append(" *)", .{}, 0);
        },
        .array => |*arr_type| {
            try section.append("typeof(", .{}, 0);
            try self.synthesizeType(arr_type.type, section);
            try section.append("[", .{}, 0);
            try self.synthesizeExpr(arr_type.len, section);
            try section.append("])", .{}, 0);
        },
        .@"fn" => |*fn_sig| {
            try self.synthesizeFnSig(fn_sig, "", section);
        },
    }
}

fn synthesizeInt(self: *@This(), @"type": *const types.IntType, section: *Section) error{OutOfMemory}!void {
    _ = self;
    const type_name = switch (@"type".*) {
        .char => "char",
        .short => "short",
        .int => "int",
        .long => "long",
        .longlong => "long long",
        .uchar => "unsigned char",
        .ushort => "unsigned short",
        .uint => "unsigned int",
        .ulong => "unsigned long",
        .ulonglong => "unsigned long long",
    };
    try section.append("{s}", .{type_name}, 0);
}

fn synthesizeExpr(self: *@This(), expr: *const types.Expr, section: *Section) error{OutOfMemory}!void {
    switch (expr.*) {
        .primary => |*primary| {
            switch (primary.*) {
                .literal => |*lit| {
                    switch (lit.*) {
                        .int => |*int_lit| {
                            const needs_cast = blk: switch (int_lit.type) {
                                .char => {
                                    try section.append("(char)(", .{}, 0);
                                    break :blk true;
                                },
                                .short => {
                                    try section.append("(short)(", .{}, 0);
                                    break :blk true;
                                },
                                .uchar => {
                                    try section.append("(unsigned char)(", .{}, 0);
                                    break :blk true;
                                },
                                .ushort => {
                                    try section.append("(unsigned short)(", .{}, 0);
                                    break :blk true;
                                },
                                else => false,
                            };
                            try section.append("{s}", .{int_lit.value}, 0);
                            switch (int_lit.type) {
                                .uchar, .ushort, .uint, .ulong, .ulonglong => {
                                    try section.append("u", .{}, 0);
                                },
                                else => {},
                            }
                            switch (int_lit.type) {
                                .long, .ulong => {
                                    try section.append("l", .{}, 0);
                                },
                                .longlong, .ulonglong => {
                                    try section.append("ll", .{}, 0);
                                },
                                else => {},
                            }
                            if (needs_cast) {
                                try section.append(")", .{}, 0);
                            }
                        },
                        .float => |*float_lit| {
                            try section.append("{s}{s}", .{
                                float_lit.value,
                                switch (float_lit.type) {
                                    .float => "f",
                                    .double => "",
                                },
                            }, 0);
                        },
                        .bool => |*bool_lit| {
                            try section.append("{s}", .{bool_lit.value}, 0);
                        },
                        .array => |*arr_lit| {
                            try section.append("{{ ", .{}, 0);
                            for (arr_lit.values, 0..) |*v, i| {
                                if (i > 0) {
                                    try section.append(", ", .{}, 0);
                                }
                                try self.synthesizeExpr(v, section);
                            }
                        },
                        .@"struct" => |*struct_lit| {
                            try section.append("({s}", .{struct_lit.tag.name}, 0);
                            if (struct_lit.tag.comp_args.len > 0) {
                                for (struct_lit.tag.comp_args) |*a| {
                                    try section.append("$", .{}, 0);
                                    try self.synthesizeType(a, section);
                                }
                            }
                            try section.append("{{ ", .{}, 0);
                            for (struct_lit.members, 0..) |*m, i| {
                                if (i > 0) {
                                    try section.append(", ", .{}, 0);
                                }
                                try section.append(".{s} = ", .{m.name}, 0);
                                try self.synthesizeExpr(&m.value, section);
                            }
                            try section.append(" }}", .{}, 0);
                        },
                        .@"union" => |union_lit| {
                            try section.append("({s}", .{union_lit.tag.name}, 0);
                            if (union_lit.tag.comp_args.len > 0) {
                                for (union_lit.tag.comp_args) |*a| {
                                    try section.append("$", .{}, 0);
                                    try self.synthesizeType(a, section);
                                }
                            }
                            try section.append("{{ .{s} = ", .{union_lit.member}, 0);
                            try self.synthesizeExpr(union_lit.value, section);
                            try section.append(" }}", .{}, 0);
                        },
                        .@"enum" => |enum_lit| {
                            try section.append("{s}${s}", .{ enum_lit.namespace, enum_lit.value }, 0);
                        },
                        .string => |str_lit| {
                            try section.append("\"{s}\"", .{str_lit.value}, 0);
                        },
                        .char => |chr_lit| {
                            try section.append("'{s}'", .{chr_lit.value}, 0);
                        },
                        .null => {
                            try section.append("nullptr", .{}, 0);
                        },
                    }
                },
                .value_ref => |*ref| {
                    try section.append("{s}", .{ref.name}, 0);
                    for (ref.comp_args) |*a| {
                        try section.append("$", .{}, 0);
                        try self.synthesizeType(a, section);
                    }
                },
                .expr => |inner| {
                    try section.append("(", .{}, 0);
                    try self.synthesizeExpr(inner, section);
                    try section.append(")", .{}, 0);
                },
                .lambda => |*lambda| {
                    const fn_name = try std.fmt.allocPrint(self.allocator, "Lambda${d}", .{self.lambda_ctr});
                    self.lambda_ctr += 1;
                    try section.append("{s}", .{fn_name}, 0);
                    try self.synthesizeFnDefn(
                        &.{
                            .name = fn_name,
                            .comp_args = &.{},
                            .sig = lambda.sig,
                            .scope = lambda.scope,
                        },
                        true,
                    );
                },
            }
        },
        .un_op => |*un_op| {
            try section.append("{s}", .{un_op.op}, 0);
            try self.synthesizeExpr(un_op.expr, section);
        },
        .bin_op => |*bin_op| {
            try self.synthesizeExpr(bin_op.expr0, section);
            try section.append(" {s} ", .{bin_op.op}, 0);
            try self.synthesizeExpr(bin_op.expr1, section);
        },
        .cast => |*cast| {
            try section.append("(", .{}, 0);
            try self.synthesizeType(&cast.type, section);
            try section.append(")(", .{}, 0);
            try self.synthesizeExpr(cast.expr, section);
            try section.append(")", .{}, 0);
        },
        .member => |*member| {
            try self.synthesizeExpr(member.base, section);
            try section.append(".{s}", .{member.name}, 0);
        },
        .index => |*index| {
            try self.synthesizeExpr(index.base, section);
            try section.append("[", .{}, 0);
            try self.synthesizeExpr(index.offset, section);
            try section.append("]", .{}, 0);
        },
        .fn_call => |*fn_call| {
            try self.synthesizeExpr(fn_call.callee, section);
            try section.append("(", .{}, 0);
            for (fn_call.dynm_args, 0..) |*a, i| {
                if (i > 0) {
                    try section.append(", ", .{}, 0);
                }
                try self.synthesizeExpr(a, section);
            }
        },
    }
}

fn synthesizeFnDefn(self: *@This(), fn_defn: *const types.FnDefn, is_lambda: bool) error{OutOfMemory}!void {
    const is_coroutine = self.isCoroutine(&fn_defn.scope);
    if (is_coroutine) {
        var var_map = VarMap.empty;
        var path = VarPathBuilder.empty;
        try self.fillVarMap(&fn_defn.scope, &var_map, &path);
    }
    const is_macro = fn_defn.comp_args.len > 0;
    const indent: usize = if (is_macro) 2 else 1;
    const decl_section = if (is_macro) &self.macro_section else &self.fn_decl_section;
    const defn_section = if (is_macro) &self.macro_section else if (is_lambda) &self.lambda_section else &self.fn_defn_section;

    const comp_args = try std.mem.join(self.allocator, ", ", fn_defn.comp_args);
    const param_name = try self.createParameterizedName(fn_defn.name, fn_defn.comp_args);
    const is_static = !self.exported_symbols.contains(param_name);

    if (is_macro) {
        try decl_section.append("#define {s}$$Decl({s}) ", .{ fn_defn.name, comp_args }, 1);
    }
    try decl_section.append("", .{}, indent);
    if (is_static) {
        try decl_section.append("static ", .{}, 0);
    }
    try self.synthesizeFnSig(&fn_defn.sig, fn_defn.name, decl_section);
    try decl_section.append(";{s}", .{self.newline_text}, 0);

    if (is_macro) {
        try defn_section.append("#define {s}$$Defn({s}) ", .{ fn_defn.name, comp_args }, 1);
    }
    try defn_section.append("", .{}, indent);
    if (is_static) {
        try defn_section.append("static ", .{}, 0);
    }
    try self.synthesizeFnSig(&fn_defn.sig, fn_defn.name, defn_section);
    try defn_section.append(" {{", .{}, 0);
    if (is_macro) {
        try defn_section.append("\\", .{}, 0);
    }
    try defn_section.append("{s}", .{self.newline_text}, 0);
    try self.synthesizeScope(&fn_defn.scope, .{
        .is_macro = is_macro,
        .is_coroutine = is_coroutine,
        .vars = &self.scope_variables,
    }, indent + 1, defn_section);
    try defn_section.append("}}{s}", .{self.newline_text}, indent);
}

fn synthesizeScope(self: *@This(), scope: *const types.Scope, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!void {
    const var_snapshot = scopes.vars.count();
    for (scope.stmts) |*stmt| {
        try section.append("", .{}, indent);
        try self.synthesizeStmt(stmt, scopes, indent, section);
        if (scopes.is_macro) {
            try section.append("\\", .{}, 0);
        }
        try section.append("{s}", .{self.newline_text}, 0);
    }
    scopes.vars.shrinkRetainingCapacity(var_snapshot);
}

fn synthesizeStmt(self: *@This(), stmt: *const types.Stmt, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!void {
    switch (stmt.*) {
        .assign_stmt => |*assign_stmt| {
            switch (assign_stmt.target) {
                .primary => |*primary| {
                    switch (primary.*) {
                        .value_ref => |*value_ref| {
                            if (!scopes.vars.contains(value_ref.name)) {
                                try section.append("auto ", .{}, 0);
                                try scopes.vars.put(self.allocator, value_ref.name, {});
                            }
                        },
                        else => {},
                    }
                },
                else => {},
            }
            try self.synthesizeExpr(&assign_stmt.target, section);
            try section.append(" = ", .{}, 0);
            try self.synthesizeExpr(&assign_stmt.value, section);
            try section.append(";", .{}, 0);
        },
        .block_stmt => |*block_stmt| {
            try section.append("{{{s}", .{self.newline_text}, indent);
            try self.synthesizeScope(&block_stmt.scope, scopes.inc(false), indent + 1, section);
            try section.append("}}{s}", .{self.newline_text}, indent);
        },
        .break_stmt => |*break_stmt| {
            try self.synthesizeJump("break", &break_stmt.index, scopes, indent, section);
        },
        .continue_stmt => |*continue_stmt| {
            try self.synthesizeJump("continue", &continue_stmt.index, scopes, indent, section);
        },
        .fn_call => |*fn_call| {
            try self.synthesizeExpr(fn_call.callee, section);
            try section.append("(", .{}, 0);
            for (fn_call.dynm_args, 0..) |*a, i| {
                if (i > 0) {
                    try section.append(", ", .{}, 0);
                }
                try self.synthesizeExpr(a, section);
            }
            try section.append(");", .{}, 0);
        },
        .for_stmt => |*for_stmt| {
            try section.append("for (", .{}, 0);
            if (for_stmt.var_defn) |*var_defn| {
                try self.synthesizeVarDefn(var_defn, section);
            }
            try section.append("; ", .{}, 0);
            try self.synthesizeExpr(&for_stmt.expr, section);
            try section.append("; ", .{}, 0);
            if (for_stmt.stmt) |_stmt| {
                try self.synthesizeStmt(_stmt, scopes, indent + 1, section);
            }
            try section.append(") {{{s}", .{self.newline_text}, 0);
            try self.synthesizeScope(&for_stmt.scope, scopes.inc(true), indent + 1, section);
            try section.append("}}; ", .{}, 0);
        },
        .if_stmt => |*if_stmt| {
            if (if_stmt.@"if".var_defn) |*if_defn| {
                try section.append("{{ ", .{}, 0);
                try self.synthesizeVarDefn(if_defn, section);
                try section.append("; ", .{}, 0);
            }
            try section.append("if (", .{}, 0);
            try self.synthesizeExpr(&if_stmt.@"if".expr, section);
            try section.append(") {{{s}", .{self.newline_text}, 0);
            try self.synthesizeScope(&if_stmt.@"if".scope, scopes.inc(false), indent + 1, section);
            try section.append("}}", .{}, indent);
            if (if_stmt.elif.len > 0 or if_stmt.@"else" != null) {
                try section.append(" else {{{s}", .{self.newline_text}, 0);
                if (if_stmt.elif.len == 0) {
                    if (if_stmt.@"else".?.var_defn) |*else_defn| {
                        try self.synthesizeVarDefn(else_defn, section);
                        try section.append(";{s}", .{self.newline_text}, 0);
                    }
                    try self.synthesizeScope(&if_stmt.@"else".?.scope, scopes.inc(false), indent + 1, section);
                } else {
                    try self.synthesizeStmt(&.{
                        .if_stmt = .{
                            .@"if" = if_stmt.elif[0],
                            .elif = if_stmt.elif[1..],
                            .@"else" = if_stmt.@"else",
                        },
                    }, scopes.inc(false), indent + 1, section);
                }
                try section.append("}}", .{}, indent);
            }
        },
        .return_stmt => |*ret_stmt| {
            try section.append("return", .{}, 0);
            if (ret_stmt.value) |*ret_expr| {
                try section.append(" ", .{}, 0);
                try self.synthesizeExpr(ret_expr, section);
            }
            try section.append(";", .{}, 0);
        },
        .var_decl => |*var_decl| {
            try self.synthesizeType(&var_decl.type, section);
            try section.append("{s};", .{var_decl.name}, 0);
        },
        .yield_stmt => |*yield_stmt| {
            _ = yield_stmt;
        },
    }
}

fn isCoroutine(self: *@This(), scope: *const types.Scope) bool {
    for (scope.stmts) |*stmt| {
        switch (stmt.*) {
            .yield_stmt => return true,
            .block_stmt => |*block_stmt| {
                if (self.isCoroutine(&block_stmt.scope)) return true;
            },
            .if_stmt => |*if_stmt| {
                if (self.isCoroutine(&if_stmt.@"if".scope)) return true;
                for (if_stmt.elif) |*elif| {
                    if (self.isCoroutine(&elif.scope)) return true;
                }
                if (if_stmt.@"else") |*@"else"| {
                    if (self.isCoroutine(&@"else".scope)) return true;
                }
            },
            .for_stmt => |*for_stmt| {
                if (for_stmt.stmt) |_stmt| {
                    var stmt_scope = [_]types.Stmt{_stmt.*};
                    if (self.isCoroutine(&.{ .stmts = &stmt_scope })) return true;
                }
                return self.isCoroutine(&for_stmt.scope);
            },
            else => {},
        }
    }
    return false;
}

fn incPath(self: *@This(), path: *VarPathBuilder) void {
    _ = self;
    path.items[path.items.len - 1] += 1;
}

fn decPath(self: *@This(), path: *VarPathBuilder) void {
    _ = self;
    path.items[path.items.len - 1] -= 1;
}

fn pushPath(self: *@This(), path: *VarPathBuilder) void {
    try path.append(self.allocator, 0);
}

fn popPath(self: *@This(), path: *VarPathBuilder) void {
    _ = self;
    path.pop();
}

fn putVarMap(self: *@This(), var_map: *VarMap, var_name: []const u8, path: *const VarPathBuilder, @"type": types.Type) error{OutOfMemory}!void {
    var inner_map: *VarMapInner = undefined;
    if (var_map.get(var_name)) |value| {
        inner_map = value;
    } else {
        inner_map = try self.allocator.create(VarMapInner);
        try var_map.put(self.allocator, var_name, inner_map);
    }
    try inner_map.put(self.allocator, (try path.clone(self.allocator)).items, @"type");
}

fn fillVarMap(self: *@This(), scope: *const types.Scope, var_map: *VarMap, path: *VarPathBuilder) error{OutOfMemory}!void {
    for (scope.stmts) |stmt| {
        switch (stmt) {
            .assign_stmt => |*assign_stmt| switch (assign_stmt.target) {
                .primary => |*primary| switch (primary.*) {
                    .value_ref => |*value_ref| try self.putVarMap(var_map, value_ref.name, path, try self.getExprType(&assign_stmt.value)),
                    else => {},
                },
                else => {},
            },
            .block_stmt => |*block_stmt| {
                try self.fillVarMap(&block_stmt.scope, var_map, path);
            },
            .for_stmt => |*for_stmt| {
                if (for_stmt.var_defn) |*var_defn| {
                    try self.putVarMap(var_map, var_defn.name, path, try self.getExprType(&var_defn.value));
                }
                try self.fillVarMap(&for_stmt.scope, var_map, path);
            },
            .if_stmt => |*if_stmt| {
                if (if_stmt.@"if".var_defn) |*if_defn| {
                    try self.putVarMap(var_map, if_defn.name, path, try self.getExprType(&if_defn.value));
                }
                try self.fillVarMap(&if_stmt.@"if".scope, var_map, path);
                for (if_stmt.elif) |*elif_branch| {
                    if (elif_branch.var_defn) |*elif_defn| {
                        try self.putVarMap(var_map, elif_defn.name, path, try self.getExprType(&elif_defn.value));
                    }
                    try self.fillVarMap(&elif_branch.scope, var_map, path);
                }
                if (if_stmt.@"else") |*else_branch| {
                    if (else_branch.var_defn) |*else_defn| {
                        try self.putVarMap(var_map, else_defn.name, path, try self.getExprType(&else_defn.value));
                    }
                    try self.fillVarMap(&else_branch.scope, var_map, path);
                }
            },
            else => {},
        }
    }
}

fn matchIntTypes(int_type_0: types.IntType, int_type_1: types.IntType) types.IntType {
    const signed_0 = isSigned(int_type_0);
    const signed_1 = isSigned(int_type_1);
    const rank_0 = getRank(int_type_0);
    const rank_1 = getRank(int_type_1);
    if (signed_0 == signed_1) {
        if (rank_0 == rank_1) {
            return int_type_0;
        } else {
            return getIntType(@max(rank_0, rank_1), signed_0);
        }
    }
    if (!signed_0 and rank_0 >= rank_1) {
        return int_type_0;
    }
    if (!signed_1 and rank_1 >= rank_0) {
        return int_type_1;
    }
    if (signed_0) {
        return int_type_0;
    } else {
        return int_type_1;
    }
}

fn getExprType(self: *@This(), expr: *const types.Expr) error{OutOfMemory}!types.Type {
    switch (expr.*) {
        .bin_op => |*bin_op| {
            const base_type_0 = try self.getExprType(bin_op.expr0);
            const base_type_1 = try self.getExprType(bin_op.expr1);
            if (base_type_0 == .double or base_type_1 == .double) {
                return .double;
            }
            if (base_type_0 == .float or base_type_1 == .float) {
                return .float;
            }
            switch (base_type_0) {
                .int => |*int_type_0| switch (base_type_1) {
                    .int => |*int_type_1| {
                        return .{ .int = matchIntTypes(int_type_0.*, int_type_1.*) };
                    },
                    else => return .void,
                },
                else => return .void,
            }
        },
        .cast => |*cast| return cast.type,
        .index => |*index| {
            const base_type = try self.getExprType(index.base);
            switch (base_type) {
                .array => |*arr_type| return arr_type.type.*,
                .pointer => |*ptr_type| return ptr_type.type.*,
                else => return .void,
            }
        },
        .member => |*member| {
            const base_type = try self.getExprType(member.base);
            switch (base_type) {
                .named => |*type_ref| {
                    if (self.named_types_defns.get(type_ref.name)) |members| {
                        for (members) |*m| {
                            if (std.mem.eql(u8, m.name, member.name)) {
                                return m.type;
                            }
                        }
                    }
                    return .void;
                },
                else => return .void,
            }
        },
        .fn_call => |*fn_call| {
            return blk: switch (try self.getExprType(fn_call.callee)) {
                .pointer => |*ptr_type| switch (ptr_type.*) { // expr is pointer to...
                    .type => |t| switch (t.*) { // expr is pointer to type...
                        .@"fn" => |*fn_sig| .{ .@"fn" = fn_sig.* },
                        else => return .void,
                    },
                    .@"fn" => |*fn_sig| { // expr is pointer to coroutine state
                        const ret_type_name = try std.mem.concat(self.allocator, u8, &.{ fn_sig.fn_name, "$$RetType" });
                        break :blk .{
                            .named = .{
                                .name = ret_type_name,
                                .comp_args = fn_sig.comp_args,
                            },
                        };
                    },
                },
                .@"fn" => |*fn_sig| (fn_sig.ret_type orelse &types.Type{ .void = {} }).*, // expr is normal function
                else => return .void,
            };
        },
        .primary => |*primary| return switch (primary.*) {
            .expr => |inner| self.getExprType(inner),
            .lambda => |*lambda| types.Type{
                .pointer = .{
                    .type = &(try self.allocator.dupe(types.Type, &.{
                        .{ .@"fn" = lambda.sig },
                    }))[0],
                },
            },
            .literal => |*lit| switch (lit.*) {
                .@"enum" => |*enum_lit| types.Type{ .named = .{
                    .name = try std.mem.concat(self.allocator, u8, &.{ enum_lit.namespace, "$", enum_lit.value }),
                    .comp_args = &.{},
                } },
                .@"struct" => |*struct_lit| types.Type{ .named = .{ .name = struct_lit.tag.name, .comp_args = struct_lit.tag.comp_args } },
                .@"union" => |*union_lit| types.Type{ .named = .{ .name = union_lit.tag.name, .comp_args = union_lit.tag.comp_args } },
                .array => |*array_lit| types.Type{
                    .array = .{
                        .len = &(try self.allocator.dupe(types.Expr, &.{
                            .{ .primary = .{
                                .literal = .{
                                    .int = .{
                                        .value = try std.fmt.allocPrint(self.allocator, "{d}", .{array_lit.values.len}),
                                        .type = .int,
                                    },
                                },
                            } },
                        }))[0],
                        .type = &(try self.allocator.dupe(types.Type, &.{try self.getExprType(&array_lit.values[0])}))[0],
                    },
                },
                .bool => types.Type{ .bool = {} },
                .char => types.Type{ .int = .char },
                .float => |*float_lit| switch (float_lit.type) {
                    .float => types.Type{ .float = {} },
                    .double => types.Type{ .double = {} },
                },
                .int => |*int_lit| switch (int_lit.type) {
                    .char => types.Type{ .int = .char },
                    .short => types.Type{ .int = .short },
                    .int => types.Type{ .int = .int },
                    .long => types.Type{ .int = .long },
                    .longlong => types.Type{ .int = .longlong },
                    .uchar => types.Type{ .int = .uchar },
                    .ushort => types.Type{ .int = .ushort },
                    .uint => types.Type{ .int = .uint },
                    .ulong => types.Type{ .int = .ulong },
                    .ulonglong => types.Type{ .int = .ulonglong },
                },
                .null => types.Type{ .named = .{
                    .name = "nullptr_t",
                    .comp_args = &.{},
                } },
                .string => types.Type{ .named = .{
                    .name = "const char *",
                    .comp_args = &.{},
                } },
            },
            .value_ref => |*value_ref| .{
                .named = .{
                    .name = value_ref.name,
                    .comp_args = value_ref.comp_args,
                },
            },
        },
        .un_op => |*un_op| {
            const base_type = try self.getExprType(un_op.expr);
            return switch (un_op.op[0]) {
                '&' => .{ .pointer = .{
                    .type = &(try self.allocator.dupe(types.Type, &.{base_type}))[0],
                } },
                '*' => switch (base_type) {
                    .pointer => |*ptr_type| ptr_type.type.*,
                    else => return .void,
                },
                '~', '+', '-' => .{
                    .int = promoteIntType(base_type.int),
                },
                else => return .void,
            };
        },
    }
}

fn promoteIntType(@"type": types.IntType) types.IntType {
    return switch (@"type") {
        .char, .short, .uchar, .ushort => .int,
        else => @"type",
    };
}

fn isSigned(@"type": types.IntType) bool {
    return switch (@"type") {
        .char, .short, .int, .long, .longlong => true,
        else => false,
    };
}

fn getRank(@"type": types.IntType) usize {
    return switch (@"type") {
        .char, .uchar => 1,
        .short, .ushort => 2,
        .int, .uint => 3,
        .long, .ulong => 4,
        .longlong, .ulonglong => 5,
    };
}

fn getIntType(rank: usize, is_signed: bool) types.IntType {
    return switch (rank) {
        1 => if (is_signed) .char else .uchar,
        2 => if (is_signed) .short else .ushort,
        3 => if (is_signed) .int else .uint,
        4 => if (is_signed) .long else .ulong,
        5 => if (is_signed) .longlong else .ulonglong,
        else => unreachable,
    };
}

fn synthesizeVarDefn(self: *@This(), var_defn: *const types.VarDefn, section: *Section) error{OutOfMemory}!void {
    try section.append("auto {s} = ", .{var_defn.name}, 0);
    try self.synthesizeExpr(&var_defn.value, section);
}

fn synthesizeJump(self: *@This(), comptime stmt: []const u8, index_expr: *const ?types.Expr, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!void {
    const fmt = "goto " ++ stmt ++ "${d};{s}";
    if (index_expr.*) |*index| index_blk: {
        switch (index.*) {
            .primary => |*primary| switch (primary.*) {
                .literal => |*lit| switch (lit.*) {
                    .int => |*int_lit| {
                        try section.append(fmt, .{ std.fmt.parseInt(usize, int_lit.value, 0) catch unreachable, self.newline_text }, 0);
                        break :index_blk;
                    },
                    else => {},
                },
                else => {},
            },
            else => {},
        }
        try section.append("switch (", .{}, indent);
        try self.synthesizeExpr(index, section);
        try section.append(") {{{s}", .{self.newline_text}, 0);
        for (0..scopes.num_scopes) |i| {
            try section.append("case  {d}: " ++ fmt, .{ 1 + i, i, self.newline_text }, indent + 1);
            try section.append("case -{d}: " ++ fmt, .{ 1 + i, scopes.num_scopes - (1 + i), self.newline_text }, indent + 1);
        }
        try section.append("}}{s}", .{self.newline_text}, indent);
        try section.append(stmt ++ ";{s}", .{self.newline_text}, indent);
    } else {
        try section.append(fmt, .{ scopes.num_scopes - 1, self.newline_text }, indent);
    }
}
