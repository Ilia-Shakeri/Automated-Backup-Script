.PHONY: lint test

lint:
	@bash -c 'for f in backup.sh "Automated Backup Script.sh" tests/*.sh; do [ -f "$$f" ] && bash -n "$$f"; done'
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -x "Automated Backup Script.sh" tests/run_tests.sh; \
	else \
		echo "shellcheck not installed; skipping"; \
	fi

test:
	@bash tests/run_tests.sh
