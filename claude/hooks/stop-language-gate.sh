#!/usr/bin/env bash
#
# Stop hook (Claude Code 専用): ターン末の報告が英語主体なら止めて書き直させる (#611)
#
# - language-reminder.sh の念押しが毎ターン出ていても英語の報告が出たため、文面ではなく Stop で止める。
#   念押しは作業中の言語の維持に効くので残し、この hook はターン末の保険として重ねる
# - 対象は ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json の .language が japanese (大文字小文字は問わない) のときだけ
# - 判定する文字列は入力の last_assistant_message (ターンの最後のテキストのブロック。2026-12-17 に Desktop 同梱の
#   CLI で、日本語のブロックの後に英語だけのブロックで終えたターンが止まることを確かめた)
# - コードブロック・インラインコード・URL・パスを除き、ひらがな (U+3041〜U+309F) の数 h と 2 文字以上の英単語の
#   数 w を数える。w が MIN_WORDS 以上かつ h / (h + w) が MAX_RATIO 未満なら exit 2 で止める
# - 閾値の根拠 (2026-12-17、今の除去の仕方で ~/.claude/projects/*/*.jsonl の各ターンの最後の assistant テキスト
#   9,335 件を実測): 指標 0.05 未満が 355 件、0.10〜0.20 が 5 件で、抜き出して読んだものはどれも英語の報告だった。
#   0.20〜0.30 は 0 件。0.30 以上の 8,975 件は日本語の報告 (英語の表や PR テンプレートを含むものを含む)。
#   MIN_WORDS は「No response requested.」(3 語) のような定型の短文を外すため
# - stop_hook_active が true のとき・入力や設定が読めないとき・jq が無いときは通す (常に fail-open)
#
# Why not URL とパスを \S / \w で除く: Oniguruma ではどちらも日本語にマッチし、空白を挟まずに続く日本語の文まで
#   消えて日本語の報告が止まる。ASCII の範囲に限る
# Why not ひらがなを scan で数える: ひらがなは 1 文字ごとにマッチし、マッチ数に比例して走査が重なるので入力長の
#   2 乗で伸びる (2026-12-17 実測、日本語 94,008 文字で hook 全体が 6.18 秒。explode で数える今の形では 0.21 秒)
# Why not 判定する長さに上限を置く: 末尾を残して切ると、切り口がコードブロックの中に入ったとき中身が本文として
#   数えられる。先頭を残して切ると、長い日本語の後に英語で締めた報告を見落とす。上限なしの最悪は timeout (10 秒) を
#   超えて fail-open で通るだけで、そこまで長い最終テキストはまれ
# Why not 自前の block 回数で無限ループを防ぐ: stop_hook_active は他の Stop hook (stop-verify-gate.sh) の
#   block でも立つので、その続きのターンの英語の報告は素通りする。状態ファイルを持たずに済む方を選び、
#   この穴は残している
# Why not claude-night/settings.json にも登録: 夜間の成果物はファイルに書かれ、最終テキストを人が読まない

# Why not -e: 失敗はすべて「通す」分岐で自分で扱う
set -uo pipefail

MIN_WORDS=8
MAX_RATIO=0.25

# Why not jq に stdin を直接読ませる: language が対象外で先に終わると、payload がパイプのバッファを超えるとき
#   書き手が SIGPIPE を受けうる
input=""
IFS= read -r -t 10 -d '' input || true

language=$(jq -r '.language // empty | strings | ascii_downcase' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null)
[[ "$language" == "japanese" ]] || exit 0

# Why not 比率を bash で計算: bash は整数しか扱えないので、判定まで jq の中で済ませる
verdict=$(printf '%s' "$input" | jq -r --argjson min "$MIN_WORDS" --argjson max "$MAX_RATIO" '
  if .hook_event_name != "Stop" or .stop_hook_active == true then "pass"
  else
    (.last_assistant_message // "" | strings
      | gsub("```[\\s\\S]*?(```|$)"; " ")
      | gsub("`[^`\\n]*`"; " ")
      | gsub("https?://[!-~]+"; " ")
      | gsub("(~|\\.{1,2})?/[A-Za-z0-9_.\\-/#@]+"; " ")) as $s
    | ([$s | explode[] | select(. >= 12353 and . <= 12447)] | length) as $h
    | ([$s | scan("[A-Za-z]{2,}")] | length) as $w
    | if $w >= $min and ($h / ($h + $w)) < $max then "block" else "pass" end
  end' 2>/dev/null)

[[ "$verdict" == "block" ]] || exit 0

echo "[stop-language-gate] 直前の報告が英語で書かれています。settings の language は japanese です。同じ内容を日本語で書き直してから終えてください (コード・識別子・引用は原文のまま)。user が英語での出力を求めていた場合は、そのまま終えてかまいません。" >&2
exit 2
