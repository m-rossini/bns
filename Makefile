# Makefile for Bean World simulation
#
# Local development uses a Python venv.
# Container builds use Podman (preferred) or Docker.

SHELL := /bin/bash
PYTHON ?= python3
VENV := .venv
PIP := $(VENV)/bin/pip
PYTHON_BIN := $(VENV)/bin/python
DEPS_STAMP := $(VENV)/.deps-installed
MAIN_MODULE := sim.main

# Runtime log level (DEBUG, INFO, WARNING, ERROR, CRITICAL).
# Override per run: `make run LOG_LEVEL=DEBUG`
LOG_LEVEL ?= INFO
BEAN_LOG_LEVEL ?= $(LOG_LEVEL)
export BEAN_LOG_LEVEL

# Detect an available container runtime: podman first, then docker, then
# nerdctl. Override with `make CONTAINER_RUNTIME=docker` (or any runtime that
# understands the Docker CLI: podman, docker, nerdctl, ...).
CONTAINER_RUNTIME ?= $(shell command -v podman 2>/dev/null || command -v docker 2>/dev/null || command -v nerdctl 2>/dev/null || echo "")
CONTAINER_IMAGE := bean-world:latest
REGISTRY ?= 192.168.1.114:5000
TAG ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo latest)
CONTAINER_NAME := bean-world

# Run the container as the invoking host user so it can write the bind-mounted
# log directory. Rootless Podman needs --userns=keep-id; Docker/nerdctl use
# --user.
CONTAINER_RUNTIME_NAME := $(notdir $(CONTAINER_RUNTIME))
ifeq ($(findstring podman,$(CONTAINER_RUNTIME_NAME)),podman)
USER_ARGS := --userns=keep-id
else
USER_ARGS := --user $$(id -u):$$(id -g)
endif

# Host directory that receives one rotating log file per run.
LOG_DIR ?= $(CURDIR)/logs

# Snapshot save/load. Override per run:
#   make run-local BEAN_LOAD=saves/bean-....json
#   make run-local BEAN_SAVE=/tmp/game.json
BEAN_SAVE ?=
BEAN_LOAD ?=
export BEAN_SAVE BEAN_LOAD
SAVE_DIR ?= $(CURDIR)/saves

.PHONY: all venv install run run-local run-headless build push run-container run-container-ui logs logs-latest logs-files saves status stop clean help check-env verify test test-pytest test-cov

all: install

check-env:
	@echo "--- Environment ---"
	@echo "Python:   $$($(PYTHON) --version 2>&1)"
	@echo "Venv:     $$([ -d $(VENV) ] && echo "exists at $(VENV)" || echo "not created")"
	@if [ -n "$(CONTAINER_RUNTIME)" ]; then \
		echo "Container runtime: $(CONTAINER_RUNTIME) ($$($(CONTAINER_RUNTIME) --version 2>/dev/null | head -1))"; \
	else \
		echo "Container runtime: none found (podman/docker/nerdctl)"; \
	fi

# --- Local venv targets ---

# Prefer the stdlib venv module. Some minimal Ubuntu images ship python3
# without ensurepip; fall back to `virtualenv`, which bundles its own pip.
$(VENV)/bin/activate:
	@if $(PYTHON) -c "import ensurepip" >/dev/null 2>&1; then \
		echo "$(PYTHON) -m venv $(VENV)"; \
		$(PYTHON) -m venv $(VENV) || { rm -rf $(VENV); \
			echo ""; \
			echo "Error: could not create $(VENV)."; \
			echo "On Debian/Ubuntu install the venv module:"; \
			echo "  sudo apt install python3.10-venv"; \
			exit 1; }; \
	elif $(PYTHON) -m virtualenv --version >/dev/null 2>&1; then \
		echo "ensurepip unavailable; using virtualenv instead"; \
		rm -rf $(VENV); \
		$(PYTHON) -m virtualenv -q $(VENV) || { rm -rf $(VENV); \
			echo "Error: virtualenv failed to create $(VENV)."; \
			exit 1; }; \
	else \
		echo ""; \
		echo "Error: cannot create $(VENV): this Python has no ensurepip."; \
		echo "Install one of these, then run make venv again:"; \
		echo "  sudo apt install python3.10-venv"; \
		echo "  sudo apt install python3-virtualenv"; \
		exit 1; \
	fi

venv: $(VENV)/bin/activate

# Installed lazily; delete the stamp to force a reinstall. Installs the full
# requirements.txt (numpy/numba stay optional at runtime; see the comment in
# requirements.txt).
$(DEPS_STAMP): requirements.txt | venv
	$(PIP) install --upgrade pip
	$(PIP) install -r requirements.txt
	@touch $(DEPS_STAMP)

install: $(DEPS_STAMP)

run-local: $(DEPS_STAMP)
	BEAN_LOG_LEVEL=$(LOG_LEVEL) $(PYTHON_BIN) -m $(MAIN_MODULE)

# Bounded headless run (no window, no display server needed)
run-headless: $(DEPS_STAMP)
	BEAN_HEADLESS=1 BEAN_HEADLESS_FRAMES=$${BEAN_HEADLESS_FRAMES:-600} \
		BEAN_LOG_LEVEL=$(LOG_LEVEL) $(PYTHON_BIN) -m $(MAIN_MODULE)

# --- Verification ---

# Foreground headless verification. Builds the image, runs a bounded headless
# session inside the container, streams the structured logs and exits with the
# container's status. This is the cheapest end-to-end check (no display).
verify: build
	@if [ -z "$(CONTAINER_RUNTIME)" ]; then \
		echo "Error: no container runtime (podman/docker/nerdctl) found."; \
		exit 1; \
	fi
	@mkdir -p $(LOG_DIR) $(SAVE_DIR)
	$(CONTAINER_RUNTIME) run --rm --init \
		$(USER_ARGS) \
		--env HOME=/tmp \
		--env PYTHONDONTWRITEBYTECODE=1 \
		--env BEAN_HEADLESS=1 \
		--env BEAN_HEADLESS_FRAMES=$${BEAN_HEADLESS_FRAMES:-600} \
		--env BEAN_LOG_LEVEL=$(LOG_LEVEL) \
		--env BEAN_LOG_DIR=/app/logs \
		--env BEAN_SAVE \
		--env BEAN_LOAD \
		--volume $(LOG_DIR):/app/logs:Z \
		--volume $(SAVE_DIR):/app/saves:Z \
		$(CONTAINER_IMAGE)

# Local compile + bounded headless run (no container).

# Testing — everything runs inside the container so the environment matches
# CI exactly. `test` is the fast pass/fail run; `test-cov` adds the full
# coverage report (terminal + htmlcov/).

test-pytest: build
	@if [ -z "$(CONTAINER_RUNTIME)" ]; then \
		echo "Error: no container runtime (podman/docker/nerdctl) found."; \
		exit 1; \
	fi
	$(CONTAINER_RUNTIME) run --rm --init \
		$(USER_ARGS) \
		--env BEAN_HEADLESS=1 \
		--env BEAN_HEADLESS_FRAMES=300 \
		--env BEAN_LOG_LEVEL=INFO \
		-v $$(pwd):/app:Z \
		-w /app \
		$(CONTAINER_IMAGE) \
		/bin/sh -c "pip install -q pytest pytest-cov coverage 2>/dev/null; python -m pytest sim/tests/ -v -p no:cacheprovider"

test-cov: build
	@if [ -z "$(CONTAINER_RUNTIME)" ]; then \
		echo "Error: no container runtime (podman/docker/nerdctl) found."; \
		exit 1; \
	fi
	$(CONTAINER_RUNTIME) run --rm --init \
		$(USER_ARGS) \
		--env BEAN_HEADLESS=1 \
		--env BEAN_HEADLESS_FRAMES=300 \
		--env BEAN_LOG_LEVEL=INFO \
		--env COVERAGE_FILE=/tmp/.coverage \
		-v $$(pwd):/app:Z \
		-w /app \
		$(CONTAINER_IMAGE) \
		/bin/sh -c "pip install -q pytest pytest-cov coverage 2>/dev/null; python -m pytest sim/tests/ --cov=sim --cov-report=term-missing --cov-report=html --cov-report=xml:coverage.xml"
	@echo "=== Full coverage report written to ./htmlcov/index.html and ./coverage.xml ==="

test: test-pytest
	@echo "=== All tests passed ==="

# --- Container targets ---

build:
	@if [ -z "$(CONTAINER_RUNTIME)" ]; then \
		echo "Error: no container runtime (podman/docker/nerdctl) found."; \
		exit 1; \
	fi
	$(CONTAINER_RUNTIME) build -t $(CONTAINER_IMAGE) -f Containerfile .

push: build ## push bns image to the local registry
	$(CONTAINER_RUNTIME) tag $(CONTAINER_IMAGE) $(REGISTRY)/bns/bean-world:$(TAG)
	$(CONTAINER_RUNTIME) push $(REGISTRY)/bns/bean-world:$(TAG)

# `make run` opens the game window locally.
# `make run-container` is the headless container default (detached, exits on
# its own); `make run-headless` is a bounded headless run in the venv.
run: run-local

# Containers run detached (`-d`). Follow output with `make logs`,
# shut down with `make stop`, inspect with `make status`.
run-container: build
	@if [ -z "$(CONTAINER_RUNTIME)" ]; then \
		echo "Error: no container runtime (podman/docker/nerdctl) found."; \
		exit 1; \
	fi
	@mkdir -p $(LOG_DIR) $(SAVE_DIR)
	-$(CONTAINER_RUNTIME) rm -f $(CONTAINER_NAME) >/dev/null 2>&1 || true
	$(CONTAINER_RUNTIME) run -d --init \
		$(USER_ARGS) \
		--env HOME=/tmp \
		--env PYTHONDONTWRITEBYTECODE=1 \
		--env BEAN_HEADLESS=1 \
		--env BEAN_HEADLESS_FRAMES=$${BEAN_HEADLESS_FRAMES:-600} \
		--env BEAN_LOG_LEVEL=$(LOG_LEVEL) \
		--env BEAN_LOG_DIR=/app/logs \
		--env BEAN_SAVE \
		--env BEAN_LOAD \
		--volume $(LOG_DIR):/app/logs:Z \
		--volume $(SAVE_DIR):/app/saves:Z \
		--name $(CONTAINER_NAME) \
		$(CONTAINER_IMAGE)
	@echo "Started $(CONTAINER_NAME) detached. Follow it with: make logs"

# Windowed run inside the container using the host X11 server.
# Requires an X session and access to /tmp/.X11-unix (see `xhost`).
run-container-ui: build
	@if [ -z "$(CONTAINER_RUNTIME)" ]; then \
		echo "Error: no container runtime (podman/docker/nerdctl) found."; \
		exit 1; \
	fi
	@if [ -z "$$DISPLAY" ]; then \
		echo "Error: DISPLAY is not set; an X11 session is required for the UI."; \
		exit 1; \
	fi
	@socket=/tmp/.X11-unix/X$$(d=$${DISPLAY#*:}; echo $${d%%.*}); \
	if [ ! -S "$$socket" ]; then \
		echo "Warning: $$socket not found; X forwarding may fail."; \
	fi; \
	auth=$${XAUTHORITY:-$$HOME/.Xauthority}; \
	auth_args=""; \
	if [ -f "$$auth" ]; then \
		auth_args="--volume $$auth:/tmp/.Xauthority:ro --env XAUTHORITY=/tmp/.Xauthority"; \
	fi; \
	mkdir -p $(LOG_DIR) $(SAVE_DIR); \
	$(CONTAINER_RUNTIME) rm -f $(CONTAINER_NAME) >/dev/null 2>&1 || true; \
	$(CONTAINER_RUNTIME) run -d --init \
		$(USER_ARGS) \
		--security-opt label=disable \
		--env HOME=/tmp \
		--env XDG_CACHE_HOME=/tmp/.cache \
		--env PYTHONDONTWRITEBYTECODE=1 \
		--env DISPLAY=$$DISPLAY \
		--env BEAN_HEADLESS=0 \
		--env BEAN_LOG_LEVEL=$(LOG_LEVEL) \
		--env BEAN_LOG_DIR=/app/logs \
		--env BEAN_SAVE \
		--env BEAN_LOAD \
		--volume /tmp/.X11-unix:/tmp/.X11-unix:ro \
		--volume $(LOG_DIR):/app/logs:Z \
		--volume $(SAVE_DIR):/app/saves:Z \
		$$auth_args \
		--name $(CONTAINER_NAME) \
		$(CONTAINER_IMAGE)
	@echo "Started $(CONTAINER_NAME) detached. Follow it with: make logs"

# Follow the detached container's output (Ctrl-C stops following only).
logs:
	@$(CONTAINER_RUNTIME) logs -f $(CONTAINER_NAME)

# Show the saved per-run log files, newest first.
logs-files:
	@ls -lht $(LOG_DIR)/*.log 2>/dev/null || echo "No log files in $(LOG_DIR)"

# List saved snapshot files, newest first.
saves:
	@ls -lht $(SAVE_DIR)/*.json 2>/dev/null || echo "No snapshots in $(SAVE_DIR)"

# Follow the newest saved log file (works after the container exits).
logs-latest:
	@latest=$$(ls -t $(LOG_DIR)/*.log 2>/dev/null | head -1); \
	if [ -z "$$latest" ]; then \
		echo "No log files in $(LOG_DIR)"; \
		exit 1; \
	fi; \
	echo "Tailing $$latest"; \
	tail -F "$$latest"

# Show the detached container's status.
status:
	@$(CONTAINER_RUNTIME) ps -a --filter name=$(CONTAINER_NAME) \
		--format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

# Stop and remove the detached container.
stop:
	@$(CONTAINER_RUNTIME) stop $(CONTAINER_NAME) >/dev/null 2>&1 || true
	@$(CONTAINER_RUNTIME) rm -f $(CONTAINER_NAME) >/dev/null 2>&1 || true
	@echo "Stopped and removed $(CONTAINER_NAME)"

# --- Cleanup ---

clean:
	rm -rf $(VENV)
	find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
	find . -type f -name "*.pyc" -delete 2>/dev/null || true
	@if [ -n "$(CONTAINER_RUNTIME)" ]; then \
		$(CONTAINER_RUNTIME) rm -f $(CONTAINER_NAME) 2>/dev/null || true; \
		$(CONTAINER_RUNTIME) rmi $(CONTAINER_IMAGE) 2>/dev/null || true; \
	fi

# --- Help ---

help:
	@echo "Bean World - Make targets"
	@echo ""
	@echo "Quick start:"
	@echo "  make run         Headless run in a container, detached (600 frames)"
	@echo ""
	@echo "Local development (run these in this order):"
	@echo "  1. make venv         Create the Python virtual environment (.venv)"
	@echo "  2. make install      Install dependencies (requirements.txt) into .venv"
	@echo "  3. make run-local    Run the simulation locally (opens the window)"
	@echo "     make run-headless Run bounded headless locally (no window)"
	@echo "  If 'make venv' fails, install the venv module:"
	@echo "       sudo apt install python3.10-venv"
	@echo ""
	@echo "Containers (podman preferred, falls back to docker), detached:"
	@echo "  make check-env         Show Python/venv/container runtime status"
	@echo "  make build             Build container image (Containerfile)"
	@echo "  make verify            Headless end-to-end run in-container (foreground)"
	@echo "  make test              Run pytest in the container (fast, no coverage)"
	@echo "  make test-cov          Run pytest in the container with full coverage report"
	@echo "  make run-container     Start headless container detached (no UI)"
	@echo "  make run-container-ui  Start UI container detached (needs X11)"
	@echo "  make logs              Follow the running container's output"
	@echo "  make logs-files        List saved per-run log files (newest first)"
	@echo "  make logs-latest       Follow the newest saved log file"
	@echo "  make saves             List saved snapshots (newest first)"
	@echo "  make status            Show the container's status"
	@echo "  make stop              Stop and remove the container"
	@echo ""
	@echo "  Logs are saved per run under $(LOG_DIR)/ (rotating, 10 MiB x 5)"
	@echo "  Override with LOG_DIR=/path make run-container"
	@echo ""
	@echo "  BEAN_HEADLESS_FRAMES=200 make run-container   Override frame count"
	@echo "  make run LOG_LEVEL=DEBUG                        Verbose logging"
	@echo "  Log levels: DEBUG, INFO (default), WARNING, ERROR"
	@echo ""
	@echo "  Snapshots are saved per run under $(SAVE_DIR)/ (JSON)"
	@echo "  make run-local BEAN_LOAD=saves/bean-....json    Resume a snapshot"
	@echo "  make run-local BEAN_SAVE=/tmp/game.json         Pin initial snapshot path"
	@echo "  Override with SAVE_DIR=/path make saves"
	@echo ""
	@echo "Maintenance:"
	@echo "  make clean   Remove venv, caches, container, image"
	@echo "  make help    Show this help"
