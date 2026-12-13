# Makefile for managing Emacs configuration

EMACS ?= emacs
DESTDIR ?=
TARGET_DIR ?= $(DESTDIR)$(HOME)/.emacs.d

SRC_ORG         := config.org
GEN_EL          := config.el
GEN_ELC         := config.elc
INIT_EL         := init.el
KEYBINDINGS_ORG := keybindings.org
SNIPPETS_DIR    := snippets
SCRIPTS_DIR     := scripts

.PHONY: all tangle build test test-syntax test-load compile install link symlink clean uninstall sync-keys check-keys check-clashes key-clashes diff-snippets import-snippets help

# Default target: tangle config.org into config.el
all: $(GEN_EL)

# Tangle Emacs Lisp code blocks from config.org into config.el
tangle: $(GEN_EL)
build: $(GEN_EL)

$(GEN_EL): $(SRC_ORG)
	@echo "Tangling $< -> $@..."
	$(EMACS) -Q --batch --eval "(require 'org)" --eval '(org-babel-tangle-file "$<" "$@")'

# Byte-compile config.el to check for compilation warnings and errors
compile: $(GEN_ELC)

$(GEN_ELC): $(GEN_EL)
	@echo "Byte-compiling $<..."
	$(EMACS) -Q --batch \
		--eval "(defmacro defhydra (&rest _) nil)" \
		-f batch-byte-compile $<

# Run test checks on the generated .el file (syntax check)
test: test-syntax

# Fast syntax check: verifies balanced parentheses and valid Elisp reader syntax
test-syntax: $(GEN_EL)
	@echo "Checking syntax of $<..."
	@$(EMACS) -Q --batch --eval '(with-temp-buffer (insert-file-contents "$<") (condition-case err (while t (read (current-buffer))) (end-of-file (message "Syntax check PASSED: $< is well-formed Elisp."))))'

# Batch load test: initializes packages and loads config.el
test-load: $(GEN_EL)
	@echo "Testing load of $< in Emacs batch mode..."
	@$(EMACS) -Q --batch \
		--eval '(package-initialize)' \
		--eval '(load-file "$<")' \
		--eval '(message "Load test PASSED: $< loaded cleanly.")'

# Synchronize keybindings.org with keybindings and comment hints from config.org
sync-keys keybindings-sync: $(SRC_ORG)
	@echo "Synchronizing $(KEYBINDINGS_ORG) with $(SRC_ORG)..."
	@$(EMACS) -Q --batch -l scripts/sync-keybindings.el -f my/sync-keybindings-cli

# Check if keybindings.org is in sync with config.org (dry-run report)
check-keys: $(SRC_ORG)
	@$(EMACS) -Q --batch -l scripts/sync-keybindings.el -f my/sync-keybindings-cli -- --check

# Check for keybinding clashes (direct conflicts, prefix collisions, cross-scope shadowing)
check-clashes key-clashes: $(SRC_ORG)
	@$(EMACS) -Q --batch -l scripts/sync-keybindings.el -f my/sync-keybindings-cli -- --clashes

# Compare snippets between repository and ~/.emacs.d
diff-snippets:
	@if [ -d $(TARGET_DIR)/$(SNIPPETS_DIR) ] && [ ! -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		echo "Comparing $(CURDIR)/$(SNIPPETS_DIR) with $(TARGET_DIR)/$(SNIPPETS_DIR)..."; \
		diff -ru $(CURDIR)/$(SNIPPETS_DIR) $(TARGET_DIR)/$(SNIPPETS_DIR) || true; \
	elif [ -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		echo "$(TARGET_DIR)/$(SNIPPETS_DIR) is a symlink to $(CURDIR)/$(SNIPPETS_DIR). All snippets are directly shared."; \
	else \
		echo "$(TARGET_DIR)/$(SNIPPETS_DIR) does not exist."; \
	fi

# Import new or modified snippets from ~/.emacs.d back into the repository
import-snippets:
	@if [ -d $(TARGET_DIR)/$(SNIPPETS_DIR) ] && [ ! -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		echo "Importing snippets from $(TARGET_DIR)/$(SNIPPETS_DIR) -> $(CURDIR)/$(SNIPPETS_DIR)..."; \
		cp -R $(TARGET_DIR)/$(SNIPPETS_DIR)/ $(CURDIR)/$(SNIPPETS_DIR)/; \
		echo "Import complete. Run 'git status' to inspect new/modified snippets."; \
	elif [ -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		echo "$(TARGET_DIR)/$(SNIPPETS_DIR) is a symlink to this repository. All snippets are already in the repository."; \
	else \
		echo "$(TARGET_DIR)/$(SNIPPETS_DIR) does not exist."; \
	fi

# Install files to ~/.emacs.d (copies init.el, config.org, config.el, keybindings.org, snippets, and scripts)
install: $(GEN_EL) $(KEYBINDINGS_ORG)
	@echo "Installing configuration to $(TARGET_DIR)..."
	mkdir -p $(TARGET_DIR)
	@for f in $(INIT_EL) $(SRC_ORG) $(GEN_EL) $(KEYBINDINGS_ORG); do \
		if [ -L $(TARGET_DIR)/$$f ]; then rm -f $(TARGET_DIR)/$$f; fi; \
		cp -f $$f $(TARGET_DIR)/$$f; \
	done
	@if [ -f private.el ] && { [ ! -e $(TARGET_DIR)/private.el ] || [ -L $(TARGET_DIR)/private.el ]; }; then \
		rm -f $(TARGET_DIR)/private.el; \
		cp -f private.el $(TARGET_DIR)/private.el; \
		echo "Installed private.el to $(TARGET_DIR)/private.el"; \
	fi
	@if [ -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		rm -f $(TARGET_DIR)/$(SNIPPETS_DIR); \
	elif [ -d $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		if ! diff -r -q $(CURDIR)/$(SNIPPETS_DIR) $(TARGET_DIR)/$(SNIPPETS_DIR) >/dev/null 2>&1; then \
			BACKUP_DIR="$(TARGET_DIR)/.snippets.backup.$$(date +%Y%m%d_%H%M%S)"; \
			echo "Notice: Local snippets in $(TARGET_DIR)/$(SNIPPETS_DIR) differ from repository."; \
			echo "Creating safety backup at $$BACKUP_DIR..."; \
			cp -R $(TARGET_DIR)/$(SNIPPETS_DIR) "$$BACKUP_DIR"; \
			echo "Importing local snippets before install..."; \
			cp -R $(TARGET_DIR)/$(SNIPPETS_DIR)/ $(CURDIR)/$(SNIPPETS_DIR)/; \
		fi; \
	fi
	mkdir -p $(TARGET_DIR)/$(SNIPPETS_DIR)
	cp -R $(SNIPPETS_DIR)/ $(TARGET_DIR)/$(SNIPPETS_DIR)/
	@if [ -L $(TARGET_DIR)/$(SCRIPTS_DIR) ]; then \
		rm -f $(TARGET_DIR)/$(SCRIPTS_DIR); \
	fi
	mkdir -p $(TARGET_DIR)/$(SCRIPTS_DIR)
	cp -R $(SCRIPTS_DIR)/ $(TARGET_DIR)/$(SCRIPTS_DIR)/
	@echo "Installation complete."

# Symlink files to ~/.emacs.d (useful for active development in repo)
link symlink: $(GEN_EL) $(KEYBINDINGS_ORG)
	@echo "Symlinking configuration to $(TARGET_DIR)..."
	mkdir -p $(TARGET_DIR)
	ln -sf $(CURDIR)/$(INIT_EL) $(TARGET_DIR)/$(INIT_EL)
	ln -sf $(CURDIR)/$(SRC_ORG) $(TARGET_DIR)/$(SRC_ORG)
	ln -sf $(CURDIR)/$(GEN_EL) $(TARGET_DIR)/$(GEN_EL)
	ln -sf $(CURDIR)/$(KEYBINDINGS_ORG) $(TARGET_DIR)/$(KEYBINDINGS_ORG)
	@if [ -d $(TARGET_DIR)/$(SNIPPETS_DIR) ] && [ ! -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		echo "Notice: $(TARGET_DIR)/$(SNIPPETS_DIR) is a physical directory."; \
		echo "Importing local snippets into repository before symlinking..."; \
		cp -R $(TARGET_DIR)/$(SNIPPETS_DIR)/ $(CURDIR)/$(SNIPPETS_DIR)/; \
		rm -rf $(TARGET_DIR)/$(SNIPPETS_DIR); \
	fi
	ln -sfn $(CURDIR)/$(SNIPPETS_DIR) $(TARGET_DIR)/$(SNIPPETS_DIR)
	@if [ -d $(TARGET_DIR)/$(SCRIPTS_DIR) ] && [ ! -L $(TARGET_DIR)/$(SCRIPTS_DIR) ]; then \
		rm -rf $(TARGET_DIR)/$(SCRIPTS_DIR); \
	fi
	ln -sfn $(CURDIR)/$(SCRIPTS_DIR) $(TARGET_DIR)/$(SCRIPTS_DIR)
	@if [ -f $(CURDIR)/private.el ] && [ ! -e $(TARGET_DIR)/private.el ]; then \
		ln -sf $(CURDIR)/private.el $(TARGET_DIR)/private.el; \
		echo "Symlinked private.el to $(TARGET_DIR)/private.el"; \
	fi
	@echo "Symlinks created in $(TARGET_DIR)."

# Clean generated .el and .elc files
clean:
	@echo "Cleaning generated files..."
	rm -f $(GEN_EL) $(GEN_ELC) *~
	@echo "Cleaned."

# Remove installed files from target directory
uninstall:
	@echo "Uninstalling files from $(TARGET_DIR)..."
	rm -f $(TARGET_DIR)/$(INIT_EL) $(TARGET_DIR)/$(SRC_ORG) $(TARGET_DIR)/$(GEN_EL) $(TARGET_DIR)/$(KEYBINDINGS_ORG)
	@if [ -L $(TARGET_DIR)/$(SNIPPETS_DIR) ]; then \
		rm -f $(TARGET_DIR)/$(SNIPPETS_DIR); \
		echo "Removed symlinked snippets directory."; \
	fi
	@if [ -L $(TARGET_DIR)/$(SCRIPTS_DIR) ]; then \
		rm -f $(TARGET_DIR)/$(SCRIPTS_DIR); \
		echo "Removed symlinked scripts directory."; \
	fi
	@echo "Uninstallation complete (custom user data in $(TARGET_DIR) preserved)."

# Display help information
help:
	@echo "Available targets:"
	@echo "  all         - Generate $(GEN_EL) from $(SRC_ORG) (default)"
	@echo "  tangle      - Alias for all"
	@echo "  test        - Run syntax and load tests on $(GEN_EL)"
	@echo "  test-syntax - Check syntax of $(GEN_EL) (reader-level validation)"
	@echo "  test-load   - Test loading $(GEN_EL) with Emacs in batch mode"
	@echo "  compile     - Byte-compile $(GEN_EL) into $(GEN_ELC)"
	@echo "  sync-keys   - Synchronize $(KEYBINDINGS_ORG) with $(SRC_ORG)"
	@echo "  check-keys  - Dry-run check of $(KEYBINDINGS_ORG) vs $(SRC_ORG)"
	@echo "  check-clashes - Detect keybinding collisions, prefix conflicts & shadowing"
	@echo "  diff-snippets - Compare snippets between repo and $(TARGET_DIR)"
	@echo "  import-snippets - Import new/modified snippets from $(TARGET_DIR) into repo"
	@echo "  install     - Copy configuration files to $(TARGET_DIR)"
	@echo "  link        - Symlink configuration files to $(TARGET_DIR)"
	@echo "  clean       - Remove generated $(GEN_EL) and $(GEN_ELC) files"
	@echo "  uninstall   - Remove installed/linked configuration files"
