const std = @import("std");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");

pub const Parser = struct {
    allocator: std.mem.Allocator,
    file: []const u8,
    source: []const u8,
    tokens: std.ArrayList(lexer.Token),
    pos: usize = 0,
    diags: *diag.DiagList,
    had_error: bool = false,
    for_counter: usize = 0,

    pub fn init(allocator: std.mem.Allocator, file: []const u8, source: []const u8, diags: *diag.DiagList) !Parser {
        var lex = lexer.Lexer.init(file, source);
        var tokens = std.ArrayList(lexer.Token).init(allocator);
        while (true) {
            const tok = lex.next();
            try tokens.append(tok);
            if (tok.kind == .eof) break;
        }
        return .{
            .allocator = allocator,
            .file = file,
            .source = source,
            .tokens = tokens,
            .diags = diags,
        };
    }

    fn peek(self: *const Parser) lexer.Token {
        if (self.pos >= self.tokens.items.len) return self.tokens.items[self.tokens.items.len - 1];
        return self.tokens.items[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) lexer.Token {
        const i = self.pos + offset;
        if (i >= self.tokens.items.len) return self.tokens.items[self.tokens.items.len - 1];
        return self.tokens.items[i];
    }

    fn prev(self: *const Parser) lexer.Token {
        if (self.pos == 0) return self.tokens.items[0];
        return self.tokens.items[self.pos - 1];
    }

    fn advance(self: *Parser) lexer.Token {
        const tok = self.peek();
        if (self.pos < self.tokens.items.len - 1) self.pos += 1;
        return tok;
    }

    fn check(self: *const Parser, kind: lexer.TokenKind) bool {
        return self.peek().kind == kind;
    }

    fn match(self: *Parser, kind: lexer.TokenKind) bool {
        if (self.check(kind)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn report(self: *Parser, decl_id: []const u8, code: []const u8, tok: lexer.Token, msg: []const u8) !void {
        self.had_error = true;
        const line = diag.extractLine(self.source, tok.span.start_line);
        try self.diags.add(decl_id, code, tok.span, msg, &.{}, line);
    }

    fn expect(self: *Parser, decl_id: []const u8, kind: lexer.TokenKind, msg: []const u8) !lexer.Token {
        if (self.check(kind)) return self.advance();
        const tok = self.peek();
        try self.report(decl_id, "E_SYNTAX", tok, msg);
        return error.ParseError;
    }

    fn makeDeclSpan(self: *const Parser, start_tok: lexer.Token, end_tok: lexer.Token) diag.Span {
        return .{
            .file = self.file,
            .start_line = start_tok.span.start_line,
            .start_col = start_tok.span.start_col,
            .end_line = end_tok.span.end_line,
            .end_col = end_tok.span.end_col,
            .byte_start = start_tok.span.byte_start,
            .byte_end = end_tok.span.byte_end,
        };
    }

    fn collectDocComments(self: *Parser) !?[]const u8 {
        if (!self.check(.doc_comment)) return null;
        var buf = std.ArrayList(u8).init(self.allocator);
        while (self.check(.doc_comment)) {
            const dt = self.advance();
            const text = if (std.mem.startsWith(u8, dt.lexeme, "///"))
                std.mem.trim(u8, dt.lexeme[3..], " \t\r")
            else
                dt.lexeme;
            if (buf.items.len > 0) try buf.append('\n');
            try buf.appendSlice(text);
        }
        return try buf.toOwnedSlice();
    }

    pub fn parseModule(self: *Parser) !ast.Module {
        var imports = std.ArrayList(ast.ImportDecl).init(self.allocator);
        var decls = std.ArrayList(ast.TopDecl).init(self.allocator);
        while (!self.check(.eof)) {
            const doc = try self.collectDocComments();
            if (self.check(.eof)) break;

            if (self.check(.kw_const) and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .eq and self.peekAt(3).kind == .kw_import_builtin) {
                const c_tok = self.advance(); // const
                const alias_tok = self.advance(); // alias
                _ = self.advance(); // =
                _ = self.advance(); // @import
                _ = try self.expect("<import>", .lparen, "expected '(' after @import");
                const path_tok = try self.expect("<import>", .string_lit, "expected string path in @import");
                _ = try self.expect("<import>", .rparen, "expected ')' after @import path");
                _ = try self.expect("<import>", .semicolon, "expected ';' after @import");
                const raw_p = path_tok.lexeme;
                const clean_p = if (raw_p.len >= 2 and raw_p[0] == '"' and raw_p[raw_p.len - 1] == '"')
                    raw_p[1 .. raw_p.len - 1]
                else
                    raw_p;
                try imports.append(.{ .alias = alias_tok.lexeme, .path = clean_p, .span = c_tok.span });
                continue;
            }
            if (self.check(.kw_import) or (self.check(.kw_pub) and self.peekAt(1).kind == .kw_import)) {
                _ = self.match(.kw_pub);
                const imp_tok = self.advance(); // import
                const alias_tok = try self.expect("<import>", .ident, "expected import alias");
                _ = try self.expect("<import>", .eq, "expected '=' in import declaration");
                const path_tok = try self.expect("<import>", .string_lit, "expected string literal path in import");
                _ = try self.expect("<import>", .semicolon, "expected ';' after import");
                const raw_p = path_tok.lexeme;
                const clean_p = if (raw_p.len >= 2 and raw_p[0] == '"' and raw_p[raw_p.len - 1] == '"')
                    raw_p[1 .. raw_p.len - 1]
                else
                    raw_p;
                try imports.append(.{ .alias = alias_tok.lexeme, .path = clean_p, .span = imp_tok.span });
                continue;
            }
            const decl = self.parseTopDecl(doc) catch {
                self.syncTopDecl();
                continue;
            };
            try decls.append(decl);
        }
        return .{
            .file = self.file,
            .source = self.source,
            .imports = try imports.toOwnedSlice(),
            .decls = try decls.toOwnedSlice(),
        };
    }

    fn syncTopDecl(self: *Parser) void {
        while (!self.check(.eof)) {
            const k = self.peek().kind;
            if (k == .kw_spec or k == .kw_impl or k == .kw_extern or k == .kw_packed or k == .kw_struct or k == .kw_union or k == .kw_enum or
                k == .kw_interface or k == .kw_error or k == .kw_const or
                k == .kw_var or k == .kw_pub or k == .kw_unsafe or k == .kw_import or k == .kw_test or k == .kw_bench or k == .doc_comment)
            {
                return;
            }
            _ = self.advance();
        }
    }

    fn parseTopDecl(self: *Parser, doc: ?[]const u8) !ast.TopDecl {
        const start_tok = self.peek();
        const is_pub = self.match(.kw_pub);

        if (self.match(.kw_spec)) {
            return .{ .spec_fn = try self.parseFnDecl(true, is_pub, start_tok, doc) };
        }
        if (self.match(.kw_impl)) {
            return .{ .impl_fn = try self.parseFnDecl(false, is_pub, start_tok, doc) };
        }
        if (self.match(.kw_extern)) {
            if (self.match(.kw_struct)) {
                var sd = try self.parseStructDecl(is_pub, start_tok, doc);
                sd.layout_kind = .extern_c;
                return .{ .struct_decl = sd };
            }
            if (self.match(.kw_union)) {
                var sd = try self.parseStructDecl(is_pub, start_tok, doc);
                sd.layout_kind = .extern_union;
                return .{ .struct_decl = sd };
            }
            _ = self.match(.string_lit); // optional ABI string e.g. extern "c" fn
            return .{ .extern_fn = try self.parseFnDecl(true, is_pub, start_tok, doc) };
        }
        if (self.match(.kw_packed)) {
            _ = try self.expect("<struct>", .kw_struct, "expected 'struct' after 'packed'");
            var backing: ?*ast.TypeExpr = null;
            if (self.match(.lparen)) {
                backing = try self.parseTypeExpr("<packed>");
                _ = try self.expect("<packed>", .rparen, "expected ')' after packed struct backing type");
            }
            var sd = try self.parseStructDecl(is_pub, start_tok, doc);
            sd.layout_kind = .packed_bits;
            sd.packed_backing = backing;
            return .{ .struct_decl = sd };
        }
        if (self.match(.kw_linear)) {
            _ = try self.expect("<struct>", .kw_struct, "expected 'struct' after 'linear'");
            var sd = try self.parseStructDecl(is_pub, start_tok, doc);
            sd.is_linear = true;
            return .{ .struct_decl = sd };
        }
        if (self.match(.kw_project)) {
            var fd = try self.parseFnDecl(false, is_pub, start_tok, doc);
            fd.is_project = true;
            return .{ .impl_fn = fd };
        }
        if (self.match(.kw_struct)) {
            return .{ .struct_decl = try self.parseStructDecl(is_pub, start_tok, doc) };
        }
        if (self.match(.kw_interface)) {
            return .{ .interface_decl = try self.parseInterfaceDecl(start_tok, doc) };
        }
        if (self.match(.kw_enum)) {
            return .{ .enum_decl = try self.parseEnumDecl(is_pub, start_tok, doc) };
        }
        if (self.match(.kw_error)) {
            return .{ .error_set_decl = try self.parseErrorSetDecl(is_pub, start_tok, doc) };
        }
        if (self.match(.kw_const)) {
            return .{ .const_decl = try self.parseConstDecl(is_pub) };
        }
        if (self.match(.kw_test)) {
            return .{ .test_decl = try self.parseTestDecl(start_tok) };
        }
        if (self.match(.kw_bench)) {
            return .{ .bench_decl = try self.parseTestDecl(start_tok) };
        }
        if (self.check(.kw_unsafe) and self.peekAt(1).kind == .kw_var) {
            _ = self.advance(); // unsafe
            _ = self.advance(); // var
            return .{ .global_var = try self.parseGlobalVarDecl(true, is_pub) };
        }
        if (self.match(.kw_var)) {
            return .{ .global_var = try self.parseGlobalVarDecl(false, is_pub) };
        }

        const tok = self.peek();
        try self.report("<module>", "E_SYNTAX", tok, "expected top-level declaration (`spec fn`, `impl fn`, `struct`, `interface`, `const`, `test`, or `unsafe var`)");
        return error.ParseError;
    }

    fn parseTestDecl(self: *Parser, start_tok: lexer.Token) !ast.TestDecl {
        const name_tok = try self.expect("<test>", .string_lit, "expected string name after `test`");
        const clean_name = if (name_tok.lexeme.len >= 2 and name_tok.lexeme[0] == '"' and name_tok.lexeme[name_tok.lexeme.len - 1] == '"')
            name_tok.lexeme[1 .. name_tok.lexeme.len - 1]
        else
            name_tok.lexeme;
        var caps = std.ArrayList([]const u8).init(self.allocator);
        if (self.match(.kw_caps)) {
            _ = try self.expect(clean_name, .lparen, "expected '(' after `caps`");
            if (!self.check(.rparen)) {
                while (true) {
                    const ctok = try self.expect(clean_name, .ident, "expected capability name");
                    var cname = ctok.lexeme;
                    if (self.match(.dot)) {
                        const sub = try self.expect(clean_name, .ident, "expected sub-capability name after '.'");
                        cname = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ ctok.lexeme, sub.lexeme });
                    }
                    try caps.append(cname);
                    if (!self.match(.comma)) break;
                    if (self.check(.rparen)) break;
                }
            }
            _ = try self.expect(clean_name, .rparen, "expected ')' after capability list");
        } else {
            try caps.append("pure");
        }
        const body = try self.parseBlock(clean_name);
        return .{
            .name = clean_name,
            .caps = try caps.toOwnedSlice(),
            .body = body,
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, self.prev()),
        };
    }

    fn parseConstDecl(self: *Parser, is_pub: bool) !ast.ConstDecl {
        const name_tok = try self.expect("<const>", .ident, "expected constant name");
        var type_expr: ?*ast.TypeExpr = null;
        if (self.match(.colon)) {
            type_expr = try self.parseTypeExpr(name_tok.lexeme);
        }
        _ = try self.expect(name_tok.lexeme, .eq, "expected '=' in const declaration");
        const val = try self.parseExpr(name_tok.lexeme);
        _ = try self.expect(name_tok.lexeme, .semicolon, "expected ';' after const declaration");
        return .{
            .is_pub = is_pub,
            .name = name_tok.lexeme,
            .type_expr = type_expr,
            .value = val,
            .span = name_tok.span,
        };
    }

    fn parseGlobalVarDecl(self: *Parser, is_unsafe: bool, is_pub: bool) !ast.GlobalVarDecl {
        const name_tok = try self.expect("<global_var>", .ident, "expected variable name");
        var type_expr: ?*ast.TypeExpr = null;
        if (self.match(.colon)) {
            type_expr = try self.parseTypeExpr(name_tok.lexeme);
        }
        _ = try self.expect(name_tok.lexeme, .eq, "expected '=' in global var declaration");
        const val = try self.parseExpr(name_tok.lexeme);
        _ = try self.expect(name_tok.lexeme, .semicolon, "expected ';' after global var declaration");
        return .{
            .is_unsafe = is_unsafe,
            .is_pub = is_pub,
            .name = name_tok.lexeme,
            .type_expr = type_expr,
            .value = val,
            .span = name_tok.span,
        };
    }

    fn parseStructDecl(self: *Parser, is_pub: bool, start_tok: lexer.Token, doc: ?[]const u8) !ast.StructDecl {
        const name_tok = try self.expect("<struct>", .ident, "expected struct name");
        var gparam: ?ast.GenericParam = null;
        var gparams: []const ast.GenericParam = &.{};
        if (self.check(.lparen)) {
            gparams = try self.parseGenericParamList(name_tok.lexeme);
            if (gparams.len > 0) gparam = gparams[0];
        }
        var struct_align: ?u64 = null;
        if (self.match(.kw_align)) {
            _ = try self.expect(name_tok.lexeme, .lparen, "expected '(' after 'align'");
            const atok = try self.expect(name_tok.lexeme, .int_lit, "expected alignment integer literal");
            struct_align = @intCast(lexer.parseIntLiteralU128(atok.lexeme) catch 0);
            _ = try self.expect(name_tok.lexeme, .rparen, "expected ')' after alignment");
        }
        var struct_inv: ?ast.StructInvariant = null;
        if (self.match(.kw_invariant)) {
            const inv_tok = self.tokens.items[self.pos - 1];
            const raw_start = inv_tok.span.byte_end;
            const inv_expr = try self.parseExpr(name_tok.lexeme);
            const raw_end = if (self.pos > 0) self.tokens.items[self.pos - 1].span.byte_end else raw_start;
            const raw_slice = if (raw_start <= raw_end and raw_end <= self.source.len)
                std.mem.trim(u8, self.source[raw_start..raw_end], " \t\r\n")
            else
                "";
            _ = self.match(.semicolon);
            struct_inv = .{
                .expr = inv_expr,
                .raw_text = raw_slice,
                .span = inv_tok.span,
            };
        }
        _ = try self.expect(name_tok.lexeme, .lbrace, "expected '{' in struct declaration");
        var fields = std.ArrayList(ast.StructField).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            _ = self.match(.kw_pub);
            const fname = try self.expect(name_tok.lexeme, .ident, "expected field name");
            _ = try self.expect(name_tok.lexeme, .colon, "expected ':' after field name");
            const ftype = try self.parseTypeExpr(name_tok.lexeme);
            var falign: ?u64 = null;
            if (self.match(.kw_align)) {
                _ = try self.expect(name_tok.lexeme, .lparen, "expected '(' after 'align'");
                const atok = try self.expect(name_tok.lexeme, .int_lit, "expected alignment integer literal");
                falign = @intCast(lexer.parseIntLiteralU128(atok.lexeme) catch 0);
                _ = try self.expect(name_tok.lexeme, .rparen, "expected ')' after alignment");
            }
            _ = self.match(.comma);
            try fields.append(.{
                .name = fname.lexeme,
                .type_expr = ftype,
                .align_val = falign,
                .span = fname.span,
            });
        }
        const close_tok = try self.expect(name_tok.lexeme, .rbrace, "expected '}' to close struct declaration");
        return .{
            .is_pub = is_pub,
            .align_val = struct_align,
            .name = name_tok.lexeme,
            .generic_param = gparam,
            .generic_params = gparams,
            .invariant = struct_inv,
            .fields = try fields.toOwnedSlice(),
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, close_tok),
            .doc_comment = doc,
        };
    }

    fn parseContracts(self: *Parser, decl_id: []const u8) ![]const ast.ContractClause {
        var contracts = std.ArrayList(ast.ContractClause).init(self.allocator);
        while (self.check(.kw_requires) or self.check(.kw_ensures) or self.check(.kw_invariant)) {
            const ctok = self.advance();
            const ckind: ast.ContractKind = switch (ctok.kind) {
                .kw_requires => .requires,
                .kw_ensures => .ensures,
                .kw_invariant => .invariant,
                else => unreachable,
            };
            const expr_start = self.peek().span.byte_start;
            const cexpr = try self.parseExpr(decl_id);
            const semi = try self.expect(decl_id, .semicolon, "expected ';' after contract clause");
            const raw = std.mem.trim(u8, self.source[expr_start..semi.span.byte_start], " \t\r\n");
            try contracts.append(.{
                .kind = ckind,
                .expr = cexpr,
                .raw_text = raw,
                .span = ctok.span,
            });
        }
        return try contracts.toOwnedSlice();
    }

    fn parseInterfaceDecl(self: *Parser, start_tok: lexer.Token, doc: ?[]const u8) !ast.InterfaceDecl {
        const name_tok = try self.expect("<interface>", .ident, "expected interface name");
        _ = try self.expect(name_tok.lexeme, .lbrace, "expected '{' in interface declaration");
        var methods = std.ArrayList(ast.InterfaceMethod).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            _ = try self.expect(name_tok.lexeme, .kw_fn, "expected 'fn' in interface body");
            const mname = try self.expect(name_tok.lexeme, .ident, "expected method name");
            _ = try self.expect(mname.lexeme, .lparen, "expected '('");
            var params = std.ArrayList(ast.Param).init(self.allocator);
            if (!self.check(.rparen)) {
                while (true) {
                    var mode: ast.PassMode = .value;
                    if (self.match(.kw_in)) mode = .in else if (self.match(.kw_inout)) mode = .inout else if (self.match(.kw_sink)) mode = .sink;
                    const pn = try self.expect(mname.lexeme, .ident, "expected param name");
                    _ = try self.expect(mname.lexeme, .colon, "expected ':'");
                    const pt_expr = try self.parseTypeExpr(mname.lexeme);
                    try params.append(.{ .mode = mode, .name = pn.lexeme, .type_expr = pt_expr, .span = pn.span });
                    if (!self.match(.comma)) break;
                    if (self.check(.rparen)) break;
                }
            }
            _ = try self.expect(mname.lexeme, .rparen, "expected ')'");
            _ = try self.expect(mname.lexeme, .arrow, "expected '->'");
            const rt = try self.parseTypeExpr(mname.lexeme);
            if (self.match(.kw_borrows_builtin)) {
                _ = try self.expect(mname.lexeme, .lparen, "expected '(' after '@borrows'");
                _ = try self.expect(mname.lexeme, .ident, "expected parameter name in '@borrows(...)'");
                _ = try self.expect(mname.lexeme, .rparen, "expected ')' after '@borrows' parameter");
            }
            var caps = std.ArrayList([]const u8).init(self.allocator);
            if (self.match(.kw_caps)) {
                _ = try self.expect(mname.lexeme, .lparen, "expected '('");
                if (!self.check(.rparen)) {
                    while (true) {
                        const c1 = try self.expect(mname.lexeme, .ident, "expected cap");
                        if (self.match(.dot)) {
                            const c2 = try self.expect(mname.lexeme, .ident, "expected subcap");
                            try caps.append(try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ c1.lexeme, c2.lexeme }));
                        } else {
                            try caps.append(c1.lexeme);
                        }
                        if (!self.match(.comma)) break;
                        if (self.check(.rparen)) break;
                    }
                }
                _ = try self.expect(mname.lexeme, .rparen, "expected ')'");
            }
            const contracts = try self.parseContracts(mname.lexeme);
            _ = try self.expect(mname.lexeme, .semicolon, "expected ';'");
            try methods.append(.{
                .name = mname.lexeme,
                .params = try params.toOwnedSlice(),
                .ret_type = rt,
                .caps = try caps.toOwnedSlice(),
                .contracts = contracts,
                .span = mname.span,
            });
        }
        const close_tok = try self.expect(name_tok.lexeme, .rbrace, "expected '}'");
        return .{
            .name = name_tok.lexeme,
            .methods = try methods.toOwnedSlice(),
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, close_tok),
            .doc_comment = doc,
        };
    }

    fn parseEnumDecl(self: *Parser, is_pub: bool, start_tok: lexer.Token, doc: ?[]const u8) !ast.EnumDecl {
        const name_tok = try self.expect("<enum>", .ident, "expected enum name");
        var backing_int: ?*ast.TypeExpr = null;
        var enum_gparams: []const ast.GenericParam = &.{};
        if (self.check(.lparen)) {
            const p1 = self.peekAt(1).kind;
            const p2 = self.peekAt(2).kind;
            if (p1 == .kw_const or (p1 == .ident and p2 == .colon)) {
                enum_gparams = try self.parseGenericParamList(name_tok.lexeme);
            } else {
                _ = self.advance();
                backing_int = try self.parseTypeExpr(name_tok.lexeme);
                _ = try self.expect(name_tok.lexeme, .rparen, "expected ')' after enum backing integer type");
            }
        }
        _ = try self.expect(name_tok.lexeme, .lbrace, "expected '{' in enum declaration");
        var variants = std.ArrayList(ast.EnumVariant).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const vname = try self.expect(name_tok.lexeme, .ident, "expected enum variant name");
            var payload_ty: ?*ast.TypeExpr = null;
            var discr_expr: ?*ast.Expr = null;
            if (self.match(.colon)) {
                if (backing_int != null) {
                    try self.report(name_tok.lexeme, "E_SYNTAX", vname, "integer-backed enum forbids payload fields");
                    return error.ParseError;
                }
                payload_ty = try self.parseTypeExpr(name_tok.lexeme);
            }
            if (self.match(.eq)) {
                if (backing_int == null) {
                    try self.report(name_tok.lexeme, "E_SYNTAX", vname, "tagged union enum forbids explicit discriminant value");
                    return error.ParseError;
                }
                discr_expr = try self.parseExpr(name_tok.lexeme);
            }
            _ = self.match(.comma);
            try variants.append(.{
                .name = vname.lexeme,
                .payload_type = payload_ty,
                .discr_expr = discr_expr,
                .span = vname.span,
            });
        }
        const rbrace = try self.expect(name_tok.lexeme, .rbrace, "expected '}' at end of enum declaration");
        return .{
            .is_pub = is_pub,
            .name = name_tok.lexeme,
            .generic_params = enum_gparams,
            .backing_int = backing_int,
            .variants = try variants.toOwnedSlice(),
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, rbrace),
            .doc_comment = doc,
        };
    }

    fn parseErrorSetDecl(self: *Parser, is_pub: bool, start_tok: lexer.Token, doc: ?[]const u8) !ast.ErrorSetDecl {
        const name_tok = try self.expect("<error>", .ident, "expected error set name");
        _ = try self.expect(name_tok.lexeme, .lbrace, "expected '{' in error set declaration");
        var tags = std.ArrayList([]const u8).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const tname = try self.expect(name_tok.lexeme, .ident, "expected error tag name");
            try tags.append(tname.lexeme);
            _ = self.match(.comma);
        }
        const rbrace = try self.expect(name_tok.lexeme, .rbrace, "expected '}' at end of error set declaration");
        return .{
            .is_pub = is_pub,
            .name = name_tok.lexeme,
            .tags = try tags.toOwnedSlice(),
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, rbrace),
            .doc_comment = doc,
        };
    }

    fn parseGenericParamList(self: *Parser, decl_id: []const u8) ![]const ast.GenericParam {
        _ = try self.expect(decl_id, .lparen, "expected '('");
        var gps = std.ArrayList(ast.GenericParam).init(self.allocator);
        if (!self.check(.rparen)) {
            while (true) {
                if (self.match(.kw_const)) {
                    const gp_name = try self.expect(decl_id, .ident, "expected const generic parameter name");
                    _ = try self.expect(decl_id, .colon, "expected ':' before const generic type");
                    const ctype = try self.expect(decl_id, .ident, "expected const generic type (e.g. usize)");
                    try gps.append(.{ .name = gp_name.lexeme, .iface_name = "", .is_const = true, .const_type = ctype.lexeme });
                } else {
                    const gp_name = try self.expect(decl_id, .ident, "expected generic type parameter name");
                    _ = try self.expect(decl_id, .colon, "expected ':' before interface constraint");
                    const gp_iface = try self.expect(decl_id, .ident, "expected interface constraint name");
                    try gps.append(.{ .name = gp_name.lexeme, .iface_name = gp_iface.lexeme });
                }
                if (!self.match(.comma)) break;
                if (self.check(.rparen)) break;
            }
        }
        _ = try self.expect(decl_id, .rparen, "expected ')' after generic parameter list");
        return gps.toOwnedSlice();
    }

    fn looksLikeGenericParamList(self: *const Parser) bool {
        if (!self.check(.lparen)) return false;
        var k: usize = 1;
        while (true) {
            if (self.peekAt(k).kind == .kw_const) k += 1;
            if (self.peekAt(k).kind != .ident) return false;
            if (self.peekAt(k + 1).kind != .colon) return false;
            if (self.peekAt(k + 2).kind != .ident) return false;
            k += 3;
            if (self.peekAt(k).kind == .comma) {
                k += 1;
                continue;
            }
            if (self.peekAt(k).kind == .rparen) {
                return self.peekAt(k + 1).kind == .lparen;
            }
            return false;
        }
    }

    fn parseMatchArms(self: *Parser, decl_id: []const u8) anyerror![]const ast.MatchArm {
        _ = try self.expect(decl_id, .lbrace, "expected '{' in match expression");
        var arms = std.ArrayList(ast.MatchArm).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const ptok = self.peek();
            var pat = ast.MatchPattern{ .kind = .wildcard, .span = ptok.span };
            if (self.check(.ident) and std.mem.eql(u8, ptok.lexeme, "_")) {
                _ = self.advance();
                pat.kind = .wildcard;
            } else if (self.match(.kw_true)) {
                pat.kind = .bool_lit;
                pat.bool_val = true;
            } else if (self.match(.kw_false)) {
                pat.kind = .bool_lit;
                pat.bool_val = false;
            } else if (self.match(.minus)) {
                const itok = try self.expect(decl_id, .int_lit, "expected integer after '-' in match pattern");
                const uval = lexer.parseIntLiteralU128(itok.lexeme) catch 0;
                pat.kind = .int_lit;
                pat.int_val = -@as(i128, @intCast(uval));
            } else if (self.match(.int_lit)) {
                const uval = lexer.parseIntLiteralU128(ptok.lexeme) catch 0;
                pat.kind = .int_lit;
                pat.int_val = @intCast(uval);
            } else if (self.match(.dot)) {
                const vtok = try self.expect(decl_id, .ident, "expected variant name after '.'");
                pat.kind = .variant;
                pat.variant_name = vtok.lexeme;
                if (self.match(.lparen)) {
                    const btok = try self.expect(decl_id, .ident, "expected payload binding name");
                    _ = try self.expect(decl_id, .rparen, "expected ')' after payload binding");
                    pat.binding_name = btok.lexeme;
                }
            } else {
                try self.report(decl_id, "E_SYNTAX", ptok, "expected match pattern (`_`, bool, int, or `.Variant`)");
                return error.ParseError;
            }
            _ = try self.expect(decl_id, .fat_arrow, "expected '=>' after match pattern");
            var body_expr: ?*ast.Expr = null;
            var body_stmts: []const *ast.Stmt = &.{};
            if (self.check(.lbrace)) {
                body_stmts = try self.parseBlock(decl_id);
                _ = self.match(.comma);
            } else {
                body_expr = try self.parseExpr(decl_id);
                _ = self.match(.comma);
            }
            try arms.append(.{
                .pattern = pat,
                .body_expr = body_expr,
                .body_stmts = body_stmts,
                .span = ptok.span,
            });
        }
        _ = try self.expect(decl_id, .rbrace, "expected '}' at end of match");
        return arms.toOwnedSlice();
    }

    fn parseFnDecl(self: *Parser, is_spec: bool, is_pub: bool, start_tok: lexer.Token, doc: ?[]const u8) !ast.FnDecl {
        _ = try self.expect("<fn>", .kw_fn, "expected 'fn' after 'spec'/'impl'");
        const name_tok = try self.expect("<fn>", .ident, "expected function name");
        var decl_id = name_tok.lexeme;
        if (self.match(.dot)) {
            const m_tok = try self.expect(decl_id, .ident, "expected method name after '.'");
            decl_id = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name_tok.lexeme, m_tok.lexeme });
        }

        var gparam: ?ast.GenericParam = null;
        var gparams: []const ast.GenericParam = &.{};
        if (self.looksLikeGenericParamList()) {
            gparams = try self.parseGenericParamList(decl_id);
            if (gparams.len > 0) gparam = gparams[0];
        }
        _ = try self.expect(decl_id, .lparen, "expected '(' after function name");
        var params = std.ArrayList(ast.Param).init(self.allocator);
        var is_varargs = false;
        if (!self.check(.rparen)) {
            while (true) {
                if (self.match(.dot_dot_dot)) {
                    is_varargs = true;
                    break;
                }
                var mode: ast.PassMode = .value;
                if (self.match(.kw_in)) {
                    mode = .in;
                } else if (self.match(.kw_inout)) {
                    mode = .inout;
                } else if (self.match(.kw_sink)) {
                    mode = .sink;
                }
                const pname = try self.expect(decl_id, .ident, "expected parameter name");
                _ = try self.expect(decl_id, .colon, "expected ':' after parameter name");
                const ptype = try self.parseTypeExpr(decl_id);
                try params.append(.{
                    .mode = mode,
                    .name = pname.lexeme,
                    .type_expr = ptype,
                    .span = pname.span,
                });
                if (!self.match(.comma)) break;
                if (self.check(.rparen)) break;
            }
        }
        _ = try self.expect(decl_id, .rparen, "expected ')' after parameter list");
        _ = try self.expect(decl_id, .arrow, "expected '->' before return type");
        const ret_type = try self.parseTypeExpr(decl_id);

        var borrows_param: ?[]const u8 = null;
        if (self.match(.kw_borrows_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@borrows'");
            const bp = try self.expect(decl_id, .ident, "expected parameter name in '@borrows(...)'");
            borrows_param = bp.lexeme;
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@borrows' parameter");
        }

        // Mandatory caps(...) clause
        var caps = std.ArrayList([]const u8).init(self.allocator);
        if (!self.match(.kw_caps)) {
            try self.report(decl_id, "E_SYNTAX", self.peek(), "expected mandatory `caps(...)` clause on function declaration");
            return error.ParseError;
        }
        _ = try self.expect(decl_id, .lparen, "expected '(' after 'caps'");
        if (!self.check(.rparen)) {
            while (true) {
                const first = try self.expect(decl_id, .ident, "expected capability name");
                if (self.match(.dot)) {
                    const second = try self.expect(decl_id, .ident, "expected capability sub-name after '.'");
                    const joined = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ first.lexeme, second.lexeme });
                    try caps.append(joined);
                } else {
                    try caps.append(first.lexeme);
                }
                if (!self.match(.comma)) break;
                if (self.check(.rparen)) break;
            }
        }
        _ = try self.expect(decl_id, .rparen, "expected ')' after capability list");

        // Optional contract clauses: requires / ensures / invariant
        const contracts = try self.parseContracts(decl_id);

        var body: []const *ast.Stmt = &.{};
        var end_tok: lexer.Token = undefined;
        if (is_spec) {
            end_tok = try self.expect(decl_id, .semicolon, "expected ';' at end of `spec fn` declaration");
        } else {
            body = try self.parseBlock(decl_id);
            end_tok = self.prev();
        }

        return .{
            .is_spec = is_spec,
            .is_pub = is_pub,
            .is_varargs = is_varargs,
            .name = decl_id,
            .generic_param = gparam,
            .generic_params = gparams,
            .params = try params.toOwnedSlice(),
            .ret_type = ret_type,
            .borrows_param = borrows_param,
            .caps = try caps.toOwnedSlice(),
            .contracts = contracts,
            .body = body,
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, end_tok),
            .doc_comment = doc,
        };
    }

    fn parseTypeExpr(self: *Parser, decl_id: []const u8) anyerror!*ast.TypeExpr {
        const tok = self.peek();
        if (tok.kind == .kw_anytype) {
            _ = self.advance();
            try self.report(decl_id, "E_FORBIDDEN_ANYTYPE", tok, "bare `anytype` is forbidden in Safe Jig code");
            return error.ParseError;
        }
        if (self.match(.question)) {
            const inner = try self.parseTypeExpr(decl_id);
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .optional, .name = "?", .inner = inner, .span = tok.span };
            return t;
        }
        if (self.match(.bang)) {
            const inner = try self.parseTypeExpr(decl_id);
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .error_union, .name = "!", .inner = inner, .span = tok.span };
            return t;
        }
        if (self.match(.star)) {
            const is_const = self.match(.kw_const);
            const inner = try self.parseTypeExpr(decl_id);
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .raw_ptr, .name = "*", .ptr_kind = .single, .is_const = is_const, .inner = inner, .span = tok.span };
            return t;
        }
        if (self.match(.lbracket)) {
            if (self.match(.star)) {
                var pk: ast.PtrKind = .many;
                if (self.match(.colon)) {
                    const ztok = try self.expect(decl_id, .int_lit, "expected '0' sentinel in '[*:0]' pointer type");
                    if (!std.mem.eql(u8, ztok.lexeme, "0")) {
                        try self.report(decl_id, "E_SYNTAX", ztok, "only ':0' sentinel is supported in sentinel-terminated raw pointer types");
                        return error.ParseError;
                    }
                    pk = .sentinel_zero;
                }
                _ = try self.expect(decl_id, .rbracket, "expected ']' in raw pointer type");
                const is_const = self.match(.kw_const);
                const inner = try self.parseTypeExpr(decl_id);
                const t = try self.allocator.create(ast.TypeExpr);
                t.* = .{ .kind = .raw_ptr, .name = if (pk == .sentinel_zero) "[*:0]" else "[*]", .ptr_kind = pk, .is_const = is_const, .inner = inner, .span = tok.span };
                return t;
            }
            if (self.check(.int_lit)) {
                const ntok = self.advance();
                const nval = lexer.parseIntLiteralU128(ntok.lexeme) catch 0;
                _ = try self.expect(decl_id, .rbracket, "expected ']' after array length");
                const inner = try self.parseTypeExpr(decl_id);
                const t = try self.allocator.create(ast.TypeExpr);
                t.* = .{ .kind = .array, .name = "[]", .array_len = @intCast(nval), .inner = inner, .span = tok.span };
                return t;
            }
            if (self.check(.ident) and self.peekAt(1).kind == .rbracket) {
                const ntok = self.advance();
                _ = try self.expect(decl_id, .rbracket, "expected ']' after array length parameter");
                const inner = try self.parseTypeExpr(decl_id);
                const t = try self.allocator.create(ast.TypeExpr);
                t.* = .{ .kind = .array, .name = "[]", .array_len_param = ntok.lexeme, .inner = inner, .span = tok.span };
                return t;
            }
            _ = try self.expect(decl_id, .rbracket, "expected ']' in slice type");
            const is_const = self.match(.kw_const);
            const inner = try self.parseTypeExpr(decl_id);
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .slice, .name = "[]", .is_const = is_const, .inner = inner, .span = tok.span };
            return t;
        }
        const ident_tok = try self.expect(decl_id, .ident, "expected type name");
        if (std.mem.eql(u8, ident_tok.lexeme, "anyopaque")) {
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .anyopaque, .name = "anyopaque", .span = ident_tok.span };
            return t;
        }
        if (std.mem.eql(u8, ident_tok.lexeme, "Arena") and self.match(.lparen)) {
            const inner = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after Arena inner type");
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .arena, .name = "Arena", .inner = inner, .span = ident_tok.span };
            return t;
        }
        if (std.mem.eql(u8, ident_tok.lexeme, "Handle") and self.match(.lparen)) {
            const inner = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after Handle inner type");
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .handle, .name = "Handle", .inner = inner, .span = ident_tok.span };
            return t;
        }
        if (self.match(.lparen)) {
            var targs = std.ArrayList(*ast.TypeExpr).init(self.allocator);
            var cargs = std.ArrayList(u64).init(self.allocator);
            if (!self.check(.rparen)) {
                while (true) {
                    if (self.check(.int_lit)) {
                        const ntok = self.advance();
                        const nv = lexer.parseIntLiteralU128(ntok.lexeme) catch 0;
                        try cargs.append(@intCast(nv));
                    } else {
                        try targs.append(try self.parseTypeExpr(decl_id));
                    }
                    if (!self.match(.comma)) break;
                }
            }
            _ = try self.expect(decl_id, .rparen, "expected ')' after generic type arguments");
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{
                .kind = .named,
                .name = ident_tok.lexeme,
                .type_args = try targs.toOwnedSlice(),
                .const_args = try cargs.toOwnedSlice(),
                .span = ident_tok.span,
            };
            return t;
        }
        if (self.match(.bang)) {
            const inner = try self.parseTypeExpr(decl_id);
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .error_union, .name = "!", .error_set_name = ident_tok.lexeme, .inner = inner, .span = ident_tok.span };
            return t;
        }
        var type_name = ident_tok.lexeme;
        if (self.match(.dot)) {
            const member_tok = try self.expect(decl_id, .ident, "expected type name after '.'");
            type_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ ident_tok.lexeme, member_tok.lexeme });
        }
        const is_prim = isPrimitiveTypeName(type_name);
        const t = try self.allocator.create(ast.TypeExpr);
        t.* = .{
            .kind = if (is_prim) .primitive else .named,
            .name = type_name,
            .span = ident_tok.span,
        };
        return t;
    }

    fn parseBlock(self: *Parser, decl_id: []const u8) anyerror![]const *ast.Stmt {
        _ = try self.expect(decl_id, .lbrace, "expected '{'");
        var stmts = std.ArrayList(*ast.Stmt).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const s = try self.parseStmt(decl_id);
            try stmts.append(s);
        }
        _ = try self.expect(decl_id, .rbrace, "expected '}'");
        return try stmts.toOwnedSlice();
    }

    fn parseStmt(self: *Parser, decl_id: []const u8) anyerror!*ast.Stmt {
        const tok = self.peek();
        const s = try self.allocator.create(ast.Stmt);

        if (self.match(.kw_let)) {
            const name_tok = try self.expect(decl_id, .ident, "expected variable name after 'let'");
            var te: ?*ast.TypeExpr = null;
            if (self.match(.colon)) te = try self.parseTypeExpr(decl_id);
            var align_v: ?u64 = null;
            if (self.match(.kw_align)) {
                _ = try self.expect(decl_id, .lparen, "expected '(' after 'align'");
                const atok = try self.expect(decl_id, .int_lit, "expected alignment integer literal");
                align_v = @intCast(lexer.parseIntLiteralU128(atok.lexeme) catch 0);
                _ = try self.expect(decl_id, .rparen, "expected ')' after alignment");
            }
            _ = try self.expect(decl_id, .eq, "expected '=' in let statement");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after let statement");
            s.* = .{ .let_stmt = .{ .name = name_tok.lexeme, .type_expr = te, .value = val, .align_val = align_v, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_var)) {
            const name_tok = try self.expect(decl_id, .ident, "expected variable name after 'var'");
            var te: ?*ast.TypeExpr = null;
            if (self.match(.colon)) te = try self.parseTypeExpr(decl_id);
            var align_v: ?u64 = null;
            if (self.match(.kw_align)) {
                _ = try self.expect(decl_id, .lparen, "expected '(' after 'align'");
                const atok = try self.expect(decl_id, .int_lit, "expected alignment integer literal");
                align_v = @intCast(lexer.parseIntLiteralU128(atok.lexeme) catch 0);
                _ = try self.expect(decl_id, .rparen, "expected ')' after alignment");
            }
            _ = try self.expect(decl_id, .eq, "expected '=' in var statement");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after var statement");
            s.* = .{ .var_stmt = .{ .name = name_tok.lexeme, .type_expr = te, .value = val, .align_val = align_v, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_return)) {
            var val: ?*ast.Expr = null;
            if (!self.check(.semicolon)) val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after return statement");
            s.* = .{ .return_stmt = .{ .value = val, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_break)) {
            _ = try self.expect(decl_id, .semicolon, "expected ';' after break");
            s.* = .{ .break_stmt = .{ .span = tok.span } };
            return s;
        }
        if (self.match(.kw_continue)) {
            _ = try self.expect(decl_id, .semicolon, "expected ';' after continue");
            s.* = .{ .continue_stmt = .{ .span = tok.span } };
            return s;
        }
        if (self.match(.kw_unsafe)) {
            const body = try self.parseBlock(decl_id);
            s.* = .{ .unsafe_block = .{ .body = body, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_asm)) {
            const is_vol = self.match(.kw_volatile);
            _ = try self.expect(decl_id, .lparen, "expected '(' after 'asm'");
            const tmpl_tok = try self.expect(decl_id, .string_lit, "expected assembly template string literal");
            const raw_t = tmpl_tok.lexeme;
            const tmpl = if (raw_t.len >= 2 and raw_t[0] == '"' and raw_t[raw_t.len - 1] == '"') raw_t[1 .. raw_t.len - 1] else raw_t;
            var sections: [3][]const u8 = .{ "", "", "" };
            var sec_idx: usize = 0;
            while (self.match(.colon) and sec_idx < 3) {
                const start_byte = self.peek().span.byte_start;
                var end_byte = start_byte;
                var paren_d: usize = 0;
                while (!self.check(.eof)) {
                    if (paren_d == 0 and (self.check(.colon) or self.check(.rparen))) break;
                    if (self.check(.lparen)) paren_d += 1;
                    if (self.check(.rparen) and paren_d > 0) paren_d -= 1;
                    const ct = self.advance();
                    end_byte = ct.span.byte_end;
                }
                if (end_byte > start_byte and end_byte <= self.source.len) {
                    sections[sec_idx] = std.mem.trim(u8, self.source[start_byte..end_byte], " \t\r\n");
                }
                sec_idx += 1;
            }
            _ = try self.expect(decl_id, .rparen, "expected ')' after inline asm");
            _ = try self.expect(decl_id, .semicolon, "expected ';' after inline asm statement");
            s.* = .{ .asm_stmt = .{
                .is_volatile = is_vol,
                .template = tmpl,
                .outputs = sections[0],
                .inputs = sections[1],
                .clobbers = sections[2],
                .span = tok.span,
            } };
            return s;
        }
        if (self.match(.kw_yield)) {
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after yield");
            s.* = .{ .yield_stmt = .{ .value = val, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_with)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after 'with'");
            var is_inout = false;
            if (self.match(.kw_inout)) {
                is_inout = true;
            } else if (self.match(.kw_in)) {
                is_inout = false;
            }
            const bname = try self.expect(decl_id, .ident, "expected binding name in 'with'");
            _ = try self.expect(decl_id, .eq, "expected '=' in 'with'");
            const call_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after 'with' binding");
            const body = try self.parseBlock(decl_id);
            s.* = .{ .with_stmt = .{ .is_inout = is_inout, .binding = bname.lexeme, .call = call_e, .body = body, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_defer)) {
            if (self.check(.lbrace)) {
                const body = try self.parseBlock(decl_id);
                s.* = .{ .defer_stmt = .{ .body = body, .span = tok.span } };
            } else {
                const inner = try self.parseStmt(decl_id);
                const arr = try self.allocator.alloc(*ast.Stmt, 1);
                arr[0] = inner;
                s.* = .{ .defer_stmt = .{ .body = arr, .span = tok.span } };
            }
            return s;
        }
        if (self.match(.kw_errdefer)) {
            if (self.check(.lbrace)) {
                const body = try self.parseBlock(decl_id);
                s.* = .{ .errdefer_stmt = .{ .body = body, .span = tok.span } };
            } else {
                const inner = try self.parseStmt(decl_id);
                const arr = try self.allocator.alloc(*ast.Stmt, 1);
                arr[0] = inner;
                s.* = .{ .errdefer_stmt = .{ .body = arr, .span = tok.span } };
            }
            return s;
        }
        if (self.match(.kw_assert)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after assert");
            const cond = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after assert condition");
            var prover_hint: ast.ProverHint = .default;
            if (self.check(.ident) and std.mem.eql(u8, self.peek().lexeme, "by")) {
                _ = self.advance();
                _ = try self.expect(decl_id, .lparen, "expected '(' after 'by'");
                const tactic_tok = try self.expect(decl_id, .ident, "expected tactic name inside by(...)");
                if (std.mem.eql(u8, tactic_tok.lexeme, "bv")) {
                    prover_hint = .bv;
                } else {
                    try self.diags.add(decl_id, "E_PARSE_ERROR", tactic_tok.span, "unknown prover tactic; expected 'bv'", &.{}, "");
                    return error.ParseError;
                }
                _ = try self.expect(decl_id, .rparen, "expected ')' after tactic name");
            }
            _ = try self.expect(decl_id, .semicolon, "expected ';' after assert");
            s.* = .{ .assert_stmt = .{ .cond = cond, .prover_hint = prover_hint, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_if)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after if");
            const cond = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after if condition");
            const then_blk = try self.parseBlock(decl_id);
            var else_blk: []const *ast.Stmt = &.{};
            if (self.match(.kw_else)) {
                if (self.check(.kw_if)) {
                    var arr = std.ArrayList(*ast.Stmt).init(self.allocator);
                    try arr.append(try self.parseStmt(decl_id));
                    else_blk = try arr.toOwnedSlice();
                } else {
                    else_blk = try self.parseBlock(decl_id);
                }
            }
            s.* = .{ .if_stmt = .{ .cond = cond, .then_block = then_blk, .else_block = else_blk, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_while)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after while");
            const cond = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after while condition");
            var invs = std.ArrayList(ast.ContractClause).init(self.allocator);
            while (self.check(.kw_invariant)) {
                const itok = self.advance();
                const estart = self.peek().span.byte_start;
                const iexpr = try self.parseExpr(decl_id);
                const semi = try self.expect(decl_id, .semicolon, "expected ';' after loop invariant");
                const raw = std.mem.trim(u8, self.source[estart..semi.span.byte_start], " \t\r\n");
                try invs.append(.{ .kind = .invariant, .expr = iexpr, .raw_text = raw, .span = itok.span });
            }
            const body = try self.parseBlock(decl_id);
            s.* = .{ .while_stmt = .{ .cond = cond, .invariants = try invs.toOwnedSlice(), .body = body, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_match)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after match");
            const subj = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after match subject");
            const arms = try self.parseMatchArms(decl_id);
            s.* = .{ .match_stmt = .{ .subject = subj, .arms = arms, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_for)) {
            // Deterministic desugaring (Spec 01 §4.3) into indexed while loop with auto-injected bounds invariant.
            _ = try self.expect(decl_id, .lparen, "expected '(' after for");
            const item_tok = try self.expect(decl_id, .ident, "expected loop variable name in for");
            _ = try self.expect(decl_id, .kw_in, "expected 'in' in for loop");
            const seq_expr = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after for header");
            var invs = std.ArrayList(ast.ContractClause).init(self.allocator);
            while (self.check(.kw_invariant)) {
                const itok = self.advance();
                const estart = self.peek().span.byte_start;
                const iexpr = try self.parseExpr(decl_id);
                const semi = try self.expect(decl_id, .semicolon, "expected ';' after loop invariant");
                const raw = std.mem.trim(u8, self.source[estart..semi.span.byte_start], " \t\r\n");
                try invs.append(.{ .kind = .invariant, .expr = iexpr, .raw_text = raw, .span = itok.span });
            }
            const user_body = try self.parseBlock(decl_id);
            self.for_counter += 1;
            const seq_name = try std.fmt.allocPrint(self.allocator, "__jig_seq_{d}", .{self.for_counter});
            const idx_name = try std.fmt.allocPrint(self.allocator, "__jig_i_{d}", .{self.for_counter});

            const let_seq = try self.allocator.create(ast.Stmt);
            let_seq.* = .{ .let_stmt = .{ .name = seq_name, .type_expr = null, .value = seq_expr, .span = tok.span } };

            const usize_te = try self.allocator.create(ast.TypeExpr);
            usize_te.* = .{ .kind = .primitive, .name = "usize", .span = tok.span };
            const zero_e = try self.allocator.create(ast.Expr);
            zero_e.* = .{ .int_lit = .{ .raw = "0", .value = 0, .span = tok.span } };
            const var_idx = try self.allocator.create(ast.Stmt);
            var_idx.* = .{ .var_stmt = .{ .name = idx_name, .type_expr = usize_te, .value = zero_e, .span = tok.span } };

            const idx_id1 = try self.allocator.create(ast.Expr);
            idx_id1.* = .{ .ident = .{ .name = idx_name, .span = tok.span } };
            const seq_id1 = try self.allocator.create(ast.Expr);
            seq_id1.* = .{ .ident = .{ .name = seq_name, .span = tok.span } };
            const seq_len1 = try self.allocator.create(ast.Expr);
            seq_len1.* = .{ .field = .{ .object = seq_id1, .name = "len", .span = tok.span } };
            const wcond = try self.allocator.create(ast.Expr);
            wcond.* = .{ .binary = .{ .op = .lt, .left = idx_id1, .right = seq_len1, .span = tok.span } };

            const idx_id2 = try self.allocator.create(ast.Expr);
            idx_id2.* = .{ .ident = .{ .name = idx_name, .span = tok.span } };
            const seq_id2 = try self.allocator.create(ast.Expr);
            seq_id2.* = .{ .ident = .{ .name = seq_name, .span = tok.span } };
            const seq_len2 = try self.allocator.create(ast.Expr);
            seq_len2.* = .{ .field = .{ .object = seq_id2, .name = "len", .span = tok.span } };
            const auto_inv_e = try self.allocator.create(ast.Expr);
            auto_inv_e.* = .{ .binary = .{ .op = .le, .left = idx_id2, .right = seq_len2, .span = tok.span } };
            var all_invs = std.ArrayList(ast.ContractClause).init(self.allocator);
            try all_invs.append(.{ .kind = .invariant, .expr = auto_inv_e, .raw_text = "__jig_i <= __jig_seq.len", .span = tok.span });
            try all_invs.appendSlice(invs.items);

            const seq_id3 = try self.allocator.create(ast.Expr);
            seq_id3.* = .{ .ident = .{ .name = seq_name, .span = tok.span } };
            const idx_id3 = try self.allocator.create(ast.Expr);
            idx_id3.* = .{ .ident = .{ .name = idx_name, .span = tok.span } };
            const elem_e = try self.allocator.create(ast.Expr);
            elem_e.* = .{ .index = .{ .object = seq_id3, .idx = idx_id3, .span = tok.span } };
            const let_item = try self.allocator.create(ast.Stmt);
            let_item.* = .{ .let_stmt = .{ .name = item_tok.lexeme, .type_expr = null, .value = elem_e, .span = item_tok.span } };

            const idx_id4 = try self.allocator.create(ast.Expr);
            idx_id4.* = .{ .ident = .{ .name = idx_name, .span = tok.span } };
            const one_e = try self.allocator.create(ast.Expr);
            one_e.* = .{ .int_lit = .{ .raw = "1", .value = 1, .span = tok.span } };
            const inc_stmt = try self.allocator.create(ast.Stmt);
            inc_stmt.* = .{ .assign_stmt = .{ .target = idx_id4, .op = .add_assign, .value = one_e, .span = tok.span } };

            var wbody = std.ArrayList(*ast.Stmt).init(self.allocator);
            try wbody.append(let_item);
            try wbody.appendSlice(user_body);
            try wbody.append(inc_stmt);

            const wstmt = try self.allocator.create(ast.Stmt);
            wstmt.* = .{ .while_stmt = .{ .cond = wcond, .invariants = try all_invs.toOwnedSlice(), .body = try wbody.toOwnedSlice(), .span = tok.span } };

            var block_stmts = std.ArrayList(*ast.Stmt).init(self.allocator);
            try block_stmts.append(let_seq);
            try block_stmts.append(var_idx);
            try block_stmts.append(wstmt);
            s.* = .{ .block_stmt = .{ .stmts = try block_stmts.toOwnedSlice(), .span = tok.span } };
            return s;
        }

        // Assignment or expression statement
        const lhs = try self.parseExpr(decl_id);
        const op: ?ast.AssignOp = switch (self.peek().kind) {
            .eq => .assign,
            .plus_eq => .add_assign,
            .minus_eq => .sub_assign,
            .star_eq => .mul_assign,
            .slash_eq => .div_assign,
            else => null,
        };
        if (op) |aop| {
            _ = self.advance();
            const rhs = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after assignment");
            s.* = .{ .assign_stmt = .{ .target = lhs, .op = aop, .value = rhs, .span = tok.span } };
            return s;
        }
        _ = try self.expect(decl_id, .semicolon, "expected ';' after expression");
        s.* = .{ .expr_stmt = .{ .expr = lhs, .span = tok.span } };
        return s;
    }

    // === Canonical 12-level operator precedence (Spec 01 §3) ===
    // 1: ||
    // 2: &&
    // 3: == !=
    // 4: < <= > >=
    // 5: |
    // 6: ^
    // 7: &
    // 8: << >>
    // 9: + - +% -%
    // 10: * / % *%
    // 11: unary ! - ~ try
    // 12: postfix .f [i] [lo..hi] (args)

    fn parseExpr(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        return self.parseOr(decl_id);
    }

    fn parseOr(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseAnd(decl_id);
        while (self.match(.pipe_pipe)) {
            const right = try self.parseAnd(decl_id);
            left = try self.makeBin(.or_op, left, right);
        }
        return left;
    }

    fn parseAnd(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseEq(decl_id);
        while (self.match(.amp_amp)) {
            const right = try self.parseEq(decl_id);
            left = try self.makeBin(.and_op, left, right);
        }
        return left;
    }

    fn parseEq(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseRel(decl_id);
        while (self.check(.eq_eq) or self.check(.bang_eq)) {
            const op: ast.BinOp = if (self.advance().kind == .eq_eq) .eq else .ne;
            const right = try self.parseRel(decl_id);
            left = try self.makeBin(op, left, right);
        }
        return left;
    }

    fn parseRel(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseBitOr(decl_id);
        while (self.check(.lt) or self.check(.lt_eq) or self.check(.gt) or self.check(.gt_eq)) {
            const op: ast.BinOp = switch (self.advance().kind) {
                .lt => .lt,
                .lt_eq => .le,
                .gt => .gt,
                .gt_eq => .ge,
                else => unreachable,
            };
            const right = try self.parseBitOr(decl_id);
            left = try self.makeBin(op, left, right);
        }
        return left;
    }

    fn parseBitOr(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseBitXor(decl_id);
        while (self.match(.pipe)) {
            const right = try self.parseBitXor(decl_id);
            left = try self.makeBin(.bit_or, left, right);
        }
        return left;
    }

    fn parseBitXor(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseBitAnd(decl_id);
        while (self.match(.caret)) {
            const right = try self.parseBitAnd(decl_id);
            left = try self.makeBin(.bit_xor, left, right);
        }
        return left;
    }

    fn parseBitAnd(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseShift(decl_id);
        while (self.match(.amp)) {
            const right = try self.parseShift(decl_id);
            left = try self.makeBin(.bit_and, left, right);
        }
        return left;
    }

    fn parseShift(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseAdd(decl_id);
        while (self.check(.lt_lt) or self.check(.gt_gt)) {
            const op: ast.BinOp = if (self.advance().kind == .lt_lt) .shl else .shr;
            const right = try self.parseAdd(decl_id);
            left = try self.makeBin(op, left, right);
        }
        return left;
    }

    fn parseAdd(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseMul(decl_id);
        while (self.check(.plus) or self.check(.minus) or self.check(.plus_pct) or self.check(.minus_pct)) {
            const op: ast.BinOp = switch (self.advance().kind) {
                .plus => .add,
                .minus => .sub,
                .plus_pct => .add_wrap,
                .minus_pct => .sub_wrap,
                else => unreachable,
            };
            const right = try self.parseMul(decl_id);
            left = try self.makeBin(op, left, right);
        }
        return left;
    }

    fn parseMul(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var left = try self.parseUnary(decl_id);
        while (self.check(.star) or self.check(.star_pct) or self.check(.slash) or self.check(.percent)) {
            const op: ast.BinOp = switch (self.advance().kind) {
                .star => .mul,
                .star_pct => .mul_wrap,
                .slash => .div,
                .percent => .mod,
                else => unreachable,
            };
            const right = try self.parseUnary(decl_id);
            left = try self.makeBin(op, left, right);
        }
        return left;
    }

    fn parseUnary(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        const tok = self.peek();
        if (self.match(.minus)) {
            const op = try self.parseUnary(decl_id);
            const e = try self.allocator.create(ast.Expr);
            e.* = .{ .unary = .{ .op = .neg, .operand = op, .span = tok.span } };
            return e;
        }
        if (self.match(.bang)) {
            const op = try self.parseUnary(decl_id);
            const e = try self.allocator.create(ast.Expr);
            e.* = .{ .unary = .{ .op = .not, .operand = op, .span = tok.span } };
            return e;
        }
        if (self.match(.tilde)) {
            const op = try self.parseUnary(decl_id);
            const e = try self.allocator.create(ast.Expr);
            e.* = .{ .unary = .{ .op = .bit_not, .operand = op, .span = tok.span } };
            return e;
        }
        if (self.match(.amp)) {
            const op = try self.parseUnary(decl_id);
            const e = try self.allocator.create(ast.Expr);
            e.* = .{ .addr_of = .{ .operand = op, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_try)) {
            const op = try self.parseUnary(decl_id);
            const e = try self.allocator.create(ast.Expr);
            e.* = .{ .try_expr = .{ .operand = op, .span = tok.span } };
            return e;
        }
        return self.parsePostfix(decl_id);
    }

    fn parsePostfix(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        var expr = try self.parsePrimary(decl_id);
        while (true) {
            if (self.match(.dot)) {
                if (self.match(.star)) {
                    const sspan = self.tokens.items[self.pos - 1].span;
                    const e = try self.allocator.create(ast.Expr);
                    e.* = .{ .deref = .{ .operand = expr, .span = sspan } };
                    expr = e;
                    continue;
                }
                if (self.match(.question)) {
                    const qspan = self.tokens.items[self.pos - 1].span;
                    const e = try self.allocator.create(ast.Expr);
                    e.* = .{ .field = .{ .object = expr, .name = "?", .span = qspan } };
                    expr = e;
                    continue;
                }
                const f = try self.expect(decl_id, .ident, "expected field name after '.'");
                if (self.match(.lparen) and expr.* == .ident) {
                    var args = std.ArrayList(*ast.Expr).init(self.allocator);
                    if (!self.check(.rparen)) {
                        while (true) {
                            try args.append(try self.parseExpr(decl_id));
                            if (!self.match(.comma)) break;
                            if (self.check(.rparen)) break;
                        }
                    }
                    _ = try self.expect(decl_id, .rparen, "expected ')' after argument list");
                    const qname = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ expr.ident.name, f.lexeme });
                    const e = try self.allocator.create(ast.Expr);
                    e.* = .{ .call = .{ .callee = qname, .args = try args.toOwnedSlice(), .span = expr.span() } };
                    expr = e;
                } else {
                    const e = try self.allocator.create(ast.Expr);
                    e.* = .{ .field = .{ .object = expr, .name = f.lexeme, .span = f.span } };
                    expr = e;
                }
            } else if (self.match(.lbracket)) {
                const idx = try self.parseExpr(decl_id);
                if (self.match(.dot_dot)) {
                    const end_e = try self.parseExpr(decl_id);
                    _ = try self.expect(decl_id, .rbracket, "expected ']' after slice expression");
                    const e = try self.allocator.create(ast.Expr);
                    e.* = .{ .slice_expr = .{ .object = expr, .start = idx, .end = end_e, .span = expr.span() } };
                    expr = e;
                } else {
                    _ = try self.expect(decl_id, .rbracket, "expected ']' after index expression");
                    const e = try self.allocator.create(ast.Expr);
                    e.* = .{ .index = .{ .object = expr, .idx = idx, .span = expr.span() } };
                    expr = e;
                }
            } else if (self.match(.kw_catch)) {
                var err_bind: ?[]const u8 = null;
                if (self.match(.pipe)) {
                    const eb = try self.expect(decl_id, .ident, "expected error binding name inside '|...|'");
                    _ = try self.expect(decl_id, .pipe, "expected closing '|'");
                    err_bind = eb.lexeme;
                }
                var fb_expr: ?*ast.Expr = null;
                var fb_stmts: []const *ast.Stmt = &.{};
                if (self.check(.lbrace)) {
                    fb_stmts = try self.parseBlock(decl_id);
                } else {
                    fb_expr = try self.parseUnary(decl_id);
                }
                const e = try self.allocator.create(ast.Expr);
                e.* = .{ .catch_expr = .{
                    .operand = expr,
                    .err_binding = err_bind,
                    .fallback_expr = fb_expr,
                    .fallback_stmts = fb_stmts,
                    .span = expr.span(),
                } };
                expr = e;
            } else {
                break;
            }
        }
        return expr;
    }

    fn parsePrimary(self: *Parser, decl_id: []const u8) anyerror!*ast.Expr {
        const tok = self.peek();
        const e = try self.allocator.create(ast.Expr);

        if (self.match(.int_lit)) {
            const uval = lexer.parseIntLiteralU128(tok.lexeme) catch 0;
            const v: i128 = if (uval <= @as(u128, @intCast(std.math.maxInt(i128)))) @intCast(uval) else std.math.maxInt(i128);
            e.* = .{ .int_lit = .{ .raw = tok.lexeme, .value = v, .span = tok.span } };
            return e;
        }
        if (self.match(.float_lit)) {
            const cleaned = try stripUnderscores(self.allocator, tok.lexeme);
            const fv = std.fmt.parseFloat(f64, cleaned) catch 0.0;
            e.* = .{ .float_lit = .{ .raw = tok.lexeme, .value = fv, .span = tok.span } };
            return e;
        }
        if (self.match(.string_lit)) {
            e.* = .{ .string_lit = .{ .raw = tok.lexeme, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_true)) {
            e.* = .{ .bool_lit = .{ .value = true, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_false)) {
            e.* = .{ .bool_lit = .{ .value = false, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_null)) {
            e.* = .{ .null_lit = .{ .span = tok.span } };
            return e;
        }
        if (self.match(.kw_result)) {
            e.* = .{ .result_ref = .{ .span = tok.span } };
            return e;
        }
        if (self.match(.kw_old)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after 'old'");
            const inner = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after 'old' argument");
            e.* = .{ .old_expr = .{ .inner = inner, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_comptime)) {
            if (self.check(.lbrace)) {
                const stmts = try self.parseBlock(decl_id);
                e.* = .{ .comptime_expr = .{ .stmts = stmts, .span = tok.span } };
                return e;
            } else {
                const inner = try self.parseExpr(decl_id);
                e.* = .{ .comptime_expr = .{ .expr = inner, .span = tok.span } };
                return e;
            }
        }
        if (self.match(.kw_cfg_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@cfg'");
            const key_tok = try self.expect(decl_id, .ident, "expected predicate key in '@cfg(...)'");
            var val_str: ?[]const u8 = null;
            if (self.match(.eq_eq)) {
                const vtok = try self.expect(decl_id, .string_lit, "expected string literal after '==' in '@cfg'");
                const raw = vtok.lexeme;
                val_str = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') raw[1 .. raw.len - 1] else raw;
            }
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@cfg' predicate");
            e.* = .{ .cfg_expr = .{ .key = key_tok.lexeme, .value = val_str, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_byteswap_builtin) or self.match(.kw_clz_builtin) or self.match(.kw_ctz_builtin) or self.match(.kw_popcount_builtin)) {
            const bkind: ast.BitBuiltinKind = switch (tok.kind) {
                .kw_byteswap_builtin => .byte_swap,
                .kw_clz_builtin => .clz,
                .kw_ctz_builtin => .ctz,
                .kw_popcount_builtin => .pop_count,
                else => unreachable,
            };
            _ = try self.expect(decl_id, .lparen, "expected '(' after bit builtin");
            const arg = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after bit builtin argument");
            e.* = .{ .bit_builtin = .{ .kind = bkind, .operand = arg, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_embedfile_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@embedFile'");
            const ptok = try self.expect(decl_id, .string_lit, "expected relative path string literal in '@embedFile(...)'");
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@embedFile' argument");
            const raw = ptok.lexeme;
            const path_str = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') raw[1 .. raw.len - 1] else raw;
            e.* = .{ .embed_file_expr = .{ .path_raw = path_str, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_ptr_cast_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@ptrCast'");
            const tgt = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' after target type in '@ptrCast'");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@ptrCast' arguments");
            e.* = .{ .ptr_cast = .{ .target = tgt, .value = val, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_int_from_ptr_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@intFromPtr'");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@intFromPtr' argument");
            e.* = .{ .int_from_ptr = .{ .value = val, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_ptr_from_int_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@ptrFromInt'");
            const tgt = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' after target type in '@ptrFromInt'");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@ptrFromInt' arguments");
            e.* = .{ .ptr_from_int = .{ .target = tgt, .value = val, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_slice_from_raw_parts_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@sliceFromRawParts'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' after pointer in '@sliceFromRawParts'");
            const len_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@sliceFromRawParts' arguments");
            e.* = .{ .slice_from_raw_parts = .{ .ptr = ptr_e, .len = len_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_sizeof_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@sizeOf'");
            const tgt = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@sizeOf' argument");
            e.* = .{ .size_of_expr = .{ .target = tgt, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_alignof_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@alignOf'");
            const tgt = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@alignOf' argument");
            e.* = .{ .align_of_expr = .{ .target = tgt, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_offsetof_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@offsetOf'");
            const tgt = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' after type in '@offsetOf'");
            const ftok = try self.expect(decl_id, .string_lit, "expected field name string literal in '@offsetOf'");
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@offsetOf' arguments");
            const raw = ftok.lexeme;
            const fname = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') raw[1 .. raw.len - 1] else raw;
            e.* = .{ .offset_of_expr = .{ .target = tgt, .field_name = fname, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_volatile_load_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@volatileLoad'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@volatileLoad' argument");
            e.* = .{ .volatile_load = .{ .ptr = ptr_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_volatile_store_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@volatileStore'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' after pointer in '@volatileStore'");
            const val_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@volatileStore' arguments");
            e.* = .{ .volatile_store = .{ .ptr = ptr_e, .value = val_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_bit_cast_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@bitCast'");
            const tgt = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' after target type in '@bitCast'");
            const val_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@bitCast' arguments");
            e.* = .{ .bit_cast = .{ .target = tgt, .value = val_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_atomic_load_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@atomicLoad'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicLoad'");
            const ord_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@atomicLoad'");
            e.* = .{ .atomic_load = .{ .ptr = ptr_e, .order = ord_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_atomic_store_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@atomicStore'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicStore'");
            const val_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicStore'");
            const ord_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@atomicStore'");
            e.* = .{ .atomic_store = .{ .ptr = ptr_e, .value = val_e, .order = ord_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_atomic_cas_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@atomicCas'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicCas'");
            const exp_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicCas'");
            const des_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicCas'");
            const ok_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicCas'");
            const fail_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@atomicCas'");
            e.* = .{ .atomic_cas = .{ .ptr = ptr_e, .expected = exp_e, .desired = des_e, .ok_order = ok_e, .fail_order = fail_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_atomic_rmw_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@atomicRmw'");
            const ptr_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicRmw'");
            const op_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicRmw'");
            const val_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@atomicRmw'");
            const ord_e = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@atomicRmw'");
            e.* = .{ .atomic_rmw = .{ .ptr = ptr_e, .op = op_e, .value = val_e, .order = ord_e, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_fn_addr_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@fnAddr'");
            const fn_tok = try self.expect(decl_id, .ident, "expected function identifier in '@fnAddr'");
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@fnAddr'");
            e.* = .{ .fn_addr = .{ .fn_name = fn_tok.lexeme, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_as_builtin)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after '@as'");
            const target = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .comma, "expected ',' in '@as(T, expr)'");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after '@as' arguments");
            e.* = .{ .as_expr = .{ .target = target, .value = val, .span = tok.span } };
            return e;
        }
        if (self.match(.lparen)) {
            const inner = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after parenthesized expression");
            return inner;
        }
        if (self.match(.kw_match)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after match");
            const subj = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after match subject");
            const arms = try self.parseMatchArms(decl_id);
            e.* = .{ .match_expr = .{ .subject = subj, .arms = arms, .span = tok.span } };
            return e;
        }
        if (self.match(.lbracket)) {
            var elems = std.ArrayList(*ast.Expr).init(self.allocator);
            var repeat_count: ?usize = null;
            if (!self.check(.rbracket)) {
                const first = try self.parseExpr(decl_id);
                try elems.append(first);
                if (self.match(.semicolon)) {
                    const cnt_tok = try self.expect(decl_id, .int_lit, "expected integer repeat count after ';' in array literal");
                    const cnt_val = lexer.parseIntLiteralU128(cnt_tok.lexeme) catch 0;
                    repeat_count = @intCast(cnt_val);
                } else if (self.match(.comma)) {
                    while (!self.check(.rbracket)) {
                        try elems.append(try self.parseExpr(decl_id));
                        if (!self.match(.comma)) break;
                    }
                }
            }
            _ = try self.expect(decl_id, .rbracket, "expected ']' after array literal");
            e.* = .{ .array_lit = .{ .elems = try elems.toOwnedSlice(), .repeat_count = repeat_count, .span = tok.span } };
            return e;
        }
        if (self.match(.dot)) {
            const vname = try self.expect(decl_id, .ident, "expected variant name after '.'");
            var payload: ?*ast.Expr = null;
            if (self.match(.lparen)) {
                payload = try self.parseExpr(decl_id);
                _ = try self.expect(decl_id, .rparen, "expected ')' after variant payload");
            }
            e.* = .{ .variant_lit = .{ .enum_name = null, .variant_name = vname.lexeme, .payload = payload, .span = tok.span } };
            return e;
        }
        if (self.match(.kw_error)) {
            _ = try self.expect(decl_id, .dot, "expected '.' after 'error'");
            const ename = try self.expect(decl_id, .ident, "expected error tag name");
            e.* = .{ .error_val = .{ .name = ename.lexeme, .span = tok.span } };
            return e;
        }
        if (self.match(.ident)) {
            // Qualified method call: Type.method(...)
            if (self.check(.dot) and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .lparen) {
                _ = self.advance(); // .
                const mname = self.advance(); // method
                _ = self.advance(); // (
                var args = std.ArrayList(*ast.Expr).init(self.allocator);
                if (!self.check(.rparen)) {
                    while (true) {
                        try args.append(try self.parseExpr(decl_id));
                        if (!self.match(.comma)) break;
                        if (self.check(.rparen)) break;
                    }
                }
                _ = try self.expect(decl_id, .rparen, "expected ')' after argument list");
                const qname = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ tok.lexeme, mname.lexeme });
                e.* = .{ .call = .{ .callee = qname, .args = try args.toOwnedSlice(), .span = tok.span } };
                return e;
            }
            // Arena(T).init() / Arena(alias.T).init() / Arena(T).withCapacity(cap)
            if (std.mem.eql(u8, tok.lexeme, "Arena") and self.check(.lparen) and
                self.peekAt(1).kind == .ident and
                ((self.peekAt(2).kind == .rparen and self.peekAt(3).kind == .dot and self.peekAt(4).kind == .ident and self.peekAt(5).kind == .lparen) or
                    (self.peekAt(2).kind == .dot and self.peekAt(3).kind == .ident and self.peekAt(4).kind == .rparen and self.peekAt(5).kind == .dot and self.peekAt(6).kind == .ident and self.peekAt(7).kind == .lparen)))
            {
                _ = self.advance(); // (
                const targ0 = self.advance(); // T or alias
                var targ_name = targ0.lexeme;
                if (self.match(.dot)) {
                    const targ1 = self.advance();
                    targ_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ targ0.lexeme, targ1.lexeme });
                }
                _ = self.advance(); // )
                _ = self.advance(); // .
                const mname = self.advance(); // init / withCapacity
                _ = self.advance(); // (
                var args = std.ArrayList(*ast.Expr).init(self.allocator);
                if (!self.check(.rparen)) {
                    while (true) {
                        try args.append(try self.parseExpr(decl_id));
                        if (!self.match(.comma)) break;
                        if (self.check(.rparen)) break;
                    }
                }
                _ = try self.expect(decl_id, .rparen, "expected ')' after Arena method arguments");
                const qname = try std.fmt.allocPrint(self.allocator, "Arena.{s}", .{mname.lexeme});
                const targs = try self.allocator.alloc([]const u8, 1);
                targs[0] = targ_name;
                e.* = .{ .call = .{ .callee = qname, .type_arg = targ_name, .type_args = targs, .args = try args.toOwnedSlice(), .span = tok.span } };
                return e;
            }
            // Generic instantiation call: foo(ConcreteType1, ...)(args...)
            if (self.check(.lparen)) {
                var look: usize = 1;
                var is_gen_call = false;
                while (self.peekAt(look).kind == .ident) {
                    look += 1;
                    if (self.peekAt(look).kind == .comma) {
                        look += 1;
                        continue;
                    }
                    if (self.peekAt(look).kind == .rparen and self.peekAt(look + 1).kind == .lparen) {
                        is_gen_call = true;
                    }
                    break;
                }
                if (is_gen_call) {
                    _ = self.advance(); // (
                    var targs = std.ArrayList([]const u8).init(self.allocator);
                    while (true) {
                        const targ = try self.expect(decl_id, .ident, "expected type argument");
                        try targs.append(targ.lexeme);
                        if (!self.match(.comma)) break;
                    }
                    _ = try self.expect(decl_id, .rparen, "expected ')' after type arguments");
                    _ = try self.expect(decl_id, .lparen, "expected '(' for call arguments");
                    var args = std.ArrayList(*ast.Expr).init(self.allocator);
                    if (!self.check(.rparen)) {
                        while (true) {
                            try args.append(try self.parseExpr(decl_id));
                            if (!self.match(.comma)) break;
                            if (self.check(.rparen)) break;
                        }
                    }
                    _ = try self.expect(decl_id, .rparen, "expected ')' after argument list");
                    const targs_slice = try targs.toOwnedSlice();
                    e.* = .{ .call = .{ .callee = tok.lexeme, .type_arg = if (targs_slice.len > 0) targs_slice[0] else null, .type_args = targs_slice, .args = try args.toOwnedSlice(), .span = tok.span } };
                    return e;
                }
            }
            // Function call
            if (self.match(.lparen)) {
                var args = std.ArrayList(*ast.Expr).init(self.allocator);
                if (!self.check(.rparen)) {
                    while (true) {
                        try args.append(try self.parseExpr(decl_id));
                        if (!self.match(.comma)) break;
                        if (self.check(.rparen)) break;
                    }
                }
                _ = try self.expect(decl_id, .rparen, "expected ')' after argument list");
                e.* = .{ .call = .{ .callee = tok.lexeme, .args = try args.toOwnedSlice(), .span = tok.span } };
                return e;
            }
            // Struct init: Name { .field = val, ... }
            if (self.check(.lbrace) and self.peekAt(1).kind == .dot) {
                _ = self.advance(); // {
                var fields = std.ArrayList(ast.FieldInit).init(self.allocator);
                while (!self.check(.rbrace) and !self.check(.eof)) {
                    _ = try self.expect(decl_id, .dot, "expected '.' before struct field initializer");
                    const fname = try self.expect(decl_id, .ident, "expected field name");
                    _ = try self.expect(decl_id, .eq, "expected '=' in field initializer");
                    const fval = try self.parseExpr(decl_id);
                    _ = self.match(.comma);
                    try fields.append(.{ .name = fname.lexeme, .value = fval });
                }
                _ = try self.expect(decl_id, .rbrace, "expected '}' after struct initializer");
                e.* = .{ .struct_init = .{ .type_name = tok.lexeme, .fields = try fields.toOwnedSlice(), .span = tok.span } };
                return e;
            }
            e.* = .{ .ident = .{ .name = tok.lexeme, .span = tok.span } };
            return e;
        }

        try self.report(decl_id, "E_SYNTAX", tok, "expected expression");
        return error.ParseError;
    }

    fn makeBin(self: *Parser, op: ast.BinOp, left: *ast.Expr, right: *ast.Expr) !*ast.Expr {
        const e = try self.allocator.create(ast.Expr);
        e.* = .{ .binary = .{ .op = op, .left = left, .right = right, .span = left.span() } };
        return e;
    }
};

fn isPrimitiveTypeName(name: []const u8) bool {
    const prims = [_][]const u8{
        "void", "bool", "i8", "i16", "i32", "i64", "i128",
        "u8",   "u16",  "u32", "u64", "u128", "usize", "isize",
        "f32",  "f64",
    };
    for (prims) |p| {
        if (std.mem.eql(u8, name, p)) return true;
    }
    return false;
}

fn stripUnderscores(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    for (s) |ch| {
        if (ch != '_') try out.append(ch);
    }
    return try out.toOwnedSlice();
}

test "parser 12-level operator precedence and exact decl_span" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        \\/// Computes bitwise combo
        \\pub impl fn f(a: i64, b: i64, c: i64) -> i64 caps(pure) {
        \\    let x: i64 = a | b & c;
        \\    let y: i64 = a + b << 1;
        \\    return x + y;
        \\}
    ;
    var diags = diag.DiagList.init(a);
    var p = try Parser.init(a, "prec.jig", src, &diags);
    const mod = try p.parseModule();
    try std.testing.expect(!p.had_error);
    try std.testing.expectEqual(@as(usize, 1), mod.decls.len);

    const fdecl = mod.decls[0].impl_fn;
    try std.testing.expectEqualStrings("Computes bitwise combo", fdecl.doc_comment.?);
    const extracted = src[fdecl.decl_span.byte_start..fdecl.decl_span.byte_end];
    try std.testing.expect(std.mem.startsWith(u8, extracted, "pub impl fn f("));
    try std.testing.expect(std.mem.endsWith(u8, extracted, "}"));

    // `a | b & c` -> `bit_or(a, bit_and(b, c))`
    const x_expr = fdecl.body[0].let_stmt.value;
    try std.testing.expectEqual(ast.BinOp.bit_or, x_expr.binary.op);
    try std.testing.expectEqual(ast.BinOp.bit_and, x_expr.binary.right.binary.op);

    // `a + b << 1` -> `shl(add(a, b), 1)`
    const y_expr = fdecl.body[1].let_stmt.value;
    try std.testing.expectEqual(ast.BinOp.shl, y_expr.binary.op);
    try std.testing.expectEqual(ast.BinOp.add, y_expr.binary.left.binary.op);
}
