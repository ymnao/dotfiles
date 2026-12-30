.PHONY: help install link update clean brewfile brewfile-drift lint lint-locale-pin test test-hooks test-locale-matrix gate

# Default target
.DEFAULT_GOAL := help

help: ## Show this help message
	@echo 'Usage: make [target]'
	@echo ''
	@echo 'Available targets:'
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

install: ## Install dotfiles and dependencies
	@bash scripts/install.sh

link: ## Create symlinks for dotfiles
	@bash scripts/link.sh

update: ## Update Homebrew packages
	@# Brewfile 記載パッケージが未インストール状態でないかを先にチェックし、
	@# 乖離があれば fail-fast する (upgrade は数分かかるので順序が重要)。
	@# check は non-destructive、一方向 = Brewfile 記載 → 実インストールのみ。
	@# 逆方向 (未記載だがインストール済み) は check では検出できず、
	@# 破壊的な bundle cleanup / dump を避けるため今回はスコープ外。
	@# cleanup は Brewfile 手動編集の構造を破壊するため使わない (CLAUDE.md 参照)。
	@# --greedy は auto_updates cask の版遅延を拾うが、常時採用はせず check のみ。
	@#   claude-code@latest は auto_updates 未設定なので素の upgrade で上がる
	@#   (実測日と経緯は docs/ai-operations.md §10)。
	@# --no-upgrade: 素の check は outdated も未充足に数えるため、直すべき
	@#   upgrade があるときほど upgrade の前で止まっていた。tap が untrusted
	@#   扱いの formula も outdated 判定できず同じく止まる (issue #394)。
	@#   付けても未インストールは exit 1 で検出される (2026-10-06 に brew 7.0.8 で実測)。
	@echo "==> Brewfile 記載パッケージのインストール状態チェック"
	@brew bundle check --no-upgrade --file=Brewfile --verbose || { \
	    echo ""; \
	    echo "HINT: 上の → 行が Brewfile と食い違う項目。未インストールなら brew bundle install で導入するか Brewfile から該当行を削除する (make brewfile は使わない)。needs to be unlinked なら brew unlink <formula>"; \
	    exit 1; \
	}
	@brew update && brew upgrade && brew cleanup

clean: ## Remove broken symlinks
	@find ~ -maxdepth 1 -type l ! -exec test -e {} \; -delete
	@find ~/.config -maxdepth 1 -type l ! -exec test -e {} \; -delete 2>/dev/null || true
	@find ~/.claude-night -maxdepth 1 -type l ! -exec test -e {} \; -delete 2>/dev/null || true

brewfile: ## Regenerate Brewfile from installed packages (destructive; requires FORCE=1)
	@# brew bundle dump --force は Brewfile のセクション・コメント・trusted:
	@# オプションを全て破壊する。Brewfile は手動編集が正 (CLAUDE.md 参照)。
	@if [ "$(FORCE)" != "1" ]; then \
	    echo "ERROR: make brewfile destroys Brewfile sections/comments/trusted: options."; \
	    echo "Brewfile is maintained by hand (see CLAUDE.md). To run anyway: make brewfile FORCE=1"; \
	    exit 1; \
	fi
	@brew bundle dump --force --file=Brewfile
	@echo "Brewfile updated"

brewfile-drift: ## Detect brew packages and uv/cargo/pnpm globals installed but not declared
	@bash scripts/brewfile-drift.sh

lint: ## Run secretlint to detect leaked secrets
	@command -v pnpm >/dev/null || { echo "pnpm not installed. Run: brew install pnpm"; exit 1; }
	@# 毎回 pnpm install を実行する。node_modules の存在判定だけで省略すると、
	@# 旧 version の secretlint が node_modules に残っている環境で lockfile
	@# 更新が反映されない。lockfile 一致時はほぼ no-op で軽量。
	@pnpm install
	@# 追跡ファイルのみ走査する。未追跡のローカル秘密 (.env, secrets/,
	@# .claude/settings.local.json 等) を「コミット前チェック」の対象外に
	@# する。git add -f で誤って追跡された場合は走査対象に戻る。
	@git ls-files -z | xargs -0 pnpm exec secretlint --

test: lint-locale-pin ## Verify shell scripts (shellcheck), JSON files (jq), and hooks
	@command -v shellcheck >/dev/null || { echo "shellcheck not installed. Run: brew install shellcheck"; exit 1; }
	@command -v jq >/dev/null || { echo "jq not installed. Run: brew install jq"; exit 1; }
	@echo "==> shellcheck (warning level and above)"
	@# symlink 除外: claude/hooks と codex/hooks は agents/hooks への symlink なので実体だけ検査する。
	@# SC2088 の局所無効化は agents/hooks/.shellcheckrc に委譲 (editor/CI 直 shellcheck も継承)。
	@git ls-files '*.sh' | while read -r f; do [ -L "$$f" ] || printf '%s\n' "$$f"; done | xargs shellcheck -S warning
	@echo "==> hook stdout の JSON 誤認検査 (issue #240)"
	@# 実 repo に対する fail-closed ゲート。codex に配線した hook の stdout が
	@# { / [ で始まると本文が model に届かないため、配線前にここで弾く。
	@bash scripts/lint-hook-stdout.sh
	@echo "==> JSON validation"
	@git ls-files '*.json' | while read -r f; do \
	    jq empty "$$f" >/dev/null || { echo "FAIL: $$f"; exit 1; }; \
	done
	@echo "==> TOML validation"
	@command -v python3 >/dev/null || { echo "python3 not installed"; exit 1; }
	@# tomllib は Python 3.11+ 標準。3.10 以下だと import で ModuleNotFoundError
	@# となり意味不明な失敗になるため、明示的に version を検証する。
	@python3 -c "import sys; sys.exit(0 if sys.version_info >= (3,11) else 1)" \
	    || { echo "python3 >= 3.11 required (tomllib は 3.11+ の標準ライブラリ)"; exit 1; }
	@# starship.toml の `\$` 系 escape ミス等、Rust 側 lenient parser では
	@# 通ってしまう仕様外の TOML を CI で FAIL させる。
	@git ls-files '*.toml' | while read -r f; do \
	    python3 -c "import tomllib,sys; tomllib.load(open(sys.argv[1],'rb'))" "$$f" || { echo "FAIL: $$f"; exit 1; }; \
	done
	@bash tests/run-hook-tests.sh
	@bash tests/parse-review-output/run-parser-tests.sh
	@bash tests/classify-risk/run-classify-risk-tests.sh
	@bash tests/merge-gate/run-merge-gate-tests.sh
	@bash tests/dependabot-bulk-classifier/run-classifier-tests.sh
	@bash tests/agents-md-sync/run-agents-md-sync-check.sh
	@bash tests/statusline/run-statusline-tests.sh
	@bash tests/stop-verify-gate/run-stop-gate-tests.sh
	@bash tests/post-format/run-post-format-tests.sh
	@bash tests/hooks-glob/run-glob-determinism-tests.sh
	@bash tests/link-backup/run-link-backup-tests.sh
	@bash tests/verify-ci/run-verify-ci-tests.sh
	@bash tests/simplify-gate/run-simplify-gate-tests.sh
	@bash tests/language-reminder/run-language-reminder-tests.sh
	@bash tests/stop-language-gate/run-stop-language-gate-tests.sh
	@bash tests/lint-gh-body/run-lint-gh-body-tests.sh
	@bash tests/hooks-integrity/run-hooks-integrity-tests.sh
	@# 実 repo に対しても 1 回走らせる (warn-only)。Stop hook 経由では
	@# stop-verify-gate.sh が gate の出力を握り潰すため、警告が人の目に入る
	@# 経路として make test / make gate の手動実行を確保しておく。
	@bash agents/hooks/hooks-integrity-warn.sh
	@# 同じ理由で、codex hook の未承認 (配線済みだが一度も実行されない) 警告も
	@# make test から呼ぶ。gate 経由の出力は握り潰されるため (warn-only、exit 0)。
	@bash tests/integrity/verify-codex-hook-trust.sh
	@bash tests/integrity/run-integrity-selftest.sh
	@bash tests/integrity/verify-guard-codex-wiring.sh
	@bash tests/integrity/verify-settings-codex-domains.sh
	@bash tests/integrity/verify-settings-no-home-path.sh
	@bash tests/integrity/verify-sandbox-exclusion-guard.sh
	@bash tests/integrity/verify-sandbox-codex-enforcement.sh
	@bash tests/session-compact/run-session-compact-tests.sh
	@bash tests/fish-pnpm/run-fish-pnpm-tests.sh
	@bash tests/fish-version-managers/run-fish-version-managers-tests.sh
	@bash tests/brewfile-drift/run-brewfile-drift-tests.sh
	@bash tests/install/run-install-tests.sh
	@bash tests/link/run-link-tests.sh
	@bash tests/codex-review-skip/run-codex-skip-tests.sh
	@bash tests/branch-name-validator/run-branch-name-validator-tests.sh
	@bash tests/same-subject-hook/run-same-subject-hook-tests.sh
	@bash tests/locale-matrix/run-locale-matrix-tests.sh
	@bash tests/lint-locale-pin/run-lint-locale-pin-tests.sh
	@bash tests/lint-hook-stdout/run-lint-hook-stdout-tests.sh
	@bash tests/install-shellcheck/run-install-shellcheck-tests.sh
	@bash tests/html-brief/run-html-brief-tests.sh
	@bash tests/new-project/run-new-project-tests.sh
	@bash tests/night-run/run-night-run-tests.sh
	@bash tests/night-run/run-night-batch-tests.sh
	@bash tests/night-run/run-night-publish-tests.sh
	@bash tests/night-run/run-night-gh-token-tests.sh
	@bash tests/night-run/run-night-relay-tests.sh
	@bash tests/night-run/run-night-plist-tests.sh
	@echo "OK: all checks passed"

test-hooks: ## Run hook regression tests
	@bash tests/run-hook-tests.sh

lint-locale-pin: ## Static linter for LC_ALL pin (issue #192, warning-only)
	@bash scripts/lint-locale-pin.sh

test-locale-matrix: ## Run `make test` under LC_ALL=C / en_US.UTF-8 / ja_JP.UTF-8 (issue #181)
	@# ロケール軸再発防止 driver。詳細は tests/run-locale-matrix.sh の冒頭コメント参照。
	@# host に無いロケールは skip される。bash 版数は現在の shell の bash をそのまま使う。
	@bash tests/run-locale-matrix.sh

gate: ## Fast verification gate (used by the Stop hook; full checks = make test)
	@command -v jq >/dev/null || { echo "jq not installed. Run: brew install jq"; exit 1; }
	@bash tests/run-gate.sh
