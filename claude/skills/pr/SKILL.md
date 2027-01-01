---
name: pr
description: Create a pull request from the current branch, with risk-tiered review and a verification-evidence section. Use when the user asks to open a PR, or when /dev or /next reaches its PR step.
---

Create a pull request from the current branch based on its commit history and diff. Before creating the PR, classify the diff's risk tier and run the review depth that tier requires. The PR body must include a verification-evidence section.

## Steps

非対話の `/dev` (`dev/SKILL.md` の「非対話モード」) から呼ばれたときは、その節の「`/pr` の進め方」に従う (GitHub に触る step は行わず、題と本文をファイルに書いて終える)。この skill の中で user を待つ箇所 (step 4 の user チェックポイント、step 5 の walkthrough) と報告して停止する箇所では、待たず、起票もしないで、その節の「止め方」で終える。codex 不能時のフォールバックは止め方に入れない。

Run each `gh` command as a bare invocation and substitute prior output literally into the next call (no `VAR=$(...)` wrapping — the permission allow-list matches by command prefix and command-substitution forms break that match).

1. Resolve the default branch and gather local branch info:
   - Run `gh repo view --json defaultBranchRef --jq '.defaultBranchRef.name'` — yields the default branch (e.g. `main`)
   - If that fails (no GitHub remote), use the empty string; the script falls back to `refs/remotes/origin/HEAD`
   - Run `bash ~/.claude/skills/pr/scripts/gather-branch-info.sh <default-branch>` substituting the value literally
2. Check for an existing OPEN PR for this branch (avoids creating a duplicate):
   - Run `gh repo view --json owner --jq '.owner.login'` — yields `<owner>`
   - Run `gh pr list --state open --limit 100 --json number,url,headRefName,baseRefName,headRepositoryOwner,files,changedFiles --jq '.[] | ([.files[].path] | unique) as $p | {number, url, headRefName, baseRefName, owner: .headRepositoryOwner.login, changedFiles, listed: ($p | length), renamed: [.files[] | select(.changeType == "RENAMED") | .path], paths: $p}'` as a bare invocation (1 PR が 1 行で出る), then read the output and keep the rows whose `headRefName` equals `branch_name`, `baseRefName` equals `base_branch`, and `owner` equals `<owner>`
   - **`--limit` を省略しない**。`gh pr list` の既定は 30 件 (`gh pr list --help` の `-L, --limit int ... (default 30)`) なので、既定のままだと open PR が 30 件を超える repo で探している行が出力に入らず、**重複 PR があるのに「0 matches」と読んで作成に進む**
   - **100 は上限ではなく閾値**なので、切り詰めを検出する。**返った行数が `--limit` の値と等しければ truncated とみなし**、limit を上げて打ち直す (一致したまま「0 matches」と結論しない)。`gh` は `--limit 1000` も受け付ける
   - **`--head <branch_name>` は使わない**。**名前をコマンドに渡さず出力側で突き合わせる** (理由は dotfiles の `claude/rules/acceptance-patterns.md` の「外部由来の名前」の項)。同じ理由で `<owner>` の `--jq` 埋め込みもやめている (`gh` を bare 単独で保てる副次効果もある)
   - 0 matches → step 2a / ≥1 match → report the PR URL and stop
2a. Check file overlap with the other open PRs (step 2 の `gh pr list` の絞り込む前の全行を使う。打ち直さない):
   - Run `git -c core.quotePath=false diff --name-only --no-renames <base_branch>...HEAD` — yields this branch's changed files (`--no-renames` の理由は dotfiles の `claude/rules/shell.md` の rename の項)
   - `baseRefName` が `base_branch` と等しい行 (owner は問わない。fork からの PR も衝突する。自分の PR の行は除く) ごとに、`paths` と上の一覧の共通部分を出す
   - **`listed` が `changedFiles` より少ない行 (途中で切れている) と、`renamed` が空でない行 (rename の元パスが `paths` に出ない)** は、その PR だけ `gh pr diff <number>` を単独で打ち、`diff --git a/<元> b/<先>` の行の両方のパスで共通部分を出し直す (`<number>` は出力の数字。ブランチ名・title は使わない。`--name-only` は元パスを出さないので付けない)。取り直しが失敗した PR は 0 件と数えず、`## マージ順` に「重なり未確認: #N」と書く
   - 共通部分が全行で 0 件、かつ重なり未確認の PR が無い → step 3 へ
   - それ以外 → 止まらずに別 PR のまま進め、PR 本文の Summary の後に `## マージ順` 節を置いて次の 3 つを書く。同じブランチに積む方がよいかは完了報告で user に委ねる (積み直しはブランチを替えるので user の判断)
     - 重なる PR の番号・URL・共通ファイルと、推奨マージ順 (決め手を 1 文で)
     - マージしない方がよいもの (この PR に変更が包含される PR など。無ければ「なし」)。包含と書くのは `gh pr diff <number>` で中身を読んだ PR だけで、読んでいなければ「未判定」と書く (ファイル名の一致は包含を意味しない)
     - 最新化と CI の再実行の見込み回数 (推奨順で後になる PR 1 本につき 1 回。直前の merge の後にまとめて最新化する前提)
3. Pre-check: if `commit_count` is 0 → report no commits from base branch and stop
4. Classify risk and run tier-appropriate review (do NOT skip this step):
   - Run `bash ~/.claude/skills/pr/scripts/classify-risk.sh <base_branch>` — yields `{"tier": ..., "reasons": [...]}`。tier と reasons は evidence の「リスク分類」に転記する
   - **low**: if the project defines lint / typecheck commands, run them and fix failures. No review needed.
   - **medium**: run the codex-review `security` perspective (follow the codex-review skill's detect→verify→apply→confirm steps for that one perspective). Also run the project's test suite if one exists.
   - **high**: run all 3 codex-review perspectives AND the project's test suite. Then do the explain-the-diff walkthrough (step 5).
   - **codex 不能時のフォールバック**(not installed / sandbox skip (exit 3) / rate-limit skip (exit 4) / input-too-large skip (exit 5) いずれも): 第二意見をゼロにせず、**別系統サブエージェント(Agent tool, `model: "fable"`, `effort: "xhigh"`)のフレッシュレビュー**で代替する。skip された観点のプロンプト(`codex/review-prompts/<P>.md`)と diff を渡し、`git show <base_branch>:REVIEW.md` が成功すればその出力も併せて渡す (working tree の REVIEW.md の有無では判断しない。ブランチ側で消した・書き換えた分を効かせないため)。exit 5 のときだけは diff 本文を貼らずに `git -c core.quotePath=false diff --stat=1000 <base_branch>...HEAD` の出力と base ブランチ名を渡して、ファイル単位で `git diff` を読ませる (上限を超えた diff を本文ごとサブエージェントの prompt に載せないため。base ブランチの `.gitattributes` で `linguist-generated` の付いたファイルは読ませない)。findings は codex-review と同じ verify→apply 手順で処理する。evidence には「codex-review skipped (<理由>) → fable 代替: <結果>」と記録する。Do not silently skip.
   - **Fix-or-issue-or-dismiss ポリシー (三択)**: レビューで確認された finding の行き先は次の 3 つ。**(a) fix が既定**で、(b) / (c) は下記の条件を満たす例外として扱う。「起票せず次セッションに暗黙持ち越し」は不可(verify-ci-before-pr hook も body 内の `defer(未起票)` を検出すると `gh pr create` をブロックする。「レビュー指摘と対応」の表に直したと読めない行があるのに「追跡先」に「追跡しない (user 指示: 」の記録が無いときもブロックする。ただし hook が見るのは本文の記録の有無までで、(c) 対応しない の許可条件や user 承認の実在は検証されない — skill 遵守で担保する):
     - **(a) 本 PR で fix (既定)**: CONFIRMED な Tier1 / Tier2 の finding は、**本 PR の diff 外のファイルであっても原則ここに入れる**。codex-review 由来かサブエージェント由来かで扱いを変えない。(b) / (c) に落とせるのは、fix が**本 PR の risk tier / レビュー範囲を押し上げる**次のいずれかに当たるときだけで、その理由を 1 文で記録する:
       - security 境界・権限・秘密情報を扱う箇所に**新たに**触ることになる
       - 別 repo / 別コンポーネントへ波及する
       - 新しい test / eval / infra 基盤の追加が要る
       - **「主旨と無関係」「対象ファイルが多い」「面倒」は理由にならない** — その場合は fix する。指摘の出所と修正が同じ PR に揃っていないと、根拠だけ別の場所に散る
     - **前提: Tier3 は三択に載せない**。`/dev` step 4-0 の三層分類で Tier3 と判定した finding は、fix も起票も**記録も**しない。分類表にも出さない。三択にかけるのは Tier1 / Tier2 だけ。Tier3 に当たるかは 4-0 の定義 (除外を含む) を読んで判定する
     - **(b) issue 起票して追跡**: (a) の例外条件に当たったうえで、次の 3 つを**すべて**満たすもの。1 つでも欠けたら (c):
       1. **実害 1 文** — 「この状態だと <誰/何> が <どう> 壊れる・気付けない」
       2. **目的接続 1 文** — repo の CLAUDE.md 冒頭にある目的文 (この repo は何のために存在するか) に照らして、直すと何が良くなるか。目的文が無い repo では「利用者に届く価値」で代用する
       3. **忘れたら手遅れになる 1 文** — 起票せず忘れた場合に、次に同じ話題が浮上した時点では手遅れになっていること
       - 定型句のコピペで 2 が埋まり始めたらゲートは形骸化している。文面が issue 間でほぼ同一になっていないか自分で点検する
       - 3 で落ちるのは前提が未確定のもの・調査タスク。確定すれば別経路 (定期サーベイ / 次に踏んだとき / 次のレビュー) で再浮上するので、issue に積むと消化されない在庫として残るだけ。逆に**時限式のもの** (放置コストが時間とともに上がる / 外部の更新で前提ごと消える) は 3 を通る
       - 同一根本原因から派生する finding は 1 本の統合 issue にまとめる (body に個別 finding を列挙)
       - 背景: レビュー観点を増やすほど finding は線形に増えるが消化速度は増えない。既定を起票にすると backlog は PR を回すほど単調増加する (この repo の実測: 2026-07 は merged PR 105 / 起票 56 / close 31 で純増 +25、棚卸し直前の open 29 件のうち 26 件がレビュー由来の内向きタスクだった)
     - **(c) 対応しない**: 次のいずれかに該当するとき。曖昧な「後でやる」で (c) にするのは不可
       1. nit / スタイル好みで既存コードベースの一般許容水準内
       2. 指摘は正しいが修正コスト > 便益が明白 (使い捨てスクリプト等)
       3. codex-review verdict が CONFIRMED だが confidence が低め、または内容が false-positive 寄りと再判断された
       4. **(b) の 3 条件 (実害 / 目的接続 / 忘れたら手遅れ) のいずれかを満たさない**
       - 例外: **実際に起きた事故の再発防止**は (a) か (b)。「今回実際に踏んだ」は実害の説明として十分
   - **user チェックポイント (必須ゲート)**: (b) or (c) の候補が **1 件でもあれば**、下記の分類表を 1 turn 提示して user 承認を待つ。全 finding が (a) fix のみなら止まらない
     - 分類表フォーマット:
       ```
       | # | Finding (file:line — summary) | 行き先 | 根拠 |
       |---|---|---|---|
       | 1 | path/to/f.sh:42 — quoting 抜け | (a) fix | 主旨直結 |
       | 2 | path/to/g.sh:10 — eval 未整備 | (b) 統合 issue #N | 同根 (finding 3 と統合) |
       | 3 | path/to/i.sh:88 — eval 未整備 | (b) 統合 issue #N | 同根 (finding 2 と統合) |
       | 4 | path/to/h.sh:5 — コメント幅 | (c) 対応しない | nit / 一般許容水準内 |
       ```
     - user の応答が「OK」「進めて」等の明示承認なら分類確定 → 起票 → PR 作成へ。個別修正の指示があれば反映して再提示。この user 承認が (c) の「user 指示」記録および hook 通過書式「追跡しない (user 指示: <承認要約>)」の根拠になる
   - Draft 判定は **PR-level triage** で行う(codex-review の per-finding 分類 `REPORT-ONLY` / `UNRESOLVED` を pr の draft 判定に自動流用しない。用語の定義は `$HOME/.claude/skills/codex-review/SKILL.md` を参照)。**上から順に評価し、最初に一致した bullet を採用**する。bullet 内の処理で state が変わった場合(起票成功で URL が付いた等)は変更後の state で bullet 1 から**再評価する**。いずれの判定でも根拠と該当 finding を evidence に記録する:
     - **本 PR で fix すべき finding (a) が残っている**(未対応、または blocker として判断保留): **draft** で作成
     - **(b) 起票対象があり、追跡 issue URL が未起票**: 上記チェックポイントで user 承認済みの分類表に従い起票する。finding (または同根統合単位) ごとに一時ファイル(例: `$TMPDIR/pr-issue-body-<n>.md`)へ body を書き出し、`gh issue create --title "<title>" --body-file <path>` で起票する。**title は finding 原文の verbatim 転記ではなく agent が書き直した平文要約**とし、`"` / `` ` `` / `$` / `\` / `$()` を含めない(finding 原文由来の記号がシェル文字列に展開されると command injection になるため。原文の failure_scenario 等は body-file 側にのみ書く — body-file 経由は shell 展開を通らない)。起票完了後 (成功・失敗とも) に一時 body ファイルは `rm` で削除する (finding 内容の残留防止)。body には `finding の failure_scenario と該当 file:line 抜粋、リンク元 PR/branch` を含める(統合 issue の場合は個別 finding を箇条書きで列挙)。成功分の URL を evidence 追跡先に記載 → bullet 1 から再評価。失敗時(auth / perms / archived / repo 未指定 等)は **draft** に退避し 根拠 `step 4 pending`(起票失敗、user 対応待ち)を記録
     - **(c) 対応しない finding が 1 件以上ある**((b) 起票済 URL との混在も含む。(a) 未 fix が残っていないことは bullet 1 で判定済): **normal** で作成する。(c) の追跡先 URL 欄に「追跡しない (user 指示: <承認要約>)」と書く(`defer(未起票)` marker は使わない — hook が block するため)。根拠に `step 4 dismiss` を記録
     - **上記に該当しない**(fix 不要のみ / 追跡 URL 記載済 / 残件なし): **normal** で作成。件数の多寡を draft 判定に使わない。追跡 URL がある場合は evidence に必ず記載する
5. Explain-the-diff walkthrough (tier=high only):
   - Split the diff into meaningful units. For each unit present: what changed / why / what could break.
   - walkthrough は user の言語で書く。この skill 本文が英語なので、直後の出力が英語に引きずられる
   - Wait for the user's response. 3 分岐で処理する:
     - (a) **明示的承認**(「進めて」「OK」等、直前の walkthrough を受けた応答): normal で作成
     - (b) **明示的却下 / 修正要求**: `gh pr create` せず中止し、user と対話
     - (c) **曖昧応答 / 無応答**(「うーん」「そうか」等、interactive で直前の walkthrough を受けたが明確でない): PR を作成せず、user に明示的な yes/no を **聞き返す**
   - **walkthrough 未提示のタイミングでの入力**(非対話の `/dev` から呼ばれたときを除く — 冒頭のとおり止める。非対話 / no-tty / `/pr` 再実行など、この turn で walkthrough を提示していない): walkthrough を先に出力し、その turn では **`gh pr create` を実行しない**(次 turn の user 応答を上記 3 分岐で処理する)。
6. Generate PR title and body:
   - **Title**: under 70 characters, summarizing the changes
   - **Body**: use the repo's PR template if `pr_template` is not null, otherwise the default template below. ALWAYS append the evidence section (below) at the end of the body.
   - **Merge verdict** (evidence の「merge 判定」に書く): Run `bash ~/.claude/skills/pr/scripts/merge-gate.sh <base_branch>` — yields `{"verdict": "要確認|候補", "reasons": [...], "files": [...]}`
     - `要確認` → `要確認 — <reasons> / <files>` と書く
     - `候補` → 次のどれかに当たれば要確認に上げて、当たった条件と読むべき箇所 (finding の file:line、未実施の検証の対象) を書く。diff には現れない事実なので、この判定は script ではなくここで行う。どれにも当たらなければ `no look merge 可` と書く
       - evidence の検証に `未実施` か FAIL がある
       - `/dev` の実機確認に未確認の項目がある
       - (b) 起票 / (c) 対応しない の finding がある
       - Draft 判定が draft
       - step 2a で open PR とファイルが重なった、または重なり未確認の PR がある (読むべき箇所は本文の `## マージ順`)
     - script の exit が 0 以外 → `要確認 — merge-gate 失敗: <stderr>` と書く (判定できていないものを `no look merge 可` にしない)
7. Run `git push origin HEAD` (no-op if origin is already up to date; also syncs review-fix commits made after an early push). **ブランチ名を代入しない**。`git push origin HEAD` は "A handy way to push the current branch to the same name on the remote" (`git help push`) で `<branch_name>` 指定と等価。**`-u` は付けない**。sandbox 内の push は `fatal: failed to store: 100001` を出しながら本体は成功するので、**`fatal:` の文言で失敗と読まず**、`git ls-remote --heads origin "refs/heads/$(git branch --show-current)"` の SHA が `git rev-parse HEAD` と一致することで確かめる。代入を避ける理由と、この `"$(...)"` が代入とは別物で安全な理由は dotfiles の `claude/rules/acceptance-patterns.md` の「外部由来の名前」の項。パターン無しの全件 (`git ls-remote --heads origin`) でも安全だが、remote のブランチ数だけ行が返るので絞る。If the push is rejected as non-fast-forward (origin advanced independently), do NOT force push — report the divergence to the user and stop. `-u` を付けない理由・`refs/heads/` を付ける理由・sandbox 内の git のほかの罠 (checkout / merge / worktree) は dotfiles の `docs/sandbox-git.md`
8. Create the PR with `gh pr create`. Add `--draft` when step 4 **or** step 5 decided draft (draft-wins). **Exception**: user が PR 作成前の任意の時点(step 5 の walkthrough 応答 / それ以前 いずれも可、tier を問わない)で「step 4 の draft 判定は別 PR で追う。normal で作って」等、draft 判定を明示的に override する指示を出した場合は normal で作成し、その override 内容(受け取った user 指示の要約と受け取った step)を evidence の Draft 判定に記録する。**制約**: normal override でも hook の defer 検査は bypass されないため、未起票 finding が残ったまま normal 化するには (b) 起票または (c) dismiss (「追跡しない (user 指示: <要約>)」の記録) が前提。marker 文字列 `defer(未起票)` を残すと hook が block して deadlock になる。If `linked_issue` exists, include `Closes #<number>` in the body. ただし **tier=high で override が step 5 前に受け取られた場合**、step 5 walkthrough で新 finding が surface した際は override 継続意思を user に再確認する(walkthrough で見えた新事実に対して pre-walkthrough override が sticky にならないよう safety net)。再確認では対象 finding の識別子を添えて override を継続するかを尋ね、その turn では `gh pr create` を実行せず、user の回答を受け取ってから作成する。

## Default template (fallback)

```
## Summary
<1-3 bullet points describing the changes>

## Test plan
<Bulleted test steps>

Closes #<issue number> (only if applicable)
```

## Evidence section (append to EVERY PR body)

```
<details>
<summary>検証エビデンス</summary>

## リスク分類
tier: <tier> — <reasons を列挙>

## 実行した検証
| 種別 | コマンド | 結果 |
|---|---|---|
| テスト | `<実行したコマンド>` | <PASS/FAIL と件数> |
| Lint | `<実行したコマンド>` | <結果> |
| レビュー | codex-review <観点> | <PASS / N findings (M fixed, K report-only)> |

## レビュー指摘と対応
<codex-review の Report format 表を転記。tier=low なら「該当なし (tier=low)」。指摘ごとの表を足すときは、最後の列を対応にし、「修正済み (<コミットハッシュ>)」「(b) <issue URL>」「対応しない — <理由>」「REFUTED — <理由>」のどれかで書き始める (hook がこの列を読む)>

## 追跡先
backlog delta: 起票 <N> 件 / 本 PR で close <M> 件 / 現在 open <合計> 件
<起票 0 件でも行ごと省略しない。open 合計は `gh issue list --state open --limit 100 --json number --jq 'length'` の実測値を書く。起票が 1 件を超えたら理由 (user 承認の要約) を併記する>

<本 PR で fix しない finding ((b) 起票 / (c) 対応しない) を列挙。0 件なら「なし」とだけ書き、表は省略。Finding 列は `file:line — 短い summary(30 字以内)` の compound identifier で書く(codex-review Report format 表には file:line 列が無く、参照だけでは同定不能なため、短い summary を併記して人間可読性を確保)。URL 列は (b) なら起票済み issue URL、(c) なら「追跡しない (user 指示: <承認要約>)」を書く。normal PR で `defer(未起票)` を残すのは不可 — hook が block する。draft のみ `defer(未起票)` を許容(起票失敗 = step 4 pending の一時待避)>

| Finding (file:line — summary) | 行き先 | URL / 記録 |
|---|---|---|
| <file:line — short summary> | (b) 統合 issue / (c) 対応しない | <issue URL または `追跡しない (user 指示: …)` または `defer(未起票)`(draft 限定)> |

## Draft 判定
- 判定: <normal / draft>
- 根拠: <step 4 / step 4 pending / step 4 dismiss / step 5 / step 8 override> — <理由と該当 finding>
- override 内容: <根拠が `step 8 override` のときのみ記載、user 指示の要約と override を受けた step>

## merge 判定
<`no look merge 可` または `要確認 — <当たった条件> / <読むべき file>`> (判定時 HEAD: <`git rev-parse --short HEAD` の値>)

</details>
```

Evidence rules (strict):
- Write ONLY results of commands actually executed in this session. Before writing each row, check it against the actual tool output. If a verification step 4 requires for this tier was not run, write "未実施"; if the tier does not require it or the project has none, write "該当なし" — never leave it blank or omit the row.
- Transcribe outputs as summaries (counts, last lines), not full logs.
- PR を作った後に commit を足したら、`/pr` は step 2 で止まるので次を手で行う: step 2 の `gh pr list` を打ち直して (PR 作成時の出力を使い回さない) step 2a を新しい HEAD で回す → step 4 のこの tier の検証とレビューを新しい HEAD で回す → step 6 の merge 判定を出し直す → `gh pr edit <PR URL> --body-file <path>` で本文を差し替える。判定は user が diff を読まずに merge する根拠になるので、script だけ走らせ直して前の HEAD の検証結果を流用しない。

## Report format

Created PR: <PR URL>

| Item | Detail |
|------|--------|
| Branch | `<branch_name>` → `<base_branch>` |
| Commits | <commit_count> |
| Changed files | <files_changed> files (+<insertions> -<deletions>) |
| Risk tier | <tier> |
| 重なる open PR | <なし (base が同じ open PR N 件と照合) / PR 番号と推奨マージ順、積むか別 PR のままかの推奨を 1 文 (詳細は本文の `## マージ順`)。積む方がよければ指示を> |
| Review | <PASS / findings summary / skipped reason> |
| Draft 判定 | <normal / draft> — <step 4 / step 4 pending / step 4 dismiss / step 5 / step 8 override, 理由> |
| merge 判定 | <no look merge 可 / 要確認 — 当たった条件 / 読むべき file> |
