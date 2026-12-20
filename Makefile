SHELL       := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

.DEFAULT_GOAL := help

# Keep build products out of the checkout. Override any of these on the
# command line or through the environment when needed.
CACHE_HOME ?= $(if $(XDG_CACHE_HOME),$(XDG_CACHE_HOME),$(HOME)/.cache)
BUILD_ROOT ?= $(CACHE_HOME)/tsumugi
CARGO_TARGET_DIR ?= $(BUILD_ROOT)/cargo
SWIFT_SCRATCH ?= $(BUILD_ROOT)/swift

PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
APPDIR ?= $(HOME)/Applications
APP_DIR ?= $(BUILD_ROOT)/Shiina.app
GUI_ARGS ?=

CARGO ?= cargo
SWIFT ?= swift
INSTALL_BIN ?= install

# Keep real home/build paths out of release binaries. Remapping the home
# prefix covers both the checkout and the external Cargo/SwiftPM caches.
RUST_REMAP := --remap-path-prefix=$(HOME)=/build
RUSTFLAGS += $(RUST_REMAP)
export CARGO_TARGET_DIR
export RUSTFLAGS

##@ Getting started

.PHONY: build
build: build-rust build-worker build-dev build-gui verify-binaries ## Build release binaries into BUILD_ROOT

.PHONY: build-rust
build-rust: ## Build the Rust TUI (release)
	@mkdir -p "$(CARGO_TARGET_DIR)"
	$(CARGO) build --release -p shiina
	@if command -v strip >/dev/null; then strip -S "$(CARGO_TARGET_DIR)/release/shiina"; fi

.PHONY: build-worker
build-worker: ## Build the Swift tsumugi-worker (release)
	@mkdir -p "$(SWIFT_SCRATCH)"
	$(SWIFT) build -c release --product tsumugi-worker --scratch-path "$(SWIFT_SCRATCH)"
	@if command -v strip >/dev/null; then strip -S "$(SWIFT_SCRATCH)/release/tsumugi-worker"; fi

.PHONY: build-dev
build-dev: ## Build the tsumugi-dev asset/verification CLI (release)
	@mkdir -p "$(SWIFT_SCRATCH)"
	$(SWIFT) build -c release --product tsumugi-dev --scratch-path "$(SWIFT_SCRATCH)"
	@if command -v strip >/dev/null; then strip -S "$(SWIFT_SCRATCH)/release/tsumugi-dev"; fi

.PHONY: build-gui
build-gui: ## Build the native Swift GUI (release)
	@mkdir -p "$(SWIFT_SCRATCH)"
	$(SWIFT) build -c release --product shiina-gui --scratch-path "$(SWIFT_SCRATCH)"
	@if command -v strip >/dev/null; then strip -S "$(SWIFT_SCRATCH)/release/shiina-gui"; fi

.PHONY: app
app: build-gui ## Assemble Shiina.app in BUILD_ROOT
	@rm -rf "$(APP_DIR)"
	@mkdir -p "$(APP_DIR)/Contents/MacOS"
	$(INSTALL_BIN) -m 0755 "$(SWIFT_SCRATCH)/release/shiina-gui" "$(APP_DIR)/Contents/MacOS/shiina-gui"
	$(INSTALL_BIN) -m 0644 packaging/Info.plist "$(APP_DIR)/Contents/Info.plist"
	@if compgen -G "$(SWIFT_SCRATCH)/release/*.bundle" >/dev/null; then \
		mkdir -p "$(APP_DIR)/Contents/Resources"; \
		cp -R "$(SWIFT_SCRATCH)/release/"*.bundle "$(APP_DIR)/Contents/Resources/"; \
	fi
	@if command -v codesign >/dev/null; then codesign --force --sign - "$(APP_DIR)" >/dev/null; fi
	@printf 'app bundle: %s\n' "$(APP_DIR)"

.PHONY: run-gui
run-gui: app ## Build the app bundle and open it (GUI_ARGS="--file $PWD/sample.m4a")
	@if [ -n "$(GUI_ARGS)" ]; then open -n "$(APP_DIR)" --args $(GUI_ARGS); else open -n "$(APP_DIR)"; fi

.PHONY: verify-binaries
verify-binaries: ## Fail if a release binary contains the local home path
	@for binary in "$(CARGO_TARGET_DIR)/release/shiina" "$(SWIFT_SCRATCH)/release/tsumugi-worker" "$(SWIFT_SCRATCH)/release/tsumugi-dev" "$(SWIFT_SCRATCH)/release/shiina-gui"; do \
		if strings "$$binary" | grep -F -q "$(HOME)"; then \
			printf 'refusing to ship %s: embedded path %s\n' "$$binary" "$(HOME)" >&2; \
			exit 1; \
		fi; \
	done
	@printf 'binary privacy check: ok\n'

.PHONY: install
install: build ## Install shiina, tsumugi-worker, and tsumugi-dev into BINDIR
	@mkdir -p "$(BINDIR)"
	$(INSTALL_BIN) -m 0755 "$(CARGO_TARGET_DIR)/release/shiina" "$(BINDIR)/shiina"
	$(INSTALL_BIN) -m 0755 "$(SWIFT_SCRATCH)/release/tsumugi-worker" "$(BINDIR)/tsumugi-worker"
	$(INSTALL_BIN) -m 0755 "$(SWIFT_SCRATCH)/release/tsumugi-dev" "$(BINDIR)/tsumugi-dev"
	@printf 'installed: %s/shiina, %s/tsumugi-worker, %s/tsumugi-dev\n' "$(BINDIR)" "$(BINDIR)" "$(BINDIR)"

.PHONY: install-app
install-app: app ## Copy Shiina.app into APPDIR
	@mkdir -p "$(APPDIR)"
	rm -rf "$(APPDIR)/Shiina.app"
	cp -R "$(APP_DIR)" "$(APPDIR)/Shiina.app"
	@printf 'installed app: %s/Shiina.app\n' "$(APPDIR)"

.PHONY: env
env: ## Print resolved build and install paths
	@printf 'BUILD_ROOT=%s\n' "$(BUILD_ROOT)"
	@printf 'CARGO_TARGET_DIR=%s\n' "$(CARGO_TARGET_DIR)"
	@printf 'SWIFT_SCRATCH=%s\n' "$(SWIFT_SCRATCH)"
	@printf 'BINDIR=%s\n' "$(BINDIR)"
	@printf 'APP_DIR=%s\n' "$(APP_DIR)"
	@printf 'APPDIR=%s\n' "$(APPDIR)"

##@ Checking

.PHONY: check
check: ## Run fmt, clippy, Rust tests, and Swift tests
	$(CARGO) fmt --all --check
	$(CARGO) clippy --workspace --all-targets --features mock -- -D warnings
	$(CARGO) test --workspace --features mock
	$(SWIFT) test --scratch-path "$(SWIFT_SCRATCH)"

##@ Maintenance

.PHONY: clean
clean: ## Remove the external build cache (BUILD_ROOT)
	@printf 'removing %s\n' "$(BUILD_ROOT)"
	rm -rf "$(BUILD_ROOT)"

##@ Help

.PHONY: help
help: ## Show this help message
	@awk 'BEGIN {FS = ":.*##"; width = 0} \
		{ lines[NR] = $$0 } \
		/^[a-zA-Z0-9_.-]+:.*##/ { if (length($$1) > width) width = length($$1) } \
		END { \
			section = ""; \
			width += 2; \
			if (width < 16) width = 16; \
			for (i = 1; i <= NR; i++) { \
				$$0 = lines[i]; \
				if ($$0 ~ /^##@/) { \
					section = substr($$0, 5); \
				} else if ($$0 ~ /^[a-zA-Z0-9_.-]+:.*##/) { \
					split($$0, parts, ":.*##"); \
					if (section != "") printf "\n\033[1m%s\033[0m\n", section; \
					section = ""; \
					printf "  \033[36m%-*s\033[0m %s\n", width, parts[1], parts[2]; \
				} \
			} \
		}' $(MAKEFILE_LIST)
	@printf "\n\033[1mVariables:\033[0m\n"
	@printf "  \033[36m%-18s\033[0m %s\n" "BUILD_ROOT" "External build cache (currently $(BUILD_ROOT))"
	@printf "  \033[36m%-18s\033[0m %s\n" "CARGO_TARGET_DIR" "Cargo target directory (currently $(CARGO_TARGET_DIR))"
	@printf "  \033[36m%-18s\033[0m %s\n" "SWIFT_SCRATCH" "SwiftPM scratch path (currently $(SWIFT_SCRATCH))"
	@printf "  \033[36m%-18s\033[0m %s\n" "BINDIR" "Install destination (currently $(BINDIR))"
	@printf "  \033[36m%-18s\033[0m %s\n" "APP_DIR" "App bundle (currently $(APP_DIR))"
	@printf "  \033[36m%-18s\033[0m %s\n" "APPDIR" "App install destination (currently $(APPDIR))"
