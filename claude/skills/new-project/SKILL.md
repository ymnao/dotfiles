---
name: new-project
description: 個人開発を新しく始めるときに、調査 → GitHub repo 作成 → 初期ファイル → main 保護 (ruleset) → ラベル → チェック → 最初の issue 起票までを 1 本の流れで行う。`/new-project check` で「開発を始められる状態か」のチェックだけを再実行する。既存 repo への後付けには使わない
---

新しい repo を、main が保護され、Claude Code の設定と CI と最初の issue が揃った
状態まで持っていく。手順が頭の中にしかないと main の保護を設定し忘れる (issue #440)。

## 前提

- **起動場所**: 新しい repo を置く親ディレクトリ (例: `~/development`) で起動する。
  repo は cwd の下に clone する。`check` 以外で cwd が git の作業ツリーの中なら
  (`git rev-parse --is-inside-work-tree` が成功したら) 止める — 既存 repo への後付けは対象外。
  `check` は対象 repo の作業ツリーの中で起動する。repo 名のフォルダが git 未初期化で既にある
  (HANDOFF.md などだけ置いてある) ときは、そのフォルダで起動して step 2 の「既存フォルダの場合」に従う
  (どちらで起動されたかは step 1 の最初に見分ける)
- `<repo-dir>` は新しい repo の作業ツリーの**絶対パス** (`pwd` で得た親ディレクトリ + `/<name>`。
  既存フォルダでは `pwd` の値。`check` 単独では `git rev-parse --show-toplevel` の値) で、以後はリテラルで埋める。相対パスに
  しないのは、Bash tool の cwd が呼び出しをまたいで残り、途中で `cd` すると指す先がずれるため
- `gh` は 1 回の Bash 呼び出しに 1 コマンドだけ書き、`&&` / `;` / パイプ / コマンド置換 /
  リダイレクトに混ぜない。加工は `--jq`、対象 repo は `--repo <owner>/<name>` をリテラルで渡す。
  `gh` を bash スクリプトの中から呼ばない (sandbox 内で走り、GitHub に通信する呼び出しは TLS 検証で必ず失敗する。
  ローカル側のチェックを `check-ready.sh` に分けているのはこのため)
- 外に見える操作 (repo 作成・push・ruleset・ラベル・issue 起票) は、**それぞれ直前に**
  打つコマンドを示して user の承認を取る。1 つの承認を次の操作に流用しない
- 一時ファイルは system prompt が示すセッションの scratchpad ディレクトリに置き、
  リテラルのパスで書く (以下 `<scratchpad>`)。中身は Write tool で書く
- skill 内のファイル (`check-ready.sh` `ruleset.json` と他 skill の SKILL.md) は
  `$HOME/.claude/skills/<skill>/...` で参照する。skill の外の dotfiles (`scripts/` `claude/templates/`) は
  `<dotfiles>` で参照する。`<dotfiles>` は `readlink "$HOME/.claude/skills"` の出力から末尾の
  `/claude/skills` を落とした値で、以後はリテラルで埋める。`$HOME/.claude/skills/../../scripts` の形で
  `claude-init.sh` を呼ばない (`claude-init.sh` は自分の場所を `cd` で求める。bash の `cd` は `..` を
  字面で畳んだ先 (`$HOME/scripts`) が存在するとそちらへ着くので、そのディレクトリがある環境でだけ壊れる)

## Steps

引数が `check` なら step 6 だけを行って終わる。

### 1. 調査

`/grill-me` の聞き方で 1 問ずつ、毎回推奨する回答を添えて決める。コードも repo も
まだ無いので、ここで決めないことは後のステップで推測に置き換わる。

repo 名 (英小文字・数字・`-` `_` `.` だけ) を最初に決め、その場で起動場所を見分ける。cwd の末尾の
ディレクトリ名が repo 名と同じなら既存フォルダ (step 2 の「既存フォルダの場合」)、違えば親ディレクトリ。
親で、cwd の下に git 未初期化の repo 名のフォルダが既にあるなら止め、そのフォルダで起動し直すよう伝える。
step 1 の途中で repo 名を変えたら、この見分けをやり直す。

- 作るもの・使う人・最初に動かす範囲 (MVP)
- 言語とパッケージマネージャ。`<dotfiles>/claude/templates/` のどのディレクトリに当たるか
  (以下 `<claude テンプレート>`。当たらなければ step 3 で CLAUDE.md と `.claude/settings.json` を
  手で書く) と、https://github.com/github/gitignore のどの雛形を使うか (以下 `<gitignore 名>`。
  ファイル名から `.gitignore` を落としたもの。例: `Node`, `Python`)
- public / private (既定は private)、
  public なら LICENSE (推奨は MIT。private では置かない)
- 類似 OSS / サービスを WebSearch で 3 件ほど挙げ、何を真似て何を変えるかを 1 行ずつ

成果は README の下書きと、step 7 の issue 候補の材料にだけ使う。調査レポートの
ファイルは作らない。

### 2. repo 作成

承認を取ってから打つ (`--private` は public を選んだら `--public` に替える。LICENSE を付けるときは
`--license mit` を足す。キーは `gh repo license list` の 1 列目):

`gh repo create <name> --private --gitignore <gitignore 名> --clone`

- 出力された URL の `<owner>/<name>` を控える。default branch の名前 (以下 `<branch>`) は
  clone した直後の `git -C <repo-dir> branch --show-current` で控える

**既存フォルダの場合**: `--clone` を外して `gh repo create <name> --private --gitignore <gitignore 名>`
を打つ (`--source` は `--gitignore` と併用できないので使わない。2026-11-15 実測)。`<branch>` は
`gh repo view <owner>/<name> --json defaultBranchRef --jq .defaultBranchRef.name` で控える。
sandbox 内では `git init` が完走しない (`<dotfiles>/docs/sandbox-git.md`) ので、次の行は
user に fish で打ってもらう (`<url>` は出力された URL):

```fish
cd "<repo-dir>"; and git init -b <branch>; and git remote add origin <url>; and git pull origin <branch>
```

HANDOFF.md はグローバル gitignore でコミットされないので、残したい内容は step 3 で
README / CLAUDE.md / docs に、作業項目は step 7 の issue に移す

user が先に置いたファイルは、step 3 で何か書く前にここで仕分ける (step 3.6 の `add -A` で
push されるのを防ぐ。経緯: #589):

1. `git -C <repo-dir> -c core.quotePath=false status --short --untracked-files=all` を打つ。出力が空なら
   聞かずに step 3 へ進む。行があれば user に見せ、初回 commit に入れないファイル (ディレクトリごとでもよい) を
   1 回で聞く。step 3.1〜3.5 で書くファイルと同じ名前のものは除外できない (step 3 が書いた方まで外れる) ので、
   印を付けて「repo の外へ移す / そのまま入れる」を同じ質問で聞く
2. 入れないものを、`<repo-dir>/.git/info/exclude` を Read してから Edit tool で末尾に 1 行 1 パスで追記する
   (commit されず、後の `add -A` でも入らない)。gitignore の書式なので先頭に `/` を付け、ディレクトリは
   `/dir/` と書き、`*` `?` `[` `\` と末尾の空白は前に `\` を足す。status が引用符つきで出した名前は、
   引用を外した実名に当てる
3. 1 の status を打ち直し、外したパスが消えたことを確かめる。残っていたら行を直す (repo の `.gitignore` の
   `!` で始まる行に当たる名前は外せないので、user に伝えて repo の外へ移してもらう)

### 3. 初期ファイル (main への直接 push はこの 1 回だけ)

1. `<repo-dir>/.claude/settings.json` (権限) が無ければ、`<dotfiles>/claude/templates/<claude テンプレート>/.claude/settings.json`
   を Read し、Write tool で `<repo-dir>/.claude/settings.json` へ置く (既存フォルダでは起動ディレクトリの
   `.claude/settings.json` に sandbox 内の Bash から書けず、`claude-init.sh` の `cp` が exit 1 で止まる。#604)。
   あれば step 2 で user が残したものなので、テンプレートで上書きしない。その後に
   `bash <dotfiles>/scripts/claude-init.sh --dir <repo-dir> --template <claude テンプレート>` で
   CLAUDE.md をコピーし、`.gitignore` に `.claude/settings.local.json` を足す (settings の `[SKIP] Exists` と
   末尾の `[WARN] Skipped files …` は正常。自分で置いた場合だけ `diff -u` でテンプレートとの一致を見る)。
   テンプレートが無い言語なら、近いテンプレートの 2 ファイルに倣って手で書き、`.gitignore` の行も手で足す
2. CLAUDE.md のコマンド表と `.claude/settings.json` の権限を、step 1 で決めた言語・PM の
   実際のコマンドに合わせて直す。PM が書くファイルの `Edit(...)` を deny に置かない
   (理由は `<dotfiles>/claude/templates/README.md`)
3. README を step 1 の下書きで書く
4. `.github/workflows/ci.yml` を 1 本書く。中身は CLAUDE.md のコマンド表にある
   lint / test を実行するだけにし、`on:` は `push` (branches: `<branch>`) と `pull_request` の
   両方にする (step 3.7 は初回 push の run を待つ)。action の pin は `$HOME/.claude/rules/github-actions.md` を
   Read して従う (repo の外から書くので、path-scoped rule の自動ロードを当てにしない)。
   lint / test のコマンドがまだ無いなら、依存の install が通ることだけを見る job にする
5. オプトイン設定を置くかを聞く。推奨は次のとおり
   - `.claude/stop-gate.conf`: 数秒で終わる lint / test があれば、そのコマンドを 1 行で置く。
     無ければ置かない
   - `.claude/backlog.conf`: 置かない (在庫が問題になってから入れる)
6. `git -C <repo-dir> add -A` → `git -C <repo-dir> commit` (メッセージは `chore: 初期設定`) →
   `git -C <repo-dir> -c core.quotePath=false show --stat --format= HEAD` を見せて承認を取ってから
   `git -C <repo-dir> push origin HEAD`
7. CI の結果を見る: `git -C <repo-dir> rev-parse HEAD` で SHA を取り、
   `gh run list --repo <owner>/<name> --commit <SHA> --limit 1 --json databaseId --jq '.[0].databaseId'`
   で id を取る。出力が空なら run がまだ登録されていないので、少し待って打ち直す
   (`--jq` の結果が null だと gh は何も出さない)。3 回打っても空なら、ci.yml の `on:` を確かめて報告する。
   `gh run watch <id> --repo <owner>/<name> --exit-status` を単独で打つ。
   落ちたら直すのは step 4 の後 (ブランチ → PR) にして、ここでは main へ再 push しない

### 4. main 保護

承認を取ってから打つ:

`gh api repos/<owner>/<name>/rulesets -X POST --input "$HOME/.claude/skills/new-project/ruleset.json" --jq .id`

- 中身は `ruleset.json` のとおり (default branch の削除・force push の禁止と、PR 経由の
  merge の必須化。承認は 0 件で足りる)。CI の成功を merge 条件にする
  `required_status_checks` は入れない — job 名が決まる前に入れると PR が merge できなくなる
- 失敗したら (プランが private repo の ruleset に対応していない等) エラーをそのまま
  報告して先へ進む。check の main 保護の項目は NG のまま残る

### 5. ラベル

`$HOME/.claude/skills/grill-issue/SKILL.md` の step 9.1 の手順と表 (名前・色・説明) の
とおりに、`need-grill` / `agent-ready` / `agent-failed` / `agent-pr` を作る。表はここに
複製しない (夜間ランナーが読むラベルの正本は grill-issue 側)。

### 6. check

1. `check` 単独で起動したときだけ、repo の中で
   `gh repo view --json nameWithOwner,defaultBranchRef --jq '"\(.nameWithOwner) \(.defaultBranchRef.name)"'`
   を打って `<owner>/<name>` と `<branch>` を取る (通しの流れでは step 2 で控えてある)
2. main 保護: `gh api repos/<owner>/<name>/rules/branches/<branch> --jq '[.[].type] | (["deletion","non_fast_forward","pull_request"] - .) | length'`
   → `0` なら OK。それ以外は足りないルールがある (step 4 をやり直す)
3. ラベル: `gh label list --repo <owner>/<name> --limit 200 --json name --jq '[.[].name] | (["need-grill","agent-ready","agent-failed","agent-pr"] - .) | length'`
   → `0` なら OK。それ以外は step 5 をやり直す
4. ローカル: `bash "$HOME/.claude/skills/new-project/check-ready.sh" <repo-dir>`
   → exit 0 なら OK。NG 行はそのまま報告に載せる

対象の `<owner>/<name>` と、2〜4 の結果を項目ごとに OK / NG で並べて報告し、NG には直し方を
添える。`check` 単独ではここで終わる (直すのは user の指示を待つ)。通しの流れでは、step 7 は
全件に `need-grill` を付けるので、3 が NG なら step 5 をやり直してから step 7 へ進む。

### 7. 最初の issue

1. step 1 で決めた内容から issue の候補を作り、title と 1 行の要約の一覧で示して
   承認を取る。件数の上限は設けない
2. 承認された分だけ、write-issue skill の書式で本文を `<scratchpad>/new-project-issue-<k>.md` に
   Write で書き、`gh issue create --repo <owner>/<name> --title "<title>" --body-file <scratchpad>/new-project-issue-<k>.md --label need-grill`
   を 1 件ずつ打つ。`agent-ready` は付けない (着手できるかは後で `/grill-issue` が判定する)。
   title はシェルの二重引用符の中に入るので、`"` `` ` `` `$` `\` を含めない (コード名などは本文に書く)

### 8. 報告

repo の URL、check の結果 (項目ごとの OK / NG)、起票した issue の URL を報告する。step 2 で
`.git/info/exclude` に外したパスがあれば並べる (以後 `git status` に出ないため)。
