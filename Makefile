.PHONY: bench-nanoui-latency bench-nanoui-memory bench-regression build bundle check clean docs format install install-zig lint run spec test test-core test-nanoui

ZIG = $(shell SCRIPT_DIR="$$PWD/scripts" . ./scripts/tools.sh && resolve_tool zig "$$NANOSPOT_ZIG_VERSION" version)

check:
	@status=0; \
	$(MAKE) --no-print-directory lint || status=1; \
	"$(ZIG)" run scripts/test_core.zig -- "$(ZIG)" || status=1; \
	"$(ZIG)" run scripts/test_nanoui.zig -- "$(ZIG)" || status=1; \
	"$(ZIG)" run -lc scripts/bench_nanoui_latency.zig -- "$(ZIG)" || status=1; \
	if [ "$$status" -ne 0 ]; then exit "$$status"; fi; \
	echo "check: all gates passed"

test: test-core test-nanoui

format:
	"$(ZIG)" fmt core/build.zig core/src
	"$(ZIG)" fmt app/build.zig app/build.zig.zon app/src
	"$(ZIG)" fmt scripts/*.zig

build:
	cd app && "$(ZIG)" build --release

bundle:
	cd app && "$(ZIG)" build bundle --release

install:
	"$(ZIG)" run -lc scripts/install_app.zig -- "$(ZIG)"

run:
	cd app && "$(ZIG)" build run

install-zig:
	./scripts/install-zig.sh

lint:
	"$(ZIG)" test scripts/lint_rules.zig
	"$(ZIG)" run scripts/lint_rules.zig

test-core:
	"$(ZIG)" run scripts/test_core.zig -- "$(ZIG)"

test-nanoui:
	"$(ZIG)" run scripts/test_nanoui.zig -- "$(ZIG)"

bench-nanoui-latency:
	"$(ZIG)" run -lc scripts/bench_nanoui_latency.zig -- "$(ZIG)"

bench-nanoui-memory:
	"$(ZIG)" run -lc scripts/bench_nanoui_memory.zig -- "$(ZIG)"

BENCH_BASE ?= origin/main
BENCH_BASE_DIR = .build/bench-base

bench-regression:
	@rm -rf "$(BENCH_BASE_DIR)"; git worktree prune
	git worktree add --detach "$(BENCH_BASE_DIR)" "$(BENCH_BASE)"
	@status=0; \
	"$(ZIG)" run scripts/bench_regression.zig -- "$(ZIG)" "$(BENCH_BASE_DIR)" || status=$$?; \
	git worktree remove --force "$(BENCH_BASE_DIR)"; \
	exit "$$status"

docs:
	bun --cwd=docs run build

EVERYSTATE = bunx everystate@0.4.1

spec:
	@status=0; \
	for model in CatalogRebuild FileIndexRebuild SearchAdopt; do \
		$(EVERYSTATE) -workers auto specs/$$model.tla > /dev/null; code=$$?; \
		if [ "$$code" -ne 0 ]; then echo "spec: $$model failed (exit $$code)"; status=1; fi; \
	done; \
	for mutant in CatalogRebuild:CatalogRebuildCapped FileIndexRebuild:FileIndexRebuildCapped SearchAdopt:SearchAdoptUnguarded; do \
		model=$${mutant%%:*}; cfg=$${mutant#*:}; \
		$(EVERYSTATE) -config specs/$$cfg.cfg specs/$$model.tla > /dev/null; code=$$?; \
		if [ "$$code" -ne 12 ]; then echo "spec: mutant $$cfg not caught (exit $$code)"; status=1; fi; \
	done; \
	if [ "$$status" -ne 0 ]; then exit "$$status"; fi; \
	echo "spec: models pass and mutants fail"

clean:
	rm -rf .build core/.zig-cache core/zig-out app/.zig-cache app/zig-out
