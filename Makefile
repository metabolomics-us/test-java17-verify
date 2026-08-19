.PHONY: test lint dev-deps
test:
	./scripts/test-all.sh
lint:
	cd ansible && ansible-lint
dev-deps:
	pip3 install --user -r requirements-dev.txt
