//! The suite supervisor owns the writer. HTTP requests open separate readers,
//! which see the most recently committed snapshot while a target is running.
const std = @import("std");
const native = @import("native.zig");
const builtin = @import("builtin");
const sqlite = @import("sqlite/bindings.zig");

pub const schema_version = "roc-star-db/2";
pub const supported_read_versions = [_][]const u8{ "roc-star-db/1", schema_version };
pub const Error = error{
    DatabaseExists,
    DatabaseOpen,
    DatabaseMissing,
    DatabaseBusy,
    DatabaseConstraint,
    DatabaseIo,
    DatabaseCorrupt,
    UnsupportedSchema,
    NewerSchema,
    Sql,
    InvalidQuery,
    QueryTimeout,
    ResultTooLarge,
    OutOfMemory,
};

pub const Value = union(enum) {
    null_value,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

pub const Database = struct {
    handle: *sqlite.Db,
    read_only: bool,
    /// Whether a suite held its lock on the file just before it was opened.
    writer_held: ?bool = null,

    /// Reserve a new file without replacing a previous suite's results.
    pub fn create(path: [:0]const u8) Error!Database {
        if (path.len == 0 or path[path.len - 1] == '/' or
            std.mem.eql(u8, path, ":memory:") or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.DatabaseOpen;

        // A symlink in a parent is normal on macOS (/tmp, /var). Resolve
        // directories before asking SQLite to reject links in the filename.
        const allocator = std.heap.c_allocator;
        const destination = if (native.windows) blk: {
            const io = std.Io.Threaded.global_single_threaded.io();
            const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| return switch (err) {
                error.PathAlreadyExists => error.DatabaseExists,
                else => error.DatabaseOpen,
            };
            file.close(io);
            break :blk path;
        } else try reservePosix(allocator, path);
        defer if (!native.windows) allocator.free(destination);
        errdefer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), destination) catch {};
        return initialize(destination);
    }

    fn reservePosix(allocator: std.mem.Allocator, path: [:0]const u8) Error![:0]const u8 {
        const parent = try allocator.dupeSentinel(u8, std.fs.path.dirname(path) orelse ".", 0);
        defer allocator.free(parent);
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = std.c.realpath(parent, &resolved_buffer) orelse return error.DatabaseOpen;
        const destination = try std.fs.path.joinZ(allocator, &.{ std.mem.span(resolved), std.fs.path.basename(path) });
        errdefer allocator.free(destination);
        const fd = std.c.open(destination.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return switch (std.c.errno(fd)) {
            .EXIST => error.DatabaseExists,
            else => error.DatabaseOpen,
        };
        _ = std.c.close(fd);
        return destination;
    }

    fn initialize(destination: [:0]const u8) Error!Database {
        const db = try open(destination, sqlite.open_readwrite | sqlite.open_nofollow);
        errdefer db.close();
        try db.exec("PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;");
        try db.setJournalMode("PRAGMA journal_mode=WAL", "wal");
        try db.exec("BEGIN IMMEDIATE");
        errdefer db.exec("ROLLBACK") catch {};
        try db.exec(@embedFile("report_schema.sql"));
        try db.run(
            \\INSERT INTO run_meta (
            \\  id, schema_version, started_at_utc, status, command, os, arch, abi,
            \\  headline_metric, counter_backend, counter_scope
            \\) VALUES (
            \\  1, ?, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), 'running', 'suite', ?, ?, ?, 'ns', 'none', 'none'
            \\)
        , .{ schema_version, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.abi) });
        try db.exec("COMMIT");
        return db;
    }

    /// Whether a new measurement can be written here. A recording of an older
    /// version lacks columns that this version fills.
    pub fn takesMeasurements(db: Database) Error!bool {
        const fresh = try open(":memory:", sqlite.open_readwrite | sqlite.open_create);
        defer fresh.close();
        try fresh.exec(@embedFile("report_schema.sql"));
        const wanted = try fresh.prepare("SELECT t.name,c.name FROM sqlite_schema t JOIN pragma_table_info(t.name) c WHERE t.type='table'");
        defer wanted.finalize();
        const held = try db.prepare("SELECT 1 FROM pragma_table_info(?1) WHERE name=?2");
        defer held.finalize();
        while (try wanted.step() == .row) {
            try held.bindText(1, wanted.column(0).text);
            try held.bindText(2, wanted.column(1).text);
            if (try held.step() != .row) return false;
            try held.reset();
        }
        return true;
    }

    /// Append probes to a suite whose original writer has finished.
    pub fn openProbeWriter(path: [:0]const u8) Error!Database {
        const db = try open(path, sqlite.open_readwrite);
        errdefer db.close();
        {
            const stmt = try db.prepare("SELECT schema_version FROM run_meta WHERE id=1 AND finished_at_utc IS NOT NULL");
            defer stmt.finalize();
            if (try stmt.step() != .row) return error.DatabaseBusy;
            const version = stmt.column(0);
            if (version != .text or !std.mem.eql(u8, version.text, schema_version)) return error.UnsupportedSchema;
        }
        try db.exec("PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;");
        try db.setJournalMode("PRAGMA journal_mode=WAL", "wal");
        return db;
    }

    pub fn openReadOnly(path: [:0]const u8) Error!Database {
        // The suite saves its last status before it gives the lock up, so the
        // lock is looked at before the status is read, never after.
        const writer_held = WriterLock.held(path);
        var db = open(path, sqlite.open_readonly) catch |err| return if (err == error.DatabaseOpen and missing(path)) error.DatabaseMissing else err;
        errdefer db.close();
        db.writer_held = writer_held;
        try db.exec("PRAGMA query_only=ON;");
        const stmt = db.prepare("SELECT schema_version FROM run_meta WHERE id=1") catch |err| switch (err) {
            error.Sql => return error.UnsupportedSchema,
            else => return err,
        };
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.UnsupportedSchema;
        const version = stmt.column(0);
        const supported = for (supported_read_versions) |accepted| {
            if (version == .text and std.mem.eql(u8, version.text, accepted)) break true;
        } else false;
        if (!supported) return if (version == .text and newerSchema(version.text)) error.NewerSchema else error.UnsupportedSchema;
        return db;
    }

    fn newerSchema(version: []const u8) bool {
        const family = "roc-star-db/";
        if (!std.mem.startsWith(u8, version, family)) return false;
        const number = std.fmt.parseInt(u32, version[family.len..], 10) catch return false;
        return number > comptime std.fmt.parseInt(u32, schema_version[family.len..], 10) catch unreachable;
    }

    fn missing(path: [:0]const u8) bool {
        std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch |err| return err == error.FileNotFound;
        return false;
    }

    /// Whether the suite that writes this recording is gone and left it
    /// unfinished. Null when the recording cannot say: the run has finished,
    /// or its suite could not lock the file, or it was made by 0.11 or earlier.
    pub fn writerGone(self: Database) Error!?bool {
        const held = self.writer_held orelse return null;
        // Other systems do not see this one's locks.
        const stmt = self.prepare("SELECT 1 FROM run_meta WHERE id=1 AND status='running' AND writer_lock=1 AND os=?1") catch |err| return if (err == error.Sql) null else err;
        defer stmt.finalize();
        try stmt.bindText(1, @tagName(builtin.os.tag));
        return if (try stmt.step() == .row) !held else null;
    }

    /// Open a database that some other program wrote, for `TARGET validate`.
    /// No roc-star schema is expected, and the file is not trusted: its
    /// schema may define views, and its pages may be damaged or crafted.
    ///
    /// The name is a plain path. `open` passes no `SQLITE_OPEN_URI`, so a
    /// name cannot select another VFS or `immutable=1`, which would skip a
    /// write-ahead log that holds the end of the recording.
    pub fn openForeign(path: [:0]const u8) Error!Database {
        // SQLite opens a private temporary database for either name.
        if (path.len == 0 or std.mem.eql(u8, path, ":memory:")) return error.DatabaseOpen;
        const db = try open(path, sqlite.open_readonly);
        errdefer db.close();
        // Defence in depth on a connection that cannot write: no writes to
        // the schema or shadow tables, and no trigger ever runs.
        _ = sqlite.sqlite3_db_config(db.handle, sqlite.dbconfig_defensive, @as(c_int, 1), @as(?*c_int, null));
        _ = sqlite.sqlite3_db_config(db.handle, sqlite.dbconfig_enable_trigger, @as(c_int, 0), @as(?*c_int, null));
        try db.exec("PRAGMA query_only=ON; PRAGMA cell_size_check=ON; PRAGMA mmap_size=0;");
        // Reading the schema is what tells a database from any other file.
        const stmt = try db.prepare("SELECT count(*) FROM sqlite_schema");
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.DatabaseCorrupt;
        return db;
    }

    /// SQLite's `quick_check`, which its guidance for untrusted files asks
    /// for before any other statement: the first problem found, or null. It
    /// reads every page once and stops at `deadline_ms`.
    pub fn quickCheck(self: Database, allocator: std.mem.Allocator, deadline_ms: usize) Error!?[]u8 {
        sqlite.sqlite3_progress_handler(self.handle, 1000, queryProgress, @ptrFromInt(monotonicMs() + deadline_ms));
        defer sqlite.sqlite3_progress_handler(self.handle, 0, null, null);
        const stmt = try self.prepare("PRAGMA quick_check(1)");
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.DatabaseCorrupt;
        const first = stmt.column(0);
        if (first == .text and std.mem.eql(u8, first.text, "ok")) return null;
        return try allocator.dupe(u8, if (first == .text) first.text else "quick_check reported a problem");
    }

    /// What `prepareExtraction` allows one query: a deadline in milliseconds
    /// from now, the bytes of one value or row, and the bytes of the SQL.
    pub const Extraction = struct { deadline_ms: usize, max_value_bytes: usize, max_sql_bytes: usize = 1024 * 1024 };

    /// Prepare the one read-only statement that selects a recording's rows
    /// from a foreign database. Unlike `prepareUserQuery`, whose SQL arrives
    /// over HTTP, the SQL here is the user's own file: every built-in
    /// function and table-valued function (`json_each`) may be used, and the
    /// result is as large as the limits given. The statement owns the
    /// authorizer and deadline until it is finalized.
    pub fn prepareExtraction(self: Database, sql: [:0]const u8, limits: Extraction) Error!Statement {
        if (!self.read_only or sql.len > limits.max_sql_bytes or std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidQuery;
        // The schema is already loaded, so these bound the query and its
        // values, never the foreign schema's own statements.
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_length, std.math.cast(c_int, limits.max_value_bytes) orelse std.math.maxInt(c_int));
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_sql_length, std.math.cast(c_int, limits.max_sql_bytes) orelse std.math.maxInt(c_int));

        try check(sqlite.sqlite3_set_authorizer(self.handle, permitExtraction, null));
        sqlite.sqlite3_progress_handler(self.handle, 1000, queryProgress, @ptrFromInt(monotonicMs() + limits.deadline_ms));

        var tail: [*:0]const u8 = undefined;
        var stmt = self.compile(sql, 0, &tail) catch |err| {
            releaseQueryControls(self.handle);
            return err;
        };
        stmt.query_db = self.handle;
        errdefer stmt.finalize();

        if (sqlite.sqlite3_stmt_readonly(stmt.handle) == 0 or stmt.columns() == 0 or
            sqlite.sqlite3_bind_parameter_count(stmt.handle) != 0) return error.InvalidQuery;

        // As in `prepareUserQuery`: trivia compiles to no statement.
        var extra: ?*sqlite.Stmt = null;
        const rc = sqlite.sqlite3_prepare_v3(self.handle, tail, -1, 0, &extra, null);
        if (extra) |second| {
            _ = sqlite.sqlite3_finalize(second);
            return error.InvalidQuery;
        }
        try check(rc);
        return stmt;
    }

    fn open(path: [:0]const u8, mode: c_int) Error!Database {
        var handle: ?*sqlite.Db = null;
        const rc = sqlite.sqlite3_open_v2(path, &handle, mode, null);
        errdefer if (handle) |db| {
            _ = sqlite.sqlite3_close_v2(db);
        };
        try check(rc);
        const db: Database = .{ .handle = handle orelse return error.DatabaseOpen, .read_only = mode == sqlite.open_readonly };
        try check(sqlite.sqlite3_busy_timeout(db.handle, if (db.read_only) 200 else 2000));
        try db.exec("PRAGMA trusted_schema=OFF;");
        _ = sqlite.sqlite3_limit(db.handle, sqlite.limit_attached, 0);
        return db;
    }

    pub fn close(self: Database) void {
        _ = sqlite.sqlite3_close_v2(self.handle);
    }

    /// Call after committing the final run status and closing live readers.
    pub fn finish(self: Database) Error!void {
        try check(sqlite.sqlite3_wal_checkpoint_v2(self.handle, null, sqlite.checkpoint_truncate, null, null));
        try self.setJournalMode("PRAGMA journal_mode=DELETE", "delete");
    }

    fn setJournalMode(self: Database, sql: [:0]const u8, desired: []const u8) Error!void {
        const stmt = try self.prepare(sql);
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.DatabaseIo;
        const mode = stmt.column(0);
        if (mode != .text or !std.mem.eql(u8, mode.text, desired)) return error.DatabaseBusy;
        if (try stmt.step() != .done) return error.DatabaseIo;
    }

    pub fn message(self: Database) [:0]const u8 {
        return std.mem.span(sqlite.sqlite3_errmsg(self.handle));
    }

    pub fn exec(self: Database, sql: [:0]const u8) Error!void {
        try check(sqlite.sqlite3_exec(self.handle, sql, null, null, null));
    }

    pub fn prepare(self: Database, sql: [:0]const u8) Error!Statement {
        return self.compile(sql, 0, null);
    }

    /// Use a dedicated read-only connection for an Observatory request.
    /// The statement owns the authorizer and deadline until it is finalized.
    pub fn prepareUserQuery(self: Database, sql: [:0]const u8) Error!Statement {
        if (!self.read_only or sql.len > 64 * 1024 or std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidQuery;
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_length, 4 * 1024 * 1024);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_sql_length, 64 * 1024);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_column, 128);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_expr_depth, 100);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_compound_select, 32);
        _ = sqlite.sqlite3_limit(self.handle, sqlite.limit_vdbe_ops, 100000);

        try check(sqlite.sqlite3_set_authorizer(self.handle, permitQuery, null));
        const deadline = monotonicMs() + 2000;
        sqlite.sqlite3_progress_handler(self.handle, 1000, queryProgress, @ptrFromInt(deadline));

        var tail: [*:0]const u8 = undefined;
        var stmt = self.compile(sql, sqlite.prepare_no_vtab, &tail) catch |err| {
            releaseQueryControls(self.handle);
            return err;
        };
        stmt.query_db = self.handle;
        errdefer stmt.finalize();

        if (sqlite.sqlite3_stmt_readonly(stmt.handle) == 0 or stmt.columns() == 0 or
            sqlite.sqlite3_bind_parameter_count(stmt.handle) != 0) return error.InvalidQuery;

        // SQLite consumes comments and separators. Compiling the tail yields
        // no statement for trivia and catches any second SQL statement.
        var extra: ?*sqlite.Stmt = null;
        const rc = sqlite.sqlite3_prepare_v3(self.handle, tail, -1, sqlite.prepare_no_vtab, &extra, null);
        if (extra) |second| {
            _ = sqlite.sqlite3_finalize(second);
            return error.InvalidQuery;
        }
        try check(rc);
        return stmt;
    }

    fn compile(self: Database, sql: [:0]const u8, flags: c_uint, tail: ?*[*:0]const u8) Error!Statement {
        var handle: ?*sqlite.Stmt = null;
        try check(sqlite.sqlite3_prepare_v3(self.handle, sql, -1, flags, &handle, tail));
        return .{ .handle = handle orelse return error.InvalidQuery };
    }

    pub fn lastInsertRowId(self: Database) i64 {
        return sqlite.sqlite3_last_insert_rowid(self.handle);
    }

    /// Bind one value per SQL parameter and execute a statement with no rows.
    pub fn run(self: Database, sql: [:0]const u8, values: anytype) Error!void {
        const stmt = try self.prepare(sql);
        defer stmt.finalize();
        if (sqlite.sqlite3_bind_parameter_count(stmt.handle) != values.len) return error.Sql;
        inline for (values, 1..) |value, index| try stmt.bind(index, value);
        if (try stmt.step() != .done) return error.Sql;
    }

    pub fn storeWitness(self: Database, raw: []const u8, shown: ?[]const u8) Error!i64 {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const stmt = try self.prepare(
            \\INSERT INTO witnesses(sha256, byte_len, raw_bytes, shown_text) VALUES (?, ?, ?, ?)
            \\ON CONFLICT(sha256) DO UPDATE SET shown_text=coalesce(witnesses.shown_text,excluded.shown_text)
            \\RETURNING witness_id
        );
        defer stmt.finalize();
        try stmt.bindText(1, &hex);
        try stmt.bindInt(2, @intCast(raw.len));
        try stmt.bindBlob(3, raw);
        try stmt.bind(4, shown);
        if (try stmt.step() != .row) return error.Sql;
        const id = stmt.column(0).integer;
        if (try stmt.step() != .done) return error.Sql;
        return id;
    }
};

pub const Statement = struct {
    handle: *sqlite.Stmt,
    query_db: ?*sqlite.Db = null,

    pub fn finalize(self: Statement) void {
        _ = sqlite.sqlite3_finalize(self.handle);
        if (self.query_db) |db| releaseQueryControls(db);
    }

    pub fn reset(self: Statement) Error!void {
        const rc = sqlite.sqlite3_reset(self.handle);
        try check(sqlite.sqlite3_clear_bindings(self.handle));
        try check(rc);
    }

    pub fn bind(self: Statement, index: usize, value: anytype) Error!void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .optional => if (value) |present| try self.bind(index, present) else try self.bindNull(index),
            .int, .comptime_int => {
                const signed = std.math.cast(i64, value) orelse {
                    // Callers store values wider than SQLite INTEGER in TEXT
                    // columns, with the decimal spelling available to SQL.
                    var buffer: [40]u8 = undefined;
                    return self.bindText(index, std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
                };
                try self.bindInt(index, signed);
            },
            .float, .comptime_float => try self.bindReal(index, value),
            .bool => try self.bindInt(index, @intFromBool(value)),
            .null => try self.bindNull(index),
            .pointer, .array => try self.bindText(index, value),
            .@"union" => if (T == Value) switch (value) {
                .null_value => try self.bindNull(index),
                .integer => |v| try self.bindInt(index, v),
                .real => |v| try self.bindReal(index, v),
                .text => |v| try self.bindText(index, v),
                .blob => |v| try self.bindBlob(index, v),
            } else @compileError("unsupported SQLite parameter " ++ @typeName(T)),
            else => @compileError("unsupported SQLite parameter " ++ @typeName(T)),
        }
    }

    pub fn bindInt(self: Statement, index: usize, value: i64) Error!void {
        try check(sqlite.sqlite3_bind_int64(self.handle, @intCast(index), value));
    }

    pub fn bindReal(self: Statement, index: usize, value: f64) Error!void {
        try check(sqlite.sqlite3_bind_double(self.handle, @intCast(index), value));
    }

    pub fn bindText(self: Statement, index: usize, value: []const u8) Error!void {
        // A null pointer would bind SQL NULL even if the supplied length is zero.
        const bytes: [*]const u8 = if (value.len == 0) "" else value.ptr;
        try check(sqlite.sqlite3_bind_text64(self.handle, @intCast(index), bytes, value.len, sqlite.transient, sqlite.utf8));
    }

    pub fn bindBlob(self: Statement, index: usize, value: []const u8) Error!void {
        const bytes: [*]const u8 = if (value.len == 0) "" else value.ptr;
        try check(sqlite.sqlite3_bind_blob64(self.handle, @intCast(index), bytes, value.len, sqlite.transient));
    }

    pub fn bindNull(self: Statement, index: usize) Error!void {
        try check(sqlite.sqlite3_bind_null(self.handle, @intCast(index)));
    }

    pub fn step(self: Statement) Error!enum { row, done } {
        const rc = sqlite.sqlite3_step(self.handle);
        switch (rc) {
            sqlite.row => return .row,
            sqlite.done => return .done,
            else => {
                try check(rc);
                unreachable;
            },
        }
    }

    pub fn columns(self: Statement) usize {
        return @intCast(sqlite.sqlite3_column_count(self.handle));
    }

    pub fn columnName(self: Statement, index: usize) [:0]const u8 {
        return std.mem.span(sqlite.sqlite3_column_name(self.handle, @intCast(index)) orelse return "");
    }

    /// Text and blob slices live until the next step, reset, or finalize.
    pub fn column(self: Statement, index: usize) Value {
        const i: c_int = @intCast(index);
        switch (sqlite.sqlite3_column_type(self.handle, i)) {
            sqlite.integer => return .{ .integer = sqlite.sqlite3_column_int64(self.handle, i) },
            sqlite.float => return .{ .real = sqlite.sqlite3_column_double(self.handle, i) },
            sqlite.text => {
                const p = sqlite.sqlite3_column_text(self.handle, i) orelse return .{ .text = "" };
                return .{ .text = p[0..@intCast(sqlite.sqlite3_column_bytes(self.handle, i))] };
            },
            sqlite.blob => {
                const p = sqlite.sqlite3_column_blob(self.handle, i) orelse return .{ .blob = "" };
                return .{ .blob = p[0..@intCast(sqlite.sqlite3_column_bytes(self.handle, i))] };
            },
            else => return .null_value,
        }
    }
};

/// The lock that a suite holds on its recording until it has saved its last
/// status. The system gives it up when the suite's process ends, however it
/// ends. It is on one byte far beyond the end of the file, so that neither
/// SQLite nor a program that reads or copies the file meets it.
pub const WriterLock = struct {
    handle: if (native.windows) std.Io.File else c_int,

    const at: i64 = 1 << 62;

    /// Null when this system or its file system has no such locks: another
    /// look at the file must see this one.
    pub fn take(path: [:0]const u8) ?WriterLock {
        const self: WriterLock = .{ .handle = open(path, true) orelse return null };
        if (self.lock() and held(path) == true) return self;
        self.release();
        return null;
    }

    pub fn release(self: WriterLock) void {
        if (native.windows) return self.handle.close(std.Io.Threaded.global_single_threaded.io());
        // The descriptor stays open: see `seen`.
        var all = range();
        all.type = std.c.F.UNLCK;
        _ = std.c.fcntl(self.handle, ofd.set, &all);
    }

    fn lock(self: WriterLock) bool {
        if (native.windows) return windows_lock.set(self.handle.handle, true) == true;
        var wanted = range();
        return std.c.fcntl(self.handle, ofd.set, &wanted) == 0;
    }

    /// Whether a suite holds the lock on `path`; null when that is not known.
    pub fn held(path: [:0]const u8) ?bool {
        if (native.windows) {
            const file = open(path, false) orelse return null;
            defer file.close(std.Io.Threaded.global_single_threaded.io());
            // Shared, so that two readers never take each other for the suite.
            return !(windows_lock.set(file.handle, false) orelse return null);
        }
        var found = range();
        if (std.c.fcntl(seen.descriptor(path) orelse return null, ofd.get, &found) != 0) return null;
        return found.type != std.c.F.UNLCK;
    }

    fn open(path: [:0]const u8, write: bool) ?@FieldType(WriterLock, "handle") {
        if (native.windows) return std.Io.Dir.cwd().openFile(std.Io.Threaded.global_single_threaded.io(), path, .{ .mode = if (write) .read_write else .read_only }) catch null;
        const fd = std.c.open(path.ptr, .{ .ACCMODE = if (write) .RDWR else .RDONLY, .CLOEXEC = true });
        return if (fd < 0) null else fd;
    }

    /// POSIX drops every lock that a process has on a file when the process
    /// closes any descriptor of that file, and SQLite relies on its own. So
    /// the descriptor to look with stays open, and is kept for the next look.
    const seen = struct {
        var fd: c_int = -1;
        var inode: std.Io.File.INode = 0;

        fn descriptor(path: [:0]const u8) ?c_int {
            const now = (std.Io.Dir.cwd().statFile(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch return null).inode;
            if (fd < 0 or inode != now) {
                fd = open(path, false) orelse return null;
                inode = now;
            }
            return fd;
        }
    };

    /// Locks of an open file, not of a process as those of SQLite are.
    const ofd = switch (builtin.os.tag) {
        .linux => struct {
            const get = 36;
            const set = 37;
        },
        else => struct {
            const get = 92;
            const set = 90;
        },
    };

    fn range() std.c.Flock {
        var one = std.mem.zeroes(std.c.Flock);
        one.type = std.c.F.WRLCK;
        one.whence = std.c.SEEK.SET;
        one.start = at;
        one.len = 1;
        return one;
    }

    const windows_lock = struct {
        const Overlapped = extern struct { internal: usize = 0, internal_high: usize = 0, offset: u32 = 0, offset_high: u32 = at >> 32, event: ?*anyopaque = null };
        extern "kernel32" fn LockFileEx(*anyopaque, u32, u32, u32, u32, *Overlapped) callconv(.winapi) c_int;
        extern "kernel32" fn GetLastError() callconv(.winapi) u32;

        /// True when the lock was free and is now held by `file`, until it is
        /// closed; false when another holds it; null when it cannot be asked.
        fn set(file: *anyopaque, exclusive: bool) ?bool {
            var place: Overlapped = .{};
            const at_once = 1;
            if (LockFileEx(file, if (exclusive) at_once | 2 else at_once, 0, 1, 0, &place) != 0) return true;
            return if (GetLastError() == 33) false else null; // ERROR_LOCK_VIOLATION
        }
    };
};

fn check(rc: c_int) Error!void {
    return switch (rc & 0xff) {
        sqlite.ok => {},
        sqlite.busy, sqlite.locked => error.DatabaseBusy,
        sqlite.nomem => error.OutOfMemory,
        sqlite.interrupt => error.QueryTimeout,
        sqlite.ioerr, sqlite.full => error.DatabaseIo,
        sqlite.corrupt, sqlite.notadb => error.DatabaseCorrupt,
        sqlite.cantopen => error.DatabaseOpen,
        sqlite.toobig => error.ResultTooLarge,
        sqlite.constraint => error.DatabaseConstraint,
        sqlite.auth => error.InvalidQuery,
        else => error.Sql,
    };
}

/// Bound SQLite's heap for the whole process, which then gets an
/// out-of-memory error from the statement that would pass it. For a command
/// that reads a file it does not trust.
pub fn limitHeap(bytes: usize) void {
    _ = sqlite.sqlite3_hard_heap_limit64(std.math.cast(i64, bytes) orelse std.math.maxInt(i64));
}

fn releaseQueryControls(db: *sqlite.Db) void {
    sqlite.sqlite3_progress_handler(db, 0, null, null);
    _ = sqlite.sqlite3_set_authorizer(db, null, null);
}

fn permitQuery(_: ?*anyopaque, action: c_int, _: ?[*:0]const u8, detail: ?[*:0]const u8, database: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) c_int {
    switch (action) {
        sqlite.select, sqlite.recursive => return sqlite.ok,
        sqlite.read => {
            if (database) |name| {
                if (std.mem.eql(u8, std.mem.span(name), "main")) return sqlite.ok;
            } else if (detail) |column| {
                // SQLite annotates an unqualified table used by count(*)
                // with neither a schema name nor a column name.
                if (column[0] == 0) return sqlite.ok;
            }
        },
        sqlite.function => if (detail) |name| {
            const functions = [_][]const u8{
                "abs",         "avg",        "cast",              "char",                "coalesce",     "concat",           "count",             "dense_rank",
                "first_value", "format",     "group_concat",      "hex",                 "if",           "ifnull",           "iif",               "instr",
                "json",        "json_array", "json_array_length", "json_error_position", "json_extract", "json_group_array", "json_group_object", "json_object",
                "json_quote",  "json_type",  "json_valid",        "->",                  "->>",          "lag",              "last_value",        "lead",
                "length",      "like",       "glob",              "lower",               "ltrim",        "max",              "min",               "mod",
                "nth_value",   "ntile",      "nullif",            "octet_length",        "percent_rank", "printf",           "quote",             "rank",
                "replace",     "round",      "row_number",        "rtrim",               "sign",         "substr",           "substring",         "sum",
                "total",       "trim",       "typeof",            "unicode",             "unhex",        "upper",            "julianday",         "date",
                "datetime",    "time",       "strftime",          "unixepoch",           "zeroblob",
                // Math functions from SQLITE_ENABLE_MATH_FUNCTIONS.
                    "acos",             "acosh",             "asin",
                "asinh",       "atan",       "atan2",             "atanh",               "ceil",         "ceiling",          "cos",               "cosh",
                "degrees",     "exp",        "floor",             "ln",                  "log",          "log10",            "log2",              "pi",
                "pow",         "power",      "radians",           "sin",                 "sinh",         "sqrt",             "tan",               "tanh",
                "trunc",
            };
            for (functions) |function| {
                if (std.ascii.eqlIgnoreCase(std.mem.span(name), function)) return sqlite.ok;
            }
        },
        else => {},
    }
    return sqlite.deny;
}

/// The authorizer of `prepareExtraction`: reads of the opened file through
/// any built-in function. A write, a PRAGMA (also as `pragma_NAME(...)`), an
/// ATTACH and a transaction statement are all refused.
fn permitExtraction(_: ?*anyopaque, action: c_int, _: ?[*:0]const u8, detail: ?[*:0]const u8, database: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) c_int {
    switch (action) {
        sqlite.select, sqlite.recursive, sqlite.function => return sqlite.ok,
        sqlite.read => {
            if (database) |name| {
                if (std.mem.eql(u8, std.mem.span(name), "main")) return sqlite.ok;
            } else if (detail) |column| {
                // See `permitQuery`: a table whose columns are not read.
                if (column[0] == 0) return sqlite.ok;
            }
        },
        else => {},
    }
    return sqlite.deny;
}

const monotonicMs = native.nowMs;

fn queryProgress(context: ?*anyopaque) callconv(.c) c_int {
    const now = monotonicMs();
    return @intFromBool(now == 0 or now >= @intFromPtr(context));
}

fn testPath(dir: std.testing.TmpDir) ![:0]u8 {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/suite.sqlite", .{root}, 0);
}

test "a reader sees committed suite telemetry and a retired writer leaves one file" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try std.testing.expectError(error.DatabaseExists, Database.create(path));
        try writer.run("INSERT INTO targets (seq_order,name,kind) VALUES (?,?,?)", .{ 1, "scaling", "bench_workload" });
        try writer.exec("BEGIN IMMEDIATE");
        try writer.run("UPDATE targets SET status='running' WHERE target_id=?", .{1});
        {
            const reader = try Database.openReadOnly(path);
            defer reader.close();
            const target = try reader.prepare("SELECT status FROM v_suite_overview");
            defer target.finalize();
            try std.testing.expectEqual(.row, try target.step());
            try std.testing.expectEqualStrings("pending", target.column(0).text);
        }
        try writer.exec("COMMIT");
        try writer.run("INSERT INTO bench_cases(target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms,single_run) VALUES (1,1,'small',1,0,50,0,0,0,1)", .{});
        const sample = try writer.prepare("INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles) VALUES (1,?,?,?,?)");
        defer sample.finalize();
        try sample.bindInt(1, 0);
        try sample.bindInt(2, 50);
        try sample.bindInt(3, 200);
        try sample.bindInt(4, 100);
        try std.testing.expectEqual(.done, try sample.step());
        try sample.reset();

        try writer.run("INSERT INTO bench_case_metrics(case_id,metric,n,min_val,p5,q1,median,mean,q3,p95,p99,max_val) VALUES (1,'ns',1,50,50,50,50,50,50,50,50,50)", .{});
        try writer.run("UPDATE targets SET status='verified' WHERE target_id=?", .{1});
        try writer.finish();
    }
    try std.testing.expectError(error.FileNotFound, dir.dir.access(std.testing.io, "suite.sqlite-wal", .{}));
    try std.testing.expectError(error.FileNotFound, dir.dir.access(std.testing.io, "suite.sqlite-shm", .{}));
    const reader = try Database.openReadOnly(path);
    defer reader.close();
    const report = try reader.prepare("SELECT status,ipc,effective_ghz,mad,ci_low FROM v_suite_overview JOIN v_bench_run_health USING(target_id) JOIN v_bench_case_summary USING(target_id,case_id)");
    defer report.finalize();
    try std.testing.expectEqual(.row, try report.step());
    try std.testing.expectEqualStrings("verified", report.column(0).text);
    try std.testing.expectEqual(@as(f64, 2), report.column(1).real);
    try std.testing.expectEqual(@as(f64, 2), report.column(2).real);
    try std.testing.expectEqual(Value.null_value, report.column(3));
    try std.testing.expectEqual(Value.null_value, report.column(4));
}

test "witnesses preserve raw bytes and full-width unsigned values can be stored exactly" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();

    const raw = &[_]u8{ 0, 1, 255 };
    const witness_id = try db.storeWitness(raw, null);
    try std.testing.expectEqual(witness_id, try db.storeWitness(raw, "decoded"));
    try std.testing.expectEqual(witness_id, try db.storeWitness(raw, "later rendering"));
    const witness = try db.prepare("SELECT raw_bytes,shown_text FROM witnesses");
    defer witness.finalize();
    try std.testing.expectEqual(.row, try witness.step());
    try std.testing.expectEqualSlices(u8, raw, witness.column(0).blob);
    try std.testing.expectEqualStrings("decoded", witness.column(1).text);
    try std.testing.expectEqual(.done, try witness.step());

    try db.exec("CREATE TABLE exact(value TEXT NOT NULL)");
    try db.run("INSERT INTO exact VALUES(?)", .{std.math.maxInt(u64)});
    const integer = try db.prepare("SELECT value FROM exact");
    defer integer.finalize();
    try std.testing.expectEqual(.row, try integer.step());
    try std.testing.expectEqualStrings("18446744073709551615", integer.column(0).text);
}

test "Observatory prepares one bounded select and leaves subsequent reads available" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try writer.finish();
    }
    const db = try Database.openReadOnly(path);
    defer db.close();
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery(""));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("CREATE TABLE new_rows(x)"));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("PRAGMA writable_schema"));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("SELECT 1; SELECT 2"));
    try std.testing.expectError(error.InvalidQuery, db.prepareUserQuery("SELECT ?"));
    {
        const stmt = try db.prepareUserQuery("SELECT schema_version AS version FROM run_meta; -- report contract");
        defer stmt.finalize();
        try std.testing.expectEqual(@as(usize, 1), stmt.columns());
        try std.testing.expectEqualStrings("version", stmt.columnName(0));
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings(schema_version, stmt.column(0).text);
    }
    try db.exec("BEGIN");
    try db.exec("ROLLBACK");

    {
        const count = try db.prepareUserQuery("SELECT count(*) FROM run_meta");
        defer count.finalize();
        try std.testing.expectEqual(.row, try count.step());
        try std.testing.expectEqual(@as(i64, 1), count.column(0).integer);
    }

    const heavy = try db.prepareUserQuery("WITH RECURSIVE series(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM series WHERE n<1000000000) SELECT sum(n) FROM series");
    defer heavy.finalize();
    try std.testing.expectError(error.QueryTimeout, heavy.step());
}

test "a writer exiting mid-transaction leaves committed telemetry readable" {
    if (native.windows) return error.SkipZigTest;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        const writer = Database.create(path) catch std.c._exit(1);
        writer.exec("INSERT INTO targets(seq_order,name,kind,status) VALUES(1,'finished','fuzz','verified')") catch std.c._exit(2);
        writer.exec("BEGIN IMMEDIATE") catch std.c._exit(3);
        writer.exec("INSERT INTO targets(seq_order,name,kind,status) VALUES(2,'partial','model_explore','running')") catch std.c._exit(4);
        // Bypass SQLite close and checkpoint, as when the writer is killed.
        std.c._exit(0);
    }
    var status: c_int = 0;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited == pid) break;
        if (std.c.errno(waited) != .INTR) return error.WaitFailed;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u8, 0), std.c.W.EXITSTATUS(@bitCast(status)));
    try dir.dir.access(std.testing.io, "suite.sqlite-wal", .{});

    const db = try Database.openReadOnly(path);
    defer db.close();
    const targets = try db.prepare("SELECT name, status FROM v_suite_overview");
    defer targets.finalize();
    try std.testing.expectEqual(.row, try targets.step());
    try std.testing.expectEqualStrings("finished", targets.column(0).text);
    try std.testing.expectEqualStrings("verified", targets.column(1).text);
    try std.testing.expectEqual(.done, try targets.step());
}

test "normal directory aliases work without replacing an existing database" {
    if (native.windows) return error.SkipZigTest;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const root_z = try allocator.dupeSentinel(u8, root, 0);
    defer allocator.free(root_z);
    const alias = try std.fs.path.joinZ(allocator, &.{ root, "alias" });
    defer allocator.free(alias);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(root_z, alias));
    defer _ = std.c.unlink(alias);
    const path = try std.fs.path.joinZ(allocator, &.{ alias, "suite.sqlite" });
    defer allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try std.testing.expectError(error.DatabaseExists, Database.create(path));
        try writer.finish();
    }
    const reader = try Database.openReadOnly(path);
    defer reader.close();
    try dir.dir.access(std.testing.io, "suite.sqlite", .{});
}

test "an invalid Solve claim records the problem with unavailable solver metrics" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();
    try db.exec("INSERT INTO targets(seq_order,name,kind) VALUES(1,'bad-range','solve')");
    try db.run(
        "INSERT INTO solve_claims(target_id,name,query_kind,verdict,conflict_budget,error_message) VALUES(1,'bad-range','prove','Problem',?,'BadRange')",
        .{std.math.maxInt(u64)},
    );
    const claim = try db.prepare("SELECT verdict,conflict_budget,clauses,budget_pct FROM v_solve_pressure");
    defer claim.finalize();
    try std.testing.expectEqual(.row, try claim.step());
    try std.testing.expectEqualStrings("Problem", claim.column(0).text);
    try std.testing.expectEqualStrings("18446744073709551615", claim.column(1).text);
    try std.testing.expectEqual(Value.null_value, claim.column(2));
    try std.testing.expectEqual(Value.null_value, claim.column(3));
}

test "concurrent reader, reopening, and unicode paths with spaces work" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const sub = try std.fs.path.join(allocator, &.{ root, "with spaces", "caf\u{00e9}_\u{65e5}\u{672c}\u{8a9e}" });
    defer allocator.free(sub);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub);
    const path = try std.fs.path.joinZ(allocator, &.{ sub, "suite.sqlite" });
    defer allocator.free(path);
    {
        const writer = try Database.create(path);
        defer writer.close();
        try std.testing.expectError(error.DatabaseExists, Database.create(path));
        try writer.exec("INSERT INTO targets(seq_order,name,kind,status) VALUES(1,'committed','solve','verified')");
        // Concurrent read-only connection sees committed row while writer is open in WAL mode.
        {
            const live_reader = try Database.openReadOnly(path);
            defer live_reader.close();
            const stmt = try live_reader.prepare("SELECT name, status FROM v_suite_overview");
            defer stmt.finalize();
            try std.testing.expectEqual(.row, try stmt.step());
            try std.testing.expectEqualStrings("committed", stmt.column(0).text);
            try std.testing.expectEqualStrings("verified", stmt.column(1).text);
        }
        try writer.finish();
    }
    const reopened = try Database.openReadOnly(path);
    defer reopened.close();
    const stmt = try reopened.prepare("SELECT count(*) FROM targets");
    defer stmt.finalize();
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqual(@as(i64, 1), stmt.column(0).integer);
}

fn createRawSqlite(path: [:0]const u8) !Database {
    const file = std.Io.Dir.cwd().createFile(std.testing.io, path, .{ .truncate = true }) catch return error.DatabaseOpen;
    file.close(std.testing.io);
    return Database.open(path, sqlite.open_readwrite);
}

test "openReadOnly accepts both roc-star-db/1 and roc-star-db/2 and rejects unknown versions" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);

    const v1_path = try std.fs.path.joinZ(allocator, &.{ root, "v1.sqlite" });
    defer allocator.free(v1_path);
    {
        const v1 = try createRawSqlite(v1_path);
        defer v1.close();
        try v1.exec(
            \\CREATE TABLE run_meta (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL);
            \\INSERT INTO run_meta (id, schema_version) VALUES (1, 'roc-star-db/1');
        );
    }
    {
        const reader = try Database.openReadOnly(v1_path);
        defer reader.close();
        const stmt = try reader.prepare("SELECT schema_version FROM run_meta WHERE id=1");
        defer stmt.finalize();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings("roc-star-db/1", stmt.column(0).text);
    }

    const bad_path = try std.fs.path.joinZ(allocator, &.{ root, "v99.sqlite" });
    defer allocator.free(bad_path);
    {
        const bad = try createRawSqlite(bad_path);
        defer bad.close();
        try bad.exec(
            \\CREATE TABLE run_meta (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL);
            \\INSERT INTO run_meta (id, schema_version) VALUES (1, 'roc-star-db/99');
        );
    }
    try std.testing.expectError(error.NewerSchema, Database.openReadOnly(bad_path));
}

fn testFile(dir: std.testing.TmpDir, name: []const u8) ![:0]u8 {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    return std.fs.path.joinZ(std.testing.allocator, &.{ root, name });
}

test "a recording says that its suite is gone only when it is sure" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testFile(dir, "gone.sqlite");
    defer std.testing.allocator.free(path);
    const writer = try Database.create(path);
    defer writer.close();
    const Says = struct {
        fn gone(of: [:0]const u8) !?bool {
            const reader = try Database.openReadOnly(of);
            defer reader.close();
            return reader.writerGone();
        }
    };
    // Nothing was recorded about the suite.
    try std.testing.expectEqual(null, try Says.gone(path));
    const lock = WriterLock.take(path) orelse return error.SkipZigTest;
    try std.testing.expect(WriterLock.take(path) == null);
    try writer.exec("UPDATE run_meta SET writer_lock=1");
    try std.testing.expectEqual(false, try Says.gone(path));
    try std.testing.expectEqual(false, try Says.gone(path));
    lock.release();
    try std.testing.expectEqual(true, try Says.gone(path));
    // The lock of another system cannot be seen from here.
    try writer.exec("UPDATE run_meta SET os='elsewhere'");
    try std.testing.expectEqual(null, try Says.gone(path));
    try writer.run("UPDATE run_meta SET os=?1,status='interrupted'", .{@tagName(builtin.os.tag)});
    try std.testing.expectEqual(null, try Says.gone(path));
    // A recording of an earlier release has no such column.
    try writer.exec("UPDATE run_meta SET status='running'; ALTER TABLE run_meta DROP COLUMN writer_lock;");
    try std.testing.expectEqual(null, try Says.gone(path));
}

test "a recording that cannot be read says why" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const absent = try testFile(dir, "absent.sqlite");
    defer std.testing.allocator.free(absent);
    try std.testing.expectError(error.DatabaseMissing, Database.openReadOnly(absent));
    const junk = try testFile(dir, "junk.sqlite");
    defer std.testing.allocator.free(junk);
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "junk.sqlite", .data = &@as([900]u8, @splat('x')) });
    try std.testing.expectError(error.DatabaseCorrupt, Database.openReadOnly(junk));
    for ([_]struct { []const u8, Error }{ .{ "roc-star-db/3", error.NewerSchema }, .{ "roc-star-db/0", error.UnsupportedSchema }, .{ "other/9", error.UnsupportedSchema } }, 0..) |case, i| {
        var name: [16]u8 = undefined;
        const path = try testFile(dir, try std.fmt.bufPrint(&name, "v{d}.sqlite", .{i}));
        defer std.testing.allocator.free(path);
        const other = try createRawSqlite(path);
        try other.exec("CREATE TABLE run_meta(id INTEGER, schema_version TEXT)");
        try other.run("INSERT INTO run_meta VALUES (1,?1)", .{case[0]});
        other.close();
        try std.testing.expectError(case[1], Database.openReadOnly(path));
    }
}

test "a foreign database opens read-only without the roc-star schema, and only reads compile" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.joinZ(allocator, &.{ root, "capture.db" });
    defer allocator.free(path);
    {
        const writer = try createRawSqlite(path);
        defer writer.close();
        try writer.exec(
            \\CREATE TABLE events(seq INTEGER PRIMARY KEY, name TEXT NOT NULL, payload TEXT);
            \\INSERT INTO events VALUES (1,'job.requested','{"id":7,"tags":["a","b"]}'), (2,'run.end',NULL);
            \\CREATE VIEW trace AS SELECT seq, name, payload FROM events;
            \\CREATE TRIGGER no_delete BEFORE DELETE ON events BEGIN SELECT raise(ABORT, 'kept'); END;
        );
    }
    // The suite reader wants its own schema; the foreign reader does not.
    try std.testing.expectError(error.UnsupportedSchema, Database.openReadOnly(path));
    const db = try Database.openForeign(path);
    defer db.close();
    try std.testing.expect(db.read_only);
    try std.testing.expectEqual(null, try db.quickCheck(allocator, 10_000));
    const limits: Database.Extraction = .{ .deadline_ms = 10_000, .max_value_bytes = 1024 * 1024 };

    {
        // A view, a JSON operator, a table-valued JSON function and a CTE.
        const stmt = try db.prepareExtraction(
            \\WITH tagged AS (SELECT t.seq, j.value AS tag FROM trace AS t, json_each(t.payload, '$.tags') AS j)
            \\SELECT trace.seq, name, payload ->> 'id' AS id, (SELECT group_concat(tag) FROM tagged WHERE tagged.seq = trace.seq) AS tags,
            \\       sqlite_version() AS version
            \\FROM trace ORDER BY seq; -- one statement
        , limits);
        defer stmt.finalize();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings("job.requested", stmt.column(1).text);
        try std.testing.expectEqual(@as(i64, 7), stmt.column(2).integer);
        try std.testing.expectEqualStrings("a,b", stmt.column(3).text);
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqual(Value.null_value, stmt.column(2));
        try std.testing.expectEqual(.done, try stmt.step());
    }

    // Nothing that writes, changes the connection or reaches another file.
    for ([_][:0]const u8{
        "",
        "-- nothing",
        "DELETE FROM events",
        "INSERT INTO events VALUES (3,'x',NULL)",
        "UPDATE events SET name='x'",
        "CREATE TABLE more(x)",
        "DROP VIEW trace",
        "PRAGMA query_only=OFF",
        "PRAGMA writable_schema",
        "ATTACH DATABASE 'other.db' AS other",
        "VACUUM INTO 'copy.db'",
        "BEGIN",
        "SELECT 1; SELECT 2",
        "SELECT seq FROM trace; DELETE FROM events",
        "SELECT ?",
        "SELECT seq FROM trace WHERE name = :name",
    }) |sql| try std.testing.expectError(error.InvalidQuery, db.prepareExtraction(sql, limits));
    {
        // A pragma as a table compiles, and is refused when it runs.
        const pragma = try db.prepareExtraction("SELECT * FROM pragma_table_info('events')", limits);
        defer pragma.finalize();
        try std.testing.expectError(error.InvalidQuery, pragma.step());
    }
    try std.testing.expectError(error.Sql, db.prepareExtraction("SELECT missing FROM trace", limits));
    try std.testing.expectError(error.Sql, db.prepareExtraction("SELECT load_extension('x')", limits));
    try std.testing.expectError(error.InvalidQuery, db.prepareExtraction("SELECT 1 -- long", .{ .deadline_ms = 10_000, .max_value_bytes = 1024, .max_sql_bytes = 8 }));
    // The connection refuses a write that reaches it some other way.
    try std.testing.expectError(error.Sql, db.exec("DELETE FROM events"));

    // The deadline and the value limit end a statement that is running.
    {
        const endless = try db.prepareExtraction("WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n) SELECT sum(i) FROM n", .{ .deadline_ms = 50, .max_value_bytes = 1024 * 1024 });
        defer endless.finalize();
        try std.testing.expectError(error.QueryTimeout, endless.step());
    }
    {
        const large = try db.prepareExtraction("SELECT zeroblob(4096)", .{ .deadline_ms = 10_000, .max_value_bytes = 1024 });
        defer large.finalize();
        try std.testing.expectError(error.ResultTooLarge, large.step());
    }
    // A statement that ended leaves no authorizer or deadline behind.
    try std.testing.expectEqual(null, try db.quickCheck(allocator, 10_000));

    // The heap limit is the process's, so put back "no limit" for other tests.
    {
        limitHeap(2 * 1024 * 1024);
        defer _ = sqlite.sqlite3_hard_heap_limit64(0);
        try std.testing.expectEqual(@as(i64, 2 * 1024 * 1024), sqlite.sqlite3_hard_heap_limit64(-1));
        const hungry = try db.prepareExtraction("SELECT length(hex(zeroblob(4000000)))", .{ .deadline_ms = 10_000, .max_value_bytes = 64 * 1024 * 1024 });
        defer hungry.finalize();
        try std.testing.expectError(error.OutOfMemory, hungry.step());
    }
}

test "a file that is not a database, a missing file and a damaged page are told apart" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const allocator = std.testing.allocator;
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);

    const missing = try std.fs.path.joinZ(allocator, &.{ root, "missing.db" });
    defer allocator.free(missing);
    try std.testing.expectError(error.DatabaseOpen, Database.openForeign(missing));
    // Opening for reading never creates the file.
    try std.testing.expectError(error.FileNotFound, dir.dir.statFile(std.testing.io, "missing.db", .{}));
    try std.testing.expectError(error.DatabaseOpen, Database.openForeign(":memory:"));
    try std.testing.expectError(error.DatabaseOpen, Database.openForeign(""));

    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "notes.db", .data = "these are notes, not a database, and they are longer than one hundred bytes so that SQLite reads a whole header from them" });
    const notes = try std.fs.path.joinZ(allocator, &.{ root, "notes.db" });
    defer allocator.free(notes);
    try std.testing.expectError(error.DatabaseCorrupt, Database.openForeign(notes));

    const path = try std.fs.path.joinZ(allocator, &.{ root, "damaged.db" });
    defer allocator.free(path);
    {
        const writer = try createRawSqlite(path);
        defer writer.close();
        try writer.exec(
            \\PRAGMA page_size=1024;
            \\CREATE TABLE events(seq INTEGER PRIMARY KEY, name TEXT NOT NULL);
            \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<2000) INSERT INTO events SELECT i, 'event ' || i FROM n;
        );
    }
    {
        // Overwrite one page in the middle of the table.
        const bytes = try dir.dir.readFileAlloc(std.testing.io, "damaged.db", allocator, .unlimited);
        defer allocator.free(bytes);
        try std.testing.expect(bytes.len > 16 * 1024);
        @memset(bytes[8 * 1024 ..][0..1024], 0xA5);
        try dir.dir.writeFile(std.testing.io, .{ .sub_path = "damaged.db", .data = bytes });
    }
    const db = try Database.openForeign(path);
    defer db.close();
    const problem = (try db.quickCheck(allocator, 10_000)) orelse return error.TestExpectedDamage;
    defer allocator.free(problem);
    try std.testing.expect(problem.len != 0);
}

test "v2 schema views query cleanly over mutant, solve, model, fuzz, and bench data" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();

    try db.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level,validity_json) VALUES
        \\  (1,1,'my-solve','solve','finding','caveat',NULL),
        \\  (2,2,'my-model','model_explore','verified','full',NULL),
        \\  (3,3,'my-mutants','model_mutants','finding','full',NULL),
        \\  (4,4,'my-fuzz','fuzz','inconclusive','caveat',NULL),
        \\  (5,5,'my-bench','bench_workload','verified','caveat','{"machine_busy":false,"sentinel_drift":0.09}');
        \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,clauses,conflicts,conflict_budget,vacuous,expect_mode) VALUES
        \\  (1,1,'c1','prove_when','Vacuous',50,10,1000,1,'Satisfiable');
        \\INSERT INTO solve_blast_ops(claim_id,op_name,width_bits,op_count,clauses_added) VALUES
        \\  (1,'times',64,1,40);
        \\INSERT INTO solve_eval_nodes(claim_id,solution_index,node_id,parent_node_id,label,op_name,defined,is_fault_origin) VALUES
        \\  (1,0,1,NULL,'guard','eq',1,1);
        \\INSERT INTO model_runs(target_id,mode,verdict,extent,total_states,total_steps) VALUES
        \\  (2,'bfs_search','Holds','Exhausted',4,8);
        \\INSERT INTO model_events(target_id,event_name,times_enabled,times_taken,times_disabled,self_loops,rules_violated_json,rules_reached_json) VALUES
        \\  (2,'Unused',0,0,4,0,'[]','[]');
        \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,total_mutants,killed_mutants,survived_mutants,mutation_score_pct) VALUES
        \\  (3,'model_mutants',1,2,1,1,50.0);
        \\INSERT INTO mutant_results(target_id,slot,name,outcome,kill_kind) VALUES
        \\  (3,1,'m1','Killed','Violated'),
        \\  (3,2,'m2','Survived','Survived');
        \\INSERT INTO worker_notes(target_id,severity,code,trust_level,message) VALUES
        \\  (4,'caveat','high_rejection_rate','caveat','95% inputs rejected');
        \\INSERT INTO fuzz_goals(target_id,name,required,reached,hit_inputs) VALUES
        \\  (4,'rare-corner',1,0,0);
    );

    const reader = try Database.openReadOnly(path);
    defer reader.close();

    const score = try reader.prepareUserQuery("SELECT total_mutants,killed_mutants,survived_mutants,mutation_score_pct FROM v_spec_mutation_score");
    defer score.finalize();
    try std.testing.expectEqual(.row, try score.step());
    try std.testing.expectEqual(@as(i64, 2), score.column(0).integer);
    try std.testing.expectEqual(@as(i64, 1), score.column(1).integer);
    try std.testing.expectEqual(@as(i64, 1), score.column(2).integer);
    try std.testing.expectEqual(@as(f64, 50.0), score.column(3).real);

    const mutants_view = try reader.prepareUserQuery("SELECT mutant_name,outcome FROM spec_mutants ORDER BY slot");
    defer mutants_view.finalize();
    try std.testing.expectEqual(.row, try mutants_view.step());
    try std.testing.expectEqualStrings("m1", mutants_view.column(0).text);
    try std.testing.expectEqualStrings("Killed", mutants_view.column(1).text);

    const bottlenecks = try reader.prepareUserQuery("SELECT top_op_name,clause_share_pct,fault_label FROM v_solve_bottlenecks");
    defer bottlenecks.finalize();
    try std.testing.expectEqual(.row, try bottlenecks.step());
    try std.testing.expectEqualStrings("times", bottlenecks.column(0).text);
    try std.testing.expectEqual(@as(f64, 80.0), bottlenecks.column(1).real);
    try std.testing.expectEqualStrings("guard", bottlenecks.column(2).text);

    const model_diag = try reader.prepareUserQuery("SELECT dead_events_json FROM v_model_diagnostics");
    defer model_diag.finalize();
    try std.testing.expectEqual(.row, try model_diag.step());
    try std.testing.expectEqualStrings("[\"Unused\"]", model_diag.column(0).text);

    const fuzz_health = try reader.prepareUserQuery("SELECT unreached_goals,unreached_goal_names_json FROM v_fuzz_health");
    defer fuzz_health.finalize();
    try std.testing.expectEqual(.row, try fuzz_health.step());
    try std.testing.expectEqual(@as(i64, 1), fuzz_health.column(0).integer);
    try std.testing.expectEqualStrings("[\"rare-corner\"]", fuzz_health.column(1).text);

    const bench_health = try reader.prepareUserQuery("SELECT sentinel_drift FROM v_bench_health");
    defer bench_health.finalize();
    try std.testing.expectEqual(.row, try bench_health.step());
    try std.testing.expectEqual(@as(f64, 0.09), bench_health.column(0).real);

    const queue = try reader.prepareUserQuery("SELECT target_name,repair_class,failure_mode FROM v_repair_queue ORDER BY seq_order");
    defer queue.finalize();
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-solve", queue.column(0).text);
    try std.testing.expectEqualStrings("spec_or_invariant_defect", queue.column(1).text);
    try std.testing.expectEqualStrings("Vacuous", queue.column(2).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-model", queue.column(0).text);
    try std.testing.expectEqualStrings("spec_or_invariant_defect", queue.column(1).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-mutants", queue.column(0).text);
    try std.testing.expectEqualStrings("spec_or_invariant_defect", queue.column(1).text);
    try std.testing.expectEqualStrings("survived_mutants", queue.column(2).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-fuzz", queue.column(0).text);
    try std.testing.expectEqualStrings("search_or_generator_blind_spot", queue.column(1).text);
    try std.testing.expectEqual(.row, try queue.step());
    try std.testing.expectEqualStrings("my-bench", queue.column(0).text);
    try std.testing.expectEqualStrings("artifact_or_environment_drift", queue.column(1).text);
    try std.testing.expectEqual(.done, try queue.step());
}

test "views never read missing or partial evidence as success" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/partial.sqlite", .{root}, 0);
    defer std.testing.allocator.free(path);
    const d = try Database.create(path);
    defer d.close();
    try d.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\ (1,1,'listing','solve','verified'),(2,2,'half','solve','finding'),(3,3,'partial fuzz','fuzz','passed_bounded'),
        \\ (4,4,'no baseline','model_mutants','error'),(5,5,'some lost','model_mutants','error'),(6,6,'never ran','model_mutants','error'),
        \\ (7,7,'conditional','model_explore','inconclusive'),(8,8,'bench','bench_workload','verified');
        \\INSERT INTO solve_claims(target_id,name,query_kind,verdict,conflict_budget,diagnostic_json) VALUES
        \\ (1,'all','enumerate','Listed',10,'{"exhausted":true}'),(1,'some','enumerate','Listed',10,'{"exhausted":false}'),
        \\ (2,'a','prove','Proved',10,NULL),(2,'b','prove','Refuted',10,NULL);
        \\INSERT INTO evidence_links(from_target_id,to_target_id,link_kind) VALUES (2,3,'solve_to_fuzz');
        \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,total_mutants,killed_mutants,errored_mutants,mutation_score_pct) VALUES
        \\ (4,'model_mutants',0,3,0,0,NULL),(5,'model_mutants',1,2,1,1,50.0);
        \\INSERT INTO model_runs(target_id,mode,verdict,extent) VALUES (7,'bfs_search','Unreached','Conditional');
        \\INSERT INTO model_rules(target_id,name,rule_kind,verdict) VALUES (7,'safe','always','conditional'),(7,'goal','sometimes','unreached_bounded'),(7,'met','sometimes','reached');
        \\INSERT INTO bench_cases(case_id,target_id,case_index,label,probe_seq,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms) VALUES (1,8,0,'n',0,1,0,5,0,0,0),(2,8,0,'n',1,1,0,9,0,0,0);
        \\INSERT INTO bench_run_samples(case_id,run_idx,ns) VALUES (1,0,5.0),(2,0,9.0);
    );
    for ([_][2][:0]const u8{
        .{ "SELECT group_concat(evidence_summary,'|') FROM (SELECT * FROM v_assurance_summary WHERE target_id IN (1,2,4,5) ORDER BY target_id)", "1/2 passed · enumeration limit reached|1/2 proved · 1 refuted · uncertified · paired fuzz passed_bounded|baseline does not pass, no mutant tried|1/2 killed (50%) · 1 errored" },
        .{ "SELECT group_concat(coalesce(baseline_ok,'-') || ':' || coalesce(mutation_score_pct,'-') || ':' || errored_mutants,' ') FROM (SELECT * FROM v_spec_mutation_score ORDER BY target_id)", "0:-:0 1:50.0:1 -:-:0" },
        .{ "SELECT unreached_rules_json || undecided_rules_json FROM v_model_diagnostics", "[\"goal\"][\"safe\",\"goal\"]" },
        .{ "SELECT repair_class FROM v_repair_queue WHERE target_id=7", "search_or_generator_blind_spot" },
        .{ "SELECT group_concat(CAST(ns AS INTEGER) || '') FROM v_bench_run_health", "5" },
    }) |case| {
        const stmt = try d.prepare(case[0]);
        defer stmt.finalize();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings(case[1], stmt.column(0).text);
    }
}

test "v_repair_queue fixes dead solve branch and classifies new formal-methods defects" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();

    try db.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level) VALUES
        \\  (1,1,'solve_cert_budget','solve','verified','caveat'),
        \\  (2,2,'solve_redundant','solve','verified','caveat'),
        \\  (3,3,'solve_disabled','solve','verified','caveat'),
        \\  (4,4,'solve_vac_disj','solve','verified','caveat'),
        \\  (5,5,'model_bad_proof','model_explore','error','degraded'),
        \\  (6,6,'model_vac_action','model_explore','finding','full'),
        \\  (7,7,'model_por_unsound','model_explore','finding','full'),
        \\  (8,8,'model_unchecked_goals','model_explore','verified','caveat'),
        \\  (9,9,'model_custom_key','model_explore','verified','caveat'),
        \\  (10,10,'fuzz_no_instr','fuzz','verified','caveat');
        \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflict_budget,certified,certify_requested) VALUES
        \\  (1,1,'c1','prove','Proved',1000,0,1),
        \\  (2,2,'c2','prove_when','Proved',1000,1,1),
        \\  (3,3,'c3','prove','Disabled',1000,0,0),
        \\  (4,4,'c4','prove','Proved',1000,0,0),
        \\  (5,5,'sym_step','prove','InvalidProof',1000,0,1);
        \\INSERT INTO model_runs(target_id,mode,verdict,extent) VALUES
        \\  (5,'symbolic_inductive','Problem','Counterexample'),
        \\  (6,'symbolic_inductive','VacuousAction','Counterexample'),
        \\  (7,'bfs_search','PorUnsound','Counterexample'),
        \\  (8,'symbolic_inductive','Holds','Proved'),
        \\  (9,'bfs_search','Holds','Exhausted');
        \\INSERT INTO worker_notes(target_id,severity,code,trust_level,message) VALUES
        \\  (1,'caveat','solve_certify_budget_exceeded','caveat','LRAT replay hit conflict budget'),
        \\  (2,'caveat','solve_redundant_given','caveat','Redundant hypothesis'),
        \\  (3,'caveat','solve_disabled_by_truth_false','caveat','Disabled by false premise'),
        \\  (4,'caveat','solve_vacuous_disjunction','caveat','Vacuous disjunction'),
        \\  (8,'caveat','symbolic_goals_unchecked','caveat','Goals unchecked'),
        \\  (9,'caveat','custom_key_new_states_verify','caveat','Custom key with NewStates');
        \\INSERT INTO notes(target_id,severity,code,message) VALUES
        \\  (10,'caveat','fuzz_build_required','Build with --fuzz');
    );

    const reader = try Database.openReadOnly(path);
    defer reader.close();

    const q = try reader.prepareUserQuery("SELECT target_name, repair_class FROM v_repair_queue ORDER BY seq_order");
    defer q.finalize();
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "solve_cert_budget", "artifact_or_environment_drift" },
        .{ "solve_redundant", "spec_or_invariant_defect" },
        .{ "solve_disabled", "spec_or_invariant_defect" },
        .{ "solve_vac_disj", "spec_or_invariant_defect" },
        .{ "model_bad_proof", "platform_defect" },
        .{ "model_vac_action", "spec_or_invariant_defect" },
        .{ "model_por_unsound", "spec_or_invariant_defect" },
        .{ "model_unchecked_goals", "spec_or_invariant_defect" },
        .{ "model_custom_key", "spec_or_invariant_defect" },
        .{ "fuzz_no_instr", "artifact_or_environment_drift" },
    };
    for (expected) |row| {
        try std.testing.expectEqual(.row, try q.step());
        try std.testing.expectEqualStrings(row[0], q.column(0).text);
        try std.testing.expectEqualStrings(row[1], q.column(1).text);
    }
    try std.testing.expectEqual(.done, try q.step());
}

test "v_assurance_summary summarizes all four disciplines and paired links in one row per target" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testPath(dir);
    defer std.testing.allocator.free(path);
    const db = try Database.create(path);
    defer db.close();

    const w1 = try db.storeWitness("a", "a");
    const w2 = try db.storeWitness("b", "b");
    try db.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level) VALUES
        \\  (1,1,'arith_spec','solve','verified','full'),
        \\  (2,2,'arith_fuzz','fuzz','verified','full'),
        \\  (3,3,'ring_model','model_explore','verified','full'),
        \\  (4,4,'ring_sym','model_explore','verified','full'),
        \\  (5,5,'ring_mutants','model_mutants','verified','full');
        \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflicts,conflict_budget,certified,certify_requested,vacuity_status,necessity_status) VALUES
        \\  (1,1,'c1','prove_when','Proved',40,1000,1,1,'checked_witnessed','necessary'),
        \\  (2,1,'c2','prove_when','Proved',20,1000,1,1,'checked_witnessed','necessary'),
        \\  (3,1,'c3','prove_when','Proved',10,1000,1,1,'checked_witnessed','necessary'),
        \\  (4,4,'ind_step','prove','Proved',5,1000,1,1,'not_applicable','not_checked');
        \\INSERT INTO model_runs(target_id,mode,verdict,extent,total_states,verify_mode,dedup_mode,por_mode,paired_target_id) VALUES
        \\  (3,'bfs_search','Holds','Exhausted',142,'EveryStep','Exact','disabled',NULL),
        \\  (4,'symbolic_k_inductive','Holds','Proved',NULL,NULL,NULL,NULL,3);
        \\UPDATE model_runs SET k_bound=3 WHERE target_id=4;
        \\INSERT INTO model_rules(target_id,name,rule_kind,verdict) VALUES
        \\  (3,'g1','sometimes','reached'),
        \\  (3,'g2','sometimes','reached'),
        \\  (3,'g3','step_sometimes','reached');
        \\INSERT INTO fuzz_progress_ticks(target_id,tick_idx,elapsed_ms,attempted,accepted,decode_rejected,property_rejected,goals_reached) VALUES
        \\  (2,0,100,100,80,10,10,1),
        \\  (2,1,500,1000,840,100,60,2);
        \\INSERT INTO fuzz_goals(target_id,name,required,reached,hit_inputs,witness_id) VALUES
        \\  (2,'g1',1,1,10,1),
        \\  (2,'g2',1,1,5,2);
        \\INSERT INTO fuzz_examples(target_id,name,revision,witness_id,outcome,duration_ms) VALUES
        \\  (2,'ex1','r1',1,'passed',1.0);
        \\INSERT INTO fuzz_trace_rules(target_id,scope_kind,region_name,rule_kind,arg_a,observed_a,observed_b,passed) VALUES
        \\  (2,'example','r','occurs','ev',1,0,1),
        \\  (2,'example','r','occurs','ev2',1,0,1);
        \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,total_mutants,killed_mutants,survived_mutants,mutation_score_pct,paired_target_id) VALUES
        \\  (5,'model_mutants',1,4,4,0,100.0,3);
        \\INSERT INTO evidence_links(from_target_id,to_target_id,link_kind) VALUES
        \\  (1,2,'solve_to_fuzz'),
        \\  (4,3,'symbolic_to_model'),
        \\  (5,3,'mutants_to_spec');
    );
    _ = w1;
    _ = w2;

    const reader = try Database.openReadOnly(path);
    defer reader.close();

    const stmt = try reader.prepareUserQuery(
        "SELECT name, claim_count, certified_claims, vacuity_checked_claims, max_budget_pct, paired_fuzz_name, paired_mutation_score_pct, fuzz_retained_witnesses, evidence_summary FROM v_assurance_summary ORDER BY seq_order",
    );
    defer stmt.finalize();

    // 1. Solve target
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqualStrings("arith_spec", stmt.column(0).text);
    try std.testing.expectEqual(@as(i64, 3), stmt.column(1).integer);
    try std.testing.expectEqual(@as(i64, 3), stmt.column(2).integer);
    try std.testing.expectEqual(@as(i64, 3), stmt.column(3).integer);
    try std.testing.expectEqual(@as(f64, 4.0), stmt.column(4).real);
    try std.testing.expectEqualStrings("arith_fuzz", stmt.column(5).text);
    try std.testing.expectEqualStrings("3/3 proved · LRAT certified · vacuity witnessed · premises necessary · paired fuzz passed · 4% budget", stmt.column(8).text);

    // 2. Fuzz target
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqualStrings("arith_fuzz", stmt.column(0).text);
    try std.testing.expectEqual(@as(i64, 2), stmt.column(7).integer);
    try std.testing.expectEqualStrings("84% accepted · goals 2/2 · 2 witnesses · 2/2 trace rules", stmt.column(8).text);

    // 3. Concrete model_explore target
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqualStrings("ring_model", stmt.column(0).text);
    try std.testing.expectEqual(@as(f64, 100.0), stmt.column(6).real);
    try std.testing.expectEqualStrings("Exhausted (142 states) · Exact · EveryStep · goals 3/3 · mutants 100% · symbolic paired", stmt.column(8).text);

    // 4. Symbolic model_explore target
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqualStrings("ring_sym", stmt.column(0).text);
    try std.testing.expectEqualStrings("Proved (k=3) · LRAT certified", stmt.column(8).text);

    // 5. Mutants target
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqualStrings("ring_mutants", stmt.column(0).text);
    try std.testing.expectEqualStrings("4/4 killed (100%)", stmt.column(8).text);

    try std.testing.expectEqual(.done, try stmt.step());
}
