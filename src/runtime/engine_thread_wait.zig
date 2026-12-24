pub fn waitBrief(cond: anytype, mutex: anytype) void {
    _ = cond.waitTimeout(mutex, 1);
}

pub fn waitRefsDrain(state: anytype, is_test: bool) void {
    if (is_test) {
        state.queue_mu.lock();
        const hook = state.refs_drain_hook_for_testing;
        const hook_data = state.refs_drain_hook_data_for_testing;
        state.queue_mu.unlock();
        if (hook) |callback| callback(hook_data);
    }
    while (true) {
        state.queue_mu.lock();
        if (state.refs.load(.seq_cst) == 0) {
            state.queue_mu.unlock();
            return;
        }
        waitBrief(&state.wake, &state.queue_mu);
        state.queue_mu.unlock();
    }
}
