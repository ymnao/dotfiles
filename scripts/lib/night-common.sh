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

# nc_clear_attributes <ディレクトリ>: 中のものから、所有者の削除も拒む macOS のフラグと ACL を外す。
# find がディレクトリの中を読む前に、その直下のすべてから外す (readattr を拒む ACL があると find は stat できず、
# そのもの自身には -exec が走らない)。
# Why not chflags -R と chmod -R -N: 上の階層が読み取りを拒むと下に届かず、symlink 自身の ACL も外れない。
# Why not 全部に chmod -h -N だけ: 対象を開くので、読み取りを拒む ACL があると失敗する (2026-12-11 実測)。
# Why not 全部に chmod -N: symlink では、先のファイル (外を指しうる) を変える。
# Why not -exec: 深いパスは PATH_MAX を超えて chflags に渡せない
nc_clear_attributes() {
  (cd "$1" && find . -type d -execdir sh -c '
    cd "./$1" || exit 0
    all() { printf "%s\0" ./* ./.[!.]* ./..?*; }
    all | xargs -0 chflags -h nouchg,nouappnd
    all | xargs -0 chmod -h -N
    for e in ./* ./.[!.]* ./..?*; do [ -L "$e" ] || printf "%s\0" "$e"; done | xargs -0 chmod -N
    for e in ./* ./.[!.]* ./..?*; do
      if [ -d "$e" ] && [ ! -L "$e" ]; then printf "%s\0" "$e"; fi
    done | xargs -0 chmod u+rwx' _ {} \;) 2>/dev/null || true
}

# nc_scrub_run_dir <実行ディレクトリ>: srt の中から書けたディレクトリを消す。消せないものがあれば stderr に出して 1。
# 中で agent が git の設定や filter を仕込めるので、残すと後で cd したときにプロンプトの git がそれを srt の外で実行する
nc_scrub_run_dir() {
  rm -rf "${1:?}/clone" "$1/tmp" "$1/config" "$1/out" 2>/dev/null || true
  [[ -n "$(nc_unscrubbed "$1")" ]] || return 0
  nc_clear_attributes "$1"
  rm -rf "${1:?}/clone" "$1/tmp" "$1/config" "$1/out" || true
  local left
  left="$(nc_unscrubbed "$1")"
  [[ -n "$left" ]] || return 0
  printf 'night-run: 消せなかった: %s\n' "$left" >&2
  return 1
}

# 消す対象のうち残っているもの。
# Why not [[ -e ]] や rm の終了コード: readattr を拒む ACL があると、あるのに「無い」と答える (2026-12-11 実測)
nc_unscrubbed() {
  local p
  for p in "$1"/*; do
    case "${p##*/}" in
      clone | tmp | config | out) printf '%s\n' "$p" ;;
    esac
  done
}
