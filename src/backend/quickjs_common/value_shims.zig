//! Shared Date / BigInt / Map / Set / DataView dispatch shims exposed by QuickJS backend structs.

pub fn create(
    comptime c: type,
    comptime datetime: type,
    comptime collections: type,
    comptime dataview: type,
) type {
    const qjs = c.qjs;
    const Value = qjs.JSValue;
    const Context = ?*qjs.JSContext;

    return struct {
        pub fn isDate(ctx: Context, val: Value) bool {
            return datetime.qjsIsDate(ctx, val);
        }

        pub fn toDateMs(ctx: Context, val: Value) ?i64 {
            return datetime.qjsToDateMs(ctx, val);
        }

        pub fn newDate(ctx: Context, ms: i64) Value {
            return datetime.qjsNewDate(ctx, ms);
        }

        pub fn isBigInt(ctx: Context, val: Value) bool {
            return datetime.qjsIsBigInt(ctx, val);
        }

        pub fn toBigIntI64(ctx: Context, val: Value) ?i64 {
            return datetime.qjsToBigIntI64(ctx, val);
        }

        pub fn toBigIntU64(ctx: Context, val: Value) ?u64 {
            return datetime.qjsToBigIntU64(ctx, val);
        }

        pub fn newBigIntI64(ctx: Context, v: i64) Value {
            return datetime.qjsNewBigIntI64(ctx, v);
        }

        pub fn newBigIntU64(ctx: Context, v: u64) Value {
            return datetime.qjsNewBigIntU64(ctx, v);
        }

        pub fn isMap(ctx: Context, val: Value) bool {
            return collections.qjsIsMap(ctx, val);
        }

        pub fn isSet(ctx: Context, val: Value) bool {
            return collections.qjsIsSet(ctx, val);
        }

        pub fn mapSetToJson(ctx: Context, val: Value) ?[]const u8 {
            return collections.qjsMapSetToJson(ctx, val);
        }

        pub fn newMapFromJson(ctx: Context, json: []const u8) Value {
            return collections.qjsNewMapFromJson(ctx, json);
        }

        pub fn newSetFromJson(ctx: Context, json: []const u8) Value {
            return collections.qjsNewSetFromJson(ctx, json);
        }

        pub fn mapSize(ctx: Context, val: Value) ?usize {
            return collections.qjsMapSize(ctx, val);
        }

        pub fn setSize(ctx: Context, val: Value) ?usize {
            return collections.qjsSetSize(ctx, val);
        }

        pub fn newMap(ctx: Context) Value {
            return collections.qjsNewMap(ctx);
        }

        pub fn newSet(ctx: Context) Value {
            return collections.qjsNewSet(ctx);
        }

        pub fn mapSet(ctx: Context, map: Value, key: Value, value: Value) bool {
            return collections.qjsMapSet(ctx, map, key, value);
        }

        pub fn setAdd(ctx: Context, set: Value, value: Value) bool {
            return collections.qjsSetAdd(ctx, set, value);
        }

        pub fn isDataView(ctx: Context, val: Value) bool {
            return dataview.qjsIsDataView(ctx, val);
        }

        pub const BackendDataViewInfo = struct {
            bytes: []u8,
            byte_offset: usize,
            byte_length: usize,
        };

        pub fn dataViewInfo(ctx: Context, val: Value) ?BackendDataViewInfo {
            const info = dataview.qjsDataViewInfo(ctx, val) orelse return null;
            return .{
                .bytes = info.bytes,
                .byte_offset = info.byte_offset,
                .byte_length = info.byte_length,
            };
        }

        pub fn newDataViewFromBuffer(
            ctx: Context,
            ab: Value,
            byte_offset: usize,
            byte_length: usize,
        ) Value {
            return dataview.qjsNewDataView(ctx, ab, byte_offset, byte_length);
        }

        pub const MapForEachFn = fn (
            ctx: Context,
            cb_ctx: ?*anyopaque,
            key: Value,
            value: Value,
        ) callconv(.c) bool;

        pub const SetForEachFn = fn (
            ctx: Context,
            cb_ctx: ?*anyopaque,
            value: Value,
        ) callconv(.c) bool;

        pub fn mapForEach(
            ctx: Context,
            val: Value,
            cb_ctx: ?*anyopaque,
            cb: *const MapForEachFn,
        ) bool {
            // MapForEachFn and QjsMapForEachFn have identical ABI shape; bitcast so callers can use the struct-local signature.
            const inner: *const collections.QjsMapForEachFn = @ptrCast(cb);
            return collections.qjsMapForEach(ctx, val, cb_ctx, inner);
        }

        pub fn setForEach(
            ctx: Context,
            val: Value,
            cb_ctx: ?*anyopaque,
            cb: *const SetForEachFn,
        ) bool {
            const inner: *const collections.QjsSetForEachFn = @ptrCast(cb);
            return collections.qjsSetForEach(ctx, val, cb_ctx, inner);
        }
    };
}
