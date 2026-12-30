//! Content-addressed storage for serialized bytecode.
//!
//! This module deliberately has no JavaScript-engine dependency. Callers own compile/run/error behavior; it only names and publishes artifacts.

const std = @import("std");
const builtin = @import("builtin");

/// Hex character length of a SHA-256 source or filename identity; source and filename keys keep all 64 characters.
pub const name_key_bytes = 64;

pub fn sha256Hex(allocator: std.mem.Allocator, source: []const u8) ?[]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const out = allocator.alloc(u8, digest.len * 2) catch return null;
    const digits = "0123456789abcdef";
    for (digest, 0..) |byte, index| {
        out[index * 2] = digits[byte >> 4];
        out[index * 2 + 1] = digits[byte & 0xf];
    }
    return out;
}

/// Hash `kind` and `source` separated by a NUL byte so incompatible bytecode artifact formats never collide on disk.
pub fn sha256TaggedHex(allocator: std.mem.Allocator, kind: []const u8, source: []const u8) ?[]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(kind);
    hasher.update(&.{0});
    hasher.update(source);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const out = allocator.alloc(u8, digest.len * 2) catch return null;
    const digits = "0123456789abcdef";
    for (digest, 0..) |byte, index| {
        out[index * 2] = digits[byte >> 4];
        out[index * 2 + 1] = digits[byte & 0xf];
    }
    return out;
}

/// Version and build fingerprint strings are inserted into a path component. Exact "." and ".." are reserved path components, so they are rejected even though `artifactPath` hyphen-joins each component into one filename.
pub fn isSafeComponent(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    for (value) |byte| {
        const allowed = (byte >= 'a' and byte <= 'z') or
            (byte >= 'A' and byte <= 'Z') or
            (byte >= '0' and byte <= '9') or
            byte == '-' or byte == '_' or byte == '.';
        if (!allowed) return false;
    }
    return true;
}

/// Source and filename identities are SHA-256 digests, encoded as 64 lowercase hexadecimal bytes. They are not generic path components.
pub fn isSha256Hex(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| {
        if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return false;
    }
    return true;
}

/// Build `<directory>/<version>-<fingerprint>-<source>-<name>.bc`. An empty directory is not a cache root, because joining it with a slash would produce a root-absolute `/<version>-...bc` path, so it is rejected like an unsafe component.
pub fn artifactPath(allocator: std.mem.Allocator, directory: []const u8, version: []const u8, fingerprint: []const u8, source_key: []const u8, name_key: []const u8) ?[]u8 {
    if (directory.len == 0) return null;
    if (!isSafeComponent(version) or !isSafeComponent(fingerprint) or !isSha256Hex(source_key) or !isSha256Hex(name_key)) return null;
    // Both keys contribute their full validated 64-character hex, so distinct filename keys never share an artifact path.
    const basename_len = version.len + 1 + fingerprint.len + 1 + source_key.len + 1 + name_key.len + 3;
    if (basename_len > 255) return null;
    const total = directory.len + 1 + basename_len;
    const path = allocator.alloc(u8, total) catch return null;
    var index: usize = 0;
    inline for (.{ directory, "/", version, "-", fingerprint, "-", source_key, "-" }) |part| {
        @memcpy(path[index .. index + part.len], part);
        index += part.len;
    }
    @memcpy(path[index .. index + name_key.len], name_key);
    index += name_key.len;
    @memcpy(path[index .. index + 3], ".bc");
    return path;
}

pub fn read(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (comptime builtin.os.tag == .freestanding) return null;
    if (builtin.os.tag == .windows) {
        return readWindows(allocator, path) catch null;
    }
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch null;
}

/// Publish bytes through a unique temporary sibling. Storage failures are intentionally non-fatal for callers that can fall back to source parsing.
pub fn writeAtomically(io: std.Io, allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) void {
    if (comptime builtin.os.tag == .freestanding) return;
    const separator = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    if (builtin.os.tag == .windows) {
        writeAtomicallyWindows(io, allocator, path, separator, bytes) catch {};
        return;
    }
    const dir = std.Io.Dir.cwd();
    if (builtin.abi.isAndroid()) {
        if (!createAndroidDirPath(allocator, path[0..separator])) return;
    } else dir.createDirPath(io, path[0..separator]) catch return;
    const suffix = temporarySuffix(io, allocator, path) orelse return;
    defer allocator.free(suffix);
    // The temporary file is a short sibling of the artifact, so a full-length artifact basename near NAME_MAX never pushes the temporary basename over 255 bytes.
    const directory_len = separator + 1;
    const temporary = allocator.alloc(u8, directory_len + suffix.len) catch return;
    defer allocator.free(temporary);
    @memcpy(temporary[0..directory_len], path[0..directory_len]);
    @memcpy(temporary[directory_len..], suffix);
    dir.writeFile(io, .{ .sub_path = temporary, .data = bytes }) catch {
        dir.deleteFile(io, temporary) catch {};
        return;
    };
    dir.rename(temporary, dir, path, io) catch dir.deleteFile(io, temporary) catch {};
}

pub fn createAndroidDirPath(allocator: std.mem.Allocator, path: []const u8) bool {
    if (path.len == 0) return true;
    var owned = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(owned);
    for (owned[1..], 1..) |*byte, index| {
        if (byte.* != '/') continue;
        byte.* = 0;
        const created = std.c.mkdir(owned[0..index :0], 0o777);
        byte.* = '/';
        if (created != 0 and std.c.errno(-1) != .EXIST) return false;
    }
    return std.c.mkdir(owned, 0o777) == 0 or std.c.errno(-1) == .EXIST;
}

pub fn delete(io: std.Io, allocator: std.mem.Allocator, path: []const u8) void {
    if (comptime builtin.os.tag == .freestanding) return;
    if (builtin.os.tag == .windows) {
        deleteWindows(allocator, path);
        return;
    }
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

// Windows file I/O avoids `std.Io.Threaded`'s stack-allocated `PathSpace` buffers (>1 MiB in Debug), which overflow standard 1-1.5 MiB Windows host thread stacks.
const win32 = if (builtin.os.tag == .windows) struct {
    const w = std.os.windows;
    const generic_read: u32 = 0x80000000;
    const generic_write: u32 = 0x40000000;
    const file_share_read: u32 = 1;
    const file_share_write: u32 = 2;
    const file_share_delete: u32 = 4;
    const create_always: u32 = 2;
    const open_existing: u32 = 3;
    const file_attribute_normal: u32 = 0x80;
    const movefile_replace_existing: u32 = 0x1;
    const error_already_exists: u32 = 183;

    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: u32,
        dwShareMode: u32,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: u32,
        dwFlagsAndAttributes: u32,
        hTemplateFile: ?w.HANDLE,
    ) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn GetFileSizeEx(hFile: w.HANDLE, lpFileSize: *i64) callconv(.winapi) w.BOOL;
    extern "kernel32" fn ReadFile(hFile: w.HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: ?*u32, lpOverlapped: ?*anyopaque) callconv(.winapi) w.BOOL;
    extern "kernel32" fn WriteFile(hFile: w.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: ?*u32, lpOverlapped: ?*anyopaque) callconv(.winapi) w.BOOL;
    extern "kernel32" fn CloseHandle(hObject: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn CreateDirectoryW(lpPathName: [*:0]const u16, lpSecurityAttributes: ?*anyopaque) callconv(.winapi) w.BOOL;
    extern "kernel32" fn MoveFileExW(lpExistingFileName: [*:0]const u16, lpNewFileName: ?[*:0]const u16, dwFlags: u32) callconv(.winapi) w.BOOL;
    extern "kernel32" fn DeleteFileW(lpFileName: [*:0]const u16) callconv(.winapi) w.BOOL;
    extern "kernel32" fn GetFullPathNameW(lpFileName: [*:0]const u16, nBufferLength: u32, lpBuffer: ?[*]u16, lpFilePart: ?*?[*]u16) callconv(.winapi) u32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
} else struct {};

const WriteWindowsError = std.mem.Allocator.Error || error{ InvalidPath, WriteFailed };

fn toWindowsPathZ(allocator: std.mem.Allocator, path: []const u8) (std.mem.Allocator.Error || error{InvalidPath})![:0]u16 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const raw = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => return error.InvalidPath,
    };
    defer allocator.free(raw);
    for (raw) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    if (raw.len >= 4 and raw[0] == '\\' and raw[1] == '\\' and raw[2] == '?' and raw[3] == '\\') {
        return try allocator.dupeSentinel(u16, raw, 0);
    }
    const needed = win32.GetFullPathNameW(raw.ptr, 0, null, null);
    if (needed == 0) return error.InvalidPath;
    const full = try allocator.alloc(u16, needed);
    defer allocator.free(full);
    const actual = win32.GetFullPathNameW(raw.ptr, needed, full.ptr, null);
    if (actual == 0 or actual >= needed) return error.InvalidPath;
    const resolved = full[0..actual];

    const extended_prefix = [_]u16{ '\\', '\\', '?', '\\' };
    const unc_prefix = [_]u16{ '\\', '\\', '?', '\\', 'U', 'N', 'C', '\\' };
    if (resolved.len >= 4 and resolved[0] == '\\' and resolved[1] == '\\' and resolved[2] == '?' and resolved[3] == '\\') {
        return try allocator.dupeSentinel(u16, resolved, 0);
    }
    if (resolved.len >= 2 and resolved[0] == '\\' and resolved[1] == '\\') {
        const out = try allocator.allocSentinel(u16, unc_prefix.len + resolved.len - 2, 0);
        @memcpy(out[0..unc_prefix.len], &unc_prefix);
        @memcpy(out[unc_prefix.len..], resolved[2..]);
        return out;
    }
    const out = try allocator.allocSentinel(u16, extended_prefix.len + resolved.len, 0);
    @memcpy(out[0..extended_prefix.len], &extended_prefix);
    @memcpy(out[extended_prefix.len..], resolved);
    return out;
}

fn createWindowsDirPath(allocator: std.mem.Allocator, path: []const u8) WriteWindowsError!void {
    if (path.len == 0) return;
    const wide = try toWindowsPathZ(allocator, path);
    defer allocator.free(wide);
    var start: usize = 0;
    if (wide.len >= 8 and wide[0] == '\\' and wide[1] == '\\' and wide[2] == '?' and wide[3] == '\\' and
        wide[4] == 'U' and wide[5] == 'N' and wide[6] == 'C' and wide[7] == '\\')
    {
        var seps: usize = 0;
        start = 8;
        while (start < wide.len) : (start += 1) {
            if (wide[start] == '\\') {
                seps += 1;
                if (seps == 2) {
                    start += 1;
                    break;
                }
            }
        }
    } else if (wide.len >= 7 and wide[0] == '\\' and wide[1] == '\\' and wide[2] == '?' and wide[3] == '\\' and
        wide[5] == ':' and wide[6] == '\\')
    {
        start = 7;
    } else if (wide.len >= 3 and wide[1] == ':' and wide[2] == '\\') {
        start = 3;
    }
    var i: usize = start;
    while (i < wide.len) : (i += 1) {
        if (wide[i] != '\\') continue;
        if (i > start) {
            wide[i] = 0;
            if (win32.CreateDirectoryW(wide.ptr, null) == .FALSE and win32.GetLastError() != win32.error_already_exists) {
                wide[i] = '\\';
                return error.WriteFailed;
            }
            wide[i] = '\\';
        }
    }
    if (win32.CreateDirectoryW(wide.ptr, null) == .FALSE and win32.GetLastError() != win32.error_already_exists) {
        return error.WriteFailed;
    }
}

const ReadWindowsError = std.mem.Allocator.Error || error{ReadFailed};

fn readWindows(allocator: std.mem.Allocator, path: []const u8) ReadWindowsError![]u8 {
    const wide = toWindowsPathZ(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.ReadFailed,
    };
    defer allocator.free(wide);
    const share = win32.file_share_read | win32.file_share_write | win32.file_share_delete;
    const handle = win32.CreateFileW(wide.ptr, win32.generic_read, share, null, win32.open_existing, win32.file_attribute_normal, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.ReadFailed;
    defer _ = win32.CloseHandle(handle);

    var size_i64: i64 = 0;
    if (win32.GetFileSizeEx(handle, &size_i64) == .FALSE or size_i64 < 0 or size_i64 > 64 * 1024 * 1024) return error.ReadFailed;
    const size: usize = @intCast(size_i64);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);

    var off: usize = 0;
    while (off < size) {
        const chunk: u32 = @intCast(@min(size - off, std.math.maxInt(u32)));
        var got: u32 = 0;
        if (win32.ReadFile(handle, buf[off..].ptr, chunk, &got, null) == .FALSE or got == 0) return error.ReadFailed;
        off += got;
    }
    return buf;
}

fn writeFileWindowsWide(wide_ptr: [*:0]const u16, bytes: []const u8) error{WriteFailed}!void {
    const share = win32.file_share_read | win32.file_share_write | win32.file_share_delete;
    const handle = win32.CreateFileW(wide_ptr, win32.generic_write, share, null, win32.create_always, win32.file_attribute_normal, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.WriteFailed;
    defer _ = win32.CloseHandle(handle);

    var off: usize = 0;
    while (off < bytes.len) {
        const chunk: u32 = @intCast(@min(bytes.len - off, std.math.maxInt(u32)));
        var wrote: u32 = 0;
        if (win32.WriteFile(handle, bytes[off..].ptr, chunk, &wrote, null) == .FALSE or wrote == 0) return error.WriteFailed;
        off += wrote;
    }
}

fn deleteWindows(allocator: std.mem.Allocator, path: []const u8) void {
    const wide = toWindowsPathZ(allocator, path) catch return;
    defer allocator.free(wide);
    _ = win32.DeleteFileW(wide.ptr);
}

fn writeAtomicallyWindows(io: std.Io, allocator: std.mem.Allocator, path: []const u8, separator: usize, bytes: []const u8) WriteWindowsError!void {
    try createWindowsDirPath(allocator, path[0..separator]);
    const suffix = temporarySuffix(io, allocator, path) orelse return error.OutOfMemory;
    defer allocator.free(suffix);
    const directory_len = separator + 1;
    const temporary = try allocator.alloc(u8, directory_len + suffix.len);
    defer allocator.free(temporary);
    @memcpy(temporary[0..directory_len], path[0..directory_len]);
    @memcpy(temporary[directory_len..], suffix);

    // Pre-convert both paths before creating the temporary file so cleanup is allocation-free on later failure.
    const temp_w = try toWindowsPathZ(allocator, temporary);
    defer allocator.free(temp_w);
    const dest_w = try toWindowsPathZ(allocator, path);
    defer allocator.free(dest_w);

    errdefer _ = win32.DeleteFileW(temp_w.ptr);
    try writeFileWindowsWide(temp_w.ptr, bytes);
    if (win32.MoveFileExW(temp_w.ptr, dest_w.ptr, win32.movefile_replace_existing) == .FALSE) {
        return error.WriteFailed;
    }
}

fn temporarySuffix(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const path_hash = sha256Hex(allocator, path) orelse return null;
    defer allocator.free(path_hash);
    const suffix = allocator.alloc(u8, 4 + 12 + 16) catch return null;
    @memcpy(suffix[0..4], ".tmp");
    @memcpy(suffix[4..16], path_hash[0..12]);
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        suffix[16 + index * 2] = digits[byte >> 4];
        suffix[16 + index * 2 + 1] = digits[byte & 0xf];
    }
    return suffix;
}
