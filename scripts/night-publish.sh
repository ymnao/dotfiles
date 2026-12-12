#!/usr/bin/env bash
#
# 夜間ランナーの結果を、朝に user が確かめてから GitHub に公開する (#567)
#
#   night-publish.sh
#
# ~/.local/state/night-run/pending/ の結果を 1 件ずつ示し、stdin から y / n / d を 1 行ずつ受ける。
#   y: PR の候補なら night/<issue>-<時刻> のブランチへ push して PR を作り、agent-pr を付けて issue の agent-ready を
#      外す。止めた理由なら issue にコメントし、agent-failed を付けて agent-ready を外す。終えたものは pending から消す
#   n: 何もしない (次に打ったときにまた聞く。night-batch.sh はその issue を拾わない)
#   d: pending から消す (issue は agent-ready のままなので、次の晩にまた拾う)
#
# - 書き込みは user の gh で行う。夜間ランナーは書き込める資格情報を持たない
# - 夜に作られた文字列 (PR の題と本文、止めた理由、変えたファイルの名前) は、issue の文面から誘導されて
#   書かれたものとして扱う。コマンドの文字列に埋め込まず、ファイルか 1 つの引数で渡し、端末には制御文字を
#   落として出す。ブランチ名はここで作る
# - .github/ を変える PR の候補は push しない。push した時点で、agent が書いた workflow が Actions で動き、
#   YAML の permissions: で書き込みの token を受け取れるため
#
# exit: 0 = 公開に失敗したものが無い / 1 = 公開に失敗したものがある (pending に残る)
#
# 依存: bash 3.2+ / gh (user の認証) / git

set -euo pipefail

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
  LC_ALL=C tr -d '\000-\010\013-\037\177'
}

# publish.git は night-run.sh が作った bare repo。user の git の設定 (hook・filter) を持ち込まない
pgit() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 git -C "$pub" "$@"
}

# 1 行目だけを、決まった形のときに返す
field() {
  local v=""
  v="$(head -n 1 "$1" 2>/dev/null)" || true
  printf '%s' "$v"
}

valid_branch() {
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$1" != *..* ]]
}

publish_pr() {
  local branch url remote_base
  if [[ "$touches_github" == 1 ]]; then
    echo "  .github/ を変えるので push しない。d で捨てるか、手で確かめて公開する"
    return 1
  fi
  branch="night/${issue}-${stamp}"
  remote_base="$(pgit -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
    ls-remote "$GITHUB_URL/$repo.git" "refs/heads/$base" | cut -f 1)" || remote_base=""
  if [[ -n "$remote_base" && "$remote_base" != "$(pgit rev-parse refs/remotes/origin/base)" ]]; then
    echo "  注意: $base は作った後に進んでいる。PR で衝突がないかを確かめる"
  fi
  # 同じ候補を打ち直したときは同じブランチに同じ commit を push するので、そのまま通る
  if ! pgit -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
    push --quiet "$GITHUB_URL/$repo.git" "refs/heads/candidate:refs/heads/$branch"; then
    echo "  push に失敗した"
    return 1
  fi
  if ! url="$(gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$(cat "$rdir/scan/title.txt")" \
    --body-file "$rdir/pr-body.md")"; then
    echo "  PR を作れなかった (ブランチ $branch は push 済み。もう一度打てば作り直す)"
    return 1
  fi
  url="$(tail -n 1 <<<"$url")"
  printf '  PR: %s\n' "$url"
  # 以下は PR ができた後なので、失敗しても pending から消す (残すと、次に打ったときに PR を二重に作る)
  # Why not gh pr create --label: ラベルが無い repo では、push の後で PR の作成ごと落ちる
  gh label create agent-pr --repo "$repo" --color 5319e7 --description "夜間ランナーが作った PR" --force >/dev/null \
    && gh pr edit "$url" --repo "$repo" --add-label agent-pr >/dev/null \
    || { echo "  agent-pr を付けられなかった。手で付ける"; status=1; }
  gh issue edit "$issue" --repo "$repo" --remove-label agent-ready >/dev/null \
    || { echo "  issue の agent-ready を外せなかった。手で外す"; status=1; }
  return 0
}

publish_failed() {
  if ! gh issue comment "$issue" --repo "$repo" --body-file "$d/comment.md" >/dev/null; then
    echo "  コメントできなかった"
    return 1
  fi
  gh issue edit "$issue" --repo "$repo" --add-label agent-failed --remove-label agent-ready >/dev/null \
    || { echo "  agent-failed を付けられなかった。手で付け替える"; status=1; }
  return 0
}

status=0
found=0
for d in "$STATE_DIR"/pending/*; do
  [[ -d "$d" && ! -L "$d" ]] || continue
  found=1
  repo="$(field "$d/repo")"
  issue="$(field "$d/issue")"
  kind="$(field "$d/kind")"
  if ! nc_valid_repo "$repo" || [[ ! "$issue" =~ ^[0-9]+$ ]] || [[ "$kind" != pr && "$kind" != failed ]]; then
    printf '\n読めない結果を飛ばす: %s\n' "$d"
    status=1
    continue
  fi
  printf '\n=== %s#%s ===\n' "$repo" "$issue"
  touches_github=0
  if [[ "$kind" == failed ]]; then
    [[ -f "$d/comment.md" ]] || { echo "コメントの材料が無いので飛ばす"; status=1; continue; }
    echo "夜間ランナーが止めた。issue にこのコメントを書き、agent-failed を付ける:"
    show < "$d/comment.md" | sed 's/^/  | /'
  else
    run_id="$(field "$d/run")"
    base="$(field "$d/base")"
    stamp="${run_id##*-}"
    rdir="$STATE_DIR/runs/$run_id"
    pub="$rdir/publish.git"
    if [[ ! "$run_id" =~ ^[A-Za-z0-9_.-]+$ || "$run_id" == *..* || ! "$stamp" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] \
      || ! valid_branch "$base" || [[ ! -d "$pub" || ! -f "$rdir/scan/title.txt" || ! -f "$rdir/pr-body.md" ]]; then
      echo "PR の候補の材料を読めないので飛ばす ($d)"
      status=1
      continue
    fi
    printf '題: %s\n' "$(show < "$rdir/scan/title.txt")"
    printf '本文: %s\n' "$rdir/pr-body.md"
    if ! pgit diff --name-only --no-renames refs/remotes/origin/base...refs/heads/candidate > "$d/files-now.txt"; then
      echo "変更を読めないので飛ばす"
      status=1
      continue
    fi
    pgit diff --stat --no-renames refs/remotes/origin/base...refs/heads/candidate | show
    ! grep -q '^\.github/' "$d/files-now.txt" || touches_github=1
    [[ "$touches_github" == 0 ]] || echo "注意: .github/ を変えている。y を選んでも push しない"
  fi
  printf '公開する? [y = 公開 / n = 見送り / d = 捨てる] '
  ans=""
  read -r ans || true
  case "$ans" in
    y)
      if "publish_$kind"; then
        rm -rf "$d"
      else
        status=1
      fi
      ;;
    d)
      rm -rf "$d"
      echo "  捨てた (issue は agent-ready のまま。次の晩にまた拾う)"
      ;;
    *) echo "  見送った" ;;
  esac
done
[[ "$found" == 1 ]] || echo "未公開の結果は無い"
exit "$status"
