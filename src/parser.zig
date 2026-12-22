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
            if (k == .kw_spec or k == .kw_impl or k == .kw_struct or k == .kw_enum or
                k == .kw_interface or k == .kw_error or k == .kw_const or
                k == .kw_var or k == .kw_pub or k == .kw_unsafe or k == .kw_import or k == .doc_comment)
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
        if (self.match(.kw_struct)) {
            return .{ .struct_decl = try self.parseStructDecl(is_pub, start_tok, doc) };
        }
        if (self.match(.kw_interface)) {
            return .{ .interface_decl = try self.parseInterfaceDecl(start_tok, doc) };
        }
        if (self.match(.kw_const)) {
            return .{ .const_decl = try self.parseConstDecl(is_pub) };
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
        try self.report("<module>", "E_SYNTAX", tok, "expected top-level declaration (`spec fn`, `impl fn`, `struct`, `interface`, `const`, or `unsafe var`)");
        return error.ParseError;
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
        if (self.match(.lparen)) {
            const gp_name = try self.expect(name_tok.lexeme, .ident, "expected generic type parameter name");
            _ = try self.expect(name_tok.lexeme, .colon, "expected ':' before interface constraint");
            const gp_iface = try self.expect(name_tok.lexeme, .ident, "expected interface constraint name");
            _ = try self.expect(name_tok.lexeme, .rparen, "expected ')' after generic parameter");
            gparam = .{ .name = gp_name.lexeme, .iface_name = gp_iface.lexeme };
        }
        _ = try self.expect(name_tok.lexeme, .lbrace, "expected '{' in struct declaration");
        var fields = std.ArrayList(ast.StructField).init(self.allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            _ = self.match(.kw_pub);
            const fname = try self.expect(name_tok.lexeme, .ident, "expected field name");
            _ = try self.expect(name_tok.lexeme, .colon, "expected ':' after field name");
            const ftype = try self.parseTypeExpr(name_tok.lexeme);
            _ = self.match(.comma);
            try fields.append(.{
                .name = fname.lexeme,
                .type_expr = ftype,
                .span = fname.span,
            });
        }
        const close_tok = try self.expect(name_tok.lexeme, .rbrace, "expected '}' to close struct declaration");
        return .{
            .is_pub = is_pub,
            .name = name_tok.lexeme,
            .generic_param = gparam,
            .fields = try fields.toOwnedSlice(),
            .span = name_tok.span,
            .decl_span = self.makeDeclSpan(start_tok, close_tok),
            .doc_comment = doc,
        };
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
            _ = try self.expect(mname.lexeme, .semicolon, "expected ';'");
            try methods.append(.{
                .name = mname.lexeme,
                .params = try params.toOwnedSlice(),
                .ret_type = rt,
                .caps = try caps.toOwnedSlice(),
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

    fn parseFnDecl(self: *Parser, is_spec: bool, is_pub: bool, start_tok: lexer.Token, doc: ?[]const u8) !ast.FnDecl {
        _ = try self.expect("<fn>", .kw_fn, "expected 'fn' after 'spec'/'impl'");
        const name_tok = try self.expect("<fn>", .ident, "expected function name");
        var decl_id = name_tok.lexeme;
        if (self.match(.dot)) {
            const m_tok = try self.expect(decl_id, .ident, "expected method name after '.'");
            decl_id = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name_tok.lexeme, m_tok.lexeme });
        }

        var gparam: ?ast.GenericParam = null;
        if (self.check(.lparen) and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .colon and self.peekAt(3).kind == .ident and self.peekAt(4).kind == .rparen and self.peekAt(5).kind == .lparen) {
            _ = self.advance(); // (
            const gp_name = self.advance();
            _ = self.advance(); // :
            const gp_iface = self.advance();
            _ = self.advance(); // )
            gparam = .{ .name = gp_name.lexeme, .iface_name = gp_iface.lexeme };
        }
        _ = try self.expect(decl_id, .lparen, "expected '(' after function name");
        var params = std.ArrayList(ast.Param).init(self.allocator);
        if (!self.check(.rparen)) {
            while (true) {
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
            .name = decl_id,
            .generic_param = gparam,
            .params = try params.toOwnedSlice(),
            .ret_type = ret_type,
            .caps = try caps.toOwnedSlice(),
            .contracts = try contracts.toOwnedSlice(),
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
        if (self.match(.lbracket)) {
            _ = try self.expect(decl_id, .rbracket, "expected ']' in slice type");
            const is_const = self.match(.kw_const);
            const inner = try self.parseTypeExpr(decl_id);
            const t = try self.allocator.create(ast.TypeExpr);
            t.* = .{ .kind = .slice, .name = "[]", .is_const = is_const, .inner = inner, .span = tok.span };
            return t;
        }
        const ident_tok = try self.expect(decl_id, .ident, "expected type name");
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
        const is_prim = isPrimitiveTypeName(ident_tok.lexeme);
        const t = try self.allocator.create(ast.TypeExpr);
        t.* = .{
            .kind = if (is_prim) .primitive else .named,
            .name = ident_tok.lexeme,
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
            _ = try self.expect(decl_id, .eq, "expected '=' in let statement");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after let statement");
            s.* = .{ .let_stmt = .{ .name = name_tok.lexeme, .type_expr = te, .value = val, .span = tok.span } };
            return s;
        }
        if (self.match(.kw_var)) {
            const name_tok = try self.expect(decl_id, .ident, "expected variable name after 'var'");
            var te: ?*ast.TypeExpr = null;
            if (self.match(.colon)) te = try self.parseTypeExpr(decl_id);
            _ = try self.expect(decl_id, .eq, "expected '=' in var statement");
            const val = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .semicolon, "expected ';' after var statement");
            s.* = .{ .var_stmt = .{ .name = name_tok.lexeme, .type_expr = te, .value = val, .span = tok.span } };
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
        if (self.match(.kw_assert)) {
            _ = try self.expect(decl_id, .lparen, "expected '(' after assert");
            const cond = try self.parseExpr(decl_id);
            _ = try self.expect(decl_id, .rparen, "expected ')' after assert condition");
            _ = try self.expect(decl_id, .semicolon, "expected ';' after assert");
            s.* = .{ .assert_stmt = .{ .cond = cond, .span = tok.span } };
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
            // Generic instantiation call: foo(ConcreteType)(args...)
            if (self.check(.lparen) and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .rparen and self.peekAt(3).kind == .lparen) {
                _ = self.advance(); // (
                const targ = self.advance(); // ConcreteType
                _ = self.advance(); // )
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
                e.* = .{ .call = .{ .callee = tok.lexeme, .type_arg = targ.lexeme, .args = try args.toOwnedSlice(), .span = tok.span } };
                return e;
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
