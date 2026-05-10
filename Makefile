SHELL := /bin/bash

PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
BASH_COMPLETION_DIR ?= $(PREFIX)/etc/bash_completion.d
ZSH_COMPLETION_DIR ?= $(PREFIX)/share/zsh/site-functions

USER_BIN_DIR ?= $(HOME)/.local/bin
USER_BASH_COMPLETION_DIR ?= $(HOME)/.local/share/bash-completion/completions
USER_ZSH_COMPLETION_DIR ?= $(HOME)/.local/share/zsh/site-functions

CLI_SRC := scripts/api2
BASH_COMP_SRC := scripts/completion/api2.bash
ZSH_COMP_SRC := scripts/completion/_api2

.PHONY: help install install-user uninstall uninstall-user

help:
	@echo "Targets:"
	@echo "  make install        Install api2 + completions to PREFIX (default: /usr/local)"
	@echo "  make uninstall      Remove api2 + completions from PREFIX"
	@echo "  make install-user   Install api2 + completions to user directories (~/.local)"
	@echo "  make uninstall-user Remove api2 + completions from user directories"
	@echo ""
	@echo "Override paths with:"
	@echo "  PREFIX=... BINDIR=... BASH_COMPLETION_DIR=... ZSH_COMPLETION_DIR=..."

install:
	install -d "$(BINDIR)" "$(BASH_COMPLETION_DIR)" "$(ZSH_COMPLETION_DIR)"
	install -m 0755 "$(CLI_SRC)" "$(BINDIR)/api2"
	install -m 0644 "$(BASH_COMP_SRC)" "$(BASH_COMPLETION_DIR)/api2"
	install -m 0644 "$(ZSH_COMP_SRC)" "$(ZSH_COMPLETION_DIR)/_api2"
	@echo "Installed:"
	@echo "  $(BINDIR)/api2"
	@echo "  $(BASH_COMPLETION_DIR)/api2"
	@echo "  $(ZSH_COMPLETION_DIR)/_api2"

uninstall:
	rm -f "$(BINDIR)/api2"
	rm -f "$(BASH_COMPLETION_DIR)/api2"
	rm -f "$(ZSH_COMPLETION_DIR)/_api2"
	@echo "Uninstalled from PREFIX paths."

install-user:
	install -d "$(USER_BIN_DIR)" "$(USER_BASH_COMPLETION_DIR)" "$(USER_ZSH_COMPLETION_DIR)"
	install -m 0755 "$(CLI_SRC)" "$(USER_BIN_DIR)/api2"
	install -m 0644 "$(BASH_COMP_SRC)" "$(USER_BASH_COMPLETION_DIR)/api2"
	install -m 0644 "$(ZSH_COMP_SRC)" "$(USER_ZSH_COMPLETION_DIR)/_api2"
	@echo "Installed (user):"
	@echo "  $(USER_BIN_DIR)/api2"
	@echo "  $(USER_BASH_COMPLETION_DIR)/api2"
	@echo "  $(USER_ZSH_COMPLETION_DIR)/_api2"
	@echo "Ensure $(USER_BIN_DIR) is in PATH."

uninstall-user:
	rm -f "$(USER_BIN_DIR)/api2"
	rm -f "$(USER_BASH_COMPLETION_DIR)/api2"
	rm -f "$(USER_ZSH_COMPLETION_DIR)/_api2"
	@echo "Uninstalled from user paths."
