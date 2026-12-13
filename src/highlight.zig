//! Built-in syntax highlighting for text previews (ranger relies on external
//! `highlight`/`pygmentize`/`bat` through scope.sh for this).
//!
//! A small table-driven lexer handles C-like, script and markup languages;
//! a few formats (markdown, diff, ini, json, html) have dedicated rules.
const std = @import("std");
const util = @import("util.zig");
const Token = @import("colorscheme.zig").Token;
const preview = @import("preview.zig");
const Builder = preview.Builder;

pub const Lang = enum {
    none,
    c,
    cpp,
    zig,
    rust,
    go,
    python,
    shell,
    javascript,
    typescript,
    java,
    kotlin,
    csharp,
    swift,
    ruby,
    lua,
    perl,
    php,
    sql,
    haskell,
    lisp,
    nim,
    makefile,
    cmake,
    dockerfile,
    vim,
    html,
    xml,
    css,
    json,
    yaml,
    toml,
    ini,
    markdown,
    diff,
    tex,
    r,
    julia,
    dart,
    scala,
    elixir,
    erlang,
    ocaml,
    fortran,
    @"asm",
    nix,
    proto,
    graphql,
    terraform,
    powershell,
    batch,
    meson,
};

const Spec = struct {
    line_comments: []const []const u8 = &.{},
    block_comments: []const [2][]const u8 = &.{},
    strings: []const u8 = "\"'",
    /// Python-style triple quoted strings.
    triple: bool = false,
    /// Backtick strings that may span lines (JS template literals, Go raw).
    backtick: bool = false,
    keywords: []const []const u8 = &.{},
    types: []const []const u8 = &.{},
    constants: []const []const u8 = &.{},
    builtins: []const []const u8 = &.{},
    preproc: ?u8 = null,
    /// `$var` and `${...}` are variables (shell, make, perl, php).
    dollar_vars: bool = false,
    /// `@name` decorators/builtins.
    at_builtins: bool = false,
    icase: bool = false,
    /// Identifiers starting with an upper case letter are types.
    caps_types: bool = false,
    /// Lisp-like: allow '-' in identifiers.
    dash_ident: bool = false,
};

const c_kw = [_][]const u8{ "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto", "if", "inline", "register", "restrict", "return", "sizeof", "static", "struct", "switch", "typedef", "union", "volatile", "while", "_Alignas", "_Alignof", "_Atomic", "_Generic", "_Noreturn", "_Static_assert", "_Thread_local" };
const cpp_kw = [_][]const u8{ "alignas", "alignof", "and", "asm", "auto", "break", "case", "catch", "class", "const", "consteval", "constexpr", "constinit", "const_cast", "continue", "co_await", "co_return", "co_yield", "decltype", "default", "delete", "do", "dynamic_cast", "else", "enum", "explicit", "export", "extern", "final", "for", "friend", "goto", "if", "inline", "mutable", "namespace", "new", "noexcept", "not", "operator", "or", "override", "private", "protected", "public", "register", "reinterpret_cast", "requires", "return", "sizeof", "static", "static_assert", "static_cast", "struct", "switch", "template", "this", "throw", "try", "typedef", "typeid", "typename", "union", "using", "virtual", "volatile", "while" };
const c_types = [_][]const u8{ "void", "char", "short", "int", "long", "float", "double", "signed", "unsigned", "bool", "_Bool", "size_t", "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "uintptr_t", "intptr_t", "ptrdiff_t", "wchar_t", "FILE", "off_t", "pid_t", "string", "vector", "map", "std" };
const c_const = [_][]const u8{ "NULL", "true", "false", "nullptr", "EOF", "stdin", "stdout", "stderr" };

const zig_kw = [_][]const u8{ "addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm", "break", "callconv", "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export", "extern", "fn", "for", "if", "inline", "linksection", "noalias", "noinline", "nosuspend", "opaque", "or", "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch", "test", "threadlocal", "try", "union", "unreachable", "usingnamespace", "var", "volatile", "while" };
const zig_types = [_][]const u8{ "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64", "i128", "u128", "isize", "usize", "c_int", "c_uint", "c_long", "c_ulong", "c_char", "f16", "f32", "f64", "f80", "f128", "bool", "void", "noreturn", "type", "anyerror", "anyopaque", "comptime_int", "comptime_float", "u1", "u2", "u3", "u4", "u5", "u6", "u7", "u21", "u29" };
const zig_const = [_][]const u8{ "true", "false", "null", "undefined" };

const rust_kw = [_][]const u8{ "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "type", "unsafe", "use", "where", "while", "yield" };
const rust_types = [_][]const u8{ "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize", "f32", "f64", "bool", "char", "str", "String", "Vec", "Option", "Result", "Box", "Rc", "Arc", "HashMap" };
const rust_const = [_][]const u8{ "true", "false", "None", "Some", "Ok", "Err" };

const go_kw = [_][]const u8{ "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var" };
const go_types = [_][]const u8{ "bool", "byte", "complex64", "complex128", "error", "float32", "float64", "int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "any" };
const go_const = [_][]const u8{ "true", "false", "nil", "iota" };
const go_builtins = [_][]const u8{ "append", "cap", "close", "complex", "copy", "delete", "imag", "len", "make", "new", "panic", "print", "println", "real", "recover" };

const py_kw = [_][]const u8{ "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield", "match", "case" };
const py_const = [_][]const u8{ "True", "False", "None", "self", "cls" };
const py_builtins = [_][]const u8{ "abs", "all", "any", "bool", "bytes", "callable", "chr", "dict", "dir", "enumerate", "filter", "float", "format", "frozenset", "getattr", "hasattr", "hash", "help", "hex", "id", "input", "int", "isinstance", "issubclass", "iter", "len", "list", "map", "max", "min", "next", "object", "open", "ord", "pow", "print", "property", "range", "repr", "reversed", "round", "set", "setattr", "slice", "sorted", "staticmethod", "str", "sum", "super", "tuple", "type", "vars", "zip", "Exception", "ValueError", "TypeError", "KeyError", "IndexError", "OSError", "RuntimeError" };

const sh_kw = [_][]const u8{ "if", "then", "else", "elif", "fi", "case", "esac", "for", "while", "until", "do", "done", "in", "function", "select", "return", "break", "continue", "local", "export", "readonly", "declare", "typeset", "unset", "shift", "exit", "trap", "source", "eval", "exec" };
const sh_builtins = [_][]const u8{ "echo", "printf", "read", "cd", "pwd", "test", "set", "alias", "command", "type", "true", "false", "getopts", "wait", "kill", "let", "mapfile", "ulimit", "umask" };

const js_kw = [_][]const u8{ "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "export", "extends", "finally", "for", "from", "function", "get", "if", "import", "in", "instanceof", "let", "new", "of", "return", "set", "static", "super", "switch", "this", "throw", "try", "typeof", "var", "void", "while", "with", "yield", "interface", "type", "enum", "implements", "namespace", "declare", "abstract", "readonly", "private", "public", "protected", "as", "keyof" };
const js_const = [_][]const u8{ "true", "false", "null", "undefined", "NaN", "Infinity" };
const js_types = [_][]const u8{ "string", "number", "boolean", "any", "unknown", "never", "object", "symbol", "bigint", "Array", "Promise", "Map", "Set", "Object", "Date", "RegExp", "Error" };

const java_kw = [_][]const u8{ "abstract", "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else", "enum", "extends", "final", "finally", "for", "goto", "if", "implements", "import", "instanceof", "interface", "native", "new", "package", "private", "protected", "public", "return", "static", "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try", "volatile", "while", "var", "record", "sealed", "permits", "yield", "fun", "val", "when", "object", "companion", "data", "override", "open", "internal", "lateinit", "suspend", "namespace", "using", "out", "ref", "readonly", "struct", "async", "await", "is", "as", "in", "lock", "sizeof", "typeof", "checked", "unchecked", "params", "partial", "virtual", "sealed", "operator", "implicit", "explicit", "event", "delegate", "where", "get", "set", "let", "func", "guard", "defer", "init", "deinit", "extension", "protocol", "self", "Self", "inout", "mutating", "def", "lazy", "case", "match", "trait", "with", "forSome", "implicit", "type" };
const java_types = [_][]const u8{ "boolean", "byte", "char", "short", "int", "long", "float", "double", "void", "String", "Integer", "Long", "Boolean", "Object", "List", "Map", "Set", "Int", "Unit", "Any", "Double", "Float", "Char", "bool", "decimal", "object", "string", "uint", "ulong", "ushort", "sbyte", "dynamic", "Array", "Optional" };
const java_const = [_][]const u8{ "true", "false", "null", "nil", "None", "Some" };

const ruby_kw = [_][]const u8{ "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end", "ensure", "for", "if", "in", "module", "next", "not", "or", "redo", "rescue", "retry", "return", "self", "super", "then", "undef", "unless", "until", "when", "while", "yield", "require", "include", "extend", "attr_accessor", "attr_reader", "attr_writer", "private", "protected", "public" };
const ruby_const = [_][]const u8{ "true", "false", "nil" };

const lua_kw = [_][]const u8{ "and", "break", "do", "else", "elseif", "end", "for", "function", "goto", "if", "in", "local", "not", "or", "repeat", "return", "then", "until", "while" };
const lua_const = [_][]const u8{ "true", "false", "nil" };
const lua_builtins = [_][]const u8{ "print", "pairs", "ipairs", "require", "type", "tostring", "tonumber", "setmetatable", "getmetatable", "pcall", "error", "assert", "select", "next", "rawget", "rawset", "table", "string", "math", "os", "io" };

const perl_kw = [_][]const u8{ "my", "our", "local", "sub", "if", "elsif", "else", "unless", "while", "until", "for", "foreach", "do", "last", "next", "redo", "return", "use", "no", "require", "package", "and", "or", "not", "eq", "ne", "lt", "gt", "le", "ge", "cmp", "print", "die", "warn", "function", "echo", "class", "public", "private", "protected", "static", "new", "namespace", "extends", "implements", "foreach", "as", "array", "isset", "unset", "empty", "include", "require_once", "include_once", "abstract", "interface", "trait", "fn", "match", "try", "catch", "finally", "throw", "switch", "case", "default", "break", "continue" };
const perl_const = [_][]const u8{ "true", "false", "null", "undef", "TRUE", "FALSE", "NULL" };

const sql_kw = [_][]const u8{ "select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "table", "drop", "alter", "add", "column", "index", "view", "join", "inner", "left", "right", "outer", "full", "on", "and", "or", "not", "null", "is", "in", "as", "order", "by", "group", "having", "limit", "offset", "distinct", "union", "all", "primary", "key", "foreign", "references", "default", "unique", "check", "constraint", "begin", "commit", "rollback", "transaction", "case", "when", "then", "else", "end", "exists", "like", "between", "with", "returning", "if", "replace", "trigger", "procedure", "function", "database", "schema", "grant", "revoke", "asc", "desc", "cascade" };
const sql_types = [_][]const u8{ "int", "integer", "bigint", "smallint", "text", "varchar", "char", "boolean", "bool", "date", "time", "timestamp", "float", "real", "double", "decimal", "numeric", "blob", "serial", "uuid", "json", "jsonb" };

const hs_kw = [_][]const u8{ "case", "class", "data", "default", "deriving", "do", "else", "if", "import", "in", "infix", "infixl", "infixr", "instance", "let", "module", "newtype", "of", "then", "type", "where", "qualified", "as", "hiding", "forall", "let", "rec", "fun", "function", "match", "with", "open", "val", "struct", "sig", "end", "begin", "mutable", "when", "receive", "after", "try", "catch", "fn", "defmodule", "defp", "def", "defmacro", "do", "end", "unless", "cond", "quote", "unquote", "use", "alias", "require" };
const lisp_kw = [_][]const u8{ "defun", "defmacro", "defvar", "defparameter", "defconst", "defcustom", "let", "let*", "lambda", "if", "when", "unless", "cond", "progn", "setq", "setf", "loop", "dolist", "dotimes", "define", "define-syntax", "begin", "and", "or", "not", "quote", "require", "provide", "defn", "def", "fn", "ns", "case", "do" };
const nim_kw = [_][]const u8{ "addr", "and", "as", "asm", "bind", "block", "break", "case", "cast", "concept", "const", "continue", "converter", "defer", "discard", "distinct", "div", "do", "elif", "else", "end", "enum", "except", "export", "finally", "for", "from", "func", "if", "import", "in", "include", "interface", "is", "isnot", "iterator", "let", "macro", "method", "mixin", "mod", "nil", "not", "notin", "object", "of", "or", "out", "proc", "ptr", "raise", "ref", "return", "shl", "shr", "static", "template", "try", "tuple", "type", "using", "var", "when", "while", "xor", "yield" };
const make_kw = [_][]const u8{ "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif", "include", "define", "endef", "export", "override", "vpath", ".PHONY" };
const docker_kw = [_][]const u8{ "FROM", "RUN", "CMD", "LABEL", "MAINTAINER", "EXPOSE", "ENV", "ADD", "COPY", "ENTRYPOINT", "VOLUME", "USER", "WORKDIR", "ARG", "ONBUILD", "STOPSIGNAL", "HEALTHCHECK", "SHELL", "AS" };
const vim_kw = [_][]const u8{ "if", "else", "elseif", "endif", "for", "endfor", "while", "endwhile", "function", "endfunction", "return", "let", "set", "map", "nnoremap", "inoremap", "vnoremap", "noremap", "autocmd", "augroup", "call", "command", "syntax", "highlight", "source", "execute", "silent", "try", "catch", "endtry" };
const cmake_kw = [_][]const u8{ "if", "else", "elseif", "endif", "foreach", "endforeach", "while", "endwhile", "function", "endfunction", "macro", "endmacro", "set", "unset", "project", "add_executable", "add_library", "target_link_libraries", "target_include_directories", "find_package", "include", "option", "message", "install", "cmake_minimum_required", "add_subdirectory", "list", "string" };
const r_kw = [_][]const u8{ "if", "else", "repeat", "while", "function", "for", "in", "next", "break", "return", "library", "require", "TRUE", "FALSE", "NULL", "NA", "Inf", "NaN", "end", "begin", "module", "using", "import", "export", "struct", "mutable", "abstract", "macro", "quote", "let", "local", "global", "const", "do", "try", "catch", "finally", "elseif" };
const dart_kw = [_][]const u8{ "abstract", "as", "assert", "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "do", "else", "enum", "export", "extends", "extension", "factory", "final", "finally", "for", "get", "if", "implements", "import", "in", "is", "late", "library", "mixin", "new", "on", "operator", "part", "required", "rethrow", "return", "set", "static", "super", "switch", "this", "throw", "try", "typedef", "var", "void", "while", "with", "yield" };
const erl_kw = [_][]const u8{ "after", "and", "andalso", "band", "begin", "bnot", "bor", "bsl", "bsr", "bxor", "case", "catch", "cond", "div", "end", "fun", "if", "let", "not", "of", "or", "orelse", "receive", "rem", "try", "when", "xor", "module", "export", "import", "record", "define" };
const fortran_kw = [_][]const u8{ "program", "end", "subroutine", "function", "module", "use", "implicit", "none", "integer", "real", "double", "precision", "complex", "logical", "character", "parameter", "dimension", "allocatable", "intent", "in", "out", "inout", "if", "then", "else", "do", "while", "call", "return", "contains", "type", "select", "case", "print", "write", "read", "stop", "allocate", "deallocate" };
const asm_kw = [_][]const u8{ "mov", "movq", "movl", "add", "sub", "mul", "imul", "div", "idiv", "inc", "dec", "and", "or", "xor", "not", "neg", "shl", "shr", "sar", "lea", "push", "pop", "call", "ret", "jmp", "je", "jne", "jz", "jnz", "jg", "jl", "jge", "jle", "ja", "jb", "cmp", "test", "syscall", "int", "nop", "section", "global", "extern", "db", "dw", "dd", "dq", "resb", "resw", "resd", "resq", "equ" };
const nix_kw = [_][]const u8{ "let", "in", "with", "rec", "inherit", "if", "then", "else", "assert", "import", "or" };
const proto_kw = [_][]const u8{ "syntax", "package", "import", "option", "message", "enum", "service", "rpc", "returns", "repeated", "optional", "required", "oneof", "map", "reserved", "extend", "stream", "type", "query", "mutation", "subscription", "fragment", "on", "schema", "interface", "union", "input", "scalar", "directive", "implements" };
const proto_types = [_][]const u8{ "double", "float", "int32", "int64", "uint32", "uint64", "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64", "bool", "string", "bytes", "Int", "Float", "String", "Boolean", "ID" };
const tf_kw = [_][]const u8{ "resource", "data", "variable", "output", "module", "provider", "terraform", "locals", "for_each", "count", "depends_on", "lifecycle", "dynamic", "for", "in", "if" };
const ps_kw = [_][]const u8{ "begin", "break", "catch", "class", "continue", "data", "do", "dynamicparam", "else", "elseif", "end", "exit", "filter", "finally", "for", "foreach", "from", "function", "if", "in", "param", "process", "return", "switch", "throw", "trap", "try", "until", "using", "var", "while", "echo", "set", "goto", "call", "rem", "setlocal", "endlocal", "not", "exist", "defined", "errorlevel" };
const meson_kw = [_][]const u8{ "if", "elif", "else", "endif", "foreach", "endforeach", "and", "or", "not", "true", "false", "project", "executable", "library", "shared_library", "static_library", "dependency", "subdir", "files", "include_directories", "declare_dependency", "install_headers", "configure_file", "custom_target", "test", "import" };
const tex_kw = [_][]const u8{};

fn spec(lang: Lang) Spec {
    return switch (lang) {
        .c => .{ .line_comments = &.{"//"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &c_kw, .types = &c_types, .constants = &c_const, .preproc = '#' },
        .cpp => .{ .line_comments = &.{"//"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &cpp_kw, .types = &c_types, .constants = &c_const, .preproc = '#' },
        .zig => .{ .line_comments = &.{"//"}, .keywords = &zig_kw, .types = &zig_types, .constants = &zig_const, .at_builtins = true, .caps_types = true },
        .rust => .{ .line_comments = &.{"//"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &rust_kw, .types = &rust_types, .constants = &rust_const, .caps_types = true, .strings = "\"" },
        .go => .{ .line_comments = &.{"//"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &go_kw, .types = &go_types, .constants = &go_const, .builtins = &go_builtins, .backtick = true },
        .python => .{ .line_comments = &.{"#"}, .keywords = &py_kw, .constants = &py_const, .builtins = &py_builtins, .triple = true, .at_builtins = true },
        .shell, .powershell => .{ .line_comments = &.{"#"}, .keywords = &sh_kw, .builtins = &sh_builtins, .dollar_vars = true, .backtick = true },
        .batch => .{ .line_comments = &.{ "::", "REM ", "rem " }, .keywords = &ps_kw, .icase = true, .dollar_vars = false },
        .javascript, .typescript => .{ .line_comments = &.{"//"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &js_kw, .constants = &js_const, .types = &js_types, .backtick = true, .at_builtins = true },
        .java, .kotlin, .csharp, .swift, .scala, .dart => .{ .line_comments = &.{"//"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = if (lang == .dart) &dart_kw else &java_kw, .types = &java_types, .constants = &java_const, .at_builtins = true, .caps_types = true, .triple = lang == .kotlin or lang == .swift or lang == .scala, .preproc = if (lang == .csharp) '#' else null },
        .ruby => .{ .line_comments = &.{"#"}, .keywords = &ruby_kw, .constants = &ruby_const, .caps_types = true, .dollar_vars = false },
        .lua => .{ .line_comments = &.{"--"}, .block_comments = &.{.{ "--[[", "]]" }}, .keywords = &lua_kw, .constants = &lua_const, .builtins = &lua_builtins },
        .perl, .php => .{ .line_comments = &.{ "#", "//" }, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &perl_kw, .constants = &perl_const, .dollar_vars = true },
        .sql => .{ .line_comments = &.{"--"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &sql_kw, .types = &sql_types, .icase = true },
        .haskell => .{ .line_comments = &.{"--"}, .block_comments = &.{.{ "{-", "-}" }}, .keywords = &hs_kw, .caps_types = true, .strings = "\"" },
        .ocaml => .{ .block_comments = &.{.{ "(*", "*)" }}, .keywords = &hs_kw, .caps_types = true, .strings = "\"" },
        .elixir => .{ .line_comments = &.{"#"}, .keywords = &hs_kw, .constants = &ruby_const, .caps_types = true, .triple = true },
        .erlang => .{ .line_comments = &.{"%"}, .keywords = &erl_kw, .caps_types = true, .strings = "\"" },
        .lisp => .{ .line_comments = &.{";"}, .keywords = &lisp_kw, .dash_ident = true, .strings = "\"" },
        .nim => .{ .line_comments = &.{"#"}, .block_comments = &.{.{ "#[", "]#" }}, .keywords = &nim_kw, .triple = true, .caps_types = true },
        .makefile => .{ .line_comments = &.{"#"}, .keywords = &make_kw, .dollar_vars = true },
        .cmake => .{ .line_comments = &.{"#"}, .keywords = &cmake_kw, .dollar_vars = true, .icase = true },
        .meson => .{ .line_comments = &.{"#"}, .keywords = &meson_kw, .triple = true },
        .dockerfile => .{ .line_comments = &.{"#"}, .keywords = &docker_kw, .dollar_vars = true, .icase = true },
        .vim => .{ .line_comments = &.{"\""}, .keywords = &vim_kw, .strings = "'" },
        .r, .julia => .{ .line_comments = &.{"#"}, .keywords = &r_kw, .triple = lang == .julia },
        .fortran => .{ .line_comments = &.{"!"}, .keywords = &fortran_kw, .icase = true },
        .@"asm" => .{ .line_comments = &.{ ";", "#", "//" }, .keywords = &asm_kw, .icase = true, .preproc = '.' },
        .nix => .{ .line_comments = &.{"#"}, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &nix_kw, .constants = &zig_const, .dollar_vars = true },
        .proto, .graphql => .{ .line_comments = &.{ "//", "#" }, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &proto_kw, .types = &proto_types, .caps_types = true },
        .terraform => .{ .line_comments = &.{ "#", "//" }, .block_comments = &.{.{ "/*", "*/" }}, .keywords = &tf_kw, .constants = &zig_const, .dollar_vars = true },
        .yaml => .{ .line_comments = &.{"#"}, .constants = &.{ "true", "false", "null", "yes", "no", "on", "off", "True", "False", "~" } },
        .toml => .{ .line_comments = &.{"#"}, .constants = &.{ "true", "false" }, .triple = true },
        .tex => .{ .line_comments = &.{"%"}, .keywords = &tex_kw, .strings = "" },
        .css => .{ .block_comments = &.{.{ "/*", "*/" }}, .line_comments = &.{"//"}, .dash_ident = true },
        else => .{},
    };
}

const ext_map = std.StaticStringMap(Lang).initComptime(.{
    .{ "c", .c },              .{ "h", .c },               .{ "cc", .cpp },          .{ "cpp", .cpp },         .{ "cxx", .cpp },
    .{ "hpp", .cpp },          .{ "hh", .cpp },            .{ "hxx", .cpp },         .{ "ino", .cpp },         .{ "cu", .cpp },
    .{ "zig", .zig },          .{ "zon", .zig },           .{ "rs", .rust },         .{ "go", .go },           .{ "py", .python },
    .{ "pyw", .python },       .{ "pyi", .python },        .{ "sh", .shell },        .{ "bash", .shell },      .{ "zsh", .shell },
    .{ "ksh", .shell },        .{ "fish", .shell },        .{ "bashrc", .shell },    .{ "zshrc", .shell },     .{ "profile", .shell },
    .{ "js", .javascript },    .{ "mjs", .javascript },    .{ "cjs", .javascript },  .{ "jsx", .javascript },  .{ "ts", .typescript },
    .{ "tsx", .typescript },   .{ "mts", .typescript },    .{ "java", .java },       .{ "kt", .kotlin },       .{ "kts", .kotlin },
    .{ "cs", .csharp },        .{ "swift", .swift },       .{ "rb", .ruby },         .{ "rake", .ruby },       .{ "gemspec", .ruby },
    .{ "lua", .lua },          .{ "pl", .perl },           .{ "pm", .perl },         .{ "php", .php },         .{ "sql", .sql },
    .{ "hs", .haskell },       .{ "lhs", .haskell },       .{ "el", .lisp },         .{ "lisp", .lisp },       .{ "cl", .lisp },
    .{ "scm", .lisp },         .{ "rkt", .lisp },          .{ "clj", .lisp },        .{ "cljs", .lisp },       .{ "fnl", .lisp },
    .{ "nim", .nim },          .{ "mk", .makefile },       .{ "mak", .makefile },    .{ "cmake", .cmake },     .{ "vim", .vim },
    .{ "html", .html },        .{ "htm", .html },          .{ "xhtml", .html },      .{ "vue", .html },        .{ "svelte", .html },
    .{ "xml", .xml },          .{ "svg", .xml },           .{ "xsl", .xml },         .{ "plist", .xml },       .{ "csproj", .xml },
    .{ "css", .css },          .{ "scss", .css },          .{ "sass", .css },        .{ "less", .css },        .{ "json", .json },
    .{ "jsonc", .json },       .{ "json5", .json },        .{ "geojson", .json },    .{ "ipynb", .json },      .{ "yaml", .yaml },
    .{ "yml", .yaml },         .{ "toml", .toml },         .{ "ini", .ini },         .{ "cfg", .ini },         .{ "conf", .ini },
    .{ "desktop", .ini },      .{ "service", .ini },       .{ "properties", .ini },  .{ "editorconfig", .ini }, .{ "gitconfig", .ini },
    .{ "md", .markdown },      .{ "markdown", .markdown }, .{ "mkd", .markdown },    .{ "rst", .markdown },    .{ "org", .markdown },
    .{ "diff", .diff },        .{ "patch", .diff },        .{ "tex", .tex },         .{ "sty", .tex },         .{ "cls", .tex },
    .{ "bib", .tex },          .{ "r", .r },               .{ "jl", .julia },        .{ "dart", .dart },       .{ "scala", .scala },
    .{ "sc", .scala },         .{ "ex", .elixir },         .{ "exs", .elixir },      .{ "erl", .erlang },      .{ "hrl", .erlang },
    .{ "ml", .ocaml },         .{ "mli", .ocaml },         .{ "fs", .ocaml },        .{ "f90", .fortran },     .{ "f95", .fortran },
    .{ "f", .fortran },        .{ "for", .fortran },       .{ "s", .@"asm" },        .{ "asm", .@"asm" },      .{ "nasm", .@"asm" },
    .{ "nix", .nix },          .{ "proto", .proto },       .{ "graphql", .graphql }, .{ "gql", .graphql },     .{ "tf", .terraform },
    .{ "hcl", .terraform },    .{ "ps1", .powershell },    .{ "psm1", .powershell }, .{ "bat", .batch },       .{ "cmd", .batch },
    .{ "gradle", .kotlin },    .{ "groovy", .java },       .{ "v", .go },            .{ "odin", .go },         .{ "glsl", .c },
    .{ "frag", .c },           .{ "vert", .c },            .{ "hlsl", .c },          .{ "wgsl", .rust },       .{ "d", .cpp },
    .{ "m", .c },              .{ "mm", .cpp },            .{ "pas", .sql },         .{ "awk", .shell },       .{ "sed", .shell },
    .{ "rc", .shell },         .{ "env", .shell },         .{ "lock", .toml },       .{ "build", .meson },     .{ "wrap", .ini },
});

const name_map = std.StaticStringMap(Lang).initComptime(.{
    .{ "makefile", .makefile },         .{ "gnumakefile", .makefile },  .{ "dockerfile", .dockerfile }, .{ "containerfile", .dockerfile },
    .{ "cmakelists.txt", .cmake },      .{ "meson.build", .meson },     .{ ".bashrc", .shell },         .{ ".zshrc", .shell },
    .{ ".profile", .shell },            .{ ".bash_profile", .shell },   .{ ".vimrc", .vim },            .{ ".gitconfig", .ini },
    .{ "rc.conf", .shell },             .{ "rifle.conf", .shell },      .{ "pkgbuild", .shell },        .{ "apkbuild", .shell },
    .{ "gemfile", .ruby },              .{ "rakefile", .ruby },         .{ "vagrantfile", .ruby },      .{ "justfile", .makefile },
    .{ "build.zig.zon", .zig },         .{ "cargo.lock", .toml },       .{ ".gitignore", .shell },      .{ ".env", .shell },
});

pub fn detect(name: []const u8, data: []const u8) Lang {
    var lb: [256]u8 = undefined;
    const lname = std.ascii.lowerString(lb[0..@min(lb.len, name.len)], name[0..@min(lb.len, name.len)]);
    if (name_map.get(lname)) |l| return l;
    if (std.mem.startsWith(u8, lname, "makefile")) return .makefile;
    if (std.mem.startsWith(u8, lname, "dockerfile")) return .dockerfile;
    const ext = util.extension(lname);
    if (ext.len > 0) {
        if (ext_map.get(ext)) |l| return l;
    }
    // shebang
    if (std.mem.startsWith(u8, data, "#!")) {
        const nl = std.mem.findScalar(u8, data, '\n') orelse data.len;
        const line = data[0..@min(nl, 200)];
        const pairs = [_]struct { []const u8, Lang }{
            .{ "python", .python }, .{ "bash", .shell }, .{ "/sh", .shell },     .{ "zsh", .shell },
            .{ "node", .javascript }, .{ "ruby", .ruby }, .{ "perl", .perl },    .{ "lua", .lua },
            .{ "php", .php },       .{ "dash", .shell }, .{ "ksh", .shell },     .{ "fish", .shell },
            .{ "env sh", .shell },  .{ "awk", .shell },  .{ "julia", .julia },   .{ "Rscript", .r },
        };
        for (pairs) |p| if (std.mem.find(u8, line, p[0]) != null) return p[1];
    }
    if (std.mem.startsWith(u8, data, "<?xml")) return .xml;
    if (std.mem.startsWith(u8, data, "<!DOCTYPE html") or std.mem.startsWith(u8, data, "<html")) return .html;
    if (std.mem.startsWith(u8, data, "diff --git") or std.mem.startsWith(u8, data, "--- ")) return .diff;
    return .none;
}

fn inList(list: []const []const u8, w: []const u8, icase: bool) bool {
    for (list) |k| {
        if (icase) {
            if (std.ascii.eqlIgnoreCase(k, w)) return true;
        } else if (std.mem.eql(u8, k, w)) return true;
    }
    return false;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isIdent(c: u8, dash: bool) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80 or (dash and (c == '-' or c == '?' or c == '!' or c == '*'));
}

const State = union(enum) {
    normal,
    block_comment: usize,
    string: struct { delim: []const u8 },
};

/// Renders `data` into the builder with syntax colors.
pub fn render(b: *Builder, lang: Lang, data: []const u8) !void {
    switch (lang) {
        .none => return plain(b, data),
        .markdown => return markdown(b, data),
        .diff => return diff(b, data),
        .ini => return ini(b, data),
        .html, .xml => return markup(b, data),
        .json => return generic(b, .{ .constants = &.{ "true", "false", "null" }, .strings = "\"" }, data, .json),
        else => return generic(b, spec(lang), data, lang),
    }
}

fn lines(data: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, data, '\n');
}

fn endLine(b: *Builder, it: *std.mem.SplitIterator(u8, .scalar)) !bool {
    if (it.peek() == null) return false;
    try b.newline();
    return !b.full();
}

fn chomp(l: []const u8) []const u8 {
    return if (l.len > 0 and l[l.len - 1] == '\r') l[0 .. l.len - 1] else l;
}

fn plain(b: *Builder, data: []const u8) !void {
    var it = lines(data);
    while (it.next()) |l| {
        try b.addTok(chomp(l), .plain);
        if (!try endLine(b, &it)) break;
    }
}

fn diff(b: *Builder, data: []const u8) !void {
    var it = lines(data);
    while (it.next()) |l0| {
        const l = chomp(l0);
        const tok: Token = if (std.mem.startsWith(u8, l, "+++") or std.mem.startsWith(u8, l, "---") or std.mem.startsWith(u8, l, "diff ") or std.mem.startsWith(u8, l, "index "))
            .heading
        else if (std.mem.startsWith(u8, l, "@@"))
            .diff_hunk
        else if (l.len > 0 and l[0] == '+')
            .diff_add
        else if (l.len > 0 and l[0] == '-')
            .diff_del
        else
            .plain;
        try b.addTok(l, tok);
        if (!try endLine(b, &it)) break;
    }
}

fn ini(b: *Builder, data: []const u8) !void {
    var it = lines(data);
    while (it.next()) |l0| {
        const l = chomp(l0);
        const t = std.mem.trimStart(u8, l, " \t");
        if (t.len > 0 and (t[0] == '#' or t[0] == ';')) {
            try b.addTok(l, .comment);
        } else if (t.len > 0 and t[0] == '[') {
            try b.addTok(l, .heading);
        } else if (std.mem.findAny(u8, l, "=:")) |eq| {
            try b.addTok(l[0..eq], .attribute);
            try b.addTok(l[eq .. eq + 1], .operator);
            const v = l[eq + 1 ..];
            const vt = std.mem.trim(u8, v, " \t");
            const tok: Token = if (vt.len > 0 and (vt[0] == '"' or vt[0] == '\'')) .string else if (vt.len > 0 and (std.ascii.isDigit(vt[0]) or vt[0] == '-')) .number else if (std.mem.eql(u8, vt, "true") or std.mem.eql(u8, vt, "false")) .constant else .plain;
            try b.addTok(v, tok);
        } else try b.addTok(l, .plain);
        if (!try endLine(b, &it)) break;
    }
}

fn markdown(b: *Builder, data: []const u8) !void {
    var it = lines(data);
    var in_code = false;
    while (it.next()) |l0| {
        const l = chomp(l0);
        const t = std.mem.trimStart(u8, l, " ");
        if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
            in_code = !in_code;
            try b.addTok(l, .preproc);
        } else if (in_code or std.mem.startsWith(u8, l, "    ") or std.mem.startsWith(u8, l, "\t")) {
            try b.addTok(l, .string);
        } else if (t.len > 0 and t[0] == '#') {
            try b.addTok(l, .heading);
        } else if (t.len > 0 and t[0] == '>') {
            try b.addTok(l, .comment);
        } else {
            // inline: `code`, **bold**, *em*, [links](url), list bullets
            var i: usize = 0;
            var start: usize = 0;
            if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ') {
                const off = l.len - t.len;
                try b.addTok(l[0 .. off + 1], .keyword);
                i = off + 1;
                start = i;
            }
            while (i < l.len) {
                const c = l[i];
                if (c == '`') {
                    const e = std.mem.findScalarPos(u8, l, i + 1, '`') orelse l.len - 1;
                    try b.addTok(l[start..i], .plain);
                    try b.addTok(l[i .. e + 1], .string);
                    i = e + 1;
                    start = i;
                } else if (c == '*' or c == '_') {
                    const dbl = i + 1 < l.len and l[i + 1] == c;
                    const delim = if (dbl) l[i .. i + 2] else l[i .. i + 1];
                    if (std.mem.findPos(u8, l, i + delim.len, delim)) |e| {
                        if (e > i + delim.len) {
                            try b.addTok(l[start..i], .plain);
                            try b.addTok(l[i .. e + delim.len], .emphasis);
                            i = e + delim.len;
                            start = i;
                            continue;
                        }
                    }
                    i += 1;
                } else if (c == '[') {
                    const close = std.mem.findScalarPos(u8, l, i, ']');
                    if (close != null and close.? + 1 < l.len and l[close.? + 1] == '(') {
                        const pe = std.mem.findScalarPos(u8, l, close.?, ')') orelse l.len - 1;
                        try b.addTok(l[start..i], .plain);
                        try b.addTok(l[i .. close.? + 1], .keyword);
                        try b.addTok(l[close.? + 1 .. pe + 1], .link);
                        i = pe + 1;
                        start = i;
                    } else i += 1;
                } else i += 1;
            }
            try b.addTok(l[start..], .plain);
        }
        if (!try endLine(b, &it)) break;
    }
}

fn markup(b: *Builder, data: []const u8) !void {
    var it = lines(data);
    var in_comment = false;
    var in_tag = false;
    while (it.next()) |l0| {
        const l = chomp(l0);
        var i: usize = 0;
        var start: usize = 0;
        while (i < l.len) {
            if (in_comment) {
                if (std.mem.findPos(u8, l, i, "-->")) |e| {
                    try b.addTok(l[start .. e + 3], .comment);
                    i = e + 3;
                    start = i;
                    in_comment = false;
                } else {
                    try b.addTok(l[start..], .comment);
                    i = l.len;
                    start = i;
                }
                continue;
            }
            if (in_tag) {
                const c = l[i];
                if (c == '>' or (c == '/' and i + 1 < l.len and l[i + 1] == '>')) {
                    const n: usize = if (c == '>') 1 else 2;
                    try b.addTok(l[start..i], .attribute);
                    try b.addTok(l[i .. i + n], .tag);
                    i += n;
                    start = i;
                    in_tag = false;
                } else if (c == '"' or c == '\'') {
                    try b.addTok(l[start..i], .attribute);
                    const e = std.mem.findScalarPos(u8, l, i + 1, c) orelse l.len - 1;
                    try b.addTok(l[i .. e + 1], .string);
                    i = e + 1;
                    start = i;
                } else if (c == '=') {
                    try b.addTok(l[start..i], .attribute);
                    try b.addTok(l[i .. i + 1], .operator);
                    i += 1;
                    start = i;
                } else i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, l[i..], "<!--")) {
                try b.addTok(l[start..i], .plain);
                start = i;
                in_comment = true;
                i += 4;
                continue;
            }
            if (l[i] == '<') {
                try b.addTok(l[start..i], .plain);
                var e = i + 1;
                while (e < l.len and (isIdent(l[e], true) or l[e] == '/' or l[e] == '!' or l[e] == '?' or l[e] == ':' or l[e] == '.')) e += 1;
                try b.addTok(l[i..e], .tag);
                i = e;
                start = i;
                in_tag = true;
                continue;
            }
            if (l[i] == '&') {
                if (std.mem.findScalarPos(u8, l, i, ';')) |e| {
                    if (e - i < 10) {
                        try b.addTok(l[start..i], .plain);
                        try b.addTok(l[i .. e + 1], .constant);
                        i = e + 1;
                        start = i;
                        continue;
                    }
                }
            }
            i += 1;
        }
        if (start < l.len) try b.addTok(l[start..], if (in_tag) .attribute else if (in_comment) .comment else .plain);
        if (!try endLine(b, &it)) break;
    }
}

fn generic(b: *Builder, sp: Spec, data: []const u8, lang: Lang) !void {
    var it = lines(data);
    var state: State = .normal;
    while (it.next()) |l0| {
        const l = chomp(l0);
        var i: usize = 0;
        var start: usize = 0;
        // line-level constructs
        if (state == .normal) {
            const t = std.mem.trimStart(u8, l, " \t");
            if (sp.preproc) |pc| {
                if (t.len > 0 and t[0] == pc and !(pc == '.' and t.len > 1 and std.ascii.isDigit(t[1]))) {
                    // the directive itself, comments after it still colored
                    try b.addTok(l, .preproc);
                    if (!try endLine(b, &it)) break;
                    continue;
                }
            }
            if (lang == .yaml) {
                if (std.mem.findScalar(u8, l, ':')) |c| {
                    const key = l[0..c];
                    const kt = std.mem.trim(u8, key, " \t-");
                    if (kt.len > 0 and std.mem.findAny(u8, kt, "\"'#{[") == null) {
                        try b.addTok(key, .attribute);
                        i = c;
                        start = i;
                    }
                }
            }
            if (lang == .makefile) {
                if (std.mem.findScalar(u8, l, ':')) |c| {
                    if (l.len > 0 and l[0] != '\t' and l[0] != '#' and std.mem.findScalar(u8, l[0..c], '=') == null and !(c + 1 < l.len and l[c + 1] == '=')) {
                        try b.addTok(l[0..c], .function);
                        i = c;
                        start = i;
                    }
                }
            }
            if (lang == .toml and t.len > 0 and t[0] == '[') {
                try b.addTok(l, .heading);
                if (!try endLine(b, &it)) break;
                continue;
            }
            if (lang == .css) {
                // selectors vs properties: a line with '{' is a selector
                if (std.mem.findScalar(u8, l, '{') != null and std.mem.findScalar(u8, l, ':') == null) {
                    try b.addTok(l, .function);
                    if (!try endLine(b, &it)) break;
                    continue;
                }
                if (std.mem.findScalar(u8, l, ':')) |c| {
                    if (std.mem.findAny(u8, l[0..c], "(\"'") == null) {
                        try b.addTok(l[0..c], .attribute);
                        i = c;
                        start = i;
                    }
                }
            }
        }
        while (i < l.len) {
            switch (state) {
                .block_comment => |bi| {
                    const close = sp.block_comments[bi][1];
                    if (std.mem.findPos(u8, l, i, close)) |e| {
                        try b.addTok(l[start .. e + close.len], .comment);
                        i = e + close.len;
                        start = i;
                        state = .normal;
                    } else {
                        try b.addTok(l[start..], .comment);
                        i = l.len;
                        start = i;
                    }
                    continue;
                },
                .string => |s| {
                    var j = i;
                    var closed = false;
                    while (j < l.len) {
                        if (l[j] == '\\' and s.delim[0] != '`') {
                            j += 2;
                            continue;
                        }
                        if (std.mem.startsWith(u8, l[j..], s.delim)) {
                            j += s.delim.len;
                            closed = true;
                            break;
                        }
                        j += 1;
                    }
                    j = @min(j, l.len);
                    try b.addTok(l[start..j], .string);
                    i = j;
                    start = i;
                    if (closed) state = .normal;
                    continue;
                },
                .normal => {},
            }
            const c = l[i];
            // comments
            var matched = false;
            for (sp.line_comments) |lc| {
                if (std.mem.startsWith(u8, l[i..], lc)) {
                    // '#' in shell is a comment only at word start
                    if (lc.len == 1 and lc[0] == '#' and (lang == .shell or lang == .makefile) and i > 0 and !std.ascii.isWhitespace(l[i - 1])) break;
                    try b.addTok(l[start..i], .plain);
                    try b.addTok(l[i..], .comment);
                    i = l.len;
                    start = i;
                    matched = true;
                    break;
                }
            }
            if (matched) break;
            for (sp.block_comments, 0..) |bc, bi| {
                if (std.mem.startsWith(u8, l[i..], bc[0])) {
                    try b.addTok(l[start..i], .plain);
                    start = i;
                    i += bc[0].len;
                    state = .{ .block_comment = bi };
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
            // strings
            if (sp.triple and (std.mem.startsWith(u8, l[i..], "\"\"\"") or std.mem.startsWith(u8, l[i..], "'''"))) {
                try b.addTok(l[start..i], .plain);
                start = i;
                const delim = l[i .. i + 3];
                i += 3;
                state = .{ .string = .{ .delim = if (delim[0] == '"') "\"\"\"" else "'''" } };
                continue;
            }
            if (std.mem.findScalar(u8, sp.strings, c) != null or (c == '`' and sp.backtick)) {
                // rust lifetimes / char literals: 'a without closing quote
                if (c == '\'' and (lang == .rust or lang == .haskell or lang == .ocaml or lang == .lisp)) {
                    i += 1;
                    continue;
                }
                try b.addTok(l[start..i], .plain);
                start = i;
                i += 1;
                state = .{ .string = .{ .delim = switch (c) {
                    '"' => "\"",
                    '\'' => "'",
                    else => "`",
                } } };
                continue;
            }
            // zig multiline string literal
            if (lang == .zig and c == '\\' and i + 1 < l.len and l[i + 1] == '\\') {
                try b.addTok(l[start..i], .plain);
                try b.addTok(l[i..], .string);
                i = l.len;
                start = i;
                break;
            }
            // variables
            if (sp.dollar_vars and c == '$' and i + 1 < l.len) {
                try b.addTok(l[start..i], .plain);
                var e = i + 1;
                if (l[e] == '{' or l[e] == '(') {
                    const close: u8 = if (l[e] == '{') '}' else ')';
                    e = (std.mem.findScalarPos(u8, l, e, close) orelse l.len - 1) + 1;
                } else {
                    while (e < l.len and (isIdent(l[e], false) or (e == i + 1 and std.mem.findScalar(u8, "@*#?$!0123456789-", l[e]) != null))) e += 1;
                }
                try b.addTok(l[i..e], .constant);
                i = e;
                start = i;
                continue;
            }
            if (sp.at_builtins and c == '@' and i + 1 < l.len and isIdentStart(l[i + 1])) {
                try b.addTok(l[start..i], .plain);
                var e = i + 1;
                while (e < l.len and (isIdent(l[e], false) or l[e] == '.')) e += 1;
                try b.addTok(l[i..e], .builtin);
                i = e;
                start = i;
                continue;
            }
            // numbers
            if (std.ascii.isDigit(c) and (i == 0 or !isIdent(l[i - 1], sp.dash_ident))) {
                try b.addTok(l[start..i], .plain);
                var e = i + 1;
                while (e < l.len and (std.ascii.isAlphanumeric(l[e]) or l[e] == '.' or l[e] == '_' or
                    ((l[e] == '+' or l[e] == '-') and (l[e - 1] == 'e' or l[e - 1] == 'E' or l[e - 1] == 'p') and !(l[1] == 'x' and false)))) e += 1;
                try b.addTok(l[i..e], .number);
                i = e;
                start = i;
                continue;
            }
            // identifiers
            if (isIdentStart(c)) {
                var e = i + 1;
                while (e < l.len and isIdent(l[e], sp.dash_ident)) e += 1;
                if (lang == .ruby and e < l.len and (l[e] == '?' or l[e] == '!')) e += 1;
                const w = l[i..e];
                var tok: Token = .plain;
                if (inList(sp.keywords, w, sp.icase)) {
                    tok = .keyword;
                } else if (inList(sp.types, w, sp.icase)) {
                    tok = .type;
                } else if (inList(sp.constants, w, sp.icase)) {
                    tok = .constant;
                } else if (inList(sp.builtins, w, sp.icase)) {
                    tok = .builtin;
                } else {
                    var k = e;
                    while (k < l.len and l[k] == ' ') k += 1;
                    if (k < l.len and l[k] == '(' and lang != .json) {
                        tok = .function;
                    } else if (sp.caps_types and std.ascii.isUpper(c) and w.len > 1) {
                        tok = .type;
                    } else if (lang == .json) {
                        tok = .plain;
                    }
                }
                if (tok != .plain) {
                    try b.addTok(l[start..i], .plain);
                    try b.addTok(w, tok);
                    start = e;
                }
                i = e;
                continue;
            }
            if (std.mem.findScalar(u8, "+-*/%=<>!&|^~?:", c) != null) {
                try b.addTok(l[start..i], .plain);
                var e = i + 1;
                while (e < l.len and std.mem.findScalar(u8, "+-*/%=<>!&|^~?:", l[e]) != null) e += 1;
                try b.addTok(l[i..e], .operator);
                i = e;
                start = i;
                continue;
            }
            i += 1;
        }
        if (start < l.len) {
            const tok: Token = switch (state) {
                .block_comment => .comment,
                .string => .string,
                .normal => .plain,
            };
            try b.addTok(l[start..], tok);
        }
        // single-line strings end at the end of the line
        if (state == .string) {
            const d = state.string.delim;
            if (d.len == 1 and d[0] != '`' and !(l.len > 0 and l[l.len - 1] == '\\')) state = .normal;
        }
        if (!try endLine(b, &it)) break;
    }
}

test "highlight detects and renders" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Lang.zig, detect("main.zig", ""));
    try std.testing.expectEqual(Lang.python, detect("script", "#!/usr/bin/env python3\n"));
    try std.testing.expectEqual(Lang.makefile, detect("Makefile", ""));
    var b = Builder.init(gpa);
    try render(&b, .c, "int main() { /* c */ return 0; } // x\n#include <a.h>\n");
    const t = try b.finish();
    defer t.release();
    try std.testing.expectEqual(@as(usize, 2), t.lines.len);
    var found_kw = false;
    for (t.segs) |s| {
        if (s.tok == .keyword and std.mem.eql(u8, t.buf[s.off .. s.off + s.len], "return")) found_kw = true;
    }
    try std.testing.expect(found_kw);
}
