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

# nc_clear_attributes <パス>: 所有者の削除も拒む macOS のフラグと ACL を、上の階層から順に外す。
# Why not chflags -R と chmod -R -N: 上の階層が読み取りを拒むと下に届かず、symlink 自身の ACL も外れない。
# Why not 全部に chmod -h -N: 対象を開くので、読み取りを拒む ACL があると失敗する (2026-12-11 実測)。
# Why not 全部に chmod -N: symlink では、先のファイル (外を指しうる) を変える
nc_clear_attributes() {
  find "$1" -exec sh -c 'chflags -h nouchg,nouappnd "$1"
    if [ -L "$1" ]; then chmod -h -N "$1"; else chmod -N "$1"; chmod u+rwx "$1"; fi' _ {} \; 2>/dev/null || true
}

# nc_scrub_run_dir <実行ディレクトリ>: srt の中から書けたディレクトリを消す。消せないものがあれば stderr に出して 1。
# 中で agent が git の設定や filter を仕込めるので、残すと後で cd したときにプロンプトの git がそれを srt の外で実行する
nc_scrub_run_dir() {
  local d status=0
  for d in clone tmp config out; do
    [[ -e "$1/$d" || -L "$1/$d" ]] || continue
    [[ -L "$1/$d" ]] || chmod -R u+rwx "$1/$d" 2>/dev/null || true
    rm -rf "${1:?}/$d" 2>/dev/null && continue
    nc_clear_attributes "$1/$d"
    rm -rf "${1:?}/$d" || { printf 'night-run: %s を消せなかった: %s\n' "$d" "$1/$d" >&2; status=1; }
  done
  return "$status"
}
