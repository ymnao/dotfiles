# shellcheck shell=bash
#
# scripts/night-run.sh と scripts/night-batch.sh が同じ答えを持つ必要のある定義

# GitHub の author_association のうち、書き込み権限のある人。nc_privileged_json は jq の --argjson 用で、
# nc_is_privileged と同じ集合を返す
nc_privileged_json() {
  printf '%s\n' '["OWNER", "MEMBER", "COLLABORATOR"]'
}

nc_is_privileged() {
  case "$1" in
    OWNER | MEMBER | COLLABORATOR) return 0 ;;
  esac
  return 1
}

# Why not 素の [[ =~ ]]: 範囲 [A-Za-z] は UTF-8 ロケールで ASCII 以外の文字にも当たりうる
nc_valid_repo() {
  local LC_ALL=C
  # repo 名は . 始まり (.github) を許すので、. と .. だけを別に弾く (URL とパスの両方に入るため)
  [[ "$1" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ && "${1#*/}" != "." && "${1#*/}" != ".." ]]
}

# 実行ディレクトリが生きている night-run.sh の回のものか (night-run.sh が書く runner.pid を見る)
nc_run_alive() {
  local pid
  pid="$(cat "$1/runner.pid" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

# srt の中から書けるディレクトリ。実行の後に消す
NC_SCRUB_DIRS=(clone tmp config out)

# nc_scrub_run_dir <実行ディレクトリ>: srt の中から書けたディレクトリを消す。消せないものがあれば stderr に出して 1。
# 中で agent が git の設定や filter を仕込めるので、残すと後で cd したときにプロンプトの git がそれを srt の外で実行する。
# 1 が返ったら、呼び側は実行ディレクトリを使い終えた後に nc_seal_run_dir を呼ぶ
nc_scrub_run_dir() {
  local d left
  for d in "${NC_SCRUB_DIRS[@]}"; do
    [[ -L "$1/$d" ]] || chmod -R u+rwx "$1/$d" 2>/dev/null || true
    rm -rf "${1:?}/$d" || true
  done
  left="$(nc_unscrubbed "$1")"
  [[ -n "$left" ]] || return 0
  printf 'night-run: 消せなかった: %s\n' "$left" >&2
  return 1
}

# 消す対象のうち残っているものの名前。実行ディレクトリの中を読めなければ、残っているものとして扱う。
# Why not [[ -e ]] や rm の終了コード: readattr を拒む ACL があると、あるのに「無い」と答える (2026-12-11 実測)
nc_unscrubbed() (
  # macOS の既定のファイルシステムは大文字と小文字を区別しない
  shopt -s nocasematch
  [[ -r "$1" && -x "$1" ]] || { printf '(中を読めない) '; exit 0; }
  for p in "$1"/*; do
    for d in "${NC_SCRUB_DIRS[@]}"; do
      [[ "${p##*/}" != "$d" ]] || printf '%s ' "${p##*/}"
    done
  done
)

# nc_seal_run_dir <実行ディレクトリ>: 消せなかったものに cd できないよう、実行ディレクトリごと開けなくする。
# Why not 中の ACL やフラグを外して消す: 中身は agent が作るので、FIFO で chmod が止まり、symlink や hard link で
# 外のファイルの属性まで変える (#571)
nc_seal_run_dir() {
  if chmod 000 "$1"; then
    printf 'night-run: 消せないものが残ったので開けなくした: %s\n' "$1" >&2
  else
    printf 'night-run: 消せないものが残り、開けなくすることもできなかった (cd しない): %s\n' "$1" >&2
  fi
}
