#!/bin/sh
# pi_setup.sh — one-time bootstrap for the pi container wrapper.
# Safe to re-run any number of times: every step is guarded and idempotent.
set -eu

resolve_dir() {
    _p=$1
    while [ -L "$_p" ]; do
        _dir=$(cd -P "$(dirname "$_p")" >/dev/null 2>&1 && pwd)
        _p=$(readlink "$_p")
        case $_p in
            /*) ;;
            *)  _p=$_dir/$_p ;;
        esac
    done
    cd -P "$(dirname "$_p")" >/dev/null 2>&1 && pwd
}

SCRIPT_DIR=$(resolve_dir "$0")

# 1. Wrapper on PATH: ~/.local/bin/pi -> this pi.sh (ln -sf cannot accumulate)
mkdir -p "$HOME/.local/bin"
ln -sf "$SCRIPT_DIR/pi.sh" "$HOME/.local/bin/pi"
echo "wrapper: $HOME/.local/bin/pi -> $SCRIPT_DIR/pi.sh"

# 2. Bash completion: append eval line once, guarded by its own command string
BASHRC="$HOME/.bashrc"
if [ -f "$BASHRC" ] && grep -qF 'pi --print-completion' "$BASHRC"; then
    echo "bashrc:   completion line already present"
elif [ -f "$BASHRC" ]; then
    printf '\n# pi wrapper bash completion\n%s\n' \
        'eval "$(pi --print-completion 2>/dev/null)"' >> "$BASHRC"
    echo "bashrc:   added completion line"
else
    printf '# pi wrapper bash completion\n%s\n' \
        'eval "$(pi --print-completion 2>/dev/null)"' > "$BASHRC"
    echo "bashrc:   created with completion line"
fi

# 3. Git repository (never touches project folders, only this wrapper dir)
if git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    echo "git:      repository already initialized"
else
    git -C "$SCRIPT_DIR" init -q
    echo "git:      initialized repository"
fi

# 4. Initial commit — skipped once HEAD exists; explicit file list only
if ! git -C "$SCRIPT_DIR" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    if ! git -C "$SCRIPT_DIR" config user.email >/dev/null 2>&1; then
        git -C "$SCRIPT_DIR" config user.name "pi-local"
        git -C "$SCRIPT_DIR" config user.email "pi@localhost"
    fi
    git -C "$SCRIPT_DIR" add pi.sh pi_setup.sh Dockerfile.pi .gitignore
    git -C "$SCRIPT_DIR" commit -q -m "Initial commit: containerized pi wrapper"
    echo "git:      created initial commit"
else
    echo "git:      HEAD exists, initial commit not needed"
fi

# 5. Keep the API key readable only by the owner
if [ -f "$SCRIPT_DIR/.env" ]; then
    chmod 600 "$SCRIPT_DIR/.env"
    echo "env:      permissions set to 600"
fi

# 6. Build the image only when it does not exist yet
if command -v podman >/dev/null 2>&1; then
    if podman image inspect pi-sandbox >/dev/null 2>&1; then
        echo "podman:   image pi-sandbox already present"
    else
        echo "podman:   building pi-sandbox image..."
        podman build -t pi-sandbox -f "$SCRIPT_DIR/Dockerfile.pi" "$SCRIPT_DIR"
    fi
else
    echo "podman:   not found, skipping image build"
fi

echo
echo "Done. Run 'exec bash' to pick up bash completion in your current shell."
