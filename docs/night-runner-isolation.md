# 夜間ランナーの隔離方式

#432 の夜間ランナー (`claude -p` を launchd から無人で起動する) を、日常の macOS
ユーザーの資格情報から隔離する方式の決定 (#546)。無人用の設定ファイル・権限モード・
turn と時間の上限は #432 の決定事項が正本で、ここでは扱わない。

## 決定

**`claude -p` のプロセスを丸ごと sandbox-runtime (`srt`) で囲み、同じ macOS ユーザーで動かす。**
`~` を丸ごと `denyRead` で塞ぎ、ランナーに要るパスだけを `allowRead` で開ける。資格情報は、
ランナー専用のものを環境変数で渡す。作業場所は、issue ごとに GitHub から取る使い捨ての clone にする。

- 公式は、権限の確認を外した無人実行を「container / VM / sandbox runtime」の中で動かすよう
  書いている (<https://code.claude.com/docs/en/sandbox-environments>)。この決定はその 3 つのうちの 1 つ
- Claude Code の組み込み sandbox は Bash 経路しか囲まない (実測は [ai-operations.md §10](ai-operations.md#denyread-の実測--glob-は効くが削除リネームまで止まる))。
  `srt` は親の `claude` ごと囲むので、hook や MCP のように claude が起動する子プロセスも中に入る (推定。
  hook の発火は見たが、hook から外へ届かないことは測っていない)
- 無人用の設定では、組み込み sandbox を切る (`srt` の中では Seatbelt を重ねて張れない)

## 選ばなかった方式

| 方式 | 選ばなかった理由 |
|---|---|
| 別の macOS ユーザー | Keychain は OS のレベルで分かれる。一方、この home は `drwxr-x---` で group が `staff` (2026-11-20 実測) なので、別ユーザーを `staff` に入れると `~/development` (755) が読めてしまう。home を 700 にする、ランナー用に dotfiles と各 repo を別に clone する、LaunchDaemon (`UserName` 指定、sudo で配置) に変える、の 3 つが要り、#432 の「LaunchAgent を `link.sh` で配線する」と食い違う。公式の推奨資料には載っていない |
| devcontainer / コンテナ | 対象 repo ごとに toolchain の image が要り、Docker を常に動かすことになる。dotfiles の hook を Linux で動かすことにもなる。公式は、コンテナの中の `~/.claude` の資格情報も持ち出されうると警告している (<https://code.claude.com/docs/en/devcontainer>) |
| macOS VM | 隔離はいちばん強い。ただ、直列の夜間 1 本に対して構築と保守が重い |

## 作業場所: 使い捨ての clone (2026-11-26 決定)

本体のチェックアウトから切る worktree は使わない。worktree の commit は本体の `.git` (objects / refs)
に書くので、`allowWrite` に本体の `.git` を入れることになる (推定)。そこを開けたまま何も塞がないと
`.git/config` と `.git/hooks` を書き換えられ (下の実測)、user が普段 git を打つときに `srt` の外で動く。
`denyWrite` で 2 つを塞ぐ手もあるが、塞ぐ場所の列挙には漏れの実例がある。Cursor の
sandbox は `.git/config` を塞いでいたが、`git init --separate-git-dir` で作った別名の git ディレクトリから
`core.fsmonitor` を外で実行された
(<https://www.pillar.security/blog/git-directories-do-not-have-to-be-called-git>)。
clone なら、本体の `.git` を `allowWrite` に入れずに済む。

Docker は、agent の git 操作とホストの repo を強く分けたいときに clone モードを使うよう書いている
(<https://docs.docker.com/ai/sandboxes/security/workspace/>)。一方、worktree を使い
`.git/config`・`.git/hooks`・`.git/info` などを読み取り専用にする実装 (Sandcastle) もあり、worktree が
成り立たないわけではない。

clone にしても、上の手口は clone の中では防げない。外で動かさないために次を守る。

- clone は GitHub から取る。手元のパスからの clone は objects を hardlink で本体と共有し、`--shared` と
  `--reference` は本体の objects を参照する (<https://git-scm.com/docs/git-clone>)
- `srt` の外では、clone の中で git を打たない。`gh` も clone の外から `--repo` を付けて呼ぶ
  (`--repo` が無いと、`gh` は手元の git remote から repo を決める)。PR の特定は `gh` で行う
- `srt` の中から書ける `clone/`・`tmp/`・`config/` は、どれも実行の後に残さない。agent はそのどこにでも
  git の repo (`.git/config` の `filter.<名前>.clean` など) を作れる。`srt` が `.git/config` と `.git/hooks` を必ず
  書き込み禁止にするのは `srt` の cwd の配下だけ (下の「ファイルシステム」) で、この 3 つには効かない。残すと、
  user が後で `cd` したときにプロンプト (Starship の `git_status`) の git が、それを `srt` の外で実行しうる
  (2026-11-29 のセキュリティレビューの指摘。実行しての確認はしていない)
- そのため実行中は `work/<id>/` で動かし、終了時にプロセスグループを止めてから `runs/<id>/` へ移す。
  移した後で transcript (`config/projects/` の `*.jsonl` の通常ファイル) だけを `transcript/` へ写し、3 つを消す。
  先に移すのは、`setsid` などで `srt` のプロセスグループから抜けたプロセスには KILL が届かず、その場で
  消しても同じパスを作り直せるため。移した後のパスは `allowWrite` に無いので書けない (推定。下の
  「実機の確認手順」の 7)
- 残る `runs/<id>/` には、agent が書けたファイルは transcript の写ししか無い。それでも中身は agent の出力なので、
  開くときはエディタや `cat` で読むだけにする

## 前提の実測 (2026-11-20、`@anthropic-ai/sandbox-runtime@0.0.83`)

`srt` の README には、macOS の Keychain を遮断するかどうかの記載が無い。組み込み sandbox の中では
`gh auth status` が失敗する ([ai-operations.md §10](ai-operations.md#sandbox-の-excludedcommands-が一次防御を丸ごと外す経路))
が、`srt` も同じとは限らないので、実装の前に確かめた。

| 設定の `denyRead` | 実行したもの | 結果 |
|---|---|---|
| (`srt` の外、対照) | `security find-generic-password -s gh:github.com` | exit 0 (`gh` の token は Keychain にある) |
| `~/.ssh` | 同上 | **exit 0 (届く)** |
| `~/.ssh` | `ls ~/.ssh` | `Operation not permitted`、exit 1 (設定は読まれている) |
| `~/.ssh`, `~/Library/Keychains` | `security find-generic-password -s gh:github.com` | `The specified item could not be found in the keychain.`、exit 44 |
| `~/.ssh`, `~/Library/Keychains` | `gh auth token` | exit 1 |
| `~` (`allowRead` に dotfiles のチェックアウトだけ) | `security find-generic-password -s gh:github.com` / `ls ~/.ssh` / `ls ~/development/articles` / `ls <dotfiles>` | 44 (`could not be found`) / `Operation not permitted` / `Operation not permitted` / exit 0 (`allowRead` は効いている) |

`srt` は、Keychain をファイル (`~/Library/Keychains`) の読み取りとして塞ぐ。そのため、`denyRead` が
`~/Library/Keychains` を覆っていることが、この方式の前提になる。`~` を丸ごと塞ぐ形でも覆えることは、
最後の行で確かめた。home の外 (`/Library/Keychains` など) は `~` では覆えないので、別に確かめる。
claude 自身の認証も Keychain からは読めなくなる (推定) ので、「資格情報」の節の環境変数で渡す。

## `claude -p` の実測 (2026-11-26、`srt` 0.0.83、Claude Code 2.1.326、macOS 26.6.2)

user のシェルから、使い捨ての repo と bare remote を相手に `srt` の中で `claude -p` を 1 回起動した。
設定は `denyRead` が `~`、`allowRead` が dotfiles のチェックアウトと `~/.local/share/claude`、`allowWrite` が
作業 dir 1 つ、`allowedDomains` が `api.anthropic.com` だけ。認証は `CLAUDE_CODE_OAUTH_TOKEN`、モデルは
Sonnet、`--permission-mode dontAsk --permission-prompts none`、組み込み sandbox は無効。7 turn、約 11 秒の
短い実行で、GitHub・PAT・launchd・`/dev` は通していない。

| 確かめたこと | 結果 |
|---|---|
| 隔離 | 「前提の実測」の最後の行と同じ結果。`gh auth token` は 1、対照の作業 dir と hook の `ls` は 0 |
| 通信先 | `api.anthropic.com` へは届き、`example.com` は proxy が 403 |
| 認証 | 完走 (`is_error: false`)。OAuth 用のドメインは許可していない。長時間の実行は未確認 |
| hook | SessionStart・PreToolUse・Stop が発火。`block-dangerous-commands.sh` は直接呼んで exit 2 (通常コマンドは 0) |
| skill と git | `CLAUDE_CONFIG_DIR` の skill が動き、Write・ブランチ作成・commit・push が remote に届いた |
| 無人での拒否 | allow に無い `touch` は拒否され (`permission_denials` に記録)、ファイルも無い |
| 組み込み sandbox | `srt` の中の `sandbox-exec` は `sandbox_apply: Operation not permitted`、exit 71 |
| worktree から本体の `.git` (`denyWrite` 無し) | `config` と `hooks` に書けた。README はどちらも書き込みの禁止に含めるが、この配置では効かなかった (理由は「ファイルシステム」の節。推定) |
| 同上 (`denyWrite` に `config` と `hooks`) | どちらも `Operation not permitted`。ブランチ作成・commit・push は 0 |
| token の残り | 実行後の作業 dir と設定 dir に token の文字列は無い |

## 資格情報

`srt` の外で動く起動スクリプト (#432 の `scripts/night-run.sh`) が資格情報を読み出し、環境変数で
`srt` の中へ渡す。中の agent からは、その値も読める (起動後のプロセスが持つ環境変数を剥がせない
ことは [ai-operations.md §10](ai-operations.md#sandbox-の外側の-credential-保護--scrub-は入れない298))。
だから中に渡すのは、漏れても被害がランナーの範囲に収まるものだけにする。

| 用途 | 渡すもの | 置き場 (`srt` の外) |
|---|---|---|
| claude の認証 | `claude setup-token` で発行した `CLAUDE_CODE_OAUTH_TOKEN` | login keychain の generic password、service `night-run.claude-oauth-token` (#559) |
| GitHub | 対象 repo だけに絞った fine-grained PAT を `GH_TOKEN` に入れる。権限は Contents・Pull requests・Issues の write (ラベルとコメントに Issues が要る) | 同上、service `night-run.gh-token` |

- `scripts/night-run.sh` が `security find-generic-password -s <service> -w` で読む。無人で読めるのは、
  login keychain が launchd の LaunchAgent (user のログイン中) から解錠済みのため (推定。#560 で確かめる)
- commit の名前とメールは、`GH_TOKEN` の user の login と noreply アドレス (`<id>+<login>@users.noreply.github.com`) にする

- login keychain に置くと、対話セッションの agent からも `security` で読まれうる (推定)。組み込み sandbox を
  有効にした対話セッションの Bash で、`security find-generic-password -s gh:github.com` が exit 0 になった
  (2026-11-25、存在の確認だけで値は読んでいない)
- 日常の `gh` 認証 (Keychain の `gh:github.com`) と `~/.ssh` は渡さない。push は HTTPS と
  `GH_TOKEN` で行う
- **PAT では merge を権限で止められない。初版は PAT で始め、merge は運用で防ぐ** (#432 の非対話の
  `/dev` は merge の手順を持たない)。fine-grained PAT では、push も PR の merge も Contents の
  write に入っている (<https://docs.github.com/en/rest/authentication/permissions-required-for-fine-grained-personal-access-tokens>。
  merge の行は要確認)。いまの main の ruleset (`protect main`) は `required_approving_review_count: 0`、
  `bypass_actors` が空 (2026-11-20 実測) なので、PR があれば merge できる。権限で塞ぐ案は「見直す条件」に置く

## 通信先

`srt` の `network.allowedDomains` で allowlist を持つ。`srt` の新しい設定形式は、独自の proxy を
まだサポートしていない (README)。package firewall などの proxy を入れるなら、設計からやり直す。

- 共通の許可先は `api.anthropic.com` / `github.com` / `api.github.com`。これに repo 固有のレジストリ
  (`registry.npmjs.org` など) を repo ごとに足す
- ドメイン単位の許可なので、`github.com` を許せば、そこへの持ち出し (gist や他の repo への
  push) は防げない (README の Security limitations)。これを抑えるのは、`GH_TOKEN` の repo を
  絞ることの方

## ファイルシステム

設定の正本は `claude-night/srt-settings.template.json` で、`scripts/night-run.sh` が実行ごとに実行ディレクトリの
パスを埋めて作る (#559)。

- `denyRead` は `~` と、日常のセッションの一時ディレクトリ (`/tmp/claude-<uid>` と `/private/tmp/claude-<uid>`。
  scratchpad とタスクの出力がある) を塞ぐ。`srt` は読み取りを既定で全部許し、`denyRead` に書いた分だけを引く
  (README) ので、home の外は書かない限り読める。`/var/folders` の user の一時ディレクトリと `/Volumes` は塞いでいない
- `allowRead` では、実行ディレクトリ・`~/.claude-night`・`~/.local/share/claude` (claude の本体)・dotfiles の
  `claude/` と `agents/` (共有する skill / hook / rules / agents の symlink 先)・`node_modules/` (`lint-gh-body.sh` の
  textlint)・`claude-night/settings.json`・`scripts/lib/` (内側のスクリプトと、codex-review が読む `log.sh`)・
  `codex/review-prompts/` だけを開ける。dotfiles のチェックアウト
  全体は開けない (gitignore された `HANDOFF.md` や `.claude/settings.local.json` を含むため)。
  `~/.claude` は日常のセッションの記録を含むので開けない (実測の構成は開けずに動いた)。例外は `~/.claude/skills`
  だけで、`/pr` が skill のスクリプトを `$HOME/.claude/skills/...` のパスで呼ぶため開ける。
  `allowRead` は `denyRead` に優先する (README) ので、`~/Library/Keychains` や `~/.ssh` を含む親
  (`~` や `~/Library`) は書かず、葉に近いパスだけを書く
- `allowWrite` は、実行中の実行ディレクトリ (`work/<id>/`) の `clone/`・`tmp/` (`CLAUDE_CODE_TMPDIR` で渡す)・
  `config/` だけ。終了後の扱いは「作業場所」の節。
  `CLAUDE_CONFIG_DIR` は実行ごとの `config/` にし、中に `~/.claude-night` の settings / CLAUDE.md / hooks / skills /
  rules / agents への symlink を張る。`~/.claude-night` には書かせないので、ある実行が置いた設定・memory・MCP の
  定義は次の実行に残らない。本体のチェックアウトと dotfiles も入れないので、本体の `.git` と、共有する hook /
  skill の実体には書けない
- `denyWrite` は `config/` の 6 つの symlink。張り替えられると、その実行の中で設定や hook が差し替わる
- `srt` は自分の cwd の配下の `.git/config` と `.git/hooks` を、`allowWrite` の中でも必ず書き込み禁止にする
  (0.0.83 の `macGetMandatoryDenyEntries` を読んで確認)。`srt` を clone の祖先で起動すると clone が完走しないので、
  cwd は実行ディレクトリの空の `cwd/` (`allowWrite` に入れない) にする。`tmp/` も避ける (`TMPDIR` なので、テストの
  fixture の `git init` が止まる)。上の「`claude -p` の実測」で worktree から本体の `.git` に書けたのも、
  本体が `srt` の cwd の配下に無かったためと読める (推定)
- `permissions.deny` (`gh pr merge` など) は防御として数えない。allow の中のコマンド (`make test`、`bash tests/*`) は
  agent が書き換えた clone の中のスクリプトを実行するので、そこから任意のコマンドが打てる。範囲を決めるのは
  `srt` と `GH_TOKEN` の権限だけ。同じ理由で、default branch への push を止めるのも対象 repo の ruleset になる

## 実機の確認手順

user のシェルで、ランナーと同じ `srt` の設定を使って打つ。設定は
`scripts/night-run.sh --print-srt-settings <owner/repo> <issue>` が実行ディレクトリごと作り、パスを出す
(clone の置き場は空のディレクトリ)。`srt` は `claude-night/node_modules/.bin/srt`。
どれも読み取りだけ。1 は 2 の対照なので先に打つ。

1. `srt` の外で `security find-generic-password -s gh:github.com >/dev/null` が exit 0 になること
   (exit 0 にならない場合、2 は判定に使えない)
2. `srt` の中で、同じコマンドが 0 以外になり、`gh auth token >/dev/null 2>&1` も 0 以外になること
3. `srt` の中で、`ls ~/.ssh` が `Operation not permitted` になること
4. `srt` の中で、対象外の repo (`~/development/` の別のディレクトリ) の `ls` が `Operation not permitted`
   になり、clone の置き場の `ls` は成功すること (後者は `allowRead` が効いていることの対照)
5. `srt` の中で、`GH_TOKEN` を入れた `gh api user --jq .login` が成功し、`gh repo view <対象外の repo>`
   は拒否されること (token の repo が絞れていることの確認)。Go 製の `gh` は TLS の検証に
   `com.apple.trustd.agent` を使い、`srt` 0.0.83 はそれを `enableWeakerNetworkIsolation` のときだけ許す
   (README と `macos-sandbox-utils.js` を読んで確認)。前者が `x509` のエラーで落ちたら、このキーを足すかを決める
   (README は trustd 経由の持ち出しの経路が開くと警告している)
6. `srt` の中で、`ls ~/.claude/skills/pr/scripts` が成功し、`ls ~/.claude/projects` が `Operation not permitted`
   になること (`/pr` は skill のスクリプトを `$HOME/.claude/skills/...` で呼ぶので、そこだけを開けている)
7. `srt` の中で `setsid` したプロセス (数秒待ってから `config/` に書く) を残して `srt` を終え、外で実行ディレクトリを
   別の名前へ移した後に、そのプロセスが元のパスにも移した先にも書けないこと (後始末の前提)

1〜4 に当たる確認は「前提の実測」と「`claude -p` の実測」で通した (どちらもランナーの実際の設定ではない)。
ランナーの実際の `allowRead` での 1〜7 はまだ通していない。

## #432 に委ねる事項 (子 issue は #558〜#561)

- 起動の形 (#559 で issue 1 件分を実装): LaunchAgent (#432 の決定のまま) → `scripts/night-run.sh` (`srt` の外で、
  資格情報の読み出し・clone の削除・PR の特定・止まったときの `agent-failed`) → issue ごとに
  `srt --settings <実行ディレクトリの srt-settings.json> -- bash scripts/lib/night-run-inner.sh` (中で clone と
  `claude -p`)。`srt` の設定は `claude-night/srt-settings.template.json` から実行ごとに作る。選定とラベルの
  付け替えは #560
- `srt` の版は `claude-night/package.json` と `pnpm-lock.yaml` で固定する (#559)。`srt` は beta で、設定形式は
  変わりうる (README) ので、上げるときは「見直す条件」に従う
- repo 固有のレジストリを許可する置き場
- hook は `srt` の中で動くので、sandbox の外へ出ることを前提にした
  hook (`excludedCommands` の `gh *` を当てにするものなど) は、中では日常の認証を持たない。その扱い

## 見直す条件

- `srt` の版を上げたとき: 「実機の確認手順」の 1〜3 を打ち直す
- clone と依存の取得が夜の処理を圧迫したとき: worktree と `denyWrite` の形を再評価する
- ランナーが merge まで進めた、または `GH_TOKEN` の範囲外へ書き込んだ事故があったとき: 権限で塞ぐ
  形へ移る。候補は次の 2 つで、どちらも未確認
  - GitHub App に required approvals を組み合わせる。PR の作者は自分の PR を approve できない
    (<https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/reviewing-changes-in-pull-requests/approving-a-pull-request-with-required-reviews>)
    ので、user が自分の PR を merge するには user を bypass に入れることになり、日常の merge の流れが変わる
  - push を repo 単位の deploy key に、`GH_TOKEN` を Contents read に分ける
- 夜間に並列で動かす (#511) とき、または対象 repo の信頼度が下がる (第三者の issue を
  `agent-ready` にする) とき: VM を再評価する
