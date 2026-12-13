# claude/templates/

新規プロジェクトにコピーして使う Claude Code 用テンプレート。各ディレクトリに
`CLAUDE.md`(コマンド表+最小の注意)と `.claude/settings.json`(権限)が入っている。

- 使い方: プロジェクトルートに両ファイルをコピーし、コマンド表を実プロジェクトに合わせて編集する
- PM の安全規則(依存追加ブロック等)は CLAUDE.md には書かない。guard-pkg-install hook と package manager の global 設定が全リポジトリに効く(分担は hook のヘッダー)
- PM が書くファイル (lock・依存のディレクトリ) の `Edit(...)` は deny ではなく ask に置く。`Edit` の deny は sandbox の書き込み禁止にも入り、sandbox 内の PM が lock を書けなくなる (#604 の観測セッションで、deny 下の `uv lock` の rename が `Operation not permitted`)。ask は入らない (2026-12-14、`/sandbox` の Writes denied で対照の deny と比べて確認)。`Edit` の deny は `.env` 系だけにする
  - ask にして失う防御: Edit / Write tool が拒否から確認に下がる (ask が確認なしで通った実測は `docs/ai-operations.md` の #499 の表)。sandbox 内の Bash からは PM 以外 (sed・リダイレクト) もこれらに書ける (推定。ask の下での実際の書き込みは未測定)
- GitHub Actions の action pin の規約は `claude/rules/github-actions.md` が全リポジトリで `.github/` の workflow・action・dependabot 設定を触るときに読み込まれるため、CLAUDE.md には書かない
- 新しい言語のテンプレートは「必要が顕在化したら」追加する(先回りで作らない)
