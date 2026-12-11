#!/bin/sh
# pi_setup.sh — one-time bootstrap for the pi container wrapper.
# Safe to re-run any number of times: every step is guarded and idempotent.
#
# Package installation (step 7) is driven by packages.txt in this directory:
#   ./pi_setup.sh                  # auto: install every uncommented entry
#   ./pi_setup.sh --packages a,b   # install only the named sources
#   ./pi_setup.sh --no-packages    # skip package installation
#   ./pi_setup.sh --interactive    # pick packages interactively (TTY)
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
PACKAGES_FILE="$SCRIPT_DIR/packages.txt"

usage() {
    cat <<'USAGE'
usage: ./pi_setup.sh [--packages a,b | --no-packages | --interactive]

Package installation (step 7) is driven by packages.txt:
  (none)          auto: install every uncommented packages.txt entry
  --packages a,b  install only the named sources (must exist in packages.txt)
  --no-packages   skip package installation
  --interactive   pick packages interactively (requires a terminal)
  --sync          reconcile packages.txt with installed packages (volume)
USAGE
}

# 0. Parse optional flags for the package step (step 7)
PKG_MODE=auto     # auto | interactive | skip
PKG_SELECTED=
while [ $# -gt 0 ]; do
    case $1 in
        --interactive)
            if [ "$PKG_MODE" != auto ] || [ -n "$PKG_SELECTED" ]; then
                echo "error: --interactive cannot be combined with other package flags" >&2
                exit 2
            fi
            PKG_MODE=interactive ;;
        --sync)
            if [ "$PKG_MODE" != auto ] || [ -n "$PKG_SELECTED" ]; then
                echo "error: --sync cannot be combined with other package flags" >&2
                exit 2
            fi
            PKG_MODE=sync ;;
        --no-packages)
            if [ "$PKG_MODE" != auto ] || [ -n "$PKG_SELECTED" ]; then
                echo "error: --no-packages cannot be combined with other package flags" >&2
                exit 2
            fi
            PKG_MODE=skip ;;
        --packages)
            if [ "$PKG_MODE" != auto ] || [ -n "$PKG_SELECTED" ]; then
                echo "error: --packages cannot be combined with other package flags" >&2
                exit 2
            fi
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                echo "error: --packages requires a comma-separated list" >&2
                exit 2
            fi
            PKG_SELECTED=$2
            shift ;;
        -h|--help)
            usage
            exit 0 ;;
        *)
            echo "error: unknown flag: $1" >&2
            usage
            exit 2 ;;
    esac
    shift
done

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
    git -C "$SCRIPT_DIR" add pi.sh pi_setup.sh Dockerfile.pi .gitignore packages.txt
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

# 7. Install pi packages from packages.txt (inside the container; state on the volume)
PKG_FAILED=0
PKG_T_ALL= PKG_T_OPT= PKG_T_SEL= PKG_T_PICK=
trap 'rm -f "$PKG_T_ALL" "$PKG_T_OPT" "$PKG_T_SEL" "$PKG_T_PICK"' EXIT

install_one_package() {
    pkg=$1
    if podman run --rm -v pi-agent-home:/root/.pi/agent -e PKG_CHECK="$pkg" pi-sandbox \
        sh -c 'grep -qF "\"$PKG_CHECK\"" /root/.pi/agent/settings.json 2>/dev/null'; then
        echo "packages: $pkg already installed"
        return 0
    fi
    echo "packages: installing $pkg ..."
    podman run --rm -v pi-agent-home:/root/.pi/agent pi-sandbox pi install "$pkg"
}

sync_packages_file() {
    declarations=$(podman run --rm -v pi-agent-home:/root/.pi/agent pi-sandbox \
        node -e 'const s = require("/root/.pi/agent/settings.json"); const p = s.packages || []; if (!Array.isArray(p)) { console.error("settings.json: packages is not an array"); process.exit(1); } p.forEach((x) => console.log(x));') || {
        echo "error: failed to read package declarations from the volume" >&2
        exit 1
    }

    tmp_new=$PKG_T_PICK
    summary_added=0
    summary_adopted=0

    while IFS= read -r line || [ -n "$line" ]; do
        stripped=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        if [ -z "$stripped" ]; then
            printf '%s\n' "$line" >> "$tmp_new"
            continue
        fi
        case $stripped in
            \#*)
                entry=$(printf '%s' "$stripped" | sed 's/^#[[:space:]]*//')
                case $entry in
                    npm:*|git:*|https://*|http://*|./*|../*)
                        if [ -n "$declarations" ] && printf '%s\n' "$declarations" | grep -qxF -e "$entry"; then
                            printf '%s\n' "$entry" >> "$tmp_new"
                            summary_adopted=$((summary_adopted + 1))
                        else
                            printf '%s\n' "$line" >> "$tmp_new"
                        fi
                        ;;
                    *)
                        printf '%s\n' "$line" >> "$tmp_new"
                        ;;
                esac
                ;;
            *)
                printf '%s\n' "$stripped" >> "$tmp_new"
                ;;
        esac
    done < "$PACKAGES_FILE"

    if [ -n "$declarations" ]; then
        while IFS= read -r decl; do
            [ -n "$decl" ] || continue
            if grep -qxF -e "$decl" "$tmp_new" >/dev/null 2>&1; then
                continue
            fi
            printf '%s\n' "$decl" >> "$tmp_new"
            summary_added=$((summary_added + 1))
        done <<EOF_DECL
$declarations
EOF_DECL
    fi

    if [ "$summary_added" -eq 0 ] && [ "$summary_adopted" -eq 0 ]; then
        echo "packages: packages.txt already in sync with installed packages"
        return 0
    fi
    mv "$tmp_new" "$PACKAGES_FILE"
    echo "packages: synced packages.txt with installed packages (+ added: $summary_added, ~ adopted: $summary_adopted)"
    echo "packages: packages.txt is tracked — review with: git diff packages.txt"
}

install_packages_step() {
    PKG_T_ALL=$(mktemp)
    PKG_T_OPT=$(mktemp)
    PKG_T_SEL=$(mktemp)
    PKG_T_PICK=$(mktemp)

    if [ ! -f "$PACKAGES_FILE" ]; then
        echo "packages: $PACKAGES_FILE not found, skipping package step"
        return 0
    fi

    if [ "$PKG_MODE" = sync ]; then
        sync_packages_file
        return 0
    fi

    # Parse packages.txt: uncommented lines -> PKG_T_ALL (defaults),
    # commented lines -> PKG_T_OPT (optional entries, offered by the picker).
    while IFS= read -r line || [ -n "$line" ]; do
        stripped=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -n "$stripped" ] || continue
        case $stripped in
            \#*)
                entry=$(printf '%s' "$stripped" | sed 's/^#[[:space:]]*//')
                case $entry in
                    npm:*|git:*|https://*|http://*|./*|../*)
                        printf '%s\n' "$entry" >> "$PKG_T_OPT"
                        ;;
                esac
                ;;
            *)
                printf '%s\n' "$stripped" >> "$PKG_T_ALL"
                ;;
        esac
    done < "$PACKAGES_FILE"

    if [ "$PKG_MODE" = interactive ]; then
        if [ ! -t 0 ]; then
            echo "error: --interactive requires a terminal" >&2
            exit 2
        fi
        cat "$PKG_T_ALL" "$PKG_T_OPT" > "$PKG_T_PICK"
        total=$(grep -c . "$PKG_T_PICK" || true)
        if [ "$total" -eq 0 ]; then
            echo "packages: packages.txt has no entries, nothing to install"
            return 0
        fi
        echo "packages: select packages to install"
        i=0
        while IFS= read -r entry; do
            i=$((i + 1))
            if grep -qxF -e "$entry" "$PKG_T_ALL"; then
                echo "  $i) [x] $entry"
            else
                echo "  $i) [ ] $entry   (optional)"
            fi
        done < "$PKG_T_PICK"

        n_all=$(grep -c . "$PKG_T_ALL" || true)
        default_nums=
        i=0
        while [ "$i" -lt "$n_all" ]; do
            i=$((i + 1))
            default_nums="$default_nums$i,"
        done
        default_nums=$(printf '%s' "$default_nums" | sed 's/,$//')

        while :; do
            if [ -n "$default_nums" ]; then
                printf 'Numbers to install (comma-separated), "all", or Enter for defaults [%s]: ' "$default_nums"
            else
                printf 'Numbers to install (comma-separated) or "all": '
            fi
            answer=
            read -r answer || answer=
            case ${answer:-} in
                "")  selected_nums=$default_nums; break ;;
                all) selected_nums=$(awk '{printf "%s%s", (NR > 1 ? "," : ""), NR}' "$PKG_T_PICK"); break ;;
            esac
            ok=1
            for num in $(printf '%s' "$answer" | tr ',' ' '); do
                case $num in
                    ''|*[!0-9]*) ok=0 ;;
                    *) [ "$num" -ge 1 ] && [ "$num" -le "$total" ] || ok=0 ;;
                esac
                [ "$ok" -eq 1 ] || break
            done
            if [ "$ok" -eq 1 ]; then
                break
            fi
            echo "invalid selection, try again"
        done

        : > "$PKG_T_SEL"
        for num in $(printf '%s' "$selected_nums" | tr ',' ' '); do
            pkg=$(sed -n "${num}p" "$PKG_T_PICK")
            grep -qxF -e "$pkg" "$PKG_T_SEL" || printf '%s\n' "$pkg" >> "$PKG_T_SEL"
        done
    elif [ "$PKG_MODE" = skip ]; then
        echo "packages: skipped (--no-packages)"
        return 0
    else
        # auto: everything uncommented; --packages selects a validated subset
        cp "$PKG_T_ALL" "$PKG_T_SEL"
        if [ -n "$PKG_SELECTED" ]; then
            : > "$PKG_T_SEL"
            for name in $(printf '%s' "$PKG_SELECTED" | tr ',' ' '); do
                [ -n "$name" ] || continue
                found=0
                for cand in "$name" "npm:$name"; do
                    if grep -qxF -e "$cand" "$PKG_T_ALL" || grep -qxF -e "$cand" "$PKG_T_OPT"; then
                        grep -qxF -e "$cand" "$PKG_T_SEL" || printf '%s\n' "$cand" >> "$PKG_T_SEL"
                        found=1
                        break
                    fi
                done
                if [ "$found" -ne 1 ]; then
                    echo "error: unknown package: $name" >&2
                    echo "packages.txt entries:" >&2
                    sed 's/^/  /' "$PKG_T_ALL" >&2
                    sed 's/^/  # /' "$PKG_T_OPT" >&2
                    exit 2
                fi
            done
        fi
        if [ ! -s "$PKG_T_SEL" ]; then
            echo "packages: nothing to install (packages.txt has no uncommented entries)"
            return 0
        fi
    fi

    if [ ! -s "$PKG_T_SEL" ]; then
        echo "packages: nothing selected"
        return 0
    fi

    while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        install_one_package "$pkg" || PKG_FAILED=1
    done < "$PKG_T_SEL"
}

if command -v podman >/dev/null 2>&1; then
    install_packages_step
else
    echo "podman:   not found, skipping package install"
fi

echo
if [ "$PKG_FAILED" -ne 0 ]; then
    echo "Done (with package install errors). Run 'exec bash' to pick up bash completion in your current shell."
    exit 1
fi
echo "Done. Run 'exec bash' to pick up bash completion in your current shell."
