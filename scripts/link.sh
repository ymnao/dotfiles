#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/log.sh
source "$SCRIPT_DIR/lib/log.sh"
# shellcheck source-path=SCRIPTDIR source=lib/backup.sh
source "$SCRIPT_DIR/lib/backup.sh"

# Check for Windows
case "$(uname -s)" in
    CYGWIN*|MINGW*|MSYS*|Windows_NT)
        error "Windows detected. Please use PowerShell script instead:
    .\\scripts\\link.ps1

For detailed Windows setup instructions, see README.md"
        ;;
esac

# Dotfiles directory
DOTFILES_DIR="${SCRIPT_DIR%/*}"

# Ensure ~/.config exists
mkdir -p "$HOME/.config"

# Link function
link_file() {
    local src="$1"
    local dest="$2"
    local backup_dir="${3:-}"

    # If destination exists and is not a symlink, back it up
    if [[ -e "$dest" ]] && [[ ! -L "$dest" ]]; then
        local backup
        if [[ -n "$backup_dir" ]]; then
            mkdir -p "$backup_dir"
            backup=$(unique_backup_path "$backup_dir/$(basename "$dest")")
        else
            backup=$(unique_backup_path "$dest")
        fi
        warn "Backing up existing file: $dest -> $backup"
        mv "$dest" "$backup"
    fi

    # Remove old symlink if it exists
    if [[ -L "$dest" ]]; then
        rm "$dest"
    fi

    # Create parent directory if needed
    mkdir -p "$(dirname "$dest")"

    # Create symlink
    ln -sf "$src" "$dest"
    info "Linked: $dest -> $src"
}

# Link WezTerm configuration
if [[ -d "$DOTFILES_DIR/wezterm" ]]; then
    link_file "$DOTFILES_DIR/wezterm" "$HOME/.config/wezterm"
fi

# Link Neovim configuration
if [[ -d "$DOTFILES_DIR/nvim" ]]; then
    link_file "$DOTFILES_DIR/nvim" "$HOME/.config/nvim"
fi

# Link Karabiner configuration
if [[ -d "$DOTFILES_DIR/karabiner" ]]; then
    link_file "$DOTFILES_DIR/karabiner" "$HOME/.config/karabiner"
fi

# Link Fish configuration
if [[ -d "$DOTFILES_DIR/fish" ]]; then
    link_file "$DOTFILES_DIR/fish" "$HOME/.config/fish"
fi

# Link Starship configuration
if [[ -f "$DOTFILES_DIR/starship/starship.toml" ]]; then
    link_file "$DOTFILES_DIR/starship/starship.toml" "$HOME/.config/starship.toml"
fi

# Git configuration
mkdir -p "$HOME/.config/git"

if [[ -f "$DOTFILES_DIR/git/config" ]]; then
    link_file "$DOTFILES_DIR/git/config" "$HOME/.config/git/config"
fi

if [[ -f "$DOTFILES_DIR/git/ignore" ]]; then
    link_file "$DOTFILES_DIR/git/ignore" "$HOME/.config/git/ignore"
fi

# Link GitHub CLI configuration
if [[ -f "$DOTFILES_DIR/gh/config.yml" ]]; then
    mkdir -p "$HOME/.config/gh"
    link_file "$DOTFILES_DIR/gh/config.yml" "$HOME/.config/gh/config.yml"
fi

# Link npm configuration
if [[ -f "$DOTFILES_DIR/npm/npmrc" ]]; then
    link_file "$DOTFILES_DIR/npm/npmrc" "$HOME/.npmrc"
fi

# Link pnpm configuration
# pnpm は XDG_CONFIG_HOME があるとその下だけを読み、OS 既定の場所へはフォールバックしない。
# fish は XDG_CONFIG_HOME=~/.config を export するが、fish 以外から起動した pnpm には無いので両方に張る
if [[ -f "$DOTFILES_DIR/pnpm/config.yaml" ]]; then
    link_file "$DOTFILES_DIR/pnpm/config.yaml" "$HOME/.config/pnpm/config.yaml"
    if [[ "$(uname -s)" == "Darwin" ]]; then
        link_file "$DOTFILES_DIR/pnpm/config.yaml" "$HOME/Library/Preferences/pnpm/config.yaml"
    fi
fi

# Link uv configuration
if [[ -f "$DOTFILES_DIR/uv/uv.toml" ]]; then
    link_file "$DOTFILES_DIR/uv/uv.toml" "$HOME/.config/uv/uv.toml"
fi

# Ensure Claude configuration directory exists if needed
if [[ -f "$DOTFILES_DIR/agents/AGENTS.md" ]] || [[ -d "$DOTFILES_DIR/claude" ]]; then
    mkdir -p "$HOME/.claude"
fi

# AI Agent guidelines (AGENTS.md → ~/.claude/CLAUDE.md)
if [[ -f "$DOTFILES_DIR/agents/AGENTS.md" ]]; then
    link_file "$DOTFILES_DIR/agents/AGENTS.md" "$HOME/.claude/CLAUDE.md"
fi

# Claude Code configuration
if [[ -d "$DOTFILES_DIR/claude" ]]; then
    if [[ -f "$DOTFILES_DIR/claude/settings.json" ]]; then
        link_file "$DOTFILES_DIR/claude/settings.json" "$HOME/.claude/settings.json"
    fi

    # claude/managed-settings.json は **意図的にここへ足さない**。
    # managed (policy) 設定は admin 所有であるべきで、user 書き込み可能な repo へ
    # symlink すると agent の Edit tool から policy を書き換えられる
    # (Edit 経路には sandbox の denyWrite が効かない)。配置は user が sudo cp で
    # 手動で行う。手順と理由は docs/ai-operations.md §10。
    # 「link が漏れている」と読んで足さないこと。

    if [[ -d "$DOTFILES_DIR/claude/skills" ]]; then
        link_file "$DOTFILES_DIR/claude/skills" "$HOME/.claude/skills"
    fi

    if [[ -d "$DOTFILES_DIR/claude/hooks" ]]; then
        link_file "$DOTFILES_DIR/claude/hooks" "$HOME/.claude/hooks"
    fi

    if [[ -d "$DOTFILES_DIR/claude/agents" ]]; then
        link_file "$DOTFILES_DIR/claude/agents" "$HOME/.claude/agents"
    fi

    if [[ -d "$DOTFILES_DIR/claude/rules" ]]; then
        link_file "$DOTFILES_DIR/claude/rules" "$HOME/.claude/rules"
    fi

    if [[ -f "$DOTFILES_DIR/claude/statusline.sh" ]]; then
        link_file "$DOTFILES_DIR/claude/statusline.sh" "$HOME/.claude/statusline.sh"
    fi
fi

# 夜間ランナー (scripts/night-run.sh) の CLAUDE_CONFIG_DIR。settings だけを無人用にし、
# ほかは ~/.claude と同じ実体を指す。ランナーは Keychain と srt を使うので macOS だけに張る
if [[ -f "$DOTFILES_DIR/claude-night/settings.json" && "$(uname -s)" == "Darwin" ]]; then
    mkdir -p "$HOME/.claude-night"
    link_file "$DOTFILES_DIR/claude-night/settings.json" "$HOME/.claude-night/settings.json"
    link_file "$DOTFILES_DIR/agents/AGENTS.md" "$HOME/.claude-night/CLAUDE.md"
    for name in skills hooks agents rules; do
        link_file "$DOTFILES_DIR/claude/$name" "$HOME/.claude-night/$name"
    done
fi

# 夜間ランナーの LaunchAgent。symlink ではなく展開したコピーを置く (理由は launchd/night-run.plist の冒頭)。
# Disabled のまま置くので、ここでは動き出さない
if [[ -f "$DOTFILES_DIR/launchd/night-run.plist" && "$(uname -s)" == "Darwin" ]]; then
    # shellcheck source-path=SCRIPTDIR source=lib/night-plist.sh
    source "$SCRIPT_DIR/lib/night-plist.sh"
    night_label="local.dotfiles.night-run"
    night_dest="$HOME/Library/LaunchAgents/$night_label.plist"
    # launchd は StandardErrorPath の親を作らない (推定) ので先に作る。権限は night-batch.sh と同じ
    { mkdir -p "$HOME/.local/state/night-run" && chmod 700 "$HOME/.local/state/night-run"; } \
        || warn "ログの置き場を作れなかった: $HOME/.local/state/night-run"
    night_rc=0
    night_plist_install "$DOTFILES_DIR/launchd/night-run.plist" "$DOTFILES_DIR" "$HOME" "$night_dest" || night_rc=$?
    case "$night_rc" in
        0) info "Placed: $night_dest (読み込み済みなら launchctl bootout gui/$(id -u)/$night_label の後に bootstrap し直す)" ;;
        2) skip "$night_dest (変更なし)" ;;
        # Why not error: 後ろの codex などの配線まで止めない (agent の sandbox からは ~/Library に書けない)
        *) warn "LaunchAgent を置けなかった: $night_dest" ;;
    esac
fi

# Codex CLI configuration
if [[ -d "$DOTFILES_DIR/codex" ]]; then
    # codex 自身と同じく CODEX_HOME があればそちらに張る。テストが fixture を .codex という
    # 名前で作らずに済むようにするため (sandbox の deny は /tmp 配下の .codex/ も覆うので作れない。#547)。
    # 防御側 (guard-codex-dir.sh と sandbox の denyWrite) は ~/.codex 固定のままで、CODEX_HOME には追従しない
    codex_home="${CODEX_HOME:-$HOME/.codex}"
    mkdir -p "$codex_home"

    if [[ -f "$DOTFILES_DIR/codex/AGENTS.md" ]]; then
        link_file "$DOTFILES_DIR/codex/AGENTS.md" "$codex_home/AGENTS.md"
    fi

    # config.toml は symlink ではなくマージ方式
    # Codex CLI は [projects.*] / [plugins.*] / [hooks.state] 等を ~/.codex/config.toml に
    # 動的に書き込むため、symlink にすると dotfiles リポジトリが汚染される。
    # マージスクリプトで base を上書きしつつ Codex 管理セクションを保持する。
    # マージ失敗で link 処理全体を止めない (set -e に殺されないよう || で受ける)。
    # ~/.codex/config.toml は sandbox の denyWrite 対象 (issue #190) なので、
    # agent の sandbox 内から make link を実行すると必ずここで失敗する。中断すると
    # 以降の hooks.json / hooks / skills の symlink が張られず、部分適用のまま
    # 「成功したつもり」になるため、warn に留めて残りを継続する。
    # config.toml の反映が必要なときはユーザーが sandbox 外で実行する。
    if [[ -f "$DOTFILES_DIR/codex/config.toml" ]]; then
        if ! bash "$SCRIPT_DIR/codex-merge-config.sh" \
            "$DOTFILES_DIR/codex/config.toml" \
            "$codex_home/config.toml"; then
            warn "Skipped $codex_home/config.toml merge (write denied?). Run 'bash scripts/codex-merge-config.sh codex/config.toml \"$codex_home/config.toml\"' outside the sandbox to apply it."
        fi
    fi

    if [[ -f "$DOTFILES_DIR/codex/hooks.json" ]]; then
        link_file "$DOTFILES_DIR/codex/hooks.json" "$codex_home/hooks.json"
    fi

    if [[ -d "$DOTFILES_DIR/codex/hooks" ]]; then
        link_file "$DOTFILES_DIR/codex/hooks" "$codex_home/hooks"
    fi

    # 旧配置 ~/.codex/skills も codex は読み続けるため、そこに残る repo 向け link を外さないと同名 skill が二重に載る
    if [[ -d "$DOTFILES_DIR/codex/skills" ]]; then
        if [[ -L "$codex_home/skills" ]]; then
            rm "$codex_home/skills"
        else
            for legacy in "$codex_home/skills"/*; do
                if [[ -L "$legacy" && "$(readlink "$legacy")" == "$DOTFILES_DIR/codex/skills/"* ]]; then
                    rm "$legacy"
                fi
            done
        fi
        for skill_path in "$DOTFILES_DIR/codex/skills"/*/; do
            [[ -d "$skill_path" ]] || continue
            # link_file 既定の退避先 (同じ階層の .backup) は codex が skill として読んでしまう
            link_file "${skill_path%/}" "$HOME/.agents/skills/$(basename "$skill_path")" "$HOME/.agents/skills-backup"
        done
    fi
fi

info "All symlinks created successfully!"
