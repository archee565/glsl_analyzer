//! Compiler diagnostics for GLSL documents.
//!
//! Shaders are compiled with `libshaderc` (the same library that powers
//! `glslc`) through its C API, loaded dynamically at runtime. The SPIR-V
//! output is discarded; only the diagnostics are used.

const std = @import("std");
const builtin = @import("builtin");
const lsp = @import("lsp.zig");
const util = @import("util.zig");
const Workspace = @import("Workspace.zig");

const max_file_size = 16 << 20;
const max_include_depth = 32;
const max_diagnostics = 500;

pub const Settings = struct {
    enabled: bool = true,
    includePaths: []const []const u8 = &.{},
    defines: []const []const u8 = &.{},
    targetEnv: []const u8 = "vulkan1.1",
    entryPoint: []const u8 = "main",
    suppressWarnings: bool = true,

    pub fn dupe(self: Settings, allocator: std.mem.Allocator) !Settings {
        const include_paths = try allocator.dupe([]const u8, self.includePaths);
        errdefer allocator.free(include_paths);
        for (include_paths) |*path| {
            path.* = try allocator.dupe(u8, path.*);
        }

        const defines = try allocator.dupe([]const u8, self.defines);
        errdefer allocator.free(defines);
        for (defines) |*define| {
            define.* = try allocator.dupe(u8, define.*);
        }

        return .{
            .enabled = self.enabled,
            .includePaths = include_paths,
            .defines = defines,
            .targetEnv = try allocator.dupe(u8, self.targetEnv),
            .entryPoint = try allocator.dupe(u8, self.entryPoint),
            .suppressWarnings = self.suppressWarnings,
        };
    }

    pub fn deinit(self: *Settings, allocator: std.mem.Allocator) void {
        for (self.includePaths) |path| allocator.free(path);
        allocator.free(self.includePaths);
        for (self.defines) |define| allocator.free(define);
        allocator.free(self.defines);
        allocator.free(self.targetEnv);
        allocator.free(self.entryPoint);
        self.* = .{};
    }
};

pub const Severity = enum {
    @"error",
    warning,
};

pub const Diagnostic = struct {
    path: []const u8,
    range: lsp.Range,
    severity: Severity,
    message: []const u8,
};

pub const Output = struct {
    diagnostics: []Diagnostic,
    /// Absolute paths of every include that was successfully resolved.
    includes: []const []const u8,
};

pub const ShaderKind = enum(c_int) {
    vertex = 0,
    fragment = 1,
    compute = 2,
    geometry = 3,
    tess_control = 4,
    tess_evaluation = 5,
    raygen = 14,
    anyhit = 15,
    closesthit = 16,
    miss = 17,
    intersection = 18,
    callable = 19,
    task = 26,
    mesh = 27,
};

pub fn shaderKindForPath(path: []const u8) ?ShaderKind {
    const suffix = std.fs.path.extension(path);
    if (suffix.len < 2) return null;

    const ext = suffix[1..];
    if (std.ascii.eqlIgnoreCase(ext, "vert") or std.ascii.eqlIgnoreCase(ext, "vs")) return .vertex;
    if (std.ascii.eqlIgnoreCase(ext, "frag") or std.ascii.eqlIgnoreCase(ext, "fs")) return .fragment;
    if (std.ascii.eqlIgnoreCase(ext, "comp") or std.ascii.eqlIgnoreCase(ext, "cs")) return .compute;
    if (std.ascii.eqlIgnoreCase(ext, "geom") or std.ascii.eqlIgnoreCase(ext, "gs")) return .geometry;
    if (std.ascii.eqlIgnoreCase(ext, "tesc")) return .tess_control;
    if (std.ascii.eqlIgnoreCase(ext, "tese")) return .tess_evaluation;
    if (std.ascii.eqlIgnoreCase(ext, "rgen")) return .raygen;
    if (std.ascii.eqlIgnoreCase(ext, "rahit")) return .anyhit;
    if (std.ascii.eqlIgnoreCase(ext, "rchit")) return .closesthit;
    if (std.ascii.eqlIgnoreCase(ext, "rmiss")) return .miss;
    if (std.ascii.eqlIgnoreCase(ext, "rint")) return .intersection;
    if (std.ascii.eqlIgnoreCase(ext, "rcall")) return .callable;
    if (std.ascii.eqlIgnoreCase(ext, "task")) return .task;
    if (std.ascii.eqlIgnoreCase(ext, "mesh")) return .mesh;
    return null;
}

const CompilerHandle = opaque {};
const OptionsHandle = opaque {};
const ResultHandle = opaque {};

const IncludeResult = extern struct {
    source_name: [*:0]const u8,
    source_name_length: usize,
    content: [*:0]const u8,
    content_length: usize,
    user_data: ?*anyopaque,
};

const ResolveFn = *const fn (
    user_data: ?*anyopaque,
    requested_source: [*:0]const u8,
    include_type: c_int,
    requesting_source: [*:0]const u8,
    include_depth: usize,
) callconv(.c) ?*IncludeResult;

const ReleaseFn = *const fn (
    user_data: ?*anyopaque,
    include_result: ?*IncludeResult,
) callconv(.c) void;

const CompilerInitializeFn = *const fn () callconv(.c) ?*CompilerHandle;
const CompilerReleaseFn = *const fn (?*CompilerHandle) callconv(.c) void;
const OptionsInitializeFn = *const fn () callconv(.c) ?*OptionsHandle;
const OptionsReleaseFn = *const fn (?*OptionsHandle) callconv(.c) void;
const OptionsSetSourceLanguageFn = *const fn (?*OptionsHandle, c_int) callconv(.c) void;
const OptionsSetTargetEnvFn = *const fn (?*OptionsHandle, c_int, u32) callconv(.c) void;
const OptionsAddMacroDefinitionFn = *const fn (
    ?*OptionsHandle,
    [*]const u8,
    usize,
    [*]const u8,
    usize,
) callconv(.c) void;
const OptionsSetIncludeCallbacksFn = *const fn (
    ?*OptionsHandle,
    ResolveFn,
    ReleaseFn,
    ?*anyopaque,
) callconv(.c) void;
const OptionsSetSuppressWarningsFn = *const fn (?*OptionsHandle) callconv(.c) void;
const CompileIntoSpvFn = *const fn (
    ?*CompilerHandle,
    [*]const u8,
    usize,
    c_int,
    [*:0]const u8,
    [*:0]const u8,
    ?*OptionsHandle,
) callconv(.c) ?*ResultHandle;
const ResultGetErrorMessageFn = *const fn (?*ResultHandle) callconv(.c) ?[*:0]const u8;
const ResultReleaseFn = *const fn (?*ResultHandle) callconv(.c) void;

const source_language_glsl: c_int = 0;
const target_env_vulkan: c_int = 0;
const target_env_opengl: c_int = 1;
const target_env_opengl_compat: c_int = 2;

const env_version_vulkan_1_0: u32 = (1 << 22);
const env_version_vulkan_1_1: u32 = (1 << 22) | (1 << 12);
const env_version_vulkan_1_2: u32 = (1 << 22) | (2 << 12);
const env_version_vulkan_1_3: u32 = (1 << 22) | (3 << 12);
const env_version_vulkan_1_4: u32 = (1 << 22) | (4 << 12);
const env_version_opengl_4_5: u32 = 450;

const include_type_relative: c_int = 0;
const include_type_standard: c_int = 1;

pub const Compiler = struct {
    lib: std.DynLib,
    handle: *CompilerHandle,

    compiler_release: CompilerReleaseFn,
    options_initialize: OptionsInitializeFn,
    options_release: OptionsReleaseFn,
    options_set_source_language: OptionsSetSourceLanguageFn,
    options_set_target_env: OptionsSetTargetEnvFn,
    options_add_macro_definition: OptionsAddMacroDefinitionFn,
    options_set_include_callbacks: OptionsSetIncludeCallbacksFn,
    options_set_suppress_warnings: OptionsSetSuppressWarningsFn,
    compile_into_spv: CompileIntoSpvFn,
    result_get_error_message: ResultGetErrorMessageFn,
    result_release: ResultReleaseFn,

    pub fn load(allocator: std.mem.Allocator) !?Compiler {
        const candidates = [_][]const u8{
            "libshaderc.so.1",
            "libshaderc.so",
            "libshaderc.dylib",
            "shaderc.dll",
        };

        if (std.process.getEnvVarOwned(allocator, "GLSL_ANALYZER_SHADERC_PATH")) |path| {
            defer allocator.free(path);
            if (try openLibrary(allocator, path)) |compiler| return compiler;
        } else |_| {}

        if (std.fs.selfExeDirPathAlloc(allocator)) |exe_dir| {
            defer allocator.free(exe_dir);
            for (candidates) |candidate| {
                const path = std.fs.path.join(allocator, &.{ exe_dir, candidate }) catch continue;
                defer allocator.free(path);
                if (try openLibrary(allocator, path)) |compiler| return compiler;
            }
        } else |_| {}

        for (candidates) |candidate| {
            if (try openLibrary(allocator, candidate)) |compiler| return compiler;
        }

        return null;
    }

    fn openLibrary(allocator: std.mem.Allocator, path: []const u8) !?Compiler {
        _ = allocator;
        var lib = std.DynLib.open(path) catch return null;
        errdefer lib.close();

        const compiler_initialize = lib.lookup(CompilerInitializeFn, "shaderc_compiler_initialize") orelse return null;
        const handle = compiler_initialize() orelse return null;

        return Compiler{
            .lib = lib,
            .handle = handle,
            .compiler_release = lib.lookup(CompilerReleaseFn, "shaderc_compiler_release") orelse return null,
            .options_initialize = lib.lookup(OptionsInitializeFn, "shaderc_compile_options_initialize") orelse return null,
            .options_release = lib.lookup(OptionsReleaseFn, "shaderc_compile_options_release") orelse return null,
            .options_set_source_language = lib.lookup(OptionsSetSourceLanguageFn, "shaderc_compile_options_set_source_language") orelse return null,
            .options_set_target_env = lib.lookup(OptionsSetTargetEnvFn, "shaderc_compile_options_set_target_env") orelse return null,
            .options_add_macro_definition = lib.lookup(OptionsAddMacroDefinitionFn, "shaderc_compile_options_add_macro_definition") orelse return null,
            .options_set_include_callbacks = lib.lookup(OptionsSetIncludeCallbacksFn, "shaderc_compile_options_set_include_callbacks") orelse return null,
            .options_set_suppress_warnings = lib.lookup(OptionsSetSuppressWarningsFn, "shaderc_compile_options_set_suppress_warnings") orelse return null,
            .compile_into_spv = lib.lookup(CompileIntoSpvFn, "shaderc_compile_into_spv") orelse return null,
            .result_get_error_message = lib.lookup(ResultGetErrorMessageFn, "shaderc_result_get_error_message") orelse return null,
            .result_release = lib.lookup(ResultReleaseFn, "shaderc_result_release") orelse return null,
        };
    }

    pub fn deinit(self: *Compiler) void {
        self.compiler_release(self.handle);
        self.lib.close();
    }

    pub fn compile(
        self: *Compiler,
        arena: std.mem.Allocator,
        options: CompileOptions,
    ) !Output {
        const root_path = if (std.fs.path.isAbsolute(options.root_path))
            try arena.dupe(u8, options.root_path)
        else blk: {
            const cwd = try std.process.getCwdAlloc(arena);
            break :blk try std.fs.path.resolve(arena, &.{ cwd, options.root_path });
        };

        var resolver = Resolver.init(
            arena,
            options.settings,
            options.workspace,
            options.workspace_root,
        );

        var discovery_visited = std.StringHashMapUnmanaged(void){};
        try discovery_visited.put(arena, try arena.dupe(u8, root_path), {});

        const version = try findVersion(
            &resolver,
            root_path,
            options.source,
            &discovery_visited,
            0,
        );

        if (version == null) {
            var diagnostics = std.ArrayListUnmanaged(Diagnostic){};
            try diagnostics.append(arena, .{
                .path = try arena.dupe(u8, root_path),
                .range = .{
                    .start = .{ .line = 0, .character = 0 },
                    .end = .{ .line = 0, .character = 0 },
                },
                .severity = .@"error",
                .message = "Missing #version directive",
            });
            return .{
                .diagnostics = try diagnostics.toOwnedSlice(arena),
                .includes = &.{},
            };
        }

        var source_buffer = std.ArrayListUnmanaged(u8){};
        try source_buffer.writer(arena).print("{s}\n#line 1\n", .{version.?});
        try writeWithoutVersionLines(source_buffer.writer(arena), options.source);
        if (options.source.len == 0 or options.source[options.source.len - 1] != '\n') {
            try source_buffer.append(arena, '\n');
        }
        const root_source = try source_buffer.toOwnedSlice(arena);

        const compile_options = self.options_initialize() orelse return error.ShadercOptions;
        defer self.options_release(compile_options);

        self.options_set_source_language(compile_options, source_language_glsl);
        const target = parseTargetEnv(options.settings.targetEnv);
        self.options_set_target_env(compile_options, target.env, target.version);
        if (options.settings.suppressWarnings) {
            self.options_set_suppress_warnings(compile_options);
        }

        for (options.settings.defines) |define| {
            const equals = std.mem.indexOfScalar(u8, define, '=');
            const name = if (equals) |index| define[0..index] else define;
            const value = if (equals) |index| define[index + 1 ..] else "1";
            if (name.len == 0) continue;
            self.options_add_macro_definition(compile_options, name.ptr, name.len, value.ptr, value.len);
        }

        var include_context = IncludeContext{
            .resolver = resolver,
        };
        self.options_set_include_callbacks(
            compile_options,
            resolveIncludeCallback,
            releaseIncludeCallback,
            &include_context,
        );

        const root_path_z = try arena.dupeZ(u8, root_path);
        const entry_point_z = try arena.dupeZ(u8, options.settings.entryPoint);

        const result = self.compile_into_spv(
            self.handle,
            root_source.ptr,
            root_source.len,
            @intFromEnum(options.kind),
            root_path_z.ptr,
            entry_point_z.ptr,
            compile_options,
        ) orelse return error.ShadercCompile;

        defer self.result_release(result);

        var diagnostics = std.ArrayListUnmanaged(Diagnostic){};
        if (self.result_get_error_message(result)) |message| {
            try parseDiagnostics(
                arena,
                &include_context.resolver,
                root_path,
                options.source,
                std.mem.span(message),
                &diagnostics,
            );
        }

        var includes = std.ArrayListUnmanaged([]const u8){};
        var visited_iterator = include_context.resolver.included.iterator();
        while (visited_iterator.next()) |entry| {
            try includes.append(arena, try arena.dupe(u8, entry.key_ptr.*));
        }

        return .{
            .diagnostics = try diagnostics.toOwnedSlice(arena),
            .includes = try includes.toOwnedSlice(arena),
        };
    }
};

pub const CompileOptions = struct {
    root_path: []const u8,
    source: []const u8,
    kind: ShaderKind,
    settings: *const Settings,
    workspace: ?*Workspace = null,
    workspace_root: ?[]const u8 = null,
};

const TargetEnv = struct {
    env: c_int,
    version: u32,
};

fn parseTargetEnv(value: []const u8) TargetEnv {
    if (std.ascii.eqlIgnoreCase(value, "vulkan1.0")) {
        return .{ .env = target_env_vulkan, .version = env_version_vulkan_1_0 };
    }
    if (std.ascii.eqlIgnoreCase(value, "vulkan1.1") or std.ascii.eqlIgnoreCase(value, "vulkan")) {
        return .{ .env = target_env_vulkan, .version = env_version_vulkan_1_1 };
    }
    if (std.ascii.eqlIgnoreCase(value, "vulkan1.2")) {
        return .{ .env = target_env_vulkan, .version = env_version_vulkan_1_2 };
    }
    if (std.ascii.eqlIgnoreCase(value, "vulkan1.3")) {
        return .{ .env = target_env_vulkan, .version = env_version_vulkan_1_3 };
    }
    if (std.ascii.eqlIgnoreCase(value, "vulkan1.4")) {
        return .{ .env = target_env_vulkan, .version = env_version_vulkan_1_4 };
    }
    if (std.ascii.eqlIgnoreCase(value, "opengl4.5") or std.ascii.eqlIgnoreCase(value, "opengl")) {
        return .{ .env = target_env_opengl, .version = env_version_opengl_4_5 };
    }
    if (std.ascii.eqlIgnoreCase(value, "opengl_compat")) {
        return .{ .env = target_env_opengl_compat, .version = env_version_opengl_4_5 };
    }
    return .{ .env = target_env_vulkan, .version = env_version_vulkan_1_1 };
}

const Resolver = struct {
    arena: std.mem.Allocator,
    settings: *const Settings,
    workspace: ?*Workspace,
    workspace_root: ?[]const u8,
    file_cache: std.StringHashMapUnmanaged([]const u8) = .{},
    included: std.StringHashMapUnmanaged(void) = .{},

    fn init(
        arena: std.mem.Allocator,
        settings: *const Settings,
        workspace: ?*Workspace,
        workspace_root: ?[]const u8,
    ) Resolver {
        return .{
            .arena = arena,
            .settings = settings,
            .workspace = workspace,
            .workspace_root = workspace_root,
        };
    }

    fn getFile(self: *Resolver, path: []const u8) !?[]const u8 {
        if (self.workspace) |workspace| {
            if (workspace.getDocumentByPath(path)) |document| {
                return document.source();
            }
        }

        if (self.file_cache.get(path)) |content| {
            return content;
        }

        const content = std.fs.cwd().readFileAlloc(self.arena, path, max_file_size) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const key = try self.arena.dupe(u8, path);
        try self.file_cache.put(self.arena, key, content);
        return content;
    }

    fn resolve(
        self: *Resolver,
        requested: []const u8,
        include_type: c_int,
        requesting: []const u8,
    ) !?[]const u8 {
        if (std.fs.path.isAbsolute(requested)) {
            if (try self.getFile(requested) != null) return requested;
            return null;
        }

        if (include_type == include_type_relative) {
            const directory = std.fs.path.dirname(requesting) orelse ".";
            const candidate = try std.fs.path.resolve(self.arena, &.{ directory, requested });
            if (try self.getFile(candidate) != null) return candidate;
        }

        for (self.settings.includePaths) |include_path| {
            const base = if (std.fs.path.isAbsolute(include_path))
                include_path
            else if (self.workspace_root) |root|
                try std.fs.path.join(self.arena, &.{ root, include_path })
            else blk: {
                const cwd = try std.process.getCwdAlloc(self.arena);
                break :blk try std.fs.path.join(self.arena, &.{ cwd, include_path });
            };

            const candidate = try std.fs.path.resolve(self.arena, &.{ base, requested });
            if (try self.getFile(candidate) != null) return candidate;
        }

        if (include_type == include_type_standard) {
            if (self.workspace_root) |root| {
                const candidate = try std.fs.path.resolve(self.arena, &.{ root, requested });
                if (try self.getFile(candidate) != null) return candidate;
            }
        }

        return null;
    }
};

const IncludeContext = struct {
    resolver: Resolver,

    fn resolve(
        self: *IncludeContext,
        requested: [*:0]const u8,
        include_type: c_int,
        requesting: [*:0]const u8,
    ) !?*IncludeResult {
        const requested_slice = std.mem.span(requested);
        const requesting_slice = std.mem.span(requesting);

        const path = try self.resolver.resolve(
            requested_slice,
            include_type,
            requesting_slice,
        ) orelse {
            return try self.failure("Include not found: {s}", .{requested_slice});
        };

        if (self.resolver.included.contains(path)) {
            return try self.success(path, "");
        }

        try self.resolver.included.put(
            self.resolver.arena,
            try self.resolver.arena.dupe(u8, path),
            {},
        );

        const content = try self.resolver.getFile(path) orelse {
            return try self.failure("Failed to read include: {s}", .{requested_slice});
        };

        var buffer = std.ArrayListUnmanaged(u8){};
        try writeWithoutVersionLines(buffer.writer(self.resolver.arena), content);
        if (content.len == 0 or content[content.len - 1] != '\n') {
            try buffer.append(self.resolver.arena, '\n');
        }
        const blanked = try buffer.toOwnedSliceSentinel(self.resolver.arena, 0);

        return try self.success(path, blanked);
    }

    fn success(self: *IncludeContext, path: []const u8, content: [:0]const u8) !*IncludeResult {
        const result = try self.resolver.arena.create(IncludeResult);
        const source_name = try self.resolver.arena.dupeZ(u8, path);
        result.* = .{
            .source_name = source_name.ptr,
            .source_name_length = source_name.len,
            .content = content.ptr,
            .content_length = content.len,
            .user_data = null,
        };
        return result;
    }

    fn failure(self: *IncludeContext, comptime fmt: []const u8, args: anytype) !*IncludeResult {
        const message = try std.fmt.allocPrintZ(self.resolver.arena, fmt, args);
        const result = try self.resolver.arena.create(IncludeResult);
        result.* = .{
            .source_name = "",
            .source_name_length = 0,
            .content = message.ptr,
            .content_length = message.len,
            .user_data = null,
        };
        return result;
    }
};

fn resolveIncludeCallback(
    user_data: ?*anyopaque,
    requested_source: [*:0]const u8,
    include_type: c_int,
    requesting_source: [*:0]const u8,
    include_depth: usize,
) callconv(.c) ?*IncludeResult {
    _ = include_depth;
    const context: *IncludeContext = @ptrCast(@alignCast(user_data orelse return null));
    return context.resolve(requested_source, include_type, requesting_source) catch null;
}

fn releaseIncludeCallback(_: ?*anyopaque, _: ?*IncludeResult) callconv(.c) void {}

fn writeWithoutVersionLines(writer: anytype, source: []const u8) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try writer.writeByte('\n');
        first = false;

        if (isVersionLine(line)) {
            if (line.len > 0 and line[line.len - 1] == '\r') {
                try writer.writeByte('\r');
            }
        } else {
            try writer.writeAll(line);
        }
    }
}

fn isVersionLine(raw_line: []const u8) bool {
    var line = std.mem.trimLeft(u8, raw_line, " \t");
    if (line.len == 0 or line[0] != '#') return false;
    line = std.mem.trimLeft(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, line, "version")) return false;
    return line.len == "version".len or std.ascii.isWhitespace(line["version".len]);
}

const IncludeDirective = struct {
    path: []const u8,
    include_type: c_int,
};

fn parseIncludeDirective(raw_line: []const u8) ?IncludeDirective {
    var line = std.mem.trimLeft(u8, raw_line, " \t");
    if (line.len == 0 or line[0] != '#') return null;
    line = std.mem.trimLeft(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, line, "include")) return null;
    line = line["include".len..];
    if (line.len == 0 or !std.ascii.isWhitespace(line[0])) return null;
    line = std.mem.trimLeft(u8, line, " \t");
    if (line.len == 0) return null;

    if (line[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse return null;
        return .{ .path = line[1..end], .include_type = include_type_relative };
    }
    if (line[0] == '<') {
        const end = std.mem.indexOfScalarPos(u8, line, 1, '>') orelse return null;
        return .{ .path = line[1..end], .include_type = include_type_standard };
    }
    return null;
}

fn findVersion(
    resolver: *Resolver,
    path: []const u8,
    source: []const u8,
    visited: *std.StringHashMapUnmanaged(void),
    depth: usize,
) !?[]const u8 {
    if (depth > max_include_depth) return null;

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");

        if (isVersionLine(line)) {
            return try resolver.arena.dupe(u8, std.mem.trim(u8, line, " \t\r"));
        }

        if (parseIncludeDirective(line)) |directive| {
            const resolved = try resolver.resolve(
                directive.path,
                directive.include_type,
                path,
            ) orelse continue;

            if (visited.contains(resolved)) continue;
            try visited.put(resolver.arena, try resolver.arena.dupe(u8, resolved), {});

            const content = try resolver.getFile(resolved) orelse continue;
            if (try findVersion(resolver, resolved, content, visited, depth + 1)) |version| {
                return version;
            }
        }
    }

    return null;
}

const ParsedDiagnostic = struct {
    path: []const u8,
    line: u32,
    column: ?u32,
    severity: Severity,
    message: []const u8,
};

fn parseDiagnosticLine(line: []const u8) ?ParsedDiagnostic {
    const markers = [_]struct { text: []const u8, severity: Severity }{
        .{ .text = ": fatal error: ", .severity = .@"error" },
        .{ .text = ": error: ", .severity = .@"error" },
        .{ .text = ": warning: ", .severity = .warning },
    };

    var marker_position: ?usize = null;
    var severity: Severity = .@"error";
    var marker_length: usize = 0;

    for (markers) |marker| {
        if (std.mem.lastIndexOf(u8, line, marker.text)) |position| {
            if (marker_position == null or position > marker_position.?) {
                marker_position = position;
                severity = marker.severity;
                marker_length = marker.text.len;
            }
        }
    }

    const position = marker_position orelse return null;
    const prefix = line[0..position];
    const message = std.mem.trim(u8, line[position + marker_length ..], " \t");

    const last_colon = std.mem.lastIndexOfScalar(u8, prefix, ':') orelse return null;
    const tail = prefix[last_colon + 1 ..];
    const tail_number = std.fmt.parseInt(u32, std.mem.trim(u8, tail, " \t"), 10) catch return null;

    var line_number = tail_number;
    var column: ?u32 = null;
    var path_end = last_colon;

    if (std.mem.lastIndexOfScalar(u8, prefix[0..last_colon], ':')) |previous_colon| {
        const middle = prefix[previous_colon + 1 .. last_colon];
        if (std.fmt.parseInt(u32, std.mem.trim(u8, middle, " \t"), 10)) |middle_number| {
            line_number = middle_number;
            column = tail_number;
            path_end = previous_colon;
        } else |_| {}
    }

    const path = prefix[0..path_end];
    if (path.len == 0) return null;

    return .{
        .path = path,
        .line = line_number,
        .column = column,
        .severity = severity,
        .message = message,
    };
}

fn parseDiagnostics(
    arena: std.mem.Allocator,
    resolver: *Resolver,
    root_path: []const u8,
    root_source: []const u8,
    message: []const u8,
    diagnostics: *std.ArrayListUnmanaged(Diagnostic),
) !void {
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |raw_line| {
        if (diagnostics.items.len >= max_diagnostics) break;

        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (line.len == 0) continue;

        if (parseDiagnosticLine(line)) |parsed| {
            if (std.mem.indexOf(u8, parsed.message, "Missing entry point") != null) {
                continue;
            }

            const content = if (std.mem.eql(u8, parsed.path, root_path))
                root_source
            else
                (try resolver.getFile(parsed.path)) orelse "";

            try diagnostics.append(arena, .{
                .path = try arena.dupe(u8, parsed.path),
                .range = try rangeFor(arena, content, parsed.line, parsed.column, parsed.message),
                .severity = parsed.severity,
                .message = try arena.dupe(u8, parsed.message),
            });
        } else if (std.mem.startsWith(u8, line, "error: ") or
            std.mem.startsWith(u8, line, "warning: ") or
            std.mem.startsWith(u8, line, "ERROR: "))
        {
            if (std.mem.indexOf(u8, line, "Missing entry point") != null) continue;

            const severity: Severity = if (std.mem.startsWith(u8, line, "warning: ")) .warning else .@"error";
            const text = if (std.mem.startsWith(u8, line, "warning: "))
                line["warning: ".len..]
            else if (std.mem.startsWith(u8, line, "ERROR: "))
                line["ERROR: ".len..]
            else
                line["error: ".len..];

            try diagnostics.append(arena, .{
                .path = try arena.dupe(u8, root_path),
                .range = .{
                    .start = .{ .line = 0, .character = 0 },
                    .end = .{ .line = 0, .character = 0 },
                },
                .severity = severity,
                .message = try arena.dupe(u8, text),
            });
        }
    }
}

fn rangeFor(
    arena: std.mem.Allocator,
    content: []const u8,
    line: u32,
    column: ?u32,
    message: []const u8,
) !lsp.Range {
    _ = arena;
    if (content.len == 0 or line == 0) {
        return .{
            .start = .{ .line = if (line == 0) 0 else line - 1, .character = 0 },
            .end = .{ .line = if (line == 0) 0 else line - 1, .character = 0 },
        };
    }

    const line_start = lineStartOffset(content, line - 1);
    const line_end = lineEndOffset(content, line_start);

    var start = line_start;
    var end = line_end;

    const identifier = quotedIdentifier(message);

    if (column) |value| {
        if (value > 0) {
            start = @min(line_start + value - 1, line_end);
            end = @min(start + 1, line_end);

            if (identifier) |name| {
                if (std.mem.indexOfPos(u8, content, start, name)) |absolute| {
                    if (absolute < line_end) {
                        start = absolute;
                        end = @min(start + name.len, line_end);
                    }
                }
            }
        }
    } else if (identifier) |name| {
        if (std.mem.indexOfPos(u8, content[line_start..line_end], 0, name)) |relative| {
            start = line_start + relative;
            end = @min(start + name.len, line_end);
        } else {
            start = line_start + leadingWhitespace(content[line_start..line_end]);
            end = trimEndOffset(content, start, line_end);
        }
    } else {
        start = line_start + leadingWhitespace(content[line_start..line_end]);
        end = trimEndOffset(content, start, line_end);
    }

    return .{
        .start = util.positionFromUtf8(content, @intCast(start)),
        .end = util.positionFromUtf8(content, @intCast(end)),
    };
}

fn lineStartOffset(content: []const u8, line: u32) usize {
    var current_line: u32 = 0;
    var index: usize = 0;
    while (index < content.len and current_line < line) : (index += 1) {
        if (content[index] == '\n') current_line += 1;
    }
    return index;
}

fn lineEndOffset(content: []const u8, line_start: usize) usize {
    const relative = std.mem.indexOfScalarPos(u8, content, line_start, '\n') orelse content.len;
    var end = relative;
    if (end > line_start and content[end - 1] == '\r') end -= 1;
    return end;
}

fn leadingWhitespace(line: []const u8) usize {
    var index: usize = 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) : (index += 1) {}
    return index;
}

fn trimEndOffset(content: []const u8, start: usize, end: usize) usize {
    var result = end;
    while (result > start and (content[result - 1] == ' ' or content[result - 1] == '\t')) : (result -= 1) {}
    return result;
}

fn quotedIdentifier(message: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, message, '\'') orelse return null;
    const end = std.mem.indexOfScalarPos(u8, message, start + 1, '\'') orelse return null;
    if (end == start + 1) return null;
    return message[start + 1 .. end];
}

pub const Manager = struct {
    allocator: std.mem.Allocator,
    settings: Settings = .{},
    settings_owned: bool = false,
    compiler: ?Compiler = null,
    roots: std.StringHashMapUnmanaged(Root) = .{},
    workspace_root: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator) Manager {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Manager) void {
        var roots = self.roots.iterator();
        while (roots.next()) |entry| {
            entry.value_ptr.arena.deinit();
            self.allocator.free(entry.key_ptr.*);
        }
        self.roots.deinit(self.allocator);

        if (self.compiler) |*compiler| compiler.deinit();
        if (self.workspace_root) |root| self.allocator.free(root);
        if (self.settings_owned) self.settings.deinit(self.allocator);
    }

    pub fn configure(
        self: *Manager,
        settings: Settings,
        workspace_root: ?[]const u8,
    ) !void {
        const owned_settings = try settings.dupe(self.allocator);

        if (self.settings_owned) self.settings.deinit(self.allocator);
        self.settings = owned_settings;
        self.settings_owned = true;

        if (self.workspace_root) |root| self.allocator.free(root);
        self.workspace_root = workspace_root;

        if (!settings.enabled) {
            if (self.compiler) |*compiler| compiler.deinit();
            self.compiler = null;
            return;
        }

        if (self.compiler == null) {
            self.compiler = Compiler.load(self.allocator) catch |err| blk: {
                std.log.warn("compile diagnostics disabled: failed to load libshaderc: {}", .{err});
                break :blk null;
            };
            if (self.compiler == null) {
                std.log.warn(
                    "compile diagnostics disabled: libshaderc was not found. Install shaderc/libshaderc or set GLSL_ANALYZER_SHADERC_PATH.",
                    .{},
                );
            }
        }
    }

    pub fn collectRootsIncluding(
        self: *Manager,
        path: []const u8,
        out: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,
    ) !void {
        var roots = self.roots.iterator();
        while (roots.next()) |entry| {
            for (entry.value_ptr.output.includes) |include| {
                if (std.mem.eql(u8, include, path)) {
                    try out.append(try allocator.dupe(u8, entry.key_ptr.*));
                    break;
                }
            }
        }
    }

    pub const RecompileResult = struct {
        old_paths: [][]const u8,
        new_paths: [][]const u8,
    };

    pub fn recompile(
        self: *Manager,
        workspace: *Workspace,
        document: *Workspace.Document,
        allocator: std.mem.Allocator,
    ) !RecompileResult {
        var old_paths = std.ArrayList([]const u8).init(allocator);
        errdefer old_paths.deinit();

        if (self.roots.fetchRemove(document.path)) |entry| {
            for (entry.value.output.diagnostics) |diagnostic| {
                try old_paths.append(try allocator.dupe(u8, diagnostic.path));
            }
            var root = entry.value;
            root.arena.deinit();
            self.allocator.free(entry.key);
        }

        const no_new_paths = try allocator.alloc([]const u8, 0);
        const empty_result = RecompileResult{
            .old_paths = try old_paths.toOwnedSlice(),
            .new_paths = no_new_paths,
        };

        if (!self.settings.enabled) return empty_result;

        const parsed = document.parseTree() catch null;
        if (parsed) |tree| {
            if (tree.diagnostics.len != 0) {
                // Parse errors are already published; compiling now would only
                // produce cascading compiler errors.
                return empty_result;
            }
        }

        const kind = shaderKindForPath(document.path) orelse return empty_result;
        const compiler = if (self.compiler) |*compiler| compiler else return empty_result;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const output = compiler.compile(arena.allocator(), .{
            .root_path = document.path,
            .source = document.source(),
            .kind = kind,
            .settings = &self.settings,
            .workspace = workspace,
            .workspace_root = self.workspace_root,
        }) catch |err| {
            std.log.warn("failed to compile {s}: {}", .{ document.path, err });
            arena.deinit();
            return empty_result;
        };

        const key = try self.allocator.dupe(u8, document.path);
        errdefer self.allocator.free(key);

        try self.roots.put(self.allocator, key, .{
            .arena = arena,
            .output = output,
        });

        std.log.debug("compiled {s}: {d} diagnostics, {d} includes", .{
            document.path,
            output.diagnostics.len,
            output.includes.len,
        });

        var new_paths = std.ArrayList([]const u8).init(allocator);
        for (output.diagnostics) |diagnostic| {
            try new_paths.append(try allocator.dupe(u8, diagnostic.path));
        }

        return .{
            .old_paths = try old_paths.toOwnedSlice(),
            .new_paths = try new_paths.toOwnedSlice(),
        };
    }

    pub fn remove(
        self: *Manager,
        path: []const u8,
        allocator: std.mem.Allocator,
    ) ![][]const u8 {
        var old_paths = std.ArrayList([]const u8).init(allocator);
        errdefer old_paths.deinit();

        if (self.roots.fetchRemove(path)) |entry| {
            for (entry.value.output.diagnostics) |diagnostic| {
                try old_paths.append(try allocator.dupe(u8, diagnostic.path));
            }
            var root = entry.value;
            root.arena.deinit();
            self.allocator.free(entry.key);
        }

        return old_paths.toOwnedSlice();
    }

    pub fn diagnosticsFor(
        self: *Manager,
        path: []const u8,
        allocator: std.mem.Allocator,
    ) ![]lsp.Diagnostic {
        var diagnostics = std.ArrayList(lsp.Diagnostic).init(allocator);
        errdefer diagnostics.deinit();

        var roots = self.roots.iterator();
        while (roots.next()) |entry| {
            for (entry.value_ptr.output.diagnostics) |diagnostic| {
                if (!std.mem.eql(u8, diagnostic.path, path)) continue;

                const lsp_diagnostic = lsp.Diagnostic{
                    .range = diagnostic.range,
                    .severity = switch (diagnostic.severity) {
                        .@"error" => .@"error",
                        .warning => .warning,
                    },
                    .source = "glslang",
                    .message = diagnostic.message,
                };

                if (!containsDiagnostic(diagnostics.items, lsp_diagnostic)) {
                    try diagnostics.append(lsp_diagnostic);
                }
            }
        }

        return diagnostics.toOwnedSlice();
    }

    const Root = struct {
        arena: std.heap.ArenaAllocator,
        output: Output,
    };
};

fn containsDiagnostic(diagnostics: []const lsp.Diagnostic, candidate: lsp.Diagnostic) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.range.start.line != candidate.range.start.line) continue;
        if (diagnostic.range.start.character != candidate.range.start.character) continue;
        if (diagnostic.range.end.line != candidate.range.end.line) continue;
        if (diagnostic.range.end.character != candidate.range.end.character) continue;
        if (!std.mem.eql(u8, diagnostic.message, candidate.message)) continue;
        return true;
    }
    return false;
}

test "shader kind from path" {
    try std.testing.expectEqual(ShaderKind.vertex, shaderKindForPath("a.vert").?);
    try std.testing.expectEqual(ShaderKind.fragment, shaderKindForPath("a.frag").?);
    try std.testing.expectEqual(ShaderKind.compute, shaderKindForPath("a.comp").?);
    try std.testing.expectEqual(ShaderKind.raygen, shaderKindForPath("a.rgen").?);
    try std.testing.expect(shaderKindForPath("a.glsl") == null);
}

test "parse diagnostic line" {
    const unix = parseDiagnosticLine("/tmp/a.frag:12: error: 'x' : undeclared identifier").?;
    try std.testing.expectEqualStrings("/tmp/a.frag", unix.path);
    try std.testing.expectEqual(@as(u32, 12), unix.line);
    try std.testing.expect(unix.column == null);
    try std.testing.expectEqual(Severity.@"error", unix.severity);

    const windows = parseDiagnosticLine("C:\\dir\\a.frag:12:3: warning: something").?;
    try std.testing.expectEqualStrings("C:\\dir\\a.frag", windows.path);
    try std.testing.expectEqual(@as(u32, 12), windows.line);
    try std.testing.expectEqual(@as(?u32, 3), windows.column);
    try std.testing.expectEqual(Severity.warning, windows.severity);
}

test "version and include directives" {
    try std.testing.expect(isVersionLine("#version 450"));
    try std.testing.expect(isVersionLine("  # version 450"));
    try std.testing.expect(!isVersionLine("#versioned 450"));

    const quoted = parseIncludeDirective("  #include \"foo.glsl\"").?;
    try std.testing.expectEqualStrings("foo.glsl", quoted.path);
    try std.testing.expectEqual(include_type_relative, quoted.include_type);

    const angled = parseIncludeDirective("#include <foo/bar.glsl>").?;
    try std.testing.expectEqualStrings("foo/bar.glsl", angled.path);
    try std.testing.expectEqual(include_type_standard, angled.include_type);
}

test "blank version lines keeps line numbers" {
    var buffer = std.ArrayList(u8).init(std.testing.allocator);
    defer buffer.deinit();

    try writeWithoutVersionLines(buffer.writer(), "#version 450\nint a;\n#version 460\nint b;\n");
    try std.testing.expectEqualStrings("\nint a;\n\nint b;\n", buffer.items);
}

test "diagnostic range underlines identifier" {
    const range = try rangeFor(
        std.testing.allocator,
        "float x = nope;\n",
        1,
        11,
        "'nope' : undeclared identifier",
    );
    try std.testing.expectEqual(@as(u32, 0), range.start.line);
    try std.testing.expectEqual(@as(u32, 10), range.start.character);
    try std.testing.expectEqual(@as(u32, 14), range.end.character);
}
