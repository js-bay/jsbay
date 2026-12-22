//! HyperValue: High-Performance Hardware-Sympathetic Value Engine.

pub const hyper_value64 = @import("hyper_value64.zig");
pub const split_box32 = @import("split_box32.zig");
pub const generational_slot_map = @import("generational_slot_map.zig");

pub const Value = hyper_value64.Value;
pub const SplitBox32 = split_box32.SplitBox32;
pub const HandlePayload = hyper_value64.HandlePayload;
pub const SsoBuffer = hyper_value64.SsoBuffer;
pub const GenerationalSlotMap = generational_slot_map.GenerationalSlotMap;
pub const SENTINEL_FREE = generational_slot_map.SENTINEL_FREE;
pub const MAX_SLOTS = generational_slot_map.MAX_SLOTS;

pub const TAG_BASE = hyper_value64.TAG_BASE;
pub const TAG_INT32 = hyper_value64.TAG_INT32;
pub const TAG_BOOL = hyper_value64.TAG_BOOL;
pub const TAG_SPECIAL = hyper_value64.TAG_SPECIAL;
pub const TAG_HANDLE = hyper_value64.TAG_HANDLE;
pub const TAG_HEAP_OBJ = hyper_value64.TAG_HEAP_OBJ;
pub const TAG_EXTENDED = hyper_value64.TAG_EXTENDED;
pub const TAG_SSO_BASE = hyper_value64.TAG_SSO_BASE;
pub const TAG_SSO_0_5 = hyper_value64.TAG_SSO_0_5;
pub const TAG_SSO_6 = hyper_value64.TAG_SSO_6;

pub const TAG_MASK = hyper_value64.TAG_MASK;
pub const PAYLOAD_MASK = hyper_value64.PAYLOAD_MASK;
pub const CANONICAL_NAN = hyper_value64.CANONICAL_NAN;
pub const NEGATIVE_ZERO = hyper_value64.NEGATIVE_ZERO;

pub const VAL_EMPTY = hyper_value64.VAL_EMPTY;
pub const VAL_UNDEFINED = hyper_value64.VAL_UNDEFINED;
pub const VAL_NULL = hyper_value64.VAL_NULL;
pub const VAL_TRUE = hyper_value64.VAL_TRUE;
pub const VAL_FALSE = hyper_value64.VAL_FALSE;
