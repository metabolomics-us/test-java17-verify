.PHONY: test lint
test:
	./scripts/test-all.sh
lint:
	cd ansible && ansible-lint
