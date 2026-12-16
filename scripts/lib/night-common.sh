# shellcheck shell=bash
#
# scripts/night-run.sh と scripts/night-batch.sh と scripts/night-publish.sh が同じ答えを持つ必要のある定義。
# 未公開の結果 (pending) と処理中の印 (wip) の関数は、呼び側が定義した $STATE_DIR の下を使う

NC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
NC_KC_APP_KEY="night-run.github-app-key"

# nc_issue_token <owner/repo>: 読み取り専用の GitHub App の installation token を、その repo だけに発行する。
# stdout に token・App の bot の login・メールアドレスをタブ区切りの 1 行で出す (寿命は 1 時間)。
# 失敗したら理由を stderr に出して 1。
# NIGHT_GH_TOKEN_BIN はテストが発行のスクリプトを差し替えるためのもの
nc_issue_token() {
  local cid_file="${NIGHT_APP_CLIENT_ID_FILE:-$HOME/.config/night-run/github-app-client-id}" cid key out \
    token bot login email LC_ALL=C
  cid="$(head -n 1 "$cid_file" 2>/dev/null)" || cid=""
  [[ "$cid" =~ ^[A-Za-z0-9.]+$ ]] || { printf 'night-run: App の Client ID を読めない: %s\n' "$cid_file" >&2; return 1; }
  key="$(security find-generic-password -s "$NC_KC_APP_KEY" -w)" \
    || { printf 'night-run: Keychain に %s が無い\n' "$NC_KC_APP_KEY" >&2; return 1; }
  # 秘密鍵は引数に載せず stdin で渡す
  if [[ -n "${NIGHT_GH_TOKEN_BIN:-}" ]]; then
    out="$(printf '%s\n' "$key" | "$NIGHT_GH_TOKEN_BIN" "$cid" "$1")" || return 1
  else
    out="$(printf '%s\n' "$key" | node "$NC_LIB_DIR/night-run-gh-token.mjs" "$cid" "$1")" || return 1
  fi
  # Why not <<<: bash 3.2 の here-string は一時ファイルを経由するので、token をディスクに書く
  token="${out%%$'\n'*}"
  bot="${out#*$'\n'}"
  bot="${bot%%$'\n'*}"
  login="${bot%%$'\t'*}"
  email="${bot#*$'\t'}"
  # token は照合 (grep -F) に、login とメールアドレスは git の設定ファイルに入るので、形を決めて受ける
  if [[ ! "$token" =~ ^[A-Za-z0-9_.-]{20,}$ || ! "$login" =~ ^[A-Za-z0-9-]+\[bot\]$ \
    || "$email" != "${email%%+*}+${login}@users.noreply.github.com" || ! "${email%%+*}" =~ ^[0-9]+$ ]]; then
    printf 'night-run: token の発行の出力が想定と違う\n' >&2
    return 1
  fi
  printf '%s\t%s\t%s\n' "$token" "$login" "$email"
}

nc_key() {
  printf '%s-%s' "${1/\//__}" "$2"
}

nc_has_pending() {
  [[ -d "$STATE_DIR/pending/$(nc_key "$1" "$2")" ]]
}

# nc_add_pending <repo> <issue> <置くファイルのあるディレクトリ>: 朝に night-publish.sh が公開する結果として登録する。
# ディレクトリには kind (pr か failed) と、pr なら run (run の id)・base (default branch)・files.txt (変えたファイル)、
# failed なら comment.md を置いておく。同じ issue の結果が既にあれば 1
nc_add_pending() {
  local dest t f
  dest="$STATE_DIR/pending/$(nc_key "$1" "$2")"
  mkdir -p "$STATE_DIR/pending" || return 1
  [[ ! -e "$dest" ]] || return 1
  t="$(mktemp -d "$STATE_DIR/pending/.new.XXXXXX")" || return 1
  # Why not mv "$3" "$dest": 呼び側のディレクトリは書きかけでも残りうるので、決まった名前だけを写す
  if printf '%s\n' "$1" > "$t/repo" && printf '%s\n' "$2" > "$t/issue"; then
    for f in kind run base files.txt comment.md; do
      [[ ! -f "$3/$f" ]] || cp "$3/$f" "$t/$f" || { rm -rf "$t"; return 1; }
    done
    # mv は dest が既にあると、その中へ入れてしまう
    [[ ! -e "$dest" ]] && mv "$t" "$dest" && return 0
  fi
  rm -rf "$t"
  return 1
}

# nc_add_failed <repo> <issue> <コメントのファイル>: 止めた理由を登録する。朝に night-publish.sh がコメントにして
# agent-failed を付ける
nc_add_failed() {
  local src rc=0
  mkdir -p "$STATE_DIR/pending" && src="$(mktemp -d "$STATE_DIR/pending/.src.XXXXXX")" || return 1
  { printf 'failed\n' > "$src/kind" && cp "$3" "$src/comment.md" && nc_add_pending "$1" "$2" "$src"; } || rc=1
  rm -rf "$src"
  return "$rc"
}

# 処理中の印。night-batch.sh が night-run.sh の前に置き、後で消す。夜の途中で落ちると残る
nc_wip_path() {
  printf '%s/wip/%s' "$STATE_DIR" "$(nc_key "$1" "$2")"
}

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

# default branch の名前は refspec と CONDITIONS.md に入るので、git の ref に使える字の一部だけを許す
nc_valid_branch() {
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$1" != *..* ]]
}

# nc_pgit <bare repo> <git の引数...>: night-run.sh が作る bare repo (publish.git と pre/base.git) を、user の git の設定 (hook・filter) を
# 持ち込まずに扱う
nc_pgit() {
  local dir="$1"
  shift
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 git -C "$dir" "$@"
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
