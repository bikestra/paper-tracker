#!/usr/bin/env bash
# SessionStart hook: installs gcloud CLI and cloud-sql-proxy if either is
# missing, so a fresh claude.ai/code cloud session has what this repo's
# deploy workflow needs (see CLAUDE.md): docker build -> gcloud run deploy,
# plus cloud-sql-proxy + alembic to run migrations against Cloud SQL.
#
# No-op (prints and exits) if both are already on PATH - e.g. on a local
# machine where they're normally installed via Homebrew/apt already.
#
# Never fails the session: on any install error this logs a warning and
# keeps going rather than blocking SessionStart.
set -uo pipefail

log() { echo "[setup-cloud-deploy-tools] $*"; }

# Pick an install dir that's actually on PATH for every shell (not just
# interactive ones - SessionStart hooks and later tool-call shells may not
# source ~/.bashrc). Prefer a system location if writable or sudo-able;
# fall back to a user-local dir plus best-effort rc-file PATH exports.
pick_bin_dir() {
    if [ -w /usr/local/bin ]; then
        echo /usr/local/bin
        return
    fi
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        echo /usr/local/bin
        return
    fi
    mkdir -p "$HOME/.local/bin"
    echo "$HOME/.local/bin"
}

BIN_DIR="$(pick_bin_dir)"
mkdir -p "$BIN_DIR" 2>/dev/null || true

ensure_path_exported() {
    # $1 = directory to ensure is on PATH, for this process and (best-effort)
    # future shells that source one of these rc files.
    dir="$1"
    case ":$PATH:" in
        *":$dir:"*) ;;
        *) export PATH="$dir:$PATH" ;;
    esac
    for rc in "$HOME/.bashrc" "$HOME/.profile" "$HOME/.zshrc"; do
        [ -f "$rc" ] || continue
        grep -qF "$dir" "$rc" 2>/dev/null || echo "export PATH=\"$dir:\$PATH\"" >> "$rc"
    done
}
ensure_path_exported "$BIN_DIR"

place_binary() {
    # $1 = source file (already executable), $2 = target name in BIN_DIR
    if [ -w "$BIN_DIR" ]; then
        mv "$1" "$BIN_DIR/$2"
    else
        sudo mv "$1" "$BIN_DIR/$2"
    fi
}

# --- cloud-sql-proxy ---
if command -v cloud-sql-proxy >/dev/null 2>&1; then
    log "cloud-sql-proxy already present: $(command -v cloud-sql-proxy)"
else
    log "installing cloud-sql-proxy..."
    tmp="$(mktemp)"
    url="https://github.com/GoogleCloudPlatform/cloud-sql-proxy/releases/latest/download/cloud-sql-proxy.linux.amd64"
    if curl -fsSL -o "$tmp" "$url"; then
        chmod +x "$tmp"
        if place_binary "$tmp" cloud-sql-proxy; then
            log "cloud-sql-proxy installed to $BIN_DIR/cloud-sql-proxy"
        else
            log "WARNING: downloaded cloud-sql-proxy but could not place it in $BIN_DIR (no write access and no sudo)"
            rm -f "$tmp"
        fi
    else
        log "WARNING: failed to download cloud-sql-proxy from $url"
        rm -f "$tmp"
    fi
fi

# --- gcloud CLI ---
if command -v gcloud >/dev/null 2>&1; then
    log "gcloud already present: $(command -v gcloud)"
else
    log "installing gcloud CLI..."
    install_root="$HOME/.gcloud-sdk"
    if curl -fsSL https://sdk.cloud.google.com -o /tmp/gcloud-install.sh \
        && bash /tmp/gcloud-install.sh --disable-prompts --install-dir="$install_root" >/tmp/gcloud-install.log 2>&1; then
        gcloud_bin="$install_root/google-cloud-sdk/bin/gcloud"
        if [ -x "$gcloud_bin" ]; then
            if ln -sf "$gcloud_bin" "$BIN_DIR/gcloud" 2>/dev/null || sudo ln -sf "$gcloud_bin" "$BIN_DIR/gcloud" 2>/dev/null; then
                log "gcloud installed, symlinked into $BIN_DIR/gcloud"
            else
                ensure_path_exported "$install_root/google-cloud-sdk/bin"
                log "gcloud installed to $install_root (couldn't symlink into $BIN_DIR; added to PATH via shell rc files instead)"
            fi
        else
            log "WARNING: gcloud install script ran but binary not found at $gcloud_bin - see /tmp/gcloud-install.log"
        fi
    else
        log "WARNING: gcloud install failed - see /tmp/gcloud-install.log"
    fi
fi

log "reminder: deploy secrets (DB_PASS, APP_PASSWORD, SESSION_SECRET, OPENAI_API_KEY, CLOUD_SQL_CONNECTION) live in this repo's gitignored deploy.sh locally - a fresh cloud clone won't have them. Set them as env vars in this cloud environment's configuration instead."

exit 0
