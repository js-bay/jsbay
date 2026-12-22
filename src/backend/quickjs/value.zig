//! Backend-typed facade for shared QuickJS value methods.

const c = @import("c_api.zig");
const exception = @import("exception.zig");
const datetime = @import("datetime.zig");
const collections = @import("collections.zig");
const dataview = @import("dataview.zig");
const utf16 = @import("utf16.zig");
const exec = @import("exec.zig");

const shared = @import("../quickjs_common/value.zig").create(
    c,
    exception,
    datetime,
    collections,
    dataview,
    utf16,
    exec,
    false,
    false,
    false,
);

pub const undefinedValue = shared.undefinedValue;
pub const nullValue = shared.nullValue;
pub const dupValue = shared.dupValue;
pub const freeValue = shared.freeValue;
pub const tryFreeNonFinal = shared.tryFreeNonFinal;
pub const isFunction = shared.isFunction;
pub const isUndefined = shared.isUndefined;
pub const isNull = shared.isNull;
pub const isBool = shared.isBool;
pub const isNumber = shared.isNumber;
pub const isString = shared.isString;
pub const isSymbol = shared.isSymbol;
pub const isObjectVal = shared.isObjectVal;
pub const isArray = shared.isArray;
pub const toBool = shared.toBool;
pub const toInt32 = shared.toInt32;
pub const toFloat64 = shared.toFloat64;
pub const newBoolVal = shared.newBoolVal;
pub const newInt32Val = shared.newInt32Val;
pub const newFloat64Val = shared.newFloat64Val;
pub const newStringVal = shared.newStringVal;
pub const newStringValUtf16 = shared.newStringValUtf16;
pub const newNullVal = shared.newNullVal;
pub const newUndefinedVal = shared.newUndefinedVal;
pub const getPropertyVal = shared.getPropertyVal;
pub const hasProperty = shared.hasProperty;
pub const getIndex = shared.getIndex;
pub const getLength = shared.getLength;
pub const callFunction = shared.callFunction;
pub const jsonParseVal = shared.jsonParseVal;
pub const jsonStringifyVal = shared.jsonStringifyVal;
pub const valueToStringAlloc = shared.valueToStringAlloc;
pub const valueToUtf16Alloc = shared.valueToUtf16Alloc;
pub const valueToStringVal = shared.valueToStringVal;
pub const isArrayBufferVal = shared.isArrayBufferVal;
pub const isTypedArrayVal = shared.isTypedArrayVal;
pub const getArrayBufferSliceVal = shared.getArrayBufferSliceVal;
pub const getTypedArrayBytesVal = shared.getTypedArrayBytesVal;
pub const newArrayBufferCopyVal = shared.newArrayBufferCopyVal;
pub const newArrayBufferNoCopyVal = shared.newArrayBufferNoCopyVal;
pub const newTypedArrayFromBufferVal = shared.newTypedArrayFromBufferVal;
pub const jsIsException = shared.jsIsException;
pub const jsIsUndefined = shared.jsIsUndefined;
pub const jsIsNull = shared.jsIsNull;
pub const jsIsObject = shared.jsIsObject;
pub const getAndFormatException = shared.getAndFormatException;
pub const jsonStringify = shared.jsonStringify;
pub const valueToString = shared.valueToString;
pub const isDate = shared.isDate;
pub const toDateMs = shared.toDateMs;
pub const newDate = shared.newDate;
pub const isBigInt = shared.isBigInt;
pub const toBigIntI64 = shared.toBigIntI64;
pub const toBigIntU64 = shared.toBigIntU64;
pub const newBigIntI64 = shared.newBigIntI64;
pub const newBigIntU64 = shared.newBigIntU64;
pub const isMap = shared.isMap;
pub const isSet = shared.isSet;
pub const mapSetToJson = shared.mapSetToJson;
pub const newMapFromJson = shared.newMapFromJson;
pub const newSetFromJson = shared.newSetFromJson;
pub const mapSize = shared.mapSize;
pub const setSize = shared.setSize;
pub const newMap = shared.newMap;
pub const newSet = shared.newSet;
pub const mapSet = shared.mapSet;
pub const setAdd = shared.setAdd;
pub const isDataView = shared.isDataView;
pub const BackendDataViewInfo = shared.BackendDataViewInfo;
pub const dataViewInfo = shared.dataViewInfo;
pub const newDataViewFromBuffer = shared.newDataViewFromBuffer;
pub const MapForEachFn = shared.MapForEachFn;
pub const SetForEachFn = shared.SetForEachFn;
pub const mapForEach = shared.mapForEach;
pub const setForEach = shared.setForEach;
pub const isConstructor = shared.isConstructor;
pub const sameValue = shared.sameValue;
pub const newArray = shared.newArray;
pub const arrayGet = shared.arrayGet;
pub const arraySet = shared.arraySet;
pub const arrayClear = shared.arrayClear;
pub const defineDataProperty = shared.defineDataProperty;
