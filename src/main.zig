const std = @import("std");

const pabrikcore = @import("pabrikcore");

// Puts pabrik's crash reporter at the FRONT of the Windows exception chain (std's vectored handler would otherwise swallow access violations).
pub const debug = pabrikcore.crash_handler.root_debug;

const ai_mod = pabrikcore.ai_mod;
const helpers = @import("helpers");
const gserverz = pabrikcore.gserverz;
const http_routes = pabrikcore.http_routes;
const static_files = pabrikcore.static_files;
// Re-exported via pabrikcore so the exe module never @imports the file directly (dual-module error — see root.zig).
const cleanup_stale_worker = pabrikcore.cleanup_stale_worker;
const cleanup_stale_background_process = pabrikcore.cleanup_stale_background_process;
// Retention crons: `logs` keeps 30 days; a transcript whose newest message is 90 days old moves to the sibling archive.db.
const prune_logs = pabrikcore.prune_logs;
const archive_transcripts = pabrikcore.archive_transcripts;
const background_process = pabrikcore.ai_mod.background_process;

// Boot phases (extracted from this file): the exe module reaches them via pabrikcore.* for the same dual-module reason as above.
const shutdown = pabrikcore.boot_shutdown;
const cli_dispatch = pabrikcore.boot_cli_dispatch;
const db_cli = pabrikcore.boot_db_cli;
const headless_dispatch = pabrikcore.boot_headless_dispatch;
const server_boot = pabrikcore.boot_server_boot;
// The DB policy and its `--db-*` overrides, plus the reader-pool reaper that keeps the elastic pool from holding a burst's readers forever.
const db_config = pabrikcore.boot_db_config;
// The `--database*` family: which backend to open, and where it lives.
const db_target = pabrikcore.boot_db_target;
const static_serve = pabrikcore.http_static_serve;
const vmd_lifecycle = pabrikcore.vmd_lifecycle;

/// The manager this server started goes down with it: SIGTERM first, so it stops the VMs it owns, then SIGKILL for a manager that will not go.
fn stopManager() void {
    const pid = vmd_lifecycle.spawnedPid() orelse return;
    std.log.info("stopping the VM manager (pid {d})", .{pid});
    switch (vmd_lifecycle.stopSpawned(vmd_lifecycle.default_stop_timeout_ms)) {
        .stopped => std.log.info("VM manager stopped", .{}),
        .killed => std.log.warn("the VM manager ignored SIGTERM; it was killed", .{}),
        .survived => std.log.err("the VM manager is still running", .{}),
        .nothing_to_stop => {},
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const environment = init.environ_map;
    const io = init.io;

    // Keep /proc/<pid>/environ (DB conninfo, OIDC secret, master key) out of reach of the uid agent commands run as (PABRIK_AGENT_UID).
    if (comptime @import("builtin").os.tag == .linux) _ = std.posix.prctl(.SET_DUMPABLE, .{0}) catch 0;

    if (try cli_dispatch.dispatchServiceSubcommand(allocator, io, environment, init)) return;
    if (try db_cli.dispatchDbSubcommand(allocator, io, environment, init)) return;
    if (try cli_dispatch.dispatchCreateAdmin(allocator, io, environment, init)) return;

    _ = pabrikcore.boot_process_job.adopt();

    // Headless mode boots the whole backend and runs a turn WITHOUT binding a port.
    if (try headless_dispatch.dispatchHeadless(allocator, io, environment, init)) return;

    server_boot.ignoreSigpipe();

    // Flatten argv for the parser (it dupes what it keeps: the iterator's buffers are freed on Windows).
    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_iter.deinit();
    var argv_flat: std.ArrayList([]const u8) = .empty;
    defer argv_flat.deinit(allocator);
    while (args_iter.next()) |arg| try argv_flat.append(allocator, arg);

    // `var` because --tls-selfsigned overwrites the parsed cert/key paths.
    var cli = (try server_boot.parseCliArgs(allocator, argv_flat.items)) orelse return;
    // Before TLS and the config thread: a refused mode must exit cleanly.
    const boot_mode = server_boot.enforceRuntimeMode(allocator, io, environment, &cli) orelse std.process.exit(2);
    std.log.info("runtime mode: {s}", .{@tagName(boot_mode)});
    const tls_ctx = try server_boot.setupTlsCtx(allocator, environment, &cli);

    if (init.environ_map.get("HOME")) |home| {
        std.log.info("HOME={s}", .{home});
    }

    var llm_config = pabrikcore.config.LlmConfig.init(allocator, io, null, environment) catch |err| {
        std.log.err("Failed to load config: {s}", .{@errorName(err)});
        return err;
    };
    // Heap-moved for the holder swap below; freed via `freeAllLlmConfigs` at shutdown, so no defer here.
    if (llm_config.validate()) |_| {} else |err| {
        std.log.warn(
            "Config validation: {s}. LLM calls will fail until api_key/model/base_url are populated in ~/.config/pabrik/config.json.",
            .{@errorName(err)},
        );
    }

    const initial_llm_config_ptr = try allocator.create(pabrikcore.config.LlmConfig);
    errdefer allocator.destroy(initial_llm_config_ptr);
    initial_llm_config_ptr.* = llm_config;

    // Which backend to open, and where it lives.
    var db_request: db_target.Request = .{};
    {
        var leftover: std.ArrayList([]const u8) = .empty;
        defer leftover.deinit(allocator);
        db_target.parseArgs(allocator, argv_flat.items, &db_request, &leftover) catch |err| {
            db_target.reportArgError(argv_flat.items, err);
            std.process.exit(2);
        };
    }

    // `--db-*` flags retune the connection policy (page cache, reader pool, mmap window), parsed here because that module owns the defaults and a bad one must be …
    var db_overrides: std.ArrayList(db_config.Override) = .empty;
    defer db_overrides.deinit(allocator);
    if (db_config.parseOverrides(allocator, argv_flat.items, &db_overrides)) |_| {} else |err| {
        // Name the offending flag: `parseOverrides` stops at the first bad one, so the last `--db-*` in argv is the one that failed.
        for (argv_flat.items) |arg| {
            if (std.mem.startsWith(u8, arg, "--db-") or std.mem.startsWith(u8, arg, "--db_")) {
                db_config.reportOverrideError(arg, err);
            }
        }
        return error.InvalidArgs;
    }

    var db_handles = server_boot.openDatabase(allocator, io, environment, db_request, db_overrides.items) catch |err| {
        if (db_target.isResolveError(err)) {
            db_target.reportResolveError(db_request, @errorCast(err));
            std.process.exit(2);
        }
        return err;
    };
    defer db_handles.deinit();
    const db = &db_handles.db;

    const tmp_path = environment.get("TMPDIR") orelse
        environment.get("TEMP") orelse
        environment.get("TMP") orelse
        "/tmp";
    const log_file_path = try std.fs.path.join(allocator, &.{ tmp_path, "agentic_coding.log" });
    defer allocator.free(log_file_path);

    pabrikcore.setPanicLogPath(log_file_path);
    // Crash handlers go in BEFORE the HTTP server starts, sharing the panic log path (see src/service/crash_handler.zig for the contract).
    pabrikcore.crash_handler.setCrashLogPath(log_file_path);
    pabrikcore.crash_handler.setCrashIo(io);
    pabrikcore.crash_handler.installCrashHandlers();

    pabrikcore.loggermod.initGlobalColor(allocator, io, .{
        .min_level = .debug,
        .output_mode = .stdout,
        .log_file_path = log_file_path,
        .include_location = true,
        .include_request_id = true,
        .include_timestamp = true,
    });
    defer pabrikcore.loggermod.deinitGlobal(io);

    const global_logger_ptr = pabrikcore.loggermod.getGlobal().?;

    const ctxParent = try allocator.create(pabrikcore.App);
    defer allocator.destroy(ctxParent);
    ctxParent.* = pabrikcore.App{
        .allocator = allocator,
        .io = io,
        .db = db,
        .llm_config_holder = .{ .current = initial_llm_config_ptr },
        .logger = global_logger_ptr,
        .environment = environment,
        .event_bus = undefined, // set below after initialization
        .server = undefined, // set below after initialization
        .group_emit_session_create = .init,
        .group_bg_watchers = .init,
    };

    // The object store.
    ctxParent.storage_runtime = pabrikcore.storage.runtime.Runtime.fromEnvironment(allocator, io, environment) catch |err| blk: {
        std.log.err("storage: object store disabled: {s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (ctxParent.storage_runtime) |runtime| runtime.deinit();

    // `--no-static-dir` wins over `--static-dir` regardless of order.
    if (cli.no_static_dir) {
        if (cli.static_dir) |dir_arg| allocator.free(dir_arg);
        std.log.info("--no-static-dir: API only, no static files at /.", .{});
    } else if (cli.static_dir) |dir_arg| ctxParent.static_dir_path = dir_arg;
    // Installer layouts ship html/ beside the install root (install.sh extracts it next to the binaries, mirroring zig-out/bin/html; Windows keeps …
    if (ctxParent.static_dir_path == null) {
        var candidates: std.ArrayList([]const u8) = .empty;
        defer {
            for (candidates.items) |c| allocator.free(c);
            candidates.deinit(allocator);
        }
        const addCandidate = struct {
            fn run(
                list: *std.ArrayList([]const u8),
                alloc: std.mem.Allocator,
                parts: []const []const u8,
            ) void {
                const dir = std.fs.path.join(alloc, parts) catch return;
                list.append(alloc, dir) catch alloc.free(dir);
            }
        }.run;
        // Next-to-executable probe.
        var exe_dir: ?[]u8 = null;
        defer if (exe_dir) |d| allocator.free(d);
        if (std.process.executablePathAlloc(io, allocator)) |exe_path| {
            defer allocator.free(exe_path);
            if (std.fs.path.dirname(exe_path)) |d| {
                exe_dir = allocator.dupe(u8, d) catch null;
            }
        } else |_| {}
        if (exe_dir == null and argv_flat.items.len > 0) {
            const argv0 = argv_flat.items[0];
            if (std.mem.indexOfAny(u8, argv0, "/\\") != null) {
                if (std.fs.path.dirname(argv0)) |d| exe_dir = allocator.dupe(u8, d) catch null;
            }
        }
        if (exe_dir) |d| {
            addCandidate(&candidates, allocator, &.{ d, "html" });
        }
        if (@import("builtin").os.tag == .windows) {
            if (environment.get("LOCALAPPDATA")) |appdata| {
                addCandidate(&candidates, allocator, &.{ appdata, "pabrik", "html" });
            }
        } else {
            if (environment.get("XDG_DATA_HOME")) |xdg| {
                addCandidate(&candidates, allocator, &.{ xdg, "pabrik", "html" });
            } else if (environment.get("HOME")) |home| {
                addCandidate(&candidates, allocator, &.{ home, ".local", "share", "pabrik", "html" });
            }
            // System installs (--system): absolute from the start.
            addCandidate(&candidates, allocator, &.{ "/", "usr", "local", "share", "pabrik", "html" });
            addCandidate(&candidates, allocator, &.{ "/", "usr", "share", "pabrik", "html" });
        }
        if (server_boot.findBundledWebapp(io, allocator, candidates.items)) |dir| {
            ctxParent.static_dir_path = dir;
            std.log.info("serving installed webapp from {s}", .{dir});
        }
    }
    // Where this database lives, so the transcript archiver puts `archive.db` beside it instead of guessing a directory.
    ctxParent.db_path = if (db_handles.target.backend == .sqlite) db_handles.target.sqlite_path else "";

    // Flags win, then the environment (a Kubernetes Secret sets these without putting them in argv). `--auth-oidc-issuer/client-id/client-secret` are one unit: any subset is a boot error, and the complete set turns auth on exactly like `--auth`.
    const oidc_issuer = cli.oidc_issuer orelse environment.get("PABRIK_OIDC_ISSUER");
    const oidc_client_id = cli.oidc_client_id orelse environment.get("PABRIK_OIDC_CLIENT_ID");
    const oidc_client_secret = cli.oidc_client_secret orelse environment.get("PABRIK_OIDC_CLIENT_SECRET");
    const oidc_parts: usize = @as(usize, @intFromBool(oidc_issuer != null)) +
        @as(usize, @intFromBool(oidc_client_id != null)) +
        @as(usize, @intFromBool(oidc_client_secret != null));
    if (oidc_parts != 0 and oidc_parts != 3) {
        std.log.err("OIDC auth needs issuer, client id and client secret together ({d}/3 given): --auth-oidc-* flags or PABRIK_OIDC_* env", .{oidc_parts});
        std.process.exit(2);
    }
    const oidc_configured = oidc_parts == 3;
    ctxParent.auth_enabled = cli.auth_enabled or oidc_configured;
    if (oidc_configured) {
        ctxParent.auth_oidc = .{
            .issuer = oidc_issuer.?,
            .client_id = oidc_client_id.?,
            .client_secret = oidc_client_secret.?,
            .redirect_url = cli.oidc_redirect_url orelse environment.get("PABRIK_OIDC_REDIRECT_URL"),
            .scopes = cli.oidc_scopes orelse environment.get("PABRIK_OIDC_SCOPES") orelse pabrikcore.oidc.default_scopes,
            .authorization_url = cli.oidc_authorization_url orelse environment.get("PABRIK_OIDC_AUTHORIZATION_URL"),
            .token_url = cli.oidc_token_url orelse environment.get("PABRIK_OIDC_TOKEN_URL"),
            .userinfo_url = cli.oidc_userinfo_url orelse environment.get("PABRIK_OIDC_USERINFO_URL"),
        };
        std.log.info("OIDC login enabled: {s}", .{oidc_issuer.?});
    }
    if (ctxParent.auth_enabled) {
        std.log.info("--auth on: per-user LLM config comes from users.config_json; config.json is ignored.", .{});
    }

    _ = try pabrikcore.setSingleton(ctxParent);

    // `mode="background_persistence"` services die with the pabrik that owns them.
    if (background_process.sweepServicesOnBoot(db, io, allocator)) |sweep| {
        if (sweep.killed > 0 or sweep.marked_orphaned > 0) {
            std.log.info(
                "background services: swept {d} row(s) from a previous run, killed {d}",
                .{ sweep.marked_orphaned, sweep.killed },
            );
        }
    } else |err| {
        std.log.warn("background service boot sweep failed: {s}", .{@errorName(err)});
    }

    // models.dev model catalog: read the cached snapshot from the DB (local, no network) and kick the detached hourly sync.
    server_boot.loadModelCatalog(allocator, db);

    // Eager globals: call sites go through the singleton instead of lazy-init on first MCP use; the defers free the arenas at shutdown.
    ctxParent.mcp_stdio_registry = pabrikcore.mcp_stdio.StdioRegistry.global(allocator);
    ctxParent.mcp_http_registry = pabrikcore.mcp_http.HttpRegistry.global(allocator);
    defer pabrikcore.mcp_stdio.StdioRegistry.deinitGlobal();
    defer pabrikcore.mcp_stdio.GuestRegistry.deinitGlobal();
    defer pabrikcore.mcp_http.HttpRegistry.deinitGlobal();

    const event_bus_mod = pabrikcore.event_bus;
    var event_bus = event_bus_mod.EventBus.init("my-bus", allocator, io);
    defer event_bus.deinit();
    ctxParent.event_bus = &event_bus;

    // Routine scheduler: a concurrent Io task (no thread spawned), after setSingleton + event bus so its fire path can emit events.
    ai_mod.startup.start(allocator, db, ctxParent, io) catch |err| {
        std.log.err("Failed to submit routine scheduler: {s}", .{@errorName(err)});
    };

    // Explicit --port wins; otherwise web_launch_enabled decides.
    var port: u16 = server_boot.resolvePort(cli.port, llm_config.web_launch_enabled);
    if (port == 0) {
        port = pabrikcore.web_port.pickFreePort(io) catch |err| {
            std.log.err("web launch: no free port in [{d},{d}]: {s}", .{
                pabrikcore.web_port.web_port_range_start,
                pabrikcore.web_port.web_port_range_end,
                @errorName(err),
            });
            return err;
        };
        std.log.info("web launch: browser mode on http://127.0.0.1:{d}/", .{port});
    }

    // Loopback by default; a container sets `--host 0.0.0.0` (or PABRIK_HOST) so the Service and kubelet probes can reach the process.
    const bind_host = cli.host orelse environment.get("PABRIK_HOST") orelse "127.0.0.1";
    const address = blk: {
        const first = gserverz.Address.init(bind_host, port) catch |err| switch (err) {
            error.BindFailed => {
                // An explicit --port is operator intent: fail loud so a typo'd flag never silently serves somewhere unexpected.
                if (cli.port != null) {
                    std.log.err("cannot bind {s}:{d} - address already in use (is another pabrik already running on this port?)", .{ bind_host, port });
                    std.process.exit(1);
                }
                // Default-port convenience, on every platform: the user asked for no port in particular (usually the 8081 default), so a taken port picks a free one instead of …
                std.log.warn("port {d} is already in use - picking a free port instead", .{port});
                port = pabrikcore.web_port.pickFreePort(io) catch |pick_err| {
                    std.log.err("no free port available: {s}", .{@errorName(pick_err)});
                    return pick_err;
                };
                break :blk try gserverz.Address.init(bind_host, port);
            },
            else => return err,
        };
        break :blk first;
    };
    const gs = try gserverz.GinwaServer.init(allocator, io, address);
    defer gs.deinit();
    gs.enable_h2c = cli.enable_h2c;

    // The engine's cross-site pre-gate is a TENANT defence: on in --saas only.
    const allowed_origins = try ai_mod.http_handlers.preview_origin.allowedFor(allocator, environment, address.port);
    // `allow_same_origin`: the app's own origin passes the gate, so a deployment behind a proxy serves its public origin with no allowlist.
    gs.cors = .{
        .enabled = boot_mode == .saas,
        .allowed_origins = allowed_origins,
        .allow_same_origin = true,
    };

    // SIGINT/SIGTERM close the listener via shutdown(), unblocking listen() so the post-listen block below runs.
    shutdown.setServer(gs);
    shutdown.reset();
    pabrikcore.signal_handlers.installShutdownHandlers(shutdown.handleShutdownSignal);

    if (tls_ctx) |ctx| gs.setTlsCtx(ctx);
    if (cli.enable_h2c) pabrikcore.loggermod.debugPrint("HTTP/2 (h2c) enabled on this port (HTTP/1.1 clients unaffected)\n", .{});

    var static_dir_cfg: ?*static_files.StaticDirConfig = null;
    defer if (static_dir_cfg) |cfg| server_boot.freeStaticDir(allocator, cfg);

    if (ctxParent.static_dir_path) |dir| {
        const cfg = try server_boot.setupStaticDir(allocator, io, dir);
        static_dir_cfg = cfg;
        gs.setStaticDirHandler(static_serve.staticDirHandler, @ptrCast(cfg));
    }

    var group: std.Io.Group = .init;
    defer group.cancel(io);

    try group.concurrent(
        io,
        struct {
            fn run(gss: *gserverz.GinwaServer) void {
                gss.sse_manager.startEventLoop(5) catch {};
            }
        }.run,
        .{gs},
    );

    ctxParent.server = gs;
    try http_routes.registerAll(gs);

    _ = try event_bus.subscribe(ai_mod.ai_workflow.RunParamsNew, "ai_worker_flow", ai_mod.ai_workflow.CallbackAiWorkerFlow.callback);
    ctxParent.server.sse_manager.on_disconnect = ai_mod.handleClientDisconnect;

    // Durability: a `worker` row is a turn a dead process left mid-flight.
    pabrikcore.resume_workers_on_boot.resumeWorkersOnBoot(ctxParent);

    pabrikcore.loggermod.debugPrint("Agent is ready to serve!\n", .{});
    // The browser URL, on every boot path — not just web-launch mode.
    pabrikcore.loggermod.debugPrint("Open in your browser: http://127.0.0.1:{d}/\n", .{port});
    if (ctxParent.static_dir_path != null) {
        pabrikcore.loggermod.debugPrint("App: http://127.0.0.1:{d}/app\n", .{port});
    } else {
        pabrikcore.loggermod.debugPrint("Health check: http://127.0.0.1:{d}/health\n", .{port});
    }

    const boot_unix = std.Io.Clock.now(.real, io).toSeconds();
    _ = gs.cronjob_manager.register(
        "* * * * *",
        "cleanup_stale_worker",
        cleanup_stale_worker.handle,
        null,
        boot_unix,
    ) catch |err| {
        std.log.err("Failed to register heartbeat cron: {s}", .{@errorName(err)});
    };
    _ = gs.cronjob_manager.register(
        "* * * * *",
        "cleanup_stale_background_process",
        cleanup_stale_background_process.handle,
        null,
        boot_unix,
    ) catch |err| {
        std.log.err("Failed to register cleanup_stale_background_process cron: {s}", .{@errorName(err)});
    };
    // Retention runs daily, in the small hours, and the two never overlap: the archive frees rows first, the log prune then hands its own pages back.
    _ = gs.cronjob_manager.register(
        "0 4 * * *",
        "prune_logs",
        prune_logs.handle,
        null,
        boot_unix,
    ) catch |err| {
        std.log.err("Failed to register prune_logs cron: {s}", .{@errorName(err)});
    };
    _ = gs.cronjob_manager.register(
        "15 4 * * *",
        "archive_transcripts",
        archive_transcripts.handle,
        null,
        boot_unix,
    ) catch |err| {
        std.log.err("Failed to register archive_transcripts cron: {s}", .{@errorName(err)});
    };
    try gs.listenEventLoop(.{ .dispatch_mode = .worker_pool });

    // The manager is this server's child, so it goes down with the server.
    stopManager();

    // Post-listen shutdown.
    if (shutdown.isRequested()) {
        std.log.info("shutdown signal received — listener closed, flushing in-flight requests", .{});

        // `mode="background_persistence"` processes belong to THIS service, so they go down with it — a dev server still holding its port after the user quit pabrik is …
        if (background_process.killServicesForShutdown(db, io, allocator)) |killed| {
            if (killed > 0) std.log.info("background services: stopped {d} on shutdown", .{killed});
        } else |err| {
            std.log.warn("background service shutdown kill failed: {s}", .{@errorName(err)});
        }

        // Exit instead of unwinding: full unwind segfaults and the stops race signal-interrupted workers.
        if (ctxParent.storage_runtime) |runtime| {
            runtime.deinit();
            ctxParent.storage_runtime = null;
        }
        helpers.sleepMillis(50);
        std.process.exit(0);
    }

    // Only /test/shutdown reaches here (the signal path exits above): join the cron thread BEFORE the defers free its context, or it segfaults ~10s later (rc=-11).
    gs.cronjob_manager.stop();
    gs.sse_manager.stop();
}
