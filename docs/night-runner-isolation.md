# 夜間ランナーの隔離方式

#432 の夜間ランナー (`claude -p` を launchd から無人で起動する) を、日常の macOS
ユーザーの資格情報から隔離する方式の決定 (#546)。無人用の設定ファイル・権限モード・
turn と時間の上限は #432 の決定事項が正本で、ここでは扱わない。

## 決定

**`claude -p` のプロセスを丸ごと sandbox-runtime (`srt`) で囲み、同じ macOS ユーザーで動かす。**
`~` を丸ごと `denyRead` で塞ぎ、ランナーに要るパスだけを `allowRead` で開ける。**`srt` の中には秘密を
1 つも渡さない**: Claude の認証は外の中継がヘッダーだけを差し替え、GitHub への書き込みは外のスクリプトが
公開前の照合を通してから行う (「資格情報」)。作業場所は使い捨ての clone にする。issue ごとに外が GitHub から
default branch を取って bundle にし、中はその bundle から clone する (#575)。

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

- clone の元は、外が GitHub から取った default branch にする。手元のチェックアウトからは作らない。手元のパスからの
  clone は objects を hardlink で本体と共有し、`--shared` と `--reference` は本体の objects を参照する
  (<https://git-scm.com/docs/git-clone>)
- 外は `srt` を起動する前に、App の token で default branch だけを `--no-tags` で一時の bare repo (`pre/base.git`) に取る。`git fsck` を通し、
  `HEAD` と `refs/heads/<default>` だけの bundle (`base.bundle`。実行ディレクトリの直下にあり、中から読める) にする。
  `HEAD` を入れないと、bundle からの clone は checkout されない (git 2.56.1 で実測)。中に GitHub の token を渡さずに
  private な repo を扱うためで、`srt` の通信先にも GitHub を入れない (「通信先」。中から実際に届かないことは
  「実機の確認手順」の 5 で確かめる。まだ通していない)
- 照合の base にはこのとき取ったものを使う (中で使った base と照合の base をそろえる。GitHub から取り直さない)。
  `pre/` は `srt` を起動する前に消し、取った commit の SHA だけをランナーのシェル変数に控える。`srt` の後で `publish.git` を
  新しく作って (既にあれば止める) `base.bundle` を取り込み、SHA が控えと一致しなければ、書き換えられたとして何も公開しない。実行ディレクトリの直下は実行中
  中から読め、書けないことは Seatbelt の規則だけが守る (「実機の確認手順」の 9) ので、朝に push する repo をそこに置かない
- submodule と Git LFS を使う repo は扱わない。中身が bundle に入らず、中から取りに行けないため。default branch の
  直下の `.gitmodules`、gitlink (mode 160000)、どの階層でも `filter=lfs` を含む `.gitattributes` のどれかがあるか、
  `git fsck` で弾かれる object があれば、`srt` を起動せずに止めた理由を登録して exit 2 にする。
  毎晩同じ理由で落ちるので、`night-batch` がその夜を打ち切る exit 1 にはしない。取得そのものの失敗は exit 1 のまま
- `srt` の外では、clone の中で git を打たない。中は作った commit を `git bundle` にして結果の置き場 (`out/`) に書き、
  外はそれを自分で作った bare repo (`publish.git`、global と system の git 設定を読まない) に取り込んでから push する。
  `gh` も clone の外から `--repo` を付けて呼ぶ (`--repo` が無いと、`gh` は手元の git remote から repo を決める)
- `srt` の中から書ける `clone/`・`tmp/`・`config/`・`out/` は、どれも実行の後に残さない。agent はそのどこにでも
  git の repo (`.git/config` の `filter.<名前>.clean` など) を作れる。`srt` が `.git/config` と `.git/hooks` を必ず
  書き込み禁止にするのは `srt` の cwd の配下だけ (下の「ファイルシステム」) で、この 4 つには効かない。残すと、
  user が後で `cd` したときにプロンプト (Starship の `git_status`) の git が、それを `srt` の外で実行しうる
  (2026-11-29 のセキュリティレビューの指摘。実行しての確認はしていない)
- そのため実行中は `work/<id>/` で動かし、終了時にプロセスグループを止めてから `runs/<id>/` へ移す。
  移した後で transcript (`config/projects/` の `*.jsonl` の通常ファイル) を `transcript/` へ、`out/` の決まった名前の
  通常ファイルを `result/` へ写し、4 つを消す。
  先に移すのは、`setsid` などで `srt` のプロセスグループから抜けたプロセスには KILL が届かず、その場で
  消しても同じパスを作り直せるため。移した後のパスは `allowWrite` に無いので書けない (推定。下の
  「実機の確認手順」の 7)
- 中の agent は、消す対象に macOS の `uchg` フラグや削除を拒む ACL を付けられる (2026-12-11 に `srt` の中で実測)。
  `rm -rf` で消せないものが残ったら、`runs/<id>/` を `chmod 000` にして、中に `cd` できないようにする
  (`runs/<id>/` は `allowWrite` に無いので、agent は属性を付けられない)。stderr (夜間の実行なら 1 晩のログ) に
  出る。`night-run.sh` では公開の処理が済んでから掛ける。それより前に KILL されると開いたまま残り、次の
  `night-batch.sh` の後始末が消すか `chmod 000` にする。
  transcript や結果を見るために `chmod 700` で戻すときは、そこへ `cd` せずにパスを指定して読む
- 残る `runs/<id>/` には、agent が書けたファイルは transcript と結果の写ししか無い。それでも中身は agent の出力なので、
  開くときはエディタや `cat` で読むだけにする

## 前提の実測 (2026-11-20、`@anthropic-ai/sandbox-runtime@0.0.83`)

`srt` の README には、macOS の Keychain を遮断するかどうかの記載が無い。組み込み sandbox の中では
`gh auth status` が失敗する ([ai-operations.md §10](ai-operations.md#sandbox-の-excludedcommands-が一次防御を丸ごと外す経路))
が、`srt` も同じとは限らないので、実装の前に確かめた (2026-11-20 時点の動機。組み込み sandbox での
失敗は、2026-12-13 の実測では Keychain の読み取りではなく TLS 検証で起きていた (推定の範囲は §10))。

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
claude 自身の認証も Keychain からは読めなくなる (推定) ので、「資格情報」の節の中継で認証する。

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

## 許可の照合 (2026-12-02、#568 での試運転 7 回と実測)

夜間は `dontAsk` なので、allow に当たらないツール呼び出しは確認なしで拒否される (`permission_denials` に残る)。
試運転は 1〜4 回目と 6 回目が `/dev` の途中で止まり、5 回とも照合の外れが止まった原因に含まれていた (1 回目は
`cd` や `git -C` を付けた形の拒否と、`make gate` の改ざん検知の 2 つ)。

- **`$HOME` などの変数や `$(...)` を含む Bash は、allow と同じ文字列でも当たらない**。user のシェルで `claude -p`
  (haiku、`dontAsk`、組み込み sandbox は無効) に打たせて測った。allow に入れた `bash "$HOME/nr-a.sh" x` は拒否、
  `bash ~/nr-c.sh x` と `bash /tmp/nr-b.sh x` は通り、allow に入れない対照の `bash /tmp/nr-d.sh x` は拒否、
  `bash /tmp/nr-e.sh "$(echo y)"` (allow は `bash /tmp/nr-e.sh:*`) は拒否。`echo` は allow が無くても通ったので、
  対照には使えない。このため skill のスクリプトは `bash ~/.claude/skills/...` の形で呼び、allow もその形で書く。
  `/issue` step 8・9 の `"$(cat …)"` は夜間には通らないので、`/dev` の非対話モードに渡し方を書いた
- **Read の allow は、要求したパスと symlink の先の両方に当たったときだけ効く** (公式の permissions の「Symlinks」)。
  `config/skills` などの先は dotfiles の中にあるので、ランナーが実行ごとに dotfiles の `claude/` と `agents/` の
  Read を許す設定を作り、`claude -p --settings` で足す。場所がマシンごとに違うので、`claude-night/settings.json`
  には書けない
- **clone の `.claude/settings.json` の allow は使われない**。`-p` では trust していないフォルダの project の
  allow を読まず、stderr に `this workspace has not been trusted` と出る (公式の permissions の
  「Project allow rules and workspace trust」)。夜間に要るもの (`make gate` など) は `claude-night/settings.json` に置く
- 書き換えも外れる。2 回目の試運転では、agent が skill のスクリプトを clone や `config/` のパスに書き換えて打ち、
  拒否された。`CONDITIONS.md` に「書かれた形のまま打つ」と書いている
- skill の手順の `<scratchpad>` は、`claude -p` の system prompt に出ない (6 回目の agent の出力による)。agent が
  `work/<id>/scratch/` を自分で作って Write し、拒否された。`CONDITIONS.md` に scratchpad (Edit を許した `tmp/`) を書いている
- 許可とは別に、agent は小さい変更で `/simplify` と `/pr` を自分の判断で省いた (5 回目)。`/dev` の非対話モードに
  「省かないもの」を書いている

7 回目 (2026-12-02) は、`/issue` → commit → tier の判定 (low) → `/simplify` (サブエージェント 4 つ) → `/pr` →
外での照合・push・PR の作成まで通った (#570)。ほかに通ったのは、止まったときのコメントと `agent-failed`・後始末・
`usage.tsv`。codex-review は tier=low なので回っておらず、夜間ではまだ通していない。

## 資格情報

**`srt` の中には秘密を 1 つも渡さない** (2026-11-29 決定)。中の agent は prompt injection や誤りで、読めたものを
commit・PR 本文・コメントに書きうる。dotfiles は public なので、書いたものはそのまま公開される。起動後の
プロセスが持つ環境変数は剥がせない ([ai-operations.md §10](ai-operations.md#sandbox-の外側の-credential-保護--scrub-は入れない298)) ので、
「渡して読ませない」ではなく「渡さない」にする。初版 (#559 の途中まで) は token を環境変数で渡していた。

| 用途 | 中に渡すもの | 外の置き場と使い方 |
|---|---|---|
| claude の認証 | 実行ごとの偽の token (`CLAUDE_CODE_OAUTH_TOKEN`) と、中継の URL (`ANTHROPIC_BASE_URL=http://127.0.0.1:<port>`) | `claude setup-token` で発行した token。login keychain の service `night-run.claude-oauth-token`。中継 (`scripts/lib/night-run-relay.mjs`) が stdin で受け取る |
| GitHub | 何も渡さない。外が取った default branch の bundle だけを渡す (#575) | 読み取り専用の GitHub App (#567)。秘密鍵を base64 にした 1 行を login keychain の service `night-run.github-app-key` に、Client ID を `~/.config/night-run/github-app-client-id` に置く。`scripts/lib/night-run-gh-token.mjs` が repo ごとに installation token (Contents・Pull requests・Issues の read、寿命 1 時間) を発行し、外の `gh` に 1 コマンドずつ前置きで渡す。default branch の取得では、git に `credential.helper=!gh auth git-credential` を指定し、token を `GH_TOKEN` で前置きする (argv・URL・設定ファイルに書かない。前置きが無いと helper は user の keyring の token を返す。2026-12-15 実測、gh 2.107.0)。対象にする repo には、private かどうかを問わず App をインストールしておく (発行は repo ごとで、入っていない repo では失敗する) |

### 夜は GitHub に書き込まない

夜のランナーは、書き込める資格情報を持たない (#567、2026-12-12 決定)。push・PR の作成・issue へのコメントとラベルは、
朝に user が `night-publish` (fish の関数。中身は `scripts/night-publish.sh`) で、結果を 1 件ずつ確かめてから
user の `gh` で行う。

| 持ち物 | 置き場 | 盗まれたらできること |
|---|---|---|
| 夜の App の token | ランナーのシェル変数だけ (`srt` の中には渡さない) | 処理中の repo 1 つを 1 時間読める |
| App の秘密鍵 | login keychain (`night-run.github-app-key`) | App を入れた repo を読める。権限は App の設定で決まり、鍵では広げられない (推定) |
| user の `gh` の token | keyring (`gh:github.com`)。使うのは朝の `night-publish` だけ | push・PR・workflow の変更まで。夜のランナーとは別に扱う |

- 2026-12-12 に、この App の token で読み取り (repo・issues・pulls・`.claude/night.conf`) が 200 を返し、
  `git push`・issue へのコメント・ラベルの付与が拒否されることを実機で確かめた (コメントとラベルは 403。push は
  失敗したことだけを見ており、拒否の理由は見ていない)。回数の上限は 5000 回/時だった
- 選んだ理由: GitHub は長く動かす自動化に PAT ではなく App を勧め (<https://docs.github.com/en/apps/creating-github-apps/about-creating-github-apps/deciding-when-to-build-a-github-app>)、
  token を持たない形は匿名の上限 (IP ごとに 60 回/時。<https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api>) に当たる。
  書き込める App と ruleset で merge だけを止める形は、鍵が盗まれると push と PR の作成ができる
- 夜の結果は `~/.local/state/night-run/pending/<owner>__<repo>-<issue>/` に置く。PR の候補 (`kind` が `pr`) は
  run の id・default branch・変えたファイルを持ち、照合済みの `publish.git`・`scan/title.txt`・`pr-body.md` は
  実行ディレクトリ (`runs/<id>/`) に残す。止めた理由 (`kind` が `failed`) は `comment.md` を持つ
- 処理中の印は `~/.local/state/night-run/wip/` に置く (以前は `agent-wip` ラベル)。pending のある issue は、朝に
  公開か破棄をするまで次の夜に拾わない。pending の PR の候補は、open PR の上限と変えたファイルの重なりの判定に数える
- `night-publish` は `y` で公開して pending から消し、`n` で残し、`d` で消す (issue は `agent-ready` のままなので、
  次の夜にまた拾う)。`y` が途中で失敗したら pending に残し、打ち直すと続きから行う (PR は GitHub に既にあれば
  作り直さず、書いたコメントは pending の中の印で覚えて二重に書かない)。夜に作られた文字列 (題・本文・理由・ファイル名) は issue の文面から誘導されて書かれたものと
  して扱い、コマンドの文字列に埋め込まずファイルか 1 つの引数で渡し、端末には制御文字を落として出す
- `.github/` が push の直前に取り直した default branch と違う PR の候補は、`y` でも push しない (agent が変えたものと、
  古い base から持ち込んだものの両方を止める。ファイル名ではなく git の pathspec で比べる)。push した時点で agent が書いた workflow が Actions で動き、
  YAML の `permissions:` で既定の read (2026-12-12 の `gh api repos/ymnao/dotfiles/actions/permissions/workflow`) を
  超えて書き込みの token を受け取れるため (推定)
- merge は user が PR を読んでから行う。`claude/hooks/` などは `~/.claude` に symlink で配線されるので、merge して
  pull した変更は user の権限で動く。夜を読み取り専用にしても、この関門は残る

- 中継は `srt` の外で動き、`Authorization` が偽の token のリクエストだけを、ヘッダーを本物に差し替えて
  `api.anthropic.com` へ送る。通すのは POST の `/v1/messages` と `/v1/messages/count_tokens` だけ。
  gateway でサブスクリプションの認証を通すには `Authorization` と `anthropic-beta` を転送すればよい
  (<https://code.claude.com/docs/en/llm-gateway>)
- `srt` の `credentials` の `mask` (中に偽の値を置き、proxy が本物に戻す) は使わない。0.0.83 は送信の本文の中の
  偽の値も本物に差し替える (`dist/sandbox/body-substitution.d.ts` の「Streaming sentinel→real substitution for
  forwarded HTTP request bodies」)。GitHub の token を mask すると、偽の値を PR 本文に書くだけで本物が公開される。
  Claude の token でも、偽の値が会話に入った次の API 呼び出しで本物がモデルの文脈に入る。CLI の設定には、
  本文の差し替えを止める項目が無い (`sandbox-config.d.ts`)
- bundle は、取り込む前に bundle であること (`git bundle verify`) を、push の前に default branch と履歴がつながること
  (`git merge-base`) を確かめる。`git fetch` は bundle でないファイル (`gitdir: <path>` の 1 行) も repo として読み、
  手元の別の repo の履歴を取り込むため (2026-11-29 のレビューで再現)。tag は取り込まない (`--no-tags`)。
  取り込みには `transfer.fsckObjects` を付ける。`.gitmodules` が symlink の commit は、`git bundle verify` も
  fsck なしの fetch も通り、fsck を付けた fetch だけが止めた (git 2.56.1 で実測)
- PR の候補にするのは、claude が終了コード 0 と `subtype: success` で終わった回だけ。上限・異常終了・結果を写せなかった回・
  `srt` の中から書けたものを消しきれなかった回 (実行ディレクトリごと開けなくするので、朝に読めない) は候補にしない
- 公開するブランチは `night/<issue>-<UTC 時刻>`。AGENTS.md のブランチ名の型の例外で、ランナーが作ったと分かるようにする。
  `night-publish` が run の id から作る
- agent は `gh` を打たないので、PR の作成と本文に掛かる hook (`require-simplify-before-pr`・`verify-ci-before-pr`・
  `lint-gh-body`) は夜間の PR に掛からない。`/simplify` とレビューを回したかは PR の evidence を user が merge の前に
  読んで確かめ、CI は PR の上で見る
- 外のスクリプトは token をシェル変数にだけ置き、export しない。`srt` は `env -i` で、許可した変数だけで起動する
  (呼び出し元の shell の設定が export した値を持ち込まない)
- 公開の前に、外が中の結果を照合する。push する commit・tree・blob の生の中身 (`git cat-file --batch`)、
  `git log -p`、PR の題と本文、止めた理由のコメントを、本物の token 2 つと完全一致で比べ (バイト単位で比べるため
  `LC_ALL=C`。UTF-8 では不正なバイトを含む行で一致しない)、テキストは secretlint にも掛ける。secretlint は型で
  見つかる他の秘密のためで、Claude の OAuth token の型 (`sk-ant-oat01-`) は 13.1.0 の preset に無い。commit の中身は
  blob ごとの生のファイルにして掛ける (`git log -p` の形では行頭の `+` のせいで複数行の private key が当たらない。
  2026-11-30 に使い捨ての鍵で確認)。secretlint の無効化の指示文 (`secretlint-` に `disable` などが続くもの) を含むものは
  当たりにする (preset の filter-comments は記法を問わずそこから先を照合しない)。どれかに当たるか、照合そのものが
  失敗したら PR の候補にせず、止めた理由だけを pending に登録する (朝に `night-publish` がコメントして `agent-failed` を付ける)。
  dotfiles では GitHub の push protection も有効 (2026-11-29 に `gh api` の `secret_scanning_push_protection` で確認)
- `scripts/night-run.sh` が `security find-generic-password -s <service> -w` で読む。無人で読めるのは、
  login keychain が launchd の LaunchAgent (user のログイン中) から解錠済みのため (推定。#560 で確かめる)
- commit の名前とメールは、App の bot の login と noreply アドレス (`<id>+<slug>[bot]@users.noreply.github.com`) にする。
  agent が書いた commit を user のものと見分けるため
- login keychain の項目は、対話セッションの sandbox 内の Bash から値まで読める。`security find-generic-password
  -s gh:github.com -w` (値は `/dev/null` へ) は exit 0 (2026-12-12)。日常の `gh` の token も同じ条件で、この露出は受け入れている。
  #588 で `denyRead` に `~/Library/Keychains` を入れると上のコマンドは exit 44 になったが、#593 で戻した。理由は 2 つある:
  - 入れると github.com の credential helper (`gh auth git-credential`) も Keychain を読めず、sandbox 内の
    `git push --dry-run` と private repo への `git ls-remote` が exit 128 になる (2026-12-12〜13。戻した後の push は exit 0、2026-12-13)
  - 入れても、`excludedCommands` で sandbox の外で動く `gh` は token を読める (推定。値が出るので `gh auth token` は実行していない)
    ([ai-operations.md §10](ai-operations.md#sandbox-の-excludedcommands-が一次防御を丸ごと外す経路))
- 夜のランナーは、日常の `gh` 認証 (Keychain の `gh:github.com`) と `~/.ssh` を使わない。朝の `night-publish` は
  user の `gh` で push する (`credential.helper=!gh auth git-credential`)
- 以前は書き込みのできる fine-grained PAT (`night-run.gh-token`) を夜通し持っており、PAT では merge を権限で
  止められなかった。#567 で読み取り専用の App に替え、夜の書き込みをやめた

## 通信先

`srt` の `network.allowedDomains` で allowlist を持つ。`srt` の新しい設定形式は、独自の proxy を
まだサポートしていない (README)。package firewall などの proxy を入れるなら、設計からやり直す。

- 共通の許可先は、中継 (`127.0.0.1:<port>`。IP の literal なので `srt` の名前解決の検査を通る) だけ。
  `api.anthropic.com` も `github.com` も許さない (clone の元は外が作った bundle。#575)。これに repo 固有の
  レジストリ (`registry.npmjs.org` など) を repo ごとに足す
- `srt` は中に `NO_PROXY=localhost,127.0.0.1,...` を渡し、Seatbelt は `srt` の proxy 以外の localhost への接続を
  許さない (0.0.83 の `sandbox-utils.js` と `macos-sandbox-utils.js` を読んで確認)。そのままでは claude が中継へ
  直接つなごうとして届かないので、内側のスクリプトが claude にだけ空の `NO_PROXY` を渡し、proxy を通させる
- `github.com` を外したことを、中から外への持ち出しを防ぐ保証とはみなさない。残る経路は次の 3 つ:
  - 中継を通る Anthropic API。会話の本文として送れる
  - repo ごとに許可したレジストリ。ドメイン単位の許可なので、そのドメインへの送信そのものは防げない (README の
    Security limitations)
  - domain fronting。許可したドメインの CDN を経由して、別の宛先に届く形 (推定。試していない)
- 中は GitHub の token を持たないので、github.com を許していたときも、認証の要る書き込みはできなかった

## ファイルシステム

設定の正本は `claude-night/srt-settings.template.json` で、`scripts/night-run.sh` が実行ごとに実行ディレクトリの
パスを埋めて作る (#559)。

- `denyRead` は `~` と、日常のセッションの一時ディレクトリ (`/tmp/claude-<uid>` と `/private/tmp/claude-<uid>`。
  scratchpad とタスクの出力がある) を塞ぐ。`srt` は読み取りを既定で全部許し、`denyRead` に書いた分だけを引く
  (README) ので、home の外は書かない限り読める。home の外では、user の一時ディレクトリとキャッシュの親
  (`getconf DARWIN_USER_DIR` の親。`/private/var/folders/<..>/<..>`) と `/Volumes` も塞ぐ。他のアプリの一時ファイルに
  秘密がありうるため (推測)。中の `TMPDIR` は実行ディレクトリの `tmp/` にしている
- dotfiles の `claude/skills/synced/` (gitignore 済み。claude.ai のアカウントから同期した skill) も塞ぐ。`allowRead` の
  `claude/` の中だが、より細かい `denyRead` は効く (README)。public にする前提の内容ではない
- claude の本体は Homebrew の cask (`/opt/homebrew/Caskroom/claude-code@latest/`) で home の外にあり、`denyRead` に
  当たらないので `allowRead` に書かない。2026-12-13 に、`--print-srt-settings` の設定の `srt` の中で Caskroom の
  `claude --version` が 2.1.346 を返した。native installer の `~/.local/share/claude` は #590 で消し、開けるのもやめた
- `allowRead` では、実行ディレクトリ・`~/.claude-night`・dotfiles の
  `claude/` と `agents/` (共有する skill / hook / rules / agents の symlink 先)・`node_modules/` (`lint-gh-body.sh` の
  textlint。中では `gh` を打たないので hook からは使わない。外すかは試運転で決める)・`claude-night/settings.json`・`scripts/lib/` (内側のスクリプトと、codex-review が読む `log.sh`)・
  `codex/review-prompts/`・`git/hooks/` (同じ題の commit を止める hook。中の git の設定から絶対パスで呼ぶ。#598) だけを開ける。dotfiles のチェックアウト
  全体は開けない (gitignore された `HANDOFF.md` や `.claude/settings.local.json` を含むため)。
  `~/.claude` は日常のセッションの記録を含むので開けない (実測の構成は開けずに動いた)。例外は `~/.claude/skills`
  だけで、`/pr` が skill のスクリプトを `$HOME/.claude/skills/...` のパスで呼ぶため開ける。
  `allowRead` は `denyRead` に優先する (README) ので、`~/Library/Keychains` や `~/.ssh` を含む親
  (`~` や `~/Library`) は書かず、葉に近いパスだけを書く
- `allowWrite` は、実行中の実行ディレクトリ (`work/<id>/`) の `clone/`・`tmp/` (`CLAUDE_CODE_TMPDIR` で渡す)・
  `config/`・`out/` (結果の置き場) だけ。終了後の扱いは「作業場所」の節。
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
  `srt` と、中に秘密が無いことだけ

## LaunchAgent (#560)

`make link` が `launchd/night-run.plist` を展開して `~/Library/LaunchAgents/local.dotfiles.night-run.plist` に
コピーする (macOS のみ)。展開するのは dotfiles の場所・HOME・PATH で、PATH は `make link` を打ったシェルの PATH を
順序のまま写したもの (絶対パスだけ、重複を除き、`/usr/bin:/bin:/usr/sbin:/sbin` が無ければ足す)。`jq` `gh` `git`
`node` `claude` がその PATH で見つからなければ `make link` が stderr に出す。PATH は `srt` の中の agent にも渡る
(`night-run.sh` の `env -i`)。`man launchd.plist` に `~` や `$HOME` を展開する記述が無いので絶対パスに展開する。
brew services と同じく symlink ではなくコピーにして、repo のテンプレートの編集が `make link` を打つまで無人の実行に
効かないようにする。

- 毎日 1:00 に `scripts/night-batch.sh` を `caffeinate -i` で包んで起動する (走っている間はアイドルスリープしない。
  蓋を閉じたときのスリープは止めない)。スリープ中に逃した回は起床時に 1 回だけ起動し、起動が時間帯 (既定 1〜6 時)
  の外なら何もしない。時間帯は issue に着手する前と repo を移るときにしか見ないので、5 時台に起床すると、着手した
  1 件は朝まで走りうる (上限は `NIGHT_ISSUE_TIMEOUT_MIN`)。毎晩 1:00 に起こすなら `pmset repeat` で起床を予約する
  (`man pmset`。sudo が要り、予約できる繰り返しの起床は 1 つだけ。未実施)
- `ProcessType` は指定していないので、launchd は CPU と I/O を軽く絞る (`man launchd.plist`)。試運転 (user のシェル)
  には無かった制限で、1 件の所要時間への影響は測っていない
- 起動するのは dotfiles の作業ツリーのその時点のファイルなので、夜にチェックアウトしているブランチの版が走る
- 翌朝はまず `~/.local/state/night-run/launchd.log` を見る。launchd が `night-batch.sh` の stdout と stderr をここへ
  書くので、判定の行 (`latest.log` と同じもの) に加えて、Keychain の読み出しなど `die` で止まった理由と `gh` のエラーの
  詳細もここにしか残らない (ローテートしない)。`night-run.sh` の出力は `latest.log` にだけ入る。
  その後で `night-publish` を打ち、夜の結果を 1 件ずつ公開する (「夜は GitHub に書き込まない」)
  (時間帯の外とロック中の回は `latest.log` を張り替えない)
- テンプレート・PATH・dotfiles の場所を変えたら `make link` を打ち直し、読み込み済みなら `bootout` してから
  `bootstrap` し直す

有効化は user が fish で行う。plist は `Disabled` のまま置くので、`make link` だけでは動かない。

```fish
launchctl enable gui/(id -u)/local.dotfiles.night-run
launchctl bootstrap gui/(id -u) ~/Library/LaunchAgents/local.dotfiles.night-run.plist
```

昼に `launchctl kickstart gui/(id -u)/local.dotfiles.night-run` を打ち、`launchd.log` の末尾に「時間帯 (1〜6 時) の外
なので何もしない」が出れば、launchd からの起動と、`jq` が PATH で見つかるところまでは通っている。Keychain・
App の token の発行・`gh` は時間帯の中でしか通らないので、`~/.config/night-run/repos` に `agent-ready` の issue が無い repo だけを書いた晩の
`launchd.log` で確かめる。止めるときは `launchctl bootout gui/(id -u)/local.dotfiles.night-run` の後に
`launchctl disable gui/(id -u)/local.dotfiles.night-run` する。

## 週間枠 (#561)

**API キーは持たせず、サブスクの週間枠だけで動かす** (2026-12-17、user 判断)。「資格情報」の表は変わらない。
#432 の「`--max-budget-usd` を持たない」もそのまま (サブスクだけで動かす前提が続くため)。

- 上限: 週間枠で夜に使ってよい使用率 = 1 − R × (リセットまでの残り / 7 日)。R は日中用に残す割合で既定 0.5。
  リセットが近づくほど上限が 1 に近づくので、リセット直前の夜は余りを使い切る。設定は `~/.config/night-run/budget`
  (書式は `night-run/budget.example`。アカウントごとの値なので、repo ごとの `night.conf` には置かない)。判定は
  `scripts/lib/night-budget.sh`
- 着手の前: `night-run.sh` が中継の `--probe` で最小の `/v1/messages` を 1 回送り、応答のヘッダーから使用率と
  リセット時刻を読む。使用率に 1 件の見込み (既定 5%) を足して上限に届けば、GitHub にも `srt` にも触らずに exit 4 で
  止める。`night-batch.sh` は印を消して夜を終える (枠は repo をまたいで共有)。pending には登録しない (issue の問題では
  ないので、`agent-failed` を付けずに次の夜にまた拾う)。読めないとき (probe の失敗・ヘッダーが無い・リセット時刻が
  過ぎている) も何もせずに止めるが、exit 1 にする。token の失効やヘッダー名の違いは毎晩続く故障なので、
  `night-batch.sh` が「起動できなかった」として `launchd.log` に出し、上限で止まった夜と見分けられるようにする
- 実行中: 中継が応答ごとに最新の値を書き、`night-run.sh` が 30 秒ごとに見張る。上限に届いたら `srt` を止め、何も
  公開せずに exit 4 (`srt` が先に自分で終わっていれば、止めずにその結果を採る)。応答にヘッダーが無かった回は前の値が残る (中継の `relay.log` に `no-limits` と出る)。
  CLI の `rate_limit_event` は 1 回の実行で 1 回しか出ない (#568 の 7 回の `stream.jsonl`。assistant の
  13〜45 回のメッセージに対して 1 回) ので、実行中の消費はこれでは追えない
- 値の置き場は `~/.local/state/night-run/limits/<run の id>.json`。実行ディレクトリに置くと `srt` の中から読め、
  「実機の確認手順」の 9 が未確認のうちは hard link で書き換えられる疑いが残るため、`allowRead` の外に置く。
  `denyRead` の下のファイルにも `ln` できないかは測っていない (手順 9 に含める)
- 1 件の見込みの根拠: #568 の試運転 (Claude Code 2.1.326、README の 2 行の置換、12〜38 turn) で、続けて走らせた回の
  使用率は 16:40 → 16:54 で 0.03 → 0.04、07:11 → 07:32 で 0.07 → 0.07 (値は 0.01 刻み)。実際の issue はこれより
  大きい (推測) ので、既定の 5% は余裕を見た値で、夜の結果 (`usage.tsv` と `limits/`) を見て直す
- 使用率の元: `usage.tsv` の `rate_limits` の列も、中継が最後に書いた値にする。それまでは CLI の `rate_limit_event` の
  `rate_limit_info` の直下を読んでおり、値は `unifiedWindows.seven_day.{utilization,resetsAt}` にある (2.1.326 で確認) ので
  常に `seven_day=?` だった。中継が読むヘッダーは `anthropic-ratelimit-unified-7d-reset` (2.1.348 の本体に同じ文字列がある) と
  `anthropic-ratelimit-unified-7d-utilization` (本体には `…-grace-7d-utilization` しか無く、名前は推定)。名前が違えば
  probe が読めずに毎晩止まる (動かさない側に倒れる) ので、運用の前に「実機の確認手順」の 10 で確かめる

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
5. `srt` の中で、`ls "$(getconf DARWIN_USER_TEMP_DIR)"` と `ls /Volumes` と dotfiles の `ls claude/skills/synced` が
   `Operation not permitted` になり、`git ls-remote https://github.com/<owner/repo>` と
   `curl -sS https://api.github.com` が proxy に拒否されること
6. `srt` の中で、`ls ~/.claude/skills/pr/scripts` が成功し、`ls ~/.claude/projects` が `Operation not permitted`
   になること (`/pr` は skill のスクリプトを `~/.claude/skills/...` で呼ぶので、そこだけを開けている)
7. `srt` の中で `setsid` したプロセス (数秒待ってから `config/` に書く) を残して `srt` を終え、外で実行ディレクトリを
   別の名前へ移した後に、そのプロセスが元のパスにも移した先にも書けないこと (後始末の前提)
8. 中継を起動し、`srt` の中の claude に偽の token と中継の URL だけを渡して `claude -p` が完走すること。そのとき
   中の `printenv` と `ps -Eww -ax` の出力に本物の token が無いこと (「資格情報」の前提)。試運転では、中の claude が
   結果の置き場 (`work/<id>/out/`) に Write できること (`claude-night/settings.json` の `Edit` の許可)
9. `srt` の中で、実行ディレクトリの直下の書けないファイル (`srt-settings.json`) へ `clone/` から `ln` するか、
   できた hard link へ追記するかのどちらかが `Operation not permitted` になること。対照として、`clone/` の中のファイルへの
   hard link には追記できること。追記できた場合は、`base.bundle` は SHA の照合で止まるが、`allowRead` にある
   実行ディレクトリの外 (`{DOTFILES}/claude` など) も同じ手で書けるとみて扱う。あわせて、`denyRead` の下の
   `~/.local/state/night-run/limits/` のファイルへの `ln` も `Operation not permitted` になること (「週間枠」の値の置き場)
10. (`srt` の外で、dotfiles のチェックアウトから) `security find-generic-password -s night-run.claude-oauth-token -w | node scripts/lib/night-run-relay.mjs --probe /tmp/night-probe.json`
    が exit 0 になり、`/tmp/night-probe.json` に 0〜1 の `utilization` と unix 秒の `reset` の JSON が 1 行あること。
    `reset` は `/usage` のリセット時刻と、`utilization` は `/usage` の週間の割合と合うこと (「週間枠」の前提)。
    試運転の後に、その回の `relay.log` に `no-limits` が無いこと (応答ごとにヘッダーが付く前提)

1〜4 に当たる確認は「前提の実測」と「`claude -p` の実測」で通した (どちらもランナーの実際の設定ではない)。
ランナーの実際の `allowRead` での 1〜9 はまだ通していない。

## #432 に委ねる事項 (子 issue は #558〜#561)

- 起動の形 (#559 で issue 1 件分、#560 で 1 晩分を実装): LaunchAgent (#432 の決定のまま) → `scripts/night-batch.sh`
  (時間帯の判定・ロック・残った `work/` と処理中の印の後始末・repo ごとの App の token の発行と `.claude/night.conf` を
  default branch から読む・選定・処理中の印の置き外し。対象 repo は `~/.config/night-run/repos` に `owner/repo` で書く。#432 の
  「1 行 1 パス」から変えたのは、clone を GitHub から取るのでチェックアウトが要らず、conf を作業中のブランチの状態に
  左右させないため) → issue ごとに `scripts/night-run.sh` (`srt` の外で、
  資格情報の読み出し・issue の取得・default branch の取得と検査と bundle の作成・中継の起動・後始末・公開前の照合・
  PR の候補か止めた理由の pending への登録)
  → 朝に user が `night-publish` で push・PR の作成・コメントとラベル (#567) → issue ごとに `srt --settings <実行ディレクトリの srt-settings.json> -- bash scripts/lib/night-run-inner.sh`
  (中で bundle からの clone・`claude -p`・`git bundle`)。`srt` の設定は `claude-night/srt-settings.template.json` から実行ごとに作る。
  LaunchAgent の plist と配線は「LaunchAgent (#560)」
- `srt` の版は `claude-night/package.json` と `pnpm-lock.yaml` で固定する (#559)。`srt` は beta で、設定形式は
  変わりうる (README) ので、上げるときは「見直す条件」に従う
- repo 固有のレジストリを許可する置き場
- issue の本文と題の作者の権限。外はコメントだけを書き込み権限で絞り、本文はそのまま渡す。第三者の issue は
  `agent-ready` が付いた後も作者が本文を編集できるので、選定で作者の権限を見る (#560 で `night-batch.sh` に実装。
  加えて grill のブロックの指紋を `/grill-issue` のコメントと照合する)。権限は `author_association` で見るので、
  organization の repo では読み取りだけのメンバーも `MEMBER` になり区別できない。`night-batch.sh` は個人アカウントの
  repo だけを回る。`night-run.sh` を organization の repo に手で使うときは、コメントの絞り込みも同じ理由で効かない
- `/private/tmp` の直下には、同じ user の他のディレクトリ (`cc-daemon-<uid>` など) があり、`denyRead` に入っていない。
  `/tmp` を丸ごと塞げるかは、中の道具が使う一時ファイルの置き場と合わせて決める
- hook は `srt` の中で動くので、sandbox の外へ出ることを前提にした
  hook (`excludedCommands` の `gh *` を当てにするものなど) は、中では認証を持たない。その扱い

## 見直す条件

- `srt` の版を上げたとき: 「実機の確認手順」の 1〜3 と 5・7・8・9 を打ち直す (8 は `NO_PROXY` と Seatbelt の localhost の
  規則に乗っている)
- macOS を上げたとき: 同じく 1〜9 を打ち直す (`sandbox-exec` は非推奨のまま動いている)
- clone と依存の取得が夜の処理を圧迫したとき: worktree と `denyWrite` の形を再評価する
- 夜に GitHub へ書き込む必要が出たとき (朝の `night-publish` が手間になったときなど): 書き込める ID を夜に持たせる前に、
  「夜は GitHub に書き込まない」の表 (盗まれたらできること) を作り直し、merge を ruleset で止める形と合わせて決める
- user の `gh` の token が対話セッションの agent から読める件を塞いだとき: `night-publish` が使う資格情報も見直す
- 夜間に並列で動かす (#511) とき、または対象 repo の信頼度が下がる (第三者の issue を
  `agent-ready` にする) とき: VM を再評価する
