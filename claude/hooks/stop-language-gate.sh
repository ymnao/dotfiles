#!/usr/bin/env bash
#
# Stop hook (Claude Code 専用): ターン末の報告が英語主体なら止めて書き直させる (#611)
#
# - language-reminder.sh の念押しが毎ターン出ていても英語の報告が出たため、文面ではなく Stop で止める
# - 対象は ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json の .language が japanese のときだけ
# - 判定する文字列は入力の last_assistant_message (そのターンの最後の assistant のテキスト)
# - コードブロック・インラインコード・URL・パスを除き、ひらがなの数 h と 2 文字以上の英単語の数 w を数える。
#   w が MIN_WORDS 以上かつ h / (h + w) が MAX_RATIO 未満なら exit 2 で止める
#   (閾値は会話ログ 9,318 ターンの最終テキストで実測した。分布は issue #611 を閉じる PR の本文)
# - stop_hook_active が true のとき・入力や設定が読めないとき・jq が無いときは通す (常に fail-open)

# Why not -e: 失敗はすべて「通す」分岐で自分で扱う
set -uo pipefail

MIN_WORDS=8
MAX_RATIO=0.25

input=""
IFS= read -r -t 10 -d '' input || true

language=$(jq -r '.language // empty | strings' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null)
[[ "$language" == "japanese" ]] || exit 0

# Why not 比率を bash で計算: bash は整数しか扱えないので、判定まで jq の中で済ませる
verdict=$(printf '%s' "$input" | jq -r --argjson min "$MIN_WORDS" --argjson max "$MAX_RATIO" '
  if .hook_event_name != "Stop" or .stop_hook_active == true then "pass"
  else
    (.last_assistant_message // "" | strings
      | gsub("```[\\s\\S]*?(```|$)"; " ")
      | gsub("`[^`\\n]*`"; " ")
      | gsub("https?://\\S+"; " ")
      | gsub("(~|\\.{1,2})?/[\\w.\\-/#@]+"; " ")) as $s
    | ([$s | scan("[ぁ-ゟ]")] | length) as $h
    | ([$s | scan("[A-Za-z]{2,}")] | length) as $w
    | if $w >= $min and ($h / ($h + $w)) < $max then "block" else "pass" end
  end' 2>/dev/null)

[[ "$verdict" == "block" ]] || exit 0

echo "[stop-language-gate] 直前の報告が英語で書かれています。settings の language は japanese です。同じ内容を日本語で書き直してから終えてください (コード・識別子・引用は原文のまま)。user が英語での出力を求めていた場合は、そのまま終えてかまいません。" >&2
exit 2
