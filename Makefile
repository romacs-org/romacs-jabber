.PHONY: build test test-elixir test-elisp lint clean

ROMACS ?= $(shell command -v romacs 2>/dev/null || echo "$(HOME)/.local/state/romacs/current/bin/romacs")
ELIXIR_ENV ?=
# Extra Lisp directories, e.g. a Romacs checkout's lisp/session for `romacs-service'.
ELISP_LOAD_PATH ?=

build:
	cd daemon && MIX_ENV=prod mix deps.get && MIX_ENV=prod mix release --overwrite
	chmod +x bin/romacs-jabber-daemon

test: test-elixir test-elisp

test-elixir:
	@tmpdb="/tmp/romacs-jabber-test-$$$$.db"; \
	(cd daemon && ROMACS_JABBER_DB="$$tmpdb" mix test); \
	rc=$$?; rm -f "$$tmpdb"*; exit $$rc

test-elisp:
	$(ROMACS) --batch $(addprefix -L ,$(ELISP_LOAD_PATH)) -L lisp -L test -l ert -l test/romacs-jabber-tests.el -f ert-run-tests-batch-and-exit

clean:
	rm -rf daemon/_build lisp/*.elc test/*.elc
