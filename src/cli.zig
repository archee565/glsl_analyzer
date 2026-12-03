const std = @import("std");

pub const NAME = "glsl_analyzer";

pub const Arguments = struct {
    version: bool = false,
    channel: ChannelKind = .stdio,
    client_pid: ?c_int = null,
    dev_mode: ?[]const u8 = null,
    parse_file: ?[]const u8 = null,
    print_ast: bool = false,
    format_file: ?[]const u8 = null,
    compile_file: ?[]const u8 = null,
    include_paths: std.ArrayListUnmanaged([]const u8) = .{},
    defines: std.ArrayListUnmanaged([]const u8) = .{},
    target_env: ?[]const u8 = null,
    entry_point: ?[]const u8 = null,

    pub const ChannelKind = union(enum) {
        stdio: void,
        socket: u16,
    };

    const usage =
        "Usage: " ++ NAME ++
        \\ [OPTIONS]
        \\
        \\LSP:
        \\     --clientProcessId <PID>  PID of the client process (used by LSP client).
        \\
        \\Options:
        \\ -h, --help               Print this message.
        \\     --stdio              Communicate over stdio. [default]
        \\ -p, --port <PORT>        Communicate over socket.
        \\     --dev-mode <PATH>    Enable development mode: redirects stderr to the given path.
        \\     --format <PATH>      Print formatted file and exit.
        \\     --parse-file <PATH>  Parses the given file, prints diagnostics, then exits.
        \\     --print-ast          Prints the parse tree. Only valid with --parse-file.
        \\     --compile-file <PATH>  Compiles the given shader, prints compiler diagnostics, then exits.
        \\ -I, --include-path <PATH>  Add an include search path (repeatable).
        \\ -D, --define <NAME[=VALUE]>  Define a preprocessor macro (repeatable).
        \\     --target-env <ENV>   vulkan1.0|vulkan1.1|vulkan1.2|vulkan1.3|vulkan1.4|opengl4.5
        \\     --entry-point <NAME> Entry point name for compilation (default: main).
        \\
        \\
        ;

    fn printHelp() noreturn {
        std.io.getStdOut().writer().writeAll(usage) catch {};
        std.process.exit(1);
    }

    fn printVersion() noreturn {
        std.io.getStdOut().writer().writeAll(@import("build_options").version) catch {};
        std.process.exit(0);
    }

    fn fail(comptime fmt: []const u8, args: anytype) noreturn {
        std.io.getStdErr().writer().writeAll(usage) catch {};
        std.log.err(fmt ++ "\n", args);
        std.process.exit(1);
    }

    const ValueParser = struct {
        args: *std.process.ArgIterator,
        option: []const u8,
        value: ?[]const u8,

        pub fn get(self: *@This(), name: []const u8) []const u8 {
            if (self.value) |value| return value;
            if (self.args.next()) |value| return value;
            fail("'{s}' expects an argument '{s}'", .{ self.option, name });
        }
    };

    pub fn parse(allocator: std.mem.Allocator, args: *std.process.ArgIterator) !Arguments {
        _ = args.skip();

        var parsed = Arguments{};

        while (args.next()) |arg| {
            const option_end = std.mem.indexOfScalar(u8, arg, '=') orelse arg.len;
            const option = arg[0..option_end];

            var value_parser = ValueParser{
                .args = args,
                .option = option,
                .value = if (option_end == arg.len) null else arg[option_end + 1 ..],
            };

            if (isAny(option, &.{ "--help", "-h" })) {
                printHelp();
            }

            if (isAny(option, &.{ "--version", "-v" })) {
                printVersion();
            }

            if (isAny(option, &.{"--stdio"})) {
                parsed.channel = .stdio;
                continue;
            }

            if (isAny(option, &.{"--dev-mode"})) {
                const path = value_parser.get("PATH");
                parsed.dev_mode = path;
                continue;
            }

            if (isAny(option, &.{ "--port", "-p" })) {
                const value = value_parser.get("PORT");
                const port = std.fmt.parseInt(u16, value, 10) catch
                    fail("{s}: not a valid port number: {s}", .{ option, value });
                parsed.channel = .{ .socket = port };
                continue;
            }

            if (isAny(option, &.{"--clientProcessId"})) {
                const value = value_parser.get("PID");
                parsed.client_pid = std.fmt.parseInt(c_int, value, 10) catch
                    fail("{s}: not a valid PID: {s}", .{ option, value });
                continue;
            }

            if (isAny(option, &.{"--parse-file"})) {
                parsed.parse_file = value_parser.get("PATH");
                continue;
            }

            if (isAny(option, &.{"--print-ast"})) {
                parsed.print_ast = true;
                continue;
            }

            if (isAny(option, &.{"--format"})) {
                parsed.format_file = value_parser.get("PATH");
                continue;
            }

            if (isAny(option, &.{"--compile-file"})) {
                parsed.compile_file = value_parser.get("PATH");
                continue;
            }

            if (isAny(option, &.{ "--include-path", "-I" })) {
                try parsed.include_paths.append(allocator, value_parser.get("PATH"));
                continue;
            }

            if (isAny(option, &.{ "--define", "-D" })) {
                try parsed.defines.append(allocator, value_parser.get("NAME[=VALUE]"));
                continue;
            }

            if (isAny(option, &.{"--target-env"})) {
                parsed.target_env = value_parser.get("ENV");
                continue;
            }

            if (isAny(option, &.{"--entry-point"})) {
                parsed.entry_point = value_parser.get("NAME");
                continue;
            }

            fail("unexpected argument '{s}'", .{arg});
        }

        return parsed;
    }

    pub fn deinit(self: *Arguments, allocator: std.mem.Allocator) void {
        self.include_paths.deinit(allocator);
        self.defines.deinit(allocator);
    }

    fn isAny(name: []const u8, expected: []const []const u8) bool {
        for (expected) |string| {
            if (std.mem.eql(u8, name, string)) return true;
        } else {
            return false;
        }
    }
};
