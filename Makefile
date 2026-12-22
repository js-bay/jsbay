PAWL ?= pawl
CHECKS ?=
PLATFORMS ?=

.PHONY: check format fast benchmark-interop bench-diff benchmark-suite harmony-har-local

# Each pawl dimension runs a hard check; no generated baseline is needed.
check:
	@$(PAWL) measure $(if $(CHECKS),--only "$(CHECKS)")

fast:
	@bash scripts/quality/fast-check.sh $(if $(BASE),--base "$(BASE)") $(if $(FULL),--full)

format:
	bash scripts/quality/format.sh $(PLATFORMS)

.PHONY: test262
test262:
	@bash tests/test262/run.sh --backend $(or $(BACKEND),quickjs_ng)

# Runs a public C-ABI benchmark by default.  RUNNER selects an SDK runner. The runner writes its build products under a temporary directory, never zig-out.
benchmark-interop:
	@bash bench/interop/run.sh $(RUNNER)

# Compares ReleaseFast zig build bench medians between BASE (default main) and HEAD on the same host.
bench-diff:
	@bash scripts/bench-diff.sh $(if $(BASE),--base "$(BASE)") $(if $(BACKEND),--backend "$(BACKEND)") $(if $(SAMPLES),--samples "$(SAMPLES)") $(if $(FILTER),--filter "$(FILTER)") $(if $(THRESHOLD),--threshold "$(THRESHOLD)") $(if $(BASELINE),--baseline "$(BASELINE)") $(if $(filter 1 true yes TRUE YES,$(WARN_ONLY)),--warn-only)

# Runs the cross-backend engine and C ABI microbenchmark suite, producing JSONL and Markdown reports.
benchmark-suite:
	@bash bench/run.sh $(BENCH_ARGS)

# Builds both OpenHarmony backends with the official local ArkTS toolchain. OUT must be fresh and outside this checkout.
harmony-har-local:
	@bash scripts/check-harmony-local.sh "$(OUT)"
