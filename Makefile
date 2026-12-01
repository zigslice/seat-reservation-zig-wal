.DEFAULT_GOAL := help
SHELL := /bin/sh
ZIG ?= zig
PYTHON ?= python3
OPTIMIZE ?= ReleaseSafe
MODE ?= strict
USERS ?= $(if $(filter strict,$(MODE)),3000,1000000)
CONCURRENCY ?= $(if $(filter strict,$(MODE)),128,16384)
CONNECTIONS ?= 256
WORKERS ?= 4
PORT ?= 19302
TIMEOUT ?= 600
SAMPLE_SIZE ?= 4
BENCH_ARGS ?=
SEATS ?= 2700
WAL ?= run/manual-$(SEATS).wal
RESULT ?=
COMMON = --users $(USERS) --concurrency $(CONCURRENCY) --connections $(CONNECTIONS) --workers $(WORKERS) --port $(PORT) --timeout-seconds $(TIMEOUT) --sample-size $(SAMPLE_SIZE)
.PHONY: help build test smoke bench bench-latency bench-strict bench-sample bench-compare serve report clean
help: ## Show targets; Zig 0.16.0 + Python 3, no sibling repository required
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  %-16s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
build: ## Build the Zig server and load generator (default ReleaseSafe)
	$(ZIG) build -Doptimize=$(OPTIMIZE)
test: build ## Zig unit tests and independent HTTP/WAL/client integration checks
	$(ZIG) build test
	$(PYTHON) scripts/verify.py
smoke: build ## Run and recover both modes at 300 users
	$(PYTHON) bench.py --mode strict --users 300 --concurrency 32 --label smoke
	$(PYTHON) bench.py --mode sample --users 300 --concurrency 32 --label smoke
bench: build ## Benchmark MODE=strict (default) or sample, with latency and recovery checks
	$(PYTHON) bench.py --mode $(MODE) $(COMMON) $(BENCH_ARGS)
bench-latency: bench ## Alias: latency is enabled by default
bench-strict: ## Alias for make bench MODE=strict
	$(MAKE) bench MODE=strict
bench-sample: ## Alias for make bench MODE=sample; not an assignment ranking
	$(MAKE) bench MODE=sample
bench-compare: build ## Sequential strict/sample comparison, same concurrency (use <= CONNECTIONS)
	$(PYTHON) bench.py --mode strict $(COMMON) $(BENCH_ARGS)
	$(PYTHON) bench.py --mode sample $(COMMON) $(BENCH_ARGS)
serve: build ## Run Zig HTTP in foreground; use a fresh WAL when changing SEATS
	@mkdir -p run
	zig-out/bin/server --port $(PORT) --seats $(SEATS) --workers $(WORKERS) --wal '$(WAL)'
report: ## Print metrics: make report RESULT=results/.../result.json
	@test -n "$(RESULT)" || { printf 'Set RESULT to a result.json file\n' >&2; exit 2; }
	$(PYTHON) scripts/report.py '$(RESULT)'

clean: ## Remove build output only, keeping WAL and benchmark results
	rm -rf zig-out .zig-cache
