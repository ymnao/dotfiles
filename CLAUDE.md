# CLAUDE.md

dotfiles リポジトリ。各種開発ツールの設定ファイルを管理し、シンボリックリンクで配置する。

## 目的 (このリポジトリが存在する理由)

**毎日使う shell / エディタ / CLI 環境の摩擦を減らし、新しいマシンで同じ環境を再現できる状態を保つこと。**

skill / hook / テスト / CI は、この目的を安全に達成するための**手段**であって目的ではない。
作業の行き先を判断するときはこの 1 文に照らす（`/pr` の起票ゲートが参照する）。

目的側のタスクは**踏んだその場で issue に落とす**（事前の棚卸しでは見つからないため）。手段側と比率で管理しない（経緯は `.claude/backlog.conf` のコメント）。

リモート（クラウド）セッションでは実装を行わず、issue の起票だけ行う（hook と大半の skill が届かないため。届けるものは `claude/cloud-setup.sh`）。書き方は write-issue skill に従う (未読なら `claude/skills/write-issue/SKILL.md` を Read)。

## 構造の要点

- 各ディレクトリ（fish/, nvim/, wezterm/ 等）が1ツールの設定に対応
- `scripts/link.sh` でシンボリックリンクを作成
- `agents/AGENTS.md` → `~/.claude/CLAUDE.md` にシンボリックリンク
- `claude/settings.json` → `~/.claude/settings.json` にシンボリックリンク
- `claude/managed-settings.json` は **symlink しない**（managed/policy 設定の正本。user が `sudo cp` で `/Library/Application Support/ClaudeCode/` へ配置する。repo へ symlink すると agent の Edit tool から policy を書き換えられるため意図的に配線しない。手順は [docs/ai-operations.md](docs/ai-operations.md) §10）
- `claude/skills/` → `~/.claude/skills/` にシンボリックリンク
- `codex/skills/<name>` → `~/.agents/skills/<name>` に skill ごとのシンボリックリンク（Codex 公式の user scope。codex は旧配置 `~/.codex/skills` も読むため、そこに残る repo 向けリンクは `scripts/link.sh` が外す）
- harness 間で内容が同一のスキルは `codex/skills/<name>` → `claude/skills/<name>` の repo 内ディレクトリシンボリックリンクで drift を防止（pr / resolve は独立ファイルのまま）。SKILL.md 単体を symlink にしないのは、Codex が skill 探索でファイル symlink を捨てるため（openai/codex#15756）
- harness 共通の hook 実装は `agents/hooks/` に正本を置き、`claude/hooks/` と `codex/hooks/` からは相対 symlink で参照する（drift を構造的に防止）。codex 固有 hook（redact-secrets / notify-stop）は `codex/hooks/` に実体のまま置く。同じ理由で **Claude 固有 hook は `claude/hooks/` に実体のまま置く**（guard-sandbox-exclusions は Claude Code の `sandbox.excludedCommands` 専用で、codex には相当機構が無い）
- `claude/cloud-setup.sh` は **symlink しない**（claude.ai/code のクラウド environment の setup script から呼び、`~/.claude/skills/` へ write-issue だけを届ける）
- `claude/agents/` → `~/.claude/agents/` にシンボリックリンク（Claude Code サブエージェント定義）
- `claude/rules/` → `~/.claude/rules/` にシンボリックリンク（path-scoped rules、frontmatter の `paths` glob にマッチしたときだけ lazy load）
- `.claude/rules/` は **symlink しない**（この repo でだけロードする project rules。全 repo 共通の `claude/rules/` から dotfiles 固有の項目を分けた置き場）
- `claude/plugins/` は **symlink しない**（第三者 Claude Code プラグインの vendoring と自作 mod の置き場。`~/.claude/plugins/` は Claude Code 自身が管理するため配線せず、`claude/settings.json` の `extraKnownMarketplaces` に `~/` 始まりの path で宣言し、セッション起動時に local marketplace として登録させる。`claude plugin marketplace add` は path をそのマシンの絶対パスに書き換えるので使わない。手順は各プラグインの README）
- `claude/statusline.sh` → `~/.claude/statusline.sh` にシンボリックリンク（Claude Code の statusline スクリプト）
- `claude-night/settings.json` → `~/.claude-night/settings.json` にシンボリックリンク（macOS のみ。夜間ランナー `scripts/night-run.sh` が実行ごとの `CLAUDE_CONFIG_DIR` から symlink で参照する無人用の設定。`~/.claude-night/` の skills / hooks / agents / rules / CLAUDE.md は `~/.claude` と同じ実体を指す）。`claude-night/srt-settings.template.json` と `package.json` (srt の版の固定) は symlink しない。隔離の方式は [docs/night-runner-isolation.md](docs/night-runner-isolation.md)
- `launchd/night-run.plist` は **symlink しない**（macOS のみ。夜間ランナー `scripts/night-batch.sh` の LaunchAgent のテンプレート。`scripts/link.sh` が dotfiles・HOME・PATH の絶対パスに展開して `~/Library/LaunchAgents/local.dotfiles.night-run.plist` にコピーする。`Disabled` のまま置くので、有効化は user が `launchctl enable` で行う。テンプレートを直したら `make link` を打ち直す）
- `git/hooks/` → `~/.config/git/hooks` にシンボリックリンク（`git/config` の `[hook "..."]` から呼ぶ全 repo 共通の git hook。`core.hooksPath` は使わない）
- `starship/starship.toml` → `~/.config/starship.toml` にシンボリックリンク（Starship プロンプト設定、fish から init される）
- `pnpm/config.yaml` → `~/.config/pnpm/config.yaml` と、macOS では `~/Library/Preferences/pnpm/config.yaml` にもシンボリックリンク（公開直後の版を入れない等の供給網の設定。`npm/npmrc` は pnpm に効かないため別に置く。pnpm は `XDG_CONFIG_HOME` の有無で読む場所が切り替わり、fish だけがそれを export するので両方に張る）
- `pnpm-workspace.yaml` は **symlink しない**（この repo の root だけを pnpm の workspace にする。無いと Dependabot の `pnpm update -r` が `claude-night/` を root の lockfile に足す。#582）
- `uv/uv.toml` → `~/.config/uv/uv.toml` にシンボリックリンク（同じく供給網の設定）
- `.claude/stop-gate.conf` はリポジトリごとの Stop hook 検証ゲート設定（`claude/hooks/stop-verify-gate.sh` が参照するオプトインファイル）
- `.claude/backlog.conf` はリポジトリごとの backlog 観測設定（`/dev` と `/next` が参照するオプトインファイル。`BACKLOG_CAP` は起票ゲートの煙探知機）
- `.claude/simplify-gate.conf` は `/simplify` を呼ばないままの `gh pr create` を止める hook (`claude/hooks/require-simplify-before-pr.sh`) のオプトインファイル（存在だけを見る）
- `.claude/merge-gate.conf` はリポジトリごとの「人の確認が要る変更」の条件（`/pr` の merge 判定が base ブランチの版を読むオプトインファイル）
- `.claude/night.conf` は夜間ランナー (`scripts/night-batch.sh`) の repo ごとの設定（GitHub の default branch の版を読むオプトインファイル。無い repo は回らない。書式は `night-run/night.conf.example`）
- `REVIEW.md` はこの repo のレビューの前提（bash 3.2 / BSD・GNU 両対応など）。codex-review が base ブランチの版を全観点のプロンプトに足す。観点プロンプト（`codex/review-prompts/`）には repo 固有の前提を書かない
- `tests/` — hook・スクリプトの回帰テスト群（make test で全実行）
- `claude/templates/` — 新規プロジェクト用の CLAUDE.md テンプレート（5 種）
- `.github/scripts/` — CI 専用スクリプトの置き場（workflow から `bash <path>` で起動する。CI 依存のバージョン pin と SHA256 の正本もここ）

## よく使うコマンド

- `make install` — 初回セットアップ（Homebrew + パッケージ + シンボリックリンク）
- `make link` — シンボリックリンクのみ作成
- `make update` — パッケージ更新
- `make brewfile-drift` — 宣言されていないインストール済みパッケージ (brew / uv・cargo・pnpm の global) を検出。agent の sandbox 内では uv と cargo の一覧が取れずエラーになるので、user の shell で走らせる
- `make lint` — secretlint でシークレット漏洩チェック。agent の sandbox 内では pnpm の store lock が取れずエラーになる (2026-11-22 実測) ので、user の shell か CI の lint job で走らせる
- `make clean` — 壊れたシンボリックリンクを削除
- `make test` — 設定ファイルの検証（hook 回帰テスト含む）
- `make test-hooks` — hook 回帰テストのみ実行
- `make test-locale-matrix` — `make test` を LC_ALL=C / en_US.UTF-8 / ja_JP.UTF-8 の 3 ロケールで順次実行（issue #181、host に無いロケールは skip）
- `make lint-locale-pin` — LC_ALL pin 忘れの静的リンター（issue #192、warning-only。`make test` からも実行）
- `make gate` — Stop hook 用の高速ゲート

AI 運用の方針（モデル使い分け・移行手順・ツール追加の審査基準）は [docs/ai-operations.md](docs/ai-operations.md) を参照

## セキュリティ

- `~/.config/git/config.local` は個人情報を含むため **絶対にコミットしない**
- `.local`, `.private`, `.env` 系ファイルはすべて .gitignore 済み
- コミット前に `make lint` でチェック

## 変更時の注意

- 新ツール追加時は `scripts/link.sh` にシンボリックリンク定義を追加
- Homebrew パッケージ追加・削除時は Brewfile を**手動で編集**する（セクション・コメント・`trusted:` オプションを維持）。uv / cargo の global install も Brewfile に `uv "<name>"` / `cargo "<name>"` で宣言する。pnpm の global は置かない（宣言先が無く、`make brewfile-drift` が drift として出す）
- `make brewfile`（`brew bundle dump --force`）は手動編集の構造を全て破壊するため使わない
- 削除候補のツールの未使用判定を shell history 単独で行わない（agent の Bash 実行は history に残らない。`figlet` / `poppler` は 0 ヒットだがセッションログに実行記録がある）。設定ファイル・state の mtime・repo やエディタ設定からの参照・agent のセッションログも併せて見る
- sandbox 内の git は `error: could not lock config file` / `fatal: failed to store: 100001` を出しながら**本体は成功する**ことがある。成否はエラー文言ではなく ref の値（`git ls-remote` の SHA と手元の SHA の一致、`git branch` の出力）で確かめる。remote 追跡ブランチから `checkout -b` / `switch -c` で切ると HEAD を元のまま残し、`git init` は完走しない。init / checkout / merge / fetch / push / branch -d / worktree の前に [docs/sandbox-git.md](docs/sandbox-git.md) を読む
