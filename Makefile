# Developer entry points. `make` lists targets; CONTRIBUTING.md has the full story.
# CI runs these same targets, so a green `make test build drift itest` locally
# reproduces the main CI job.

TEST_PACKAGES := agentcore controller supervisor initializer crdgen tsgen
BUILD_PACKAGES := controller supervisor initializer crdgen tsgen

.DEFAULT_GOAL := help

.PHONY: help
help: ## List available targets
	@grep -hE '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  %-18s %s\n", $$1, $$2}'

.PHONY: test
test: ## Unit tests for every package that has them
	@set -e; for pkg in $(TEST_PACKAGES); do echo ">> dub test :$$pkg"; dub test :$$pkg; done

.PHONY: build
build: ## Build all runtime and codegen binaries
	@set -e; for pkg in $(BUILD_PACKAGES); do echo ">> dub build :$$pkg"; dub build :$$pkg; done

.PHONY: itest
itest: ## Host-level integration tests (no cluster, no docker)
	./scripts/itest-supervisor.sh
	./scripts/itest-initializer.sh
	./scripts/itest-delivery.sh

.PHONY: itest-controller
itest-controller: ## Controller integration tests (needs kind/minikube + docker)
	./scripts/itest-controller.sh

.PHONY: demo
demo: ## Local cluster + install + run an example (real with ANTHROPIC_API_KEY, else mocked)
	./scripts/demo.sh

.PHONY: itest-examples
itest-examples: ## Every examples/ manifest schema-checked and run, mocked (needs kind/minikube + docker)
	MOCK=1 EXAMPLES=all ./scripts/demo.sh

.PHONY: record-fixtures
record-fixtures: ## Re-record the claude CLI and Anthropic batch fixtures (needs ANTHROPIC_API_KEY)
	./scripts/record-cli-events.sh
	./scripts/record-batch-response.sh

.PHONY: record-fixtures-gemini
record-fixtures-gemini: ## Re-record the gemini CLI and Gemini batch fixtures (needs GEMINI_API_KEY)
	./scripts/record-cli-events.sh "" gemini
	./scripts/record-batch-response.sh "" gemini

.PHONY: record-fixtures-openai
record-fixtures-openai: ## Re-record the codex CLI and OpenAI batch fixtures (needs OPENAI_API_KEY)
	./scripts/record-cli-events.sh "" codex
	./scripts/record-batch-response.sh "" openai

.PHONY: record-fixtures-pi
record-fixtures-pi: ## Re-record the pi CLI fixtures (needs ANTHROPIC_API_KEY; the error run uses an invalid key)
	./scripts/record-cli-events.sh "" pi
	RECORD_ERROR=1 ANTHROPIC_API_KEY=invalid ./scripts/record-cli-events.sh "" pi

.PHONY: itest-batch
itest-batch: ## Live CLI-vs-batch event parity check (needs ANTHROPIC_API_KEY; VENDOR=gemini needs GEMINI_API_KEY; VENDOR=openai needs OPENAI_API_KEY)
	./scripts/itest-batch.sh

.PHONY: ctest
ctest: ## Cross-distro container tests (needs docker)
	./scripts/ctest-supervisor.sh
	./scripts/ctest-initializer.sh
	./scripts/ctest-init-portable.sh

.PHONY: regen
regen: ## Regenerate deploy/crds (and the Helm chart's copy) and the TypeScript, Go, Java, Python, Rust and C# contracts from the D model
	dub build :crdgen
	./packages/crdgen/ai-agent-crdgen write-structures deploy/crds
	cp deploy/crds/*.yaml deploy/helm/ai-agent-subsystem/crds/
	dub run :tsgen -c application -q -- emit packages/agent-contracts/src/types.generated.ts
	dub run :tsgen -c application -q -- emit-go packages/agent-contracts-go/types.generated.go
	dub run :tsgen -c application -q -- emit-java packages/agent-contracts-java/src/main/java/com/recinq/agentcontracts/types
	dub run :tsgen -c application -q -- emit-python packages/agent-contracts-python/src/agent_contracts/types_generated.py
	dub run :tsgen -c application -q -- emit-rust packages/agent-contracts-rust/src/types.rs
	dub run :tsgen -c application -q -- emit-csharp packages/agent-contracts-dotnet/src/ReCinq.AgentContracts/Types.g.cs

.PHONY: drift
drift: ## Fail if generated CRDs, contract types or the Helm chart drifted from their sources
	./scripts/check-crd-drift.sh
	./scripts/check-contracts-drift.sh
	./scripts/check-helm-drift.sh

.PHONY: contracts
contracts: ## Test and build the @re-cinq/agent-contracts npm package (100% coverage gate)
	cd packages/agent-contracts && npm ci && npm run test:coverage && npm run build

.PHONY: contracts-go
contracts-go: ## Vet, format-check and test the Go contracts module (needs Go)
	cd packages/agent-contracts-go && go vet ./... && test -z "$$(gofmt -l .)" && go test ./...

.PHONY: contracts-java
contracts-java: ## Compile, test (100% coverage gate on the client) and package the Java contracts (needs JDK 17+ and Maven)
	cd packages/agent-contracts-java && mvn -B -q verify

.PHONY: contracts-python
contracts-python: ## Test the Python contracts (100% coverage gate on the client) in a local venv (needs Python 3.10+)
	cd packages/agent-contracts-python && python3 -m venv .venv && .venv/bin/pip install -q -e '.[test]' && .venv/bin/python -m pytest -q

.PHONY: contracts-rust
contracts-rust: ## Format-check, lint and test the Rust contracts (needs cargo with rustfmt and clippy)
	cd packages/agent-contracts-rust && cargo fmt --check && cargo clippy -q --all-targets -- -D warnings && cargo test -q

.PHONY: contracts-dotnet
contracts-dotnet: ## Build and test the C# contracts (100% coverage gate on the client) (needs the .NET 10 SDK)
	cd packages/agent-contracts-dotnet && dotnet test --coverlet --coverlet-include '[ReCinq.AgentContracts]ReCinq.AgentContracts.AgentContractsClient*' --coverlet-threshold 100

.PHONY: docs
docs: ## Build the documentation site
	cd website && npm ci && npm run build

.PHONY: hooks
hooks: ## Install the git pre-push hook (runs the drift checks)
	git config core.hooksPath .githooks
	@echo "pre-push hook installed (core.hooksPath -> .githooks)"
