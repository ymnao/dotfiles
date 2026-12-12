#!/usr/bin/env bash
#
# 夜間ランナーの結果を、朝に user が確かめてから GitHub に公開する (#567)
#
#   night-publish.sh
#
# ~/.local/state/night-run/pending/ の結果を 1 件ずつ示し、stdin から y / n / d を 1 行ずつ受ける。
#   y: PR の候補なら night/<issue>-<時刻> のブランチへ push して PR を作り、agent-pr を付けて issue の agent-ready を
#      外す。止めた理由なら issue にコメントし、agent-failed を付けて agent-ready を外す。終えたものは pending から消す。
#      途中で失敗したものは pending に残す (次に y を打つと続きから行う。PR の有無は GitHub に尋ね、書いたコメントは
#      pending の中の印で覚える)
#   n: 何もしない (次に打ったときにまた聞く。night-batch.sh はその issue を拾わない)
#   d: pending から消す (issue は agent-ready のままなので、次の晩にまた拾う)
#
# - 書き込みは user の gh で行う。夜間ランナーは書き込める資格情報を持たない
# - 夜に作られた文字列 (PR の題と本文、止めた理由、変えたファイルの名前) は、issue の文面から誘導されて
#   書かれたものとして扱う。コマンドの文字列に埋め込まず、ファイルか 1 つの引数で渡し、端末には制御文字を
#   落として出す。ブランチ名はここで作る
# - .github/ が push の直前に取り直した default branch と違う PR の候補は push しない。push した時点で、
#   agent が書いた (または古い base から持ち込んだ) workflow が Actions で動き、YAML の permissions: で
#   書き込みの token を受け取れるため
#
# exit: 0 = 公開に失敗したものが無い / 1 = 公開に失敗したものがある (pending に残る)
#
# 依存: bash 3.2+ / gh (user の認証) / git

set -euo pipefail
# 夜に作られたファイルとパスはバイト列のまま扱う (BSD の sed・tr は UTF-8 ロケールで不正なバイトに当たると落ちる)
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/night-common.sh
. "$SCRIPT_DIR/lib/night-common.sh"

STATE_DIR="$HOME/.local/state/night-run"
# NIGHT_GITHUB_URL はテストが手元の bare repo を GitHub の代わりにするためのもの
GITHUB_URL="${NIGHT_GITHUB_URL:-https://github.com}"

command -v gh >/dev/null || { echo "night-publish: gh が無い" >&2; exit 1; }
command -v git >/dev/null || { echo "night-publish: git が無い" >&2; exit 1; }

# 端末のエスケープシーケンスで表示を偽らせないよう、タブと改行のほかの制御文字を落とす
show() {
  tr -d '\000-\010\013-\037\177'
}

pgit() {
  nc_pgit "$pub" "$@"
}

# GitHub には user の gh の認証で届く
pgit_gh() {
  pgit -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"
}

# 1 行目だけを返す。形は呼び側で確かめる
field() {
  head -n 1 "$1" 2>/dev/null || true
}

# github_differs <ref>: 候補の .github/ が <ref> と違う (または比べられない) なら 0。
# Why not 名前の一覧を grep: git は非 ASCII を含むパスを引用符で囲んで出す。
# Why not three-dot: 古い base の上に積んだ候補は、base より古い版の workflow を持ち込める
github_differs() {
  ! pgit diff --quiet --no-renames "$1" refs/heads/candidate -- .github
}

publish_pr() {
  local branch url oid
  branch="night/${issue}-${stamp}"
  oid="$(pgit rev-parse refs/heads/candidate)"
  if [[ ! "$oid" =~ ^[0-9a-f]{40,64}$ ]]; then
    echo "  候補の commit を読めない"
    return 1
  fi
  # 前に打ったときの PR を拾う (PR を作った後で失敗した回)。merge・close された後も作り直さない。
  # --head は fork の同じ名前のブランチにも当たるので、この repo のブランチで候補と同じ commit のものだけを採る
  if ! url="$(gh pr list --repo "$repo" --head "$branch" --state all --json url,isCrossRepository,headRefOid \
    --jq "[.[] | select((.isCrossRepository | not) and .headRefOid == \"$oid\")][0].url // \"\"")"; then
    echo "  PR が既にあるかを確かめられなかった"
    return 1
  fi
  if [[ -z "$url" ]]; then
    # 判定は push の直前の今の版で行う (夜の後で default branch が workflow を直した・消したときに、古い版を持ち込まない)
    if ! pgit_gh fetch --quiet --no-tags "$GITHUB_URL/$repo.git" "+refs/heads/$base:refs/remotes/origin/now"; then
      echo "  今の $base を取れないので push しない"
      return 1
    fi
    if github_differs refs/remotes/origin/now; then
      echo "  .github/ が今の $base と違うので push しない。d で捨てるか、手で確かめて公開する"
      return 1
    fi
    if [[ "$(pgit rev-parse refs/remotes/origin/now)" != "$(pgit rev-parse refs/remotes/origin/base)" ]]; then
      echo "  注意: $base は作った後に進んでいる。PR で衝突がないかを確かめる"
    fi
    # 同じ候補を打ち直したときは同じブランチに同じ commit を push するので、そのまま通る
    if ! pgit_gh push --quiet "$GITHUB_URL/$repo.git" "refs/heads/candidate:refs/heads/$branch"; then
      echo "  push に失敗した"
      return 1
    fi
    if ! url="$(gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$(cat "$rdir/scan/title.txt")" \
      --body-file "$rdir/pr-body.md")"; then
      echo "  PR を作れなかった (ブランチ $branch は push 済み。もう一度打てば続きから行う)"
      return 1
    fi
    url="$(tail -n 1 <<<"$url")"
  fi
  printf '  PR: %s\n' "$url"
  # 以下は何度打っても結果が同じなので、失敗したら pending に残し、打ち直しでまとめてやり直す
  # Why not gh pr create --label: ラベルが無い repo では、push の後で PR の作成ごと落ちる
  # 既にあれば作成は失敗するが、手で変えた色や説明を上書きしないよう --force は付けない
  gh label create agent-pr --repo "$repo" --color 5319e7 --description "夜間ランナーが作った PR" >/dev/null 2>&1 || true
  gh pr edit "$url" --repo "$repo" --add-label agent-pr >/dev/null \
    || { echo "  agent-pr を付けられなかった。もう一度打てば続きから行う"; return 1; }
  # 外せないまま pending から消すと、次の晩にその issue をまた拾う
  gh issue edit "$issue" --repo "$repo" --remove-label agent-ready >/dev/null \
    || { echo "  issue の agent-ready を外せなかった。もう一度打てば続きから行う"; return 1; }
}

publish_failed() {
  # コメントだけは打ち直すと二重になるので、書いたら印を残す
  if [[ ! -f "$d/done.comment" ]]; then
    if ! gh issue comment "$issue" --repo "$repo" --body-file "$d/comment.md" >/dev/null; then
      echo "  コメントできなかった"
      return 1
    fi
    : > "$d/done.comment"
  fi
  # ラベルが無い repo で付け替えが毎回落ちないよう、先に作る (既にあれば失敗するが、上書きしない)
  gh label create agent-failed --repo "$repo" --color b60205 --description "夜間ランナーが止めた issue" \
    >/dev/null 2>&1 || true
  gh issue edit "$issue" --repo "$repo" --add-label agent-failed --remove-label agent-ready >/dev/null \
    || { echo "  agent-failed を付けられなかった。もう一度打てば、コメントは書かずに続きから行う"; return 1; }
}

# inspect_failed / inspect_pr: 公開する内容を出す。公開できなければ理由を $problem に入れる
inspect_failed() {
  if [[ ! -f "$d/comment.md" ]]; then
    problem="コメントの材料が無い"
    return
  fi
  echo "夜間ランナーが止めた。issue にこのコメントを書き、agent-failed を付ける:"
  show < "$d/comment.md" | sed 's/^/  | /'
  [[ ! -f "$d/done.comment" ]] || echo "前に打ったときにコメントは書いた。y ではラベルだけを付け替える"
}

inspect_pr() {
  local stat_out
  run_id="$(field "$d/run")"
  base="$(field "$d/base")"
  stamp="${run_id##*-}"
  rdir="$STATE_DIR/runs/$run_id"
  pub="$rdir/publish.git"
  if [[ ! "$run_id" =~ ^[A-Za-z0-9_.-]+$ || "$run_id" == *..* || ! "$stamp" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] \
    || ! nc_valid_branch "$base" || [[ ! -d "$pub" || ! -f "$rdir/scan/title.txt" || ! -f "$rdir/pr-body.md" ]]; then
    problem="PR の候補の材料を読めない"
    return
  fi
  if ! stat_out="$(pgit diff --stat --no-renames refs/remotes/origin/base...refs/heads/candidate)"; then
    problem="変更を読めない"
    return
  fi
  printf '題: %s\n' "$(show < "$rdir/scan/title.txt")"
  printf '本文: %s\n' "$rdir/pr-body.md"
  printf '%s\n' "$stat_out" | show
  # 先に知らせるだけ。push するかは publish_pr が今の版で決める
  if github_differs refs/remotes/origin/base; then
    echo "注意: .github/ が夜に取った default branch と違う (または比べられない)。y を選んでも、今の版と違えば push しない"
  fi
}

status=0
found=0
for d in "$STATE_DIR"/pending/*; do
  [[ -d "$d" && ! -L "$d" ]] || continue
  found=1
  repo="$(field "$d/repo")"
  issue="$(field "$d/issue")"
  kind="$(field "$d/kind")"
  # 材料を読めない件も、捨てられるようにする (残ると night-batch.sh がその issue を拾わず、上限にも数え続ける)
  problem=""
  if ! nc_valid_repo "$repo" || [[ ! "$issue" =~ ^[0-9]+$ ]] || [[ "$kind" != pr && "$kind" != failed ]]; then
    printf '\n=== %s ===\n' "$d"
    problem="結果を読めない"
  else
    printf '\n=== %s#%s ===\n' "$repo" "$issue"
    "inspect_$kind"
  fi
  [[ ! -f "$d/tried" ]] || echo "(前に y を打って途中で失敗した)"
  if [[ -n "$problem" ]]; then
    printf '%sので公開できない。捨てる? [d = 捨てる / n = 見送り] ' "$problem"
  else
    printf '公開する? [y = 公開 / n = 見送り / d = 捨てる] '
  fi
  ans=""
  read -r ans || true
  [[ -z "$problem" || "$ans" != y ]] || ans=n
  case "$ans" in
    y)
      : > "$d/tried"
      if "publish_$kind"; then
        rm -rf "$d"
      else
        status=1
      fi
      ;;
    d)
      # 途中まで公開した PR やコメントは GitHub に残る。agent-ready が付いたままだと次の晩にまた拾い、二重になる
      [[ ! -f "$d/tried" ]] || echo "  前に公開を試みている。GitHub に PR かコメントが残っていれば、issue の agent-ready を手で外す"
      rm -rf "$d"
      echo "  捨てた (issue は agent-ready のまま。次の晩にまた拾う)"
      ;;
    *)
      echo "  見送った"
      [[ -z "$problem" ]] || status=1
      ;;
  esac
done
[[ "$found" == 1 ]] || echo "未公開の結果は無い"
exit "$status"
