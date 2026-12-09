//! Aggregated CDP bridge test suite imports.

pub const Harness = @import("cdp_test_harness.zig").Harness;

test {
    _ = @import("cdp_session_lifecycle_test.zig");
    _ = @import("cdp_replay_basics_test.zig");
    _ = @import("cdp_deferred_ordering_test.zig");
    _ = @import("cdp_replay_budgets_test.zig");
    _ = @import("cdp_remove_basics_test.zig");
    _ = @import("cdp_disable_races_test.zig");
    _ = @import("cdp_disable_transitions_test.zig");
    _ = @import("cdp_disable_state_test.zig");
    _ = @import("cdp_timeout_recovery_test.zig");
    _ = @import("cdp_direct_breakpoints_test.zig");
    _ = @import("cdp_direct_failures_test.zig");
    _ = @import("cdp_pump_timeouts_test.zig");
    _ = @import("cdp_cleanup_races_test.zig");
    _ = @import("cdp_suite_13_test.zig");
    _ = @import("cdp_owner_recovery_test.zig");
    _ = @import("cdp_pause_oom_test.zig");
    _ = @import("cdp_concurrency_regressions_test.zig");
}
