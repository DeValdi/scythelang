const std = @import("std");
const types = @import("../syntax/types.zig");
const util = @import("../syntax/util.zig");

const Synthesizer = @This();

allocator: std.mem.Allocator,
initial_indent: usize,
indent_text: []const u8,
newline_text: []const u8,

import_section: Section,
util_macro_section: Section,
c_macro_section: Section,
type_decl_macro_section: Section,
type_defn_macro_section: Section,
fn_decl_macro_section: Section,
fn_defn_macro_section: Section,
aliases: std.array_hash_map.String(*const types.AliasStmt) = .empty,
extern_section: Section,
type_decl_section: Section,
fn_decl_section: Section,
type_defn_section: Section,
global_var_section: Section,
fn_defn_section_0: Section,
fn_defn_section_1: Section,
lambda_section: Section,
export_section: Section,

lambda_ctr: usize = 0,
named_type_members: std.array_hash_map.String([]types.VarDecl) = .empty,
named_type_history: std.array_hash_map.String(void) = .empty,
exported_symbols: std.array_hash_map.String(void) = .empty,

uses_coroutines: bool = false,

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

const VariableScope = struct {
    locals: std.array_hash_map.String(types.Type) = .empty,
    scopes: std.ArrayList(VariableScope) = .empty,
    parent: ?*const VariableScope = null,

    fn pushScope(self: *@This(), allocator: std.mem.Allocator) error{OutOfMemory}!*@This() {
        const scope = try self.scopes.addOne(allocator);
        scope.* = .{ .parent = self };
        return scope;
    }

    fn hasSeenVar(self: *const @This(), var_name: []const u8) bool {
        if (self.locals.contains(var_name)) {
            return true;
        } else if (self.parent) |p| {
            return p.hasSeenVar(var_name);
        } else {
            return false;
        }
    }

    fn addVar(self: *@This(), allocator: std.mem.Allocator, var_name: []const u8, var_type: types.Type) error{OutOfMemory}!void {
        if (!self.hasSeenVar(var_name)) {
            try self.locals.put(allocator, var_name, var_type);
        }
    }

    fn bake(self: *const @This(), allocator: std.mem.Allocator) error{OutOfMemory}!types.Type {
        var members = std.ArrayList(types.VarDecl).empty;
        for (self.locals.keys(), self.locals.values()) |k, v| {
            try members.append(allocator, .{
                .name = try std.fmt.allocPrint(allocator, "var__{s}", .{k}),
                .type = v,
            });
        }
        var scopes = std.ArrayList(types.VarDecl).empty;
        for (self.scopes.items, 0..) |s, i| {
            const scope = try s.bake(allocator);
            if (scope.co_struct.len > 0) { // avoid empty struct due to not being ISO C
                try scopes.append(allocator, .{
                    .name = try std.fmt.allocPrint(allocator, "branch__{d}", .{i}),
                    .type = scope,
                });
            }
        }
        if (scopes.items.len > 0) { // avoid empty union due to not being ISO C
            try members.append(allocator, .{
                .name = "",
                .type = .{
                    .co_union = scopes.items,
                },
            });
        }
        return .{
            .co_struct = members.items,
        };
    }

    fn getType(self: *const @This(), var_name: []const u8) ?types.Type {
        var value = self.locals.get(var_name);
        if (value) |v| {
            return v;
        }
        for (self.scopes.items) |*s| {
            value = s.getType(var_name);
            if (value) |v| {
                return v;
            }
        }
        return .void;
    }
};

const VariablePathElem = struct {
    var_index: usize = 0,
    scope_index: usize = 0,
};
const VariablePath = std.ArrayList(VariablePathElem);

const ScopeInfo = struct {
    is_macro: bool,
    is_coroutine: bool,
    last_is_loop: bool = false,

    var_scope: *const VariableScope,
    var_path: *VariablePath,

    yield_ctr: *usize,

    fn init(allocator: std.mem.Allocator, is_macro: bool, is_coroutine: bool, var_scope: *const VariableScope) error{OutOfMemory}!ScopeInfo {
        const var_path = try allocator.create(VariablePath);
        var_path.* = .empty;
        try var_path.append(allocator, .{});

        const yield_ctr = try allocator.create(usize);
        yield_ctr.* = 1;

        return .{
            .is_macro = is_macro,
            .is_coroutine = is_coroutine,
            .var_scope = var_scope,
            .var_path = var_path,
            .yield_ctr = yield_ctr,
        };
    }

    fn pushScope(self: *const @This(), allocator: std.mem.Allocator, is_loop: bool) error{OutOfMemory}!ScopeInfo {
        const scope = try self.var_path.addOne(allocator);
        scope.* = .{};
        return .{
            .is_macro = self.is_macro,
            .is_coroutine = self.is_coroutine,
            .last_is_loop = is_loop,
            .var_scope = self.var_scope,
            .var_path = self.var_path,
            .yield_ctr = self.yield_ctr,
        };
    }

    fn popScope(self: *const @This()) void {
        _ = self.var_path.pop();
        self.var_path.items[self.var_path.items.len - 1].scope_index += 1;
    }

    fn addVar(self: *const @This()) void {
        self.var_path.items[self.var_path.items.len - 1].var_index += 1;
    }

    fn hasSeenVar(self: *const @This(), var_name: []const u8) bool {
        if (self.is_coroutine) {
            return true;
        }
        var scope = self.var_scope;
        for (self.var_path.items, 0..) |*path_elem, i| {
            for (scope.locals.keys(), 0..) |key, j| {
                if (j == path_elem.var_index) {
                    break;
                }
                if (std.mem.eql(u8, key, var_name)) {
                    return true;
                }
            }
            if (i == self.var_path.items.len - 1) {
                break;
            }
            scope = &scope.scopes.items[path_elem.scope_index];
        }
        return false;
    }

    fn getCoVarName(self: *const @This(), allocator: std.mem.Allocator, var_name: []const u8) error{OutOfMemory}![]const u8 {
        var buffer = std.ArrayList(u8).empty;
        try buffer.appendSlice(allocator, "(*co__State)");

        var scope = self.var_scope;
        for (self.var_path.items[0 .. self.var_path.items.len - 1]) |*e| {
            if (scope.locals.contains(var_name)) {
                break;
            }
            try buffer.print(allocator, ".branch__{d}", .{e.scope_index});
            scope = &scope.scopes.items[e.scope_index];
        }
        if (scope.locals.contains(var_name)) {
            try buffer.print(allocator, ".var__{s}", .{var_name});
            return buffer.items;
        } else {
            return var_name;
        }
    }

    fn getJmpLblName(self: *const @This(), allocator: std.mem.Allocator, limit: usize) error{OutOfMemory}![]const u8 {
        var scope_path_builder = std.ArrayList(u8).empty;
        for (self.var_path.items[0..limit]) |*e| {
            try scope_path_builder.print(allocator, "__{d}", .{e.scope_index});
        }
        return scope_path_builder.items;
    }
};

pub fn init(allocator: std.mem.Allocator, initial_indent: usize, indent_text: []const u8, newline_text: []const u8) error{OutOfMemory}!*Synthesizer {
    const synth = try allocator.create(Synthesizer);
    synth.* = .{
        .allocator = allocator,
        .initial_indent = initial_indent,
        .indent_text = indent_text,
        .newline_text = newline_text,

        .import_section = try Section.init(synth, "Imports"),
        .util_macro_section = try Section.init(synth, "Utility Macros"),
        .c_macro_section = try Section.init(synth, "C Macros"),
        .type_decl_macro_section = try Section.init(synth, "Type Declaration Macros"),
        .type_defn_macro_section = try Section.init(synth, "Type Definition Macros"),
        .fn_decl_macro_section = try Section.init(synth, "Function Declaration Macros"),
        .fn_defn_macro_section = try Section.init(synth, "Function Definition Macros"),
        .extern_section = try Section.init(synth, "Externs"),
        .type_decl_section = try Section.init(synth, "Type Declarations"),
        .fn_decl_section = try Section.init(synth, "Function Declarations"),
        .type_defn_section = try Section.init(synth, "Type Definitions"),
        .global_var_section = try Section.init(synth, "Global Variables"),
        .fn_defn_section_0 = try Section.init(synth, "Function Definitions 0"),
        .fn_defn_section_1 = try Section.init(synth, "Function Definitions 1"),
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
            .alias_stmt => |*value| try self.aliases.put(self.allocator, value.name.name, value),
            else => {},
        }
    }
    for (ast.items) |*item| {
        try self.synthesizeTopItem(item, 1);
    }
    try self.import_section.synthesize(writer);
    try self.util_macro_section.synthesize(writer);
    try self.c_macro_section.synthesize(writer);
    try self.type_decl_macro_section.synthesize(writer);
    try self.type_defn_macro_section.synthesize(writer);
    try self.fn_decl_macro_section.synthesize(writer);
    try self.fn_defn_macro_section.synthesize(writer);

    try self.extern_section.synthesize(writer);
    try self.type_decl_section.synthesize(writer);
    try self.fn_decl_section.synthesize(writer);
    try self.type_defn_section.synthesize(writer);
    try self.global_var_section.synthesize(writer);
    try self.fn_defn_section_0.synthesize(writer);
    try self.fn_defn_section_1.synthesize(writer);
    try self.lambda_section.synthesize(writer);
    try self.export_section.synthesize(writer);
}

fn synthesizeTopItem(self: *@This(), item: *const types.TopItem, indent: usize) error{OutOfMemory}!void {
    switch (item.*) {
        .type_defn => |*value| try self.synthesizeTypeDefn(value, indent),
        .alias_stmt => {}, // expanded at every use, see expandAlias
        .export_stmt => {},
        .fn_decl => |*value| {
            try self.extern_section.append("extern ", .{}, indent);
            try self.synthesizeFnSig(&value.sig, value.name, &self.extern_section);
            try self.extern_section.append(";{s}", .{self.newline_text}, 0);

            try self.extern_section.append("typedef ", .{}, indent);
            try self.synthesizeType(value.sig.ret_type orelse &.void, 0, &self.extern_section);
            try self.extern_section.append(" RetType__{s};{s}", .{ value.name, self.newline_text }, 0);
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
                    try self.c_macro_section.append("#define {s}__CMacro({s}) {s}{s}", .{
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
            const is_static = !value.is_extern and !self.exported_symbols.contains(value.var_decl.name);
            try section.append("", .{}, indent);
            if (is_static) {
                try section.append("static ", .{}, 0);
            }
            if (value.is_extern) {
                try section.append("extern ", .{}, 0);
            }
            try self.synthesizeType(&value.var_decl.type, 0, section);
            try section.append(" {s};{s}", .{ value.var_decl.name, self.newline_text }, 0);
        },
        .var_defn => |*value| {
            try self.global_var_section.append("", .{}, 1);
            try self.synthesizeVarDefn(value, null, &self.global_var_section);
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
                    switch (try self.getExprType(expr, null)) {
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
                try self.type_defn_section.append("{s}__{s}", .{ value.tag, member.name }, indent + 1);
                if (member.value) |*member_value| {
                    try self.type_defn_section.append(" = ", .{}, 0);
                    try self.synthesizeExpr(member_value, null, &self.type_defn_section);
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
    return try std.mem.join(self.allocator, "##__##", prepended);
}

fn synthesizeStructOrUnionDefn(self: *@This(), comptime kind: []const u8, defn: anytype, indent: usize) error{OutOfMemory}!void {
    const is_macro = defn.tag.comp_args.len > 0;
    const defn_indent: usize = if (is_macro) 1 else indent;
    const decl_section = if (is_macro) &self.type_decl_macro_section else &self.type_decl_section;
    const defn_section = if (is_macro) &self.type_defn_macro_section else &self.type_defn_section;

    const comp_args = try std.mem.join(self.allocator, ", ", defn.tag.comp_args);
    const param_name = try self.createParameterizedName(defn.tag.name, defn.tag.comp_args);

    if (is_macro) {
        try decl_section.append("#define {s}__decl({s}) ", .{ defn.tag.name, comp_args }, 1);
    } else {
        try decl_section.append("", .{}, indent);
    }
    try decl_section.append("typedef " ++ kind ++ " {s} {s};{s}", .{ param_name, param_name, self.newline_text }, 0);

    if (is_macro) {
        try defn_section.append("#define {s}__defn({s}) ", .{ defn.tag.name, comp_args }, 1);
    } else {
        try defn_section.append("", .{}, indent);
    }
    try defn_section.append("typedef " ++ kind ++ " {s} {{", .{param_name}, 0);
    if (is_macro) {
        try defn_section.append("\\", .{}, 0);
    }
    try defn_section.append("{s}", .{self.newline_text}, 0);

    for (defn.members) |*member| {
        try defn_section.append("", .{}, defn_indent + 1);
        try self.synthesizeType(&member.type, 2, defn_section);
        try defn_section.append(" {s};", .{member.name}, 0);
        if (is_macro) {
            try defn_section.append("\\", .{}, 0);
        }
        try defn_section.append("{s}", .{self.newline_text}, 0);
    }
    try defn_section.append("}} {s};{s}", .{ param_name, self.newline_text }, defn_indent);

    try self.named_type_members.put(self.allocator, defn.tag.name, defn.members);
}

fn synthesizeFnSig(self: *@This(), sig: *const types.FnSig, name: []const u8, section: *Section) error{OutOfMemory}!void {
    try self.synthesizeType(if (sig.ret_type) |ret_type| ret_type else &.void, 0, section);
    try section.append(" {s}(", .{name}, 0);
    for (sig.args, 0..) |*a, i| {
        if (i > 0) {
            try section.append(", ", .{}, 0);
        }
        try self.synthesizeType(&a.type, 0, section);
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

fn is_macro_section(self: *@This(), section: *const Section) bool {
    if (section == &self.type_decl_macro_section) return true;
    if (section == &self.type_defn_macro_section) return true;
    if (section == &self.fn_decl_macro_section) return true;
    if (section == &self.fn_defn_macro_section) return true;
    return false;
}

/// The type an alias stands for when used with the given arguments.
fn expandAlias(self: *@This(), alias: *const types.AliasStmt, args: []const types.Type) error{OutOfMemory}!*const types.Type {
    const expanded = try self.allocator.create(types.Type);
    expanded.* = try self.substituteType(&alias.type, alias.name.comp_args, args);
    return expanded;
}

/// Replaces every use of the alias parameters `params` in `@"type"` by the matching `args`.
fn substituteType(self: *@This(), @"type": *const types.Type, params: []const []const u8, args: []const types.Type) error{OutOfMemory}!types.Type {
    switch (@"type".*) {
        .named => |ref| {
            if (ref.comp_args.len == 0) {
                for (params, 0..) |param, i| {
                    if (i < args.len and std.mem.eql(u8, param, ref.name)) return args[i];
                }
            }
            return .{ .named = .{ .name = ref.name, .comp_args = try self.substituteTypes(ref.comp_args, params, args) } };
        },
        .pointer => |ptr| switch (ptr) {
            .type => |inner| return .{ .pointer = .{ .type = try self.substituteTypeBoxed(inner, params, args) } },
            .@"fn" => |context| return .{ .pointer = .{ .@"fn" = .{
                .fn_name = context.fn_name,
                .comp_args = try self.substituteTypes(context.comp_args, params, args),
            } } },
        },
        .array => |array| return .{ .array = .{
            .len = array.len,
            .type = try self.substituteTypeBoxed(array.type, params, args),
        } },
        .@"fn" => |sig| {
            const sig_args = try self.allocator.alloc(types.VarDecl, sig.args.len);
            for (sig.args, sig_args) |arg, *out| {
                out.* = .{ .name = arg.name, .type = try self.substituteType(&arg.type, params, args) };
            }
            return .{ .@"fn" = .{
                .args = sig_args,
                .variadic = sig.variadic,
                .ret_type = if (sig.ret_type) |ret| try self.substituteTypeBoxed(ret, params, args) else null,
            } };
        },
        else => return @"type".*,
    }
}

fn substituteTypeBoxed(self: *@This(), @"type": *const types.Type, params: []const []const u8, args: []const types.Type) error{OutOfMemory}!*types.Type {
    const boxed = try self.allocator.create(types.Type);
    boxed.* = try self.substituteType(@"type", params, args);
    return boxed;
}

fn substituteTypes(self: *@This(), list: []const types.Type, params: []const []const u8, args: []const types.Type) error{OutOfMemory}![]types.Type {
    const result = try self.allocator.alloc(types.Type, list.len);
    for (list, result) |*item, *out| out.* = try self.substituteType(item, params, args);
    return result;
}

fn handleNamed(self: *@This(), ref: anytype, section: *Section) error{OutOfMemory}!void {
    const snapshot = section.beginSnapshot();
    try section.append("{s}", .{ref.name}, 0);
    if (ref.comp_args.len > 0) {
        // very hacky check to see if we're in a macro definition
        const is_macro = self.is_macro_section(section);
        for (ref.comp_args) |*t| {
            // inside a macro, every `__` must be its own token next to the pasted parameters
            if (is_macro) {
                try section.append("##__##", .{}, 0);
            } else {
                try section.append("__", .{}, 0);
            }
            try self.synthesizeType(t, 0, section);
        }
        const type_name = section.endSnapshot(snapshot);
        if (!is_macro and !self.named_type_history.contains(type_name)) {
            const decl_section = if (@TypeOf(ref.*) == types.TypeRef) &self.type_decl_section else &self.fn_decl_section;
            const defn_section = if (@TypeOf(ref.*) == types.TypeRef) &self.type_defn_section else &self.fn_defn_section_0;
            try decl_section.append("{s}__decl(", .{ref.name}, 1);
            try defn_section.append("{s}__defn(", .{ref.name}, 1);
            for (ref.comp_args, 0..) |*t, i| {
                if (i > 0) {
                    try decl_section.append(", ", .{}, 0);
                    try defn_section.append(", ", .{}, 0);
                }
                try self.synthesizeType(t, 0, decl_section);
                try self.synthesizeType(t, 0, defn_section);
            }
            try decl_section.append("){s}", .{self.newline_text}, 0);
            try defn_section.append("){s}", .{self.newline_text}, 0);
            try self.named_type_history.put(self.allocator, type_name, {});
        }
    }
}

fn synthesizeType(self: *@This(), @"type": *const types.Type, indent: usize, section: *Section) error{OutOfMemory}!void {
    switch (@"type".*) {
        .int => |*int_type| try self.synthesizeInt(int_type, section),
        .float => try section.append("float", .{}, 0),
        .double => try section.append("double", .{}, 0),
        .void => try section.append("void", .{}, 0),
        .bool => try section.append("bool", .{}, 0),
        .named => |*type_ref| {
            if (self.aliases.get(type_ref.name)) |alias| {
                try self.synthesizeType(try self.expandAlias(alias, type_ref.comp_args), indent, section);
            } else {
                try self.handleNamed(type_ref, section);
            }
        },
        .pointer => |*ptr_type| {
            switch (ptr_type.*) {
                .@"fn" => |*@"fn"| {
                    try self.synthesizeType(&.{ .named = .{
                        .name = try std.fmt.allocPrint(self.allocator, "State__{s}", .{@"fn".fn_name}),
                        .comp_args = @"fn".comp_args,
                    } }, indent, section);
                },
                .type => |t| {
                    try section.append("typeof(", .{}, 0);
                    try self.synthesizeType(t, 0, section);
                    try section.append(" *)", .{}, 0);
                },
            }
        },
        .array => |*arr_type| {
            try section.append("typeof(", .{}, 0);
            try self.synthesizeType(arr_type.type, 0, section);
            try section.append("[", .{}, 0);
            try self.synthesizeExpr(arr_type.len, null, section);
            try section.append("])", .{}, 0);
        },
        .@"fn" => |*fn_sig| {
            try self.synthesizeFnSig(fn_sig, "", section);
        },
        .co_struct => |*co_struct| {
            try section.append("struct {{", .{}, 0);
            if (self.is_macro_section(section)) {
                try section.append("\\", .{}, 0);
            }
            try section.append("{s}", .{self.newline_text}, 0);
            for (co_struct.*) |*m| {
                try section.append("", .{}, indent + 1);
                try self.synthesizeType(&m.type, indent + 1, section);
                try section.append(" {s};", .{m.name}, 0);
                if (self.is_macro_section(section)) {
                    try section.append("\\", .{}, 0);
                }
                try section.append("{s}", .{self.newline_text}, 0);
            }
            try section.append("}}", .{}, indent);
        },
        .co_union => |*co_union| {
            try section.append("union {{", .{}, 0);
            if (self.is_macro_section(section)) {
                try section.append("\\", .{}, 0);
            }
            try section.append("{s}", .{self.newline_text}, 0);
            for (co_union.*) |*m| {
                try section.append("", .{}, indent + 1);
                try self.synthesizeType(&m.type, indent + 1, section);
                try section.append(" {s};", .{m.name}, 0);
                if (self.is_macro_section(section)) {
                    try section.append("\\", .{}, 0);
                }
                try section.append("{s}", .{self.newline_text}, 0);
            }
            try section.append("}}", .{}, indent);
            //if (self.is_macro_section(section)) {
            //    try section.append("\\", .{}, 0);
            //}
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

fn synthesizeExpr(self: *@This(), expr: *const types.Expr, scopes: ?ScopeInfo, section: *Section) error{OutOfMemory}!void {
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
                            try section.append("{{", .{}, 0);
                            for (arr_lit.values, 0..) |*v, i| {
                                if (i > 0) {
                                    try section.append(", ", .{}, 0);
                                }
                                try self.synthesizeExpr(v, scopes, section);
                            }
                            try section.append("}}", .{}, 0);
                        },
                        .@"struct" => |*struct_lit| {
                            try section.append("(", .{}, 0);
                            try self.synthesizeType(&.{
                                .named = struct_lit.tag,
                            }, 0, section);
                            try section.append("){{ ", .{}, 0);
                            for (struct_lit.members, 0..) |*m, i| {
                                if (i > 0) {
                                    try section.append(", ", .{}, 0);
                                }
                                try section.append(".{s} = ", .{m.name}, 0);
                                try self.synthesizeExpr(&m.value, scopes, section);
                            }
                            try section.append(" }}", .{}, 0);
                        },
                        .@"union" => |union_lit| {
                            try section.append("(", .{}, 0);
                            try self.synthesizeType(&.{
                                .named = union_lit.tag,
                            }, 0, section);
                            try section.append("){{ .{s} = ", .{union_lit.member}, 0);
                            try self.synthesizeExpr(union_lit.value, scopes, section);
                            try section.append(" }}", .{}, 0);
                        },
                        .@"enum" => |enum_lit| {
                            try section.append("{s}__{s}", .{ enum_lit.namespace, enum_lit.value }, 0);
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
                    var name = ref.name;
                    if (scopes) |s| {
                        if (s.is_coroutine) {
                            name = try s.getCoVarName(self.allocator, name);
                        }
                    }
                    try self.handleNamed(&types.ValueRef{
                        .name = name,
                        .comp_args = ref.comp_args,
                    }, section);
                },
                .expr => |inner| {
                    try section.append("(", .{}, 0);
                    try self.synthesizeExpr(inner, scopes, section);
                    try section.append(")", .{}, 0);
                },
                .lambda => |*lambda| {
                    const fn_name = try std.fmt.allocPrint(self.allocator, "Lambda__{d}", .{self.lambda_ctr});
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
            var op = un_op.op;
            if (std.mem.eql(u8, op, "not")) {
                op = "!";
            }
            try section.append("{s}", .{op}, 0);
            try self.synthesizeExpr(un_op.expr, scopes, section);
        },
        .bin_op => |*bin_op| {
            var op = bin_op.op;
            if (std.mem.eql(u8, op, "and")) {
                op = "&&";
            } else if (std.mem.eql(u8, op, "or")) {
                op = "||";
            }
            try self.synthesizeExpr(bin_op.expr0, scopes, section);
            try section.append(" {s} ", .{op}, 0);
            try self.synthesizeExpr(bin_op.expr1, scopes, section);
        },
        .cast => |*cast| {
            try section.append("(", .{}, 0);
            try self.synthesizeType(&cast.type, 0, section);
            try section.append(")(", .{}, 0);
            try self.synthesizeExpr(cast.expr, scopes, section);
            try section.append(")", .{}, 0);
        },
        .member => |*member| {
            try self.synthesizeExpr(member.base, scopes, section);
            try section.append(".{s}", .{member.name}, 0);
        },
        .index => |*index| {
            try self.synthesizeExpr(index.base, scopes, section);
            try section.append("[", .{}, 0);
            try self.synthesizeExpr(index.offset, scopes, section);
            try section.append("]", .{}, 0);
        },
        .fn_call => |*fn_call| {
            try self.synthesizeExpr(fn_call.callee, scopes, section);
            try section.append("(", .{}, 0);
            for (fn_call.dynm_args, 0..) |*a, i| {
                if (i > 0) {
                    try section.append(", ", .{}, 0);
                }
                try self.synthesizeExpr(a, scopes, section);
            }
            try section.append(")", .{}, 0);
        },
    }
}

fn synthesizeFnDefn(self: *@This(), fn_defn: *const types.FnDefn, is_lambda: bool) error{OutOfMemory}!void {
    const is_coroutine = self.isCoroutine(&fn_defn.scope);

    const is_macro = fn_defn.comp_args.len > 0;
    const decl_section = if (is_macro) &self.fn_decl_macro_section else &self.fn_decl_section;
    const defn_section = if (is_macro) &self.fn_defn_macro_section else if (is_lambda) &self.lambda_section else &self.fn_defn_section_1;

    const comp_args = try std.mem.join(self.allocator, ", ", fn_defn.comp_args);
    const param_name = try self.createParameterizedName(fn_defn.name, fn_defn.comp_args);
    const is_static = !self.exported_symbols.contains(param_name);

    var var_scope = VariableScope{};
    var scopes = try ScopeInfo.init(
        self.allocator,
        is_macro,
        is_coroutine,
        &var_scope,
    );

    // if (!is_coroutine) {
    for (fn_defn.sig.args) |*arg| {
        try var_scope.addVar(self.allocator, arg.name, arg.type);
        scopes.addVar();
    }
    // }

    try self.collectVariables(&fn_defn.scope, &var_scope);

    // correct by function parameters
    if (is_coroutine) {
        for (fn_defn.sig.args) |_| {
            var_scope.locals.orderedRemoveAt(0);
            scopes.var_path.items[0].var_index -= 1;
        }
    }

    var sig = fn_defn.sig;
    if (is_coroutine) {
        const state_type = try var_scope.bake(self.allocator);
        var prepended = std.ArrayList(types.VarDecl).empty;
        try prepended.append(self.allocator, .{
            .name = "line",
            .type = .{ .int = .int },
        });
        try prepended.appendSlice(self.allocator, state_type.co_struct);
        // util.dump(state_type);

        const raw_state_name = try std.fmt.allocPrint(self.allocator, "State__{s}", .{fn_defn.name});
        const gen_state_name = try self.createParameterizedName(
            raw_state_name,
            fn_defn.comp_args,
        );
        try self.synthesizeTypeDefn(&.{ .@"struct" = types.StructDefn{
            .tag = .{
                .name = raw_state_name,
                .comp_args = fn_defn.comp_args,
            },
            .members = prepended.items,
        } }, 1);

        if (!self.uses_coroutines) {
            try self.util_macro_section.append("#define co__Begin switch((*co__State).line) {{ case 0:;{s}", .{self.newline_text}, 1);
            try self.util_macro_section.append("#define co__Finish }}{s}", .{self.newline_text}, 1);
            try self.util_macro_section.append("#define co__Return(i, v) do {{ (*co__State).line = i; return v; case i:; }} while (0){s}", .{self.newline_text}, 1);
            self.uses_coroutines = true;
        }

        var extended_args = std.ArrayList(types.VarDecl).empty;
        var inner = types.Type{
            .named = .{
                .name = gen_state_name,
                .comp_args = &.{},
            },
        };
        try extended_args.append(self.allocator, .{
            .name = "co__State",
            .type = .{
                .pointer = .{
                    .type = &inner,
                },
            },
        });
        try extended_args.appendSlice(self.allocator, sig.args);
        sig.args = extended_args.items;
    }

    if (is_macro) {
        try decl_section.append("#define {s}__decl({s}) ", .{ fn_defn.name, comp_args }, 1);
    } else {
        try decl_section.append("", .{}, 1);
    }
    if (is_static) {
        try decl_section.append("static ", .{}, 0);
    }
    try self.synthesizeFnSig(&sig, param_name, decl_section);
    try decl_section.append(";", .{}, 0);
    if (is_macro) {
        try decl_section.append("\\", .{}, 0);
    }
    try decl_section.append("{s}", .{self.newline_text}, 0);

    try decl_section.append("typedef ", .{}, 1);
    try self.synthesizeType(fn_defn.sig.ret_type orelse &.void, 0, decl_section);
    try decl_section.append(" RetType__{s};{s}", .{ param_name, self.newline_text }, 0);

    if (is_macro) {
        try defn_section.append("#define {s}__defn({s}) ", .{ fn_defn.name, comp_args }, 1);
    } else {
        try defn_section.append("", .{}, 1);
    }
    if (is_static) {
        try defn_section.append("static ", .{}, 0);
    }
    try self.synthesizeFnSig(&sig, param_name, defn_section);
    try defn_section.append(" {{", .{}, 0);
    if (is_coroutine) {
        try defn_section.append(" co__Begin", .{}, 0);
    }
    if (is_macro) {
        try defn_section.append("\\", .{}, 0);
    }
    try defn_section.append("{s}", .{self.newline_text}, 0);

    try self.synthesizeLbl("continue", false, scopes, 2, defn_section);
    try defn_section.append("", .{}, 2);
    if (is_macro) {
        try defn_section.append("\\", .{}, 0);
    }
    try defn_section.append("{s}", .{self.newline_text}, 0);

    try self.synthesizeScope(
        &fn_defn.scope,
        scopes,
        2,
        defn_section,
    );

    try defn_section.append("", .{}, 2);
    if (is_macro) {
        try defn_section.append("\\", .{}, 0);
    }
    try defn_section.append("{s}", .{self.newline_text}, 0);
    try self.synthesizeLbl("break", false, scopes, 2, defn_section);

    try defn_section.append("", .{}, 1);
    if (is_coroutine) {
        try defn_section.append("co__Finish ", .{}, 0);
    }
    try defn_section.append("}}{s}", .{self.newline_text}, 0);
}

fn synthesizeLbl(self: *@This(), comptime lbl: []const u8, is_if: bool, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!void {
    const scopePath = try scopes.getJmpLblName(self.allocator, scopes.var_path.items.len - 1);
    try section.append(lbl ++ "__scope{s}:;", .{scopePath}, indent);
    if (!is_if) {
        if (scopes.is_macro) {
            try section.append("\\", .{}, 0);
        }
        try section.append("{s}", .{self.newline_text}, 0);
    }
}

fn synthesizeScope(self: *@This(), scope: *const types.Scope, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!void {
    for (scope.stmts) |*stmt| {
        try section.append("", .{}, indent);
        if (try self.synthesizeStmt(stmt, scopes, indent, section)) {
            try section.append(";", .{}, 0);
        }
        if (scopes.is_macro) {
            try section.append("\\", .{}, 0);
        }
        try section.append("{s}", .{self.newline_text}, 0);
    }
}

fn synthesizeStmt(self: *@This(), stmt: *const types.Stmt, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!bool {
    switch (stmt.*) {
        .assign_stmt => |*assign_stmt| {
            switch (assign_stmt.target) {
                .primary => |*primary| {
                    switch (primary.*) {
                        .value_ref => |*value_ref| {
                            if (!scopes.hasSeenVar(value_ref.name)) {
                                if (try self.arrayLiteralType(&assign_stmt.value, scopes)) |array_type| {
                                    try self.synthesizeType(array_type, 0, section);
                                    try section.append(" ", .{}, 0);
                                } else {
                                    try section.append("auto ", .{}, 0);
                                }
                                scopes.addVar();
                            }
                        },
                        else => {},
                    }
                },
                else => {},
            }
            try self.synthesizeExpr(&assign_stmt.target, scopes, section);
            try section.append(" = ", .{}, 0);
            try self.synthesizeExpr(&assign_stmt.value, scopes, section);
            return true;
        },
        .block_stmt => |*block_stmt| {
            try section.append("{{", .{}, indent);
            if (scopes.is_macro) {
                try section.append("\\", .{}, 0);
            }
            try section.append("{s}", .{self.newline_text}, indent);
            const new_scopes = try scopes.pushScope(self.allocator, false);
            try self.synthesizeLbl("continue", false, new_scopes, indent + 1, section);
            try self.synthesizeScope(&block_stmt.scope, new_scopes, indent + 1, section);
            try self.synthesizeLbl("break", false, new_scopes, indent + 1, section);
            scopes.popScope();
            try section.append("}}{s}", .{self.newline_text}, indent);
        },
        .break_stmt => |*break_stmt| {
            return try self.synthesizeJump("break", &break_stmt.index, scopes, indent, section);
        },
        .continue_stmt => |*continue_stmt| {
            return try self.synthesizeJump("continue", &continue_stmt.index, scopes, indent, section);
        },
        .fn_call => |*fn_call| {
            try self.synthesizeExpr(fn_call.callee, scopes, section);
            try section.append("(", .{}, 0);
            for (fn_call.dynm_args, 0..) |*a, i| {
                if (i > 0) {
                    try section.append(", ", .{}, 0);
                }
                try self.synthesizeExpr(a, scopes, section);
            }
            try section.append(")", .{}, 0);
            return true;
        },
        .for_stmt => |*for_stmt| {
            try section.append("for (", .{}, 0);
            const new_scopes = try scopes.pushScope(self.allocator, true);
            if (for_stmt.var_defn) |*var_defn| {
                try self.synthesizeVarDefn(var_defn, scopes, section);
            }
            try section.append("; ", .{}, 0);
            try self.synthesizeExpr(&for_stmt.expr, scopes, section);
            try section.append("; ", .{}, 0);
            if (for_stmt.stmt) |_stmt| {
                _ = try self.synthesizeStmt(_stmt, scopes, indent + 1, section);
            }
            try section.append(") {{", .{}, 0);
            if (scopes.is_macro) {
                try section.append("\\", .{}, 0);
            }
            try section.append("{s}", .{self.newline_text}, 0);

            try self.synthesizeScope(&for_stmt.scope, new_scopes, indent + 1, section);
            try self.synthesizeLbl("continue", false, new_scopes, indent + 1, section);

            try section.append("}}", .{}, indent);
            if (scopes.is_macro) {
                try section.append("\\", .{}, 0);
            }
            try section.append("{s}", .{self.newline_text}, 0);

            try self.synthesizeLbl("break", false, scopes, indent, section);
            try section.append("", .{}, indent);

            scopes.popScope();
        },
        .if_stmt => |*if_stmt| {
            try section.append("{{ ", .{}, 0);
            const new_scopes = try scopes.pushScope(self.allocator, false);
            try self.synthesizeLbl("continue", true, new_scopes, 0, section);

            if (if_stmt.@"if".var_defn) |*if_defn| {
                try self.synthesizeVarDefn(if_defn, new_scopes, section);
                try section.append("; ", .{}, 0);
            }

            try section.append("if (", .{}, 0);
            try self.synthesizeExpr(&if_stmt.@"if".expr, scopes, section);
            try section.append(") {{", .{}, 0);
            if (scopes.is_macro) {
                try section.append("\\", .{}, 0);
            }
            try section.append("{s}", .{self.newline_text}, 0);
            const if_scopes = try new_scopes.pushScope(self.allocator, false);

            try self.synthesizeLbl("continue", false, new_scopes, indent + 1, section);
            try self.synthesizeScope(&if_stmt.@"if".scope, if_scopes, indent + 1, section);
            try self.synthesizeLbl("break", false, new_scopes, indent + 1, section);

            new_scopes.popScope();
            try section.append("}} ", .{}, indent);

            if (if_stmt.elif.len > 0 or if_stmt.@"else" != null) {
                try section.append("else {{", .{}, 0);
                if (scopes.is_macro) {
                    try section.append("\\", .{}, 0);
                }
                try section.append("{s}", .{self.newline_text}, 0);
                const else_scopes = try new_scopes.pushScope(self.allocator, false);

                try self.synthesizeLbl("continue", false, else_scopes, indent + 1, section);
                if (if_stmt.elif.len > 0) {
                    try section.append("", .{}, indent + 1);
                    _ = try self.synthesizeStmt(&.{
                        .if_stmt = .{
                            .@"if" = if_stmt.elif[0],
                            .elif = if_stmt.elif[1..],
                            .@"else" = if_stmt.@"else",
                        },
                    }, else_scopes, indent + 1, section);
                    if (scopes.is_macro) {
                        try section.append("\\", .{}, 0);
                    }
                    try section.append("{s}", .{self.newline_text}, 0);
                } else {
                    if (if_stmt.@"else".?.var_defn) |*else_defn| {
                        try section.append("", .{}, indent + 1);
                        try self.synthesizeVarDefn(else_defn, else_scopes, section);
                        try section.append(";", .{}, 0);
                        if (scopes.is_macro) {
                            try section.append("\\", .{}, 0);
                        }
                        try section.append("{s}", .{self.newline_text}, 0);
                    }
                    try self.synthesizeScope(&if_stmt.@"else".?.scope, else_scopes, indent + 1, section);
                }
                try self.synthesizeLbl("break", false, scopes, indent + 1, section);

                new_scopes.popScope();
                try section.append("}} ", .{}, indent);
            }

            try self.synthesizeLbl("break", true, new_scopes, 0, section);
            scopes.popScope();
            try section.append(" }}", .{}, 0);
        },
        .return_stmt => |*ret_stmt| {
            try section.append("return", .{}, 0);
            if (ret_stmt.value) |*ret_expr| {
                try section.append(" ", .{}, 0);
                try self.synthesizeExpr(ret_expr, scopes, section);
            }
            return true;
        },
        .var_decl => |*var_decl| {
            if (scopes.is_coroutine) {
                try section.append("/* skipped declaration of {s} */", .{var_decl.name}, 0);
                return false;
            } else {
                try self.synthesizeType(&var_decl.type, 0, section);
                try section.append(" {s}", .{var_decl.name}, 0);
                scopes.addVar();
                return true;
            }
        },
        .yield_stmt => |*yield_stmt| {
            try section.append("co__Return({d},", .{scopes.yield_ctr.*}, 0);
            scopes.yield_ctr.* += 1;
            if (yield_stmt.value) |*v| {
                try section.append(" (", .{}, 0);
                try self.synthesizeExpr(v, scopes, section);
                try section.append(")", .{}, 0);
            }
            try section.append(")", .{}, 0);
            return true;
        },
        .coinit_stmt => |*coinit_stmt| {
            var state = coinit_stmt.state;
            return try self.synthesizeStmt(&.{
                .assign_stmt = .{
                    .target = .{
                        .member = .{
                            .base = &state,
                            .name = "line",
                        },
                    },
                    .value = .{
                        .primary = .{
                            .literal = .{
                                .int = .{
                                    .type = .int,
                                    .value = "0",
                                },
                            },
                        },
                    },
                },
            }, scopes, indent, section);
        },
    }
    return false;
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

fn collectVariablesStmt(self: *@This(), stmt: *const types.Stmt, var_scope: *VariableScope) error{OutOfMemory}!void {
    switch (stmt.*) {
        .assign_stmt => |*assign_stmt| switch (assign_stmt.target) {
            .primary => |*primary| switch (primary.*) {
                .value_ref => |*value_ref| {
                    try var_scope.addVar(self.allocator, value_ref.name, try self.getExprType(&assign_stmt.value, var_scope));
                },
                else => {},
            },
            else => {},
        },
        .block_stmt => |*block_stmt| {
            try self.collectVariables(&block_stmt.scope, try var_scope.pushScope(self.allocator));
        },
        .for_stmt => |*for_stmt| {
            const new_var_scope = try var_scope.pushScope(self.allocator);
            if (for_stmt.var_defn) |*var_defn| {
                try new_var_scope.addVar(self.allocator, var_defn.name, try self.getExprType(&var_defn.value, var_scope));
            }
            try self.collectVariables(&for_stmt.scope, new_var_scope);
        },
        .if_stmt => |*if_stmt| {
            const new_var_scope = try var_scope.pushScope(self.allocator);

            if (if_stmt.@"if".var_defn) |*if_defn| {
                try new_var_scope.addVar(self.allocator, if_defn.name, try self.getExprType(&if_defn.value, new_var_scope));
            }
            const if_var_scope = try new_var_scope.pushScope(self.allocator);
            try self.collectVariables(&if_stmt.@"if".scope, if_var_scope);

            if (if_stmt.elif.len > 0 or if_stmt.@"else" != null) {
                const else_var_scope = try new_var_scope.pushScope(self.allocator);
                if (if_stmt.elif.len > 0) {
                    try self.collectVariablesStmt(&.{
                        .if_stmt = .{
                            .@"if" = if_stmt.elif[0],
                            .elif = if_stmt.elif[1..],
                            .@"else" = if_stmt.@"else",
                        },
                    }, else_var_scope);
                } else {
                    if (if_stmt.@"else".?.var_defn) |*else_defn| {
                        try else_var_scope.addVar(self.allocator, else_defn.name, try self.getExprType(&else_defn.value, new_var_scope));
                    }
                    try self.collectVariables(&if_stmt.@"else".?.scope, else_var_scope);
                }
            }
        },
        .var_decl => |*var_decl| {
            try var_scope.addVar(self.allocator, var_decl.name, var_decl.type);
        },
        else => {},
    }
}

fn collectVariables(self: *@This(), scope: *const types.Scope, var_scope: *VariableScope) error{OutOfMemory}!void {
    for (scope.stmts) |*stmt| {
        try self.collectVariablesStmt(stmt, var_scope);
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

fn getExprType(self: *@This(), expr: *const types.Expr, var_scope: ?*const VariableScope) error{OutOfMemory}!types.Type {
    switch (expr.*) {
        .bin_op => |*bin_op| {
            const base_type_0 = try self.getExprType(bin_op.expr0, var_scope);
            const base_type_1 = try self.getExprType(bin_op.expr1, var_scope);
            if (base_type_0 == .double or base_type_1 == .double) {
                return .double;
            }
            if (base_type_0 == .float or base_type_1 == .float) {
                return .float;
            }
            return switch (base_type_0) {
                .int => |*int_type_0| switch (base_type_1) {
                    .int => |*int_type_1| .{ .int = matchIntTypes(int_type_0.*, int_type_1.*) },
                    else => .void,
                },
                .bool => switch (base_type_1) {
                    .bool => .bool,
                    else => .void,
                },
                else => .void,
            };
        },
        .cast => |*cast| return cast.type,
        .index => |*index| {
            const base_type = try self.getExprType(index.base, var_scope);
            switch (base_type) {
                .array => |*arr_type| return arr_type.type.*,
                .pointer => |*ptr_type| return ptr_type.type.*,
                else => return .void,
            }
        },
        .member => |*member| {
            const base_type = try self.getExprType(member.base, var_scope);
            switch (base_type) {
                .named => |*type_ref| {
                    if (self.named_type_members.get(type_ref.name)) |members| {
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
            return switch (try self.getExprType(fn_call.callee, var_scope)) {
                .named => |*value_ref| .{ .named = .{
                    .name = try std.fmt.allocPrint(self.allocator, "RetType__{s}", .{value_ref.name}),
                    .comp_args = value_ref.comp_args,
                } }, // callee is a named function, use recorded return type
                .@"fn" => |*fn_sig| (fn_sig.ret_type orelse &types.Type{ .void = {} }).*, // callee is a lambda function, deduce from signature
                else => .void, // unknown how to handle
            };
        },
        .primary => |*primary| return switch (primary.*) {
            .expr => |inner| self.getExprType(inner, var_scope),
            .lambda => |*lambda| types.Type{
                .pointer = .{
                    .type = &(try self.allocator.dupe(types.Type, &.{
                        .{ .@"fn" = lambda.sig },
                    }))[0],
                },
            },
            .literal => |*lit| switch (lit.*) {
                .@"enum" => |*enum_lit| types.Type{ .named = .{
                    .name = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ enum_lit.namespace, enum_lit.value }),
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
                        .type = &(try self.allocator.dupe(types.Type, &.{try self.getExprType(&array_lit.values[0], null)}))[0],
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
            .value_ref => |value_ref| {
                if (var_scope) |vs| {
                    if (vs.getType(value_ref.name)) |t| {
                        return t;
                    }
                }
                return .void;
            },
        },
        .un_op => |*un_op| {
            const base_type = try self.getExprType(un_op.expr, var_scope);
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

/// The array type of a variable that is defined by an array literal, if it is known.
/// (C23 `auto` cannot deduce a type from a brace list, so the type must be spelled out.)
fn arrayLiteralType(self: *@This(), value: *const types.Expr, scopes: ?ScopeInfo) error{OutOfMemory}!?*const types.Type {
    switch (value.*) {
        .primary => |*primary| switch (primary.*) {
            .literal => |*literal| switch (literal.*) {
                .array => {},
                else => return null,
            },
            else => return null,
        },
        else => return null,
    }
    const array_type = try self.allocator.create(types.Type);
    array_type.* = try self.getExprType(value, if (scopes) |s| s.var_scope else null);
    switch (array_type.*) {
        .array => |*array| if (array.type.* != .void) return array_type,
        else => {},
    }
    return null;
}

fn synthesizeVarDefn(self: *@This(), var_defn: *const types.VarDefn, scopes: ?ScopeInfo, section: *Section) error{OutOfMemory}!void {
    if (scopes == null or !scopes.?.hasSeenVar(var_defn.name)) {
        if (try self.arrayLiteralType(&var_defn.value, scopes)) |array_type| {
            try self.synthesizeType(array_type, 0, section);
            try section.append(" ", .{}, 0);
        } else {
            try section.append("auto ", .{}, 0);
        }
        if (scopes) |s| {
            s.addVar();
        }
    }
    var name = var_defn.name;
    if (scopes) |s| {
        if (s.is_coroutine) {
            name = try s.getCoVarName(self.allocator, name);
        }
    }
    try section.append("{s} = ", .{name}, 0);
    try self.synthesizeExpr(&var_defn.value, scopes, section);
}

fn synthesizeJump(self: *@This(), comptime kind: []const u8, index_expr: *const ?types.Expr, scopes: ScopeInfo, indent: usize, section: *Section) error{OutOfMemory}!bool {
    const goto_fmt = "goto " ++ kind ++ "__scope{s}";
    const num_scopes = scopes.var_path.items.len;
    if (index_expr.*) |*index| {
        try section.append("switch (", .{}, 0);
        try self.synthesizeExpr(index, scopes, section);
        try section.append(") {{{s}", .{self.newline_text}, 0);
        for (1..num_scopes + 1) |i| {
            try section.append("case  {d}: " ++ goto_fmt ++ ";{s}", .{ i, try scopes.getJmpLblName(self.allocator, i - 1), self.newline_text }, indent + 1);
            try section.append("case -{d}: " ++ goto_fmt ++ ";{s}", .{ i, try scopes.getJmpLblName(self.allocator, num_scopes - i), self.newline_text }, indent + 1);
        }
        try section.append("}}", .{}, indent);
        return false;
    } else {
        if (scopes.last_is_loop) {
            try section.append(kind, .{}, 0);
        } else {
            try section.append(goto_fmt, .{try scopes.getJmpLblName(self.allocator, num_scopes - 1)}, 0);
        }
        return true;
    }
}
