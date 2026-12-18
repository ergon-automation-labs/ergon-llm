SCRIPTS_DIRECTORY ?= $(abspath $(CURDIR)/../scripts)

.PHONY: test-handlers test-stores test-nats test-integration test-full setup help deps run test dialyzer coverage check format clean release publish-release setup-hooks setup-db reset-db logs logs-tail logs-errors push-and-publish sync-release-version


##@ Setup commands
setup: init deps setup-hooks setup-db ## Set up project (deps.get + install git hooks + setup database)
	@echo "✓ Setup complete!"
	@echo ""
	@echo "Next steps:"
	@echo "  1. Configure .env with your database settings (if needed)"
	@echo "  2. Run: make test"
	@echo "  3. Start developing!"
	@echo ""

setup-db: ## Create and migrate test database (required for testing)
	@echo "Setting up test database..."
	@MIX_ENV=test $(MIX) ecto.create || true
	@MIX_ENV=test $(MIX) ecto.migrate
	@echo "✓ Test database created and migrations applied"

reset-db: ## Drop and recreate test database (useful for troubleshooting)
	@echo "⚠️  Resetting test database (dropping and recreating)..."
	@MIX_ENV=test $(MIX) ecto.drop || true
	@MIX_ENV=test $(MIX) ecto.create
	@MIX_ENV=test $(MIX) ecto.migrate
	@echo "✓ Test database reset complete"

init:
	@if [ ! -d .git ]; then git init; echo "Git initialized."; else echo "Git already initialized."; fi

_compile-impl:
	@LOG_FILE="/tmp/compile-llm-$$(date +%s).log"; \
	echo "Compiling llm and logging to $$LOG_FILE..."; \
	set -o pipefail; \
	$(MIX) compile 2>&1 | tee "$$LOG_FILE"; \
	rc=$$?; \
	echo "✓ Compilation log: $$LOG_FILE"; \
	exit $$rc

deps:
	$(MIX) deps.get

##@ Development commands
run: ## Start LLM service (NATS consumer)
	$(MIX) run --no-halt

test: ## Run all tests
	@BOT_NAME=llm; \
	LOG_FILE="/tmp/test-$${BOT_NAME}-$$(date +%s).log"; \
	echo "Running tests and logging to $$LOG_FILE..."; \
	set -o pipefail; \
	$(MIX) test 2>&1 | tee "$$LOG_FILE"; \
	rc=$$?; \
	echo "✓ Test log: $$LOG_FILE"; \
	exit $$rc

test-handlers:
	MIX_ENV=test $(MIX) test --only handlers --trace

test-stores:
	MIX_ENV=test $(MIX) test --only stores --trace

test-nats:
	MIX_ENV=test $(MIX) test --only nats --trace

test-integration:
	$(MIX) test --include integration --trace

test-full:
	$(MIX) test --include integration --include nats_live --trace

dialyzer: deps ## Run static analysis
	$(MIX) dialyzer

coverage: ## Run tests with coverage
	$(MIX) coveralls

check: test credo ## Run all checks (test, credo, dialyzer)
	@echo "All checks passed!"

format: ## Format Elixir code
	$(MIX) format

clean: ## Clean build artifacts
	$(MIX) clean
	rm -rf _build cover
	rm -rf llm_proxy-*.tar.gz

##@ Release commands
release: check ## Build OTP release (runs test first; same gate as pre-push)
	@echo "==============================================="
	@echo "Building OTP release"
	@echo "==============================================="
	rm -rf _build/prod/rel/llm_proxy _build/prod/rel/llm_bot
	MIX_ENV=prod $(MIX) release llm_proxy
	@echo ""
	@echo "✓ Release built successfully"
	@echo "Location: _build/prod/rel/llm_proxy/"
	@echo ""

test-release-smoke:
	@echo "==============================================="
	@echo "Running release smoke test"
	@echo "==============================================="
	@RELEASE_NAME=llm_proxy NATS_SERVERS=nats://localhost:4224 \
		bash $(SCRIPTS_DIRECTORY)/test_release_smoke.sh

# Detect if branch touches responder, NATS consumer, or bridge envelope code.
# Used as a gate in publish-release to require integration tests.
HAS_RESPONDER_CHANGES := $(shell git diff --name-only origin/main 2>/dev/null | grep -qE 'lib/.*/(responders|nats|consumers)/|lib/.*/bridge.*\.ex|lib/.*/event.*\.ex' && echo 1 || echo 0)

sync-release-version:
	@VERSION=$$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' mix.exs | head -n 1); \
	if [ -z "$$VERSION" ]; then \
		echo "❌ Failed to resolve version from mix.exs"; exit 1; \
	fi; \
	TIMESTAMP=$$(date -u +"%Y-%m-%dT%H:%M:%SZ"); \
	echo "$$VERSION" > .release-published; \
	echo "✅ Synced release version: v$$VERSION ($$TIMESTAMP)"

publish-release: ## Build, package, and publish to GitHub
	@BOT_NAME=llm; LOG_FILE="/tmp/publish-release-$${BOT_NAME}-$$(date +%s).log"; { \
	set -e; \
	set -o pipefail; \
	VERSION=$$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' mix.exs | head -n 1); \
	if [ -z "$$VERSION" ]; then \
		echo "Failed to resolve version from mix.exs"; \
		exit 1; \
	fi; \
	TARBALL=llm_proxy-$$VERSION.tar.gz; \
	echo "Version: $$VERSION"; \
	echo ""; \
	if [ -f "$$TARBALL" ]; then \
		echo "✓ Tarball already exists locally: $$TARBALL (skipping rebuild)"; \
	else \
		echo "📦 Building release (tarball not found locally)..."; \
		if [ "$(HAS_RESPONDER_CHANGES)" = "1" ] && [ "$(SKIP_INTEGRATION_GATE)" != "1" ]; then \
			echo "🔒 Responder/NATS/bridge changes detected. Integration tests required before publish."; \
			$(MAKE) test-integration || { echo "❌ Integration tests failed. Publish blocked."; exit 1; }; \
			echo "✅ Integration tests passed."; \
		else \
			[ "$(HAS_RESPONDER_CHANGES)" = "1" ] && echo "⚠️  Skipping integration gate (SKIP_INTEGRATION_GATE=1)" || true; \
		fi; \
		$(MAKE) release || { echo "❌ Release build failed. Publish blocked."; exit 1; }; \
		$(MAKE) test-release-smoke || { echo "❌ Smoke test failed. Publish blocked."; exit 1; }; \
		echo "Creating release tarball..."; \
		rm -f "$$TARBALL"; \
		tar -czf "$$TARBALL" -C _build/prod/rel llm_proxy/; \
		echo "✓ Tarball created: $$TARBALL"; \
	fi; \
	echo "Verifying $$TARBALL before upload (an asset that cannot start is worse than no release)..."; \
	tar -tzf "$$TARBALL" >/dev/null 2>&1 || { echo "❌ $$TARBALL is not a readable tarball. Publish blocked."; exit 1; }; \
	tar -tzf "$$TARBALL" | grep -qx 'llm_proxy/bin/llm_proxy' || { echo "❌ $$TARBALL has no llm_proxy/bin/llm_proxy. Publish blocked."; exit 1; }; \
	echo "✓ Tarball verified ($$(du -h "$$TARBALL" | cut -f1))"; \
	echo ""; \
	echo "Creating GitHub release v$$VERSION..."; \
	if gh release view "v$$VERSION" >/dev/null 2>&1; then \
		gh release upload "v$$VERSION" "$$TARBALL" --clobber; \
	else \
		gh release create "v$$VERSION" "$$TARBALL" \
			--title "Release v$$VERSION" \
			--notes "LLM Bot Elixir release v$$VERSION" \
			--draft=false; \
	fi; \
	echo "✓ Release published to GitHub"; \
	echo "Asserting the published asset exists (a gh rc is not proof)..."; \
	gh release view "v$$VERSION" --json assets -q '.assets[].name' | grep -qx "$$TARBALL" || { echo "❌ No published asset $$TARBALL on v$$VERSION - publish FAILED."; exit 1; }; \
	echo "✓ Verified on GitHub: v$$VERSION / $$TARBALL"; \
	$(MAKE) sync-release-version; \
	echo ""; \
	echo "Publishing deploy.release.requested to the deploy pipeline (prod bus)..."; \
	BOT_NAME=$$(basename $$(pwd) | sed 's/bot_army_//'); \
	REPO_SLUG=$$(git config --get remote.origin.url | sed 's/.*\///; s/\.git$$//'); \
	TARGET_NODE=$${TARGET:-air}; \
	REQUEST_ID="publish-release-$$(date +%s)-$$RANDOM"; \
	DEPLOY_SUBJECT="deploy.release.requested.$${TARGET_NODE}"; \
	ENVELOPE=$$(jq -n \
		--arg eid "$$(uuidgen | tr 'A-Z' 'a-z')" \
		--arg ts "$$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		--arg node "$$(hostname -s)" \
		--arg payload "$$(jq -n --arg bot "$$BOT_NAME" --arg repo "$$REPO_SLUG" --arg version "$$VERSION" --arg tag "v$$VERSION" --arg target "$$TARGET_NODE" --arg request_id "$$REQUEST_ID" '{bot: $$bot, repo: $$repo, version: $$version, tag: $$tag, release_tag: $$tag, target: $$target, request_id: $$request_id}')" \
		'{event_id: $$eid, event: "deploy.release.requested", schema_version: "1.0", timestamp: $$ts, source: "publish_release", source_node: $$node, triggered_by: "user", payload: ($$payload | fromjson)}'); \
	NATS_PUBLISH_SCRIPT=""; \
	for candidate in "$(abspath $(CURDIR)/../bot_army_infra/salt/common/files/nats_publish.sh)" "$(abspath $(CURDIR)/../../bot_army_infra/salt/common/files/nats_publish.sh)"; do \
		[ -f "$$candidate" ] && { NATS_PUBLISH_SCRIPT="$$candidate"; break; }; \
	done; \
	if [ -f "$$NATS_PUBLISH_SCRIPT" ] && NATS_ENV=production bash "$$NATS_PUBLISH_SCRIPT" "$$DEPLOY_SUBJECT" "$$ENVELOPE"; then \
		echo "✓ Deploy event published (subject $$DEPLOY_SUBJECT, job $$REQUEST_ID — pipeline validates the envelope)"; \
	else \
		[ -f "$$NATS_PUBLISH_SCRIPT" ] || echo "    (nats_publish.sh not found — expected next to the bot_army_infra checkout)"; \
		echo "⚠️  Deploy event NOT published (subject $$DEPLOY_SUBJECT, job $$REQUEST_ID)"; \
		echo "    The release is on GitHub, but nothing was asked to deploy it. Deploy it directly:"; \
		echo "    make -C ../bot_army_infra deploy-bot-direct BOT=llm TARGET=$$TARGET_NODE"; \
	fi; \
	echo ""; \
	echo "✓ Publish-release log: $$LOG_FILE"; \
	} 2>&1 | tee "$$LOG_FILE"

##@ Normal workflow
push-and-publish: git-push publish-release ## Push then publish release asset
##@ Logging commands (server /var/log/bot_army/llm_proxy.log)
logs: ## Last 100 lines with grc colors
	@echo "Last 100 lines of llm_proxy logs:"
	@echo "=================================="
	@tail -100 /var/log/bot_army/llm_proxy.log 2>/dev/null | grc --config=conf.bot_army_elixir cat || echo "Log file not found at /var/log/bot_army/llm_proxy.log (brew install grc; make -C .. install-grc)"

logs-tail: ## Tail with grc (brew install grc; make -C .. install-grc)
	@$(SCRIPTS_DIRECTORY)/tail_bot_log.sh

logs-errors: ## Recent errors/warnings with grc
	@echo "Error and warning lines from llm_proxy logs:"
	@echo "============================================="
	@grep -E '\[error\]|\[warning\]' /var/log/bot_army/llm_proxy.log 2>/dev/null | tail -50 | grc --config=conf.bot_army_elixir cat || echo "No errors found or log file not accessible"

# Test pre-push hook workflow - v0.5.6









# Shared targets (push, credo, pre-push-cleanup, bump-version, git-push).
# Defined once in bot_army_infra so they cannot drift per repo.
BOT_ARMY_COMMON_MK := $(abspath $(CURDIR)/../bot_army_infra/make/common.mk)
ifeq ($(wildcard $(BOT_ARMY_COMMON_MK)),)
$(warning bot_army_infra not found at $(BOT_ARMY_COMMON_MK) - shared targets unavailable)
else
include $(BOT_ARMY_COMMON_MK)
endif
HELP_TITLE := BotArmyLlm - LLM Bot
