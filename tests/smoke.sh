#!/bin/sh
# tests/smoke.sh — end-to-end smoke tests for the pi-sandbox image and wrapper.
#
# Verifies the invariants that matter after a change (pin bumps, entrypoint,
# asdf resolution, policy install, volume seeding, setup guard) against the
# real podman and the real pi-sandbox image. Uses throwaway volumes and
# scratch directories only — never touches pi-agent-home / pi-npm-global /
# pi-asdf or your project directories.
#
# usage: tests/smoke.sh [--no-build]
#   (default: builds the image if missing; --no-build: require it to exist)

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

SCRIPT_DIR=$(resolve_dir "$0")   # .../tests
ROOT=$(dirname "$SCRIPT_DIR")    # repo root
IMAGE=pi-sandbox

BUILD=1
case "${1:-}" in
    --no-build) BUILD=0 ;;
    "") ;;
    *) echo "usage: tests/smoke.sh [--no-build]" >&2; exit 2 ;;
esac

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n' "$1"
}

# check NAME EXPECTED CMD... — passes when CMD's combined output contains
# EXPECTED (fixed-string match) and CMD exits zero.
check() {
    _name=$1; _expect=$2; shift 2
    if _out=$("$@" 2>&1); then
        if printf '%s' "$_out" | grep -qF -- "$_expect"; then
            ok "$_name"
        else
            fail "$_name (missing '$_expect'; got: $(printf '%s' "$_out" | head -c 200))"
        fi
    else
        _rc=$?
        fail "$_name (exit $_rc: $(printf '%s' "$_out" | head -c 200))"
    fi
}

# Scratch resources (unique names so parallel runs don't collide)
SCRATCH=$(mktemp -d)
AGENT_VOL="pi-smoke-agent-$$"
ASDF_VOL="pi-smoke-asdf-$$"
cleanup() {
    podman volume rm "$AGENT_VOL" "$ASDF_VOL" >/dev/null 2>&1 || true
    rm -rf "$SCRATCH"
}
trap cleanup EXIT INT TERM

# Expected pins, parsed from the Dockerfile so the tests track pin bumps
PI_VERSION=$(sed -n 's/^ARG PI_VERSION=//p' "$ROOT/Dockerfile.pi")
NODE_VERSION=$(sed -n 's/^ARG NODE_VERSION=//p' "$ROOT/Dockerfile.pi")
ASDF_VERSION=$(sed -n 's/^ARG ASDF_VERSION=//p' "$ROOT/Dockerfile.pi")
if [ -z "$PI_VERSION" ] || [ -z "$NODE_VERSION" ] || [ -z "$ASDF_VERSION" ]; then
    echo "smoke: could not parse ARG pins from Dockerfile.pi" >&2
    exit 1
fi

if ! podman image inspect "$IMAGE" >/dev/null 2>&1; then
    if [ "$BUILD" -eq 1 ]; then
        echo "smoke: image $IMAGE missing — building..."
        podman build -t "$IMAGE" -f "$ROOT/Dockerfile.pi" "$ROOT"
    else
        echo "smoke: image $IMAGE missing (run without --no-build to build it)" >&2
        exit 1
    fi
fi

echo "smoke: image=$IMAGE pi=$PI_VERSION node=$NODE_VERSION asdf=$ASDF_VERSION"
echo

# 1. Entrypoint: pinned Node -> pi (no volumes mounted; baked /opt/asdf used)
check "entrypoint execs pi on pinned Node" "$PI_VERSION" \
    podman run --rm "$IMAGE" --version

# 2. Entrypoint `--` passthrough: node resolves via shims + home-default pin
check "passthrough node matches pin" "v$NODE_VERSION" \
    podman run --rm "$IMAGE" -- node -e 'console.log(process.version)'

# 3. asdf core version
check "asdf core version" "$ASDF_VERSION" \
    podman run --rm --entrypoint asdf "$IMAGE" version

# 4. Default pin resolution: no .tool-versions in cwd chain -> /root/.tool-versions
check "default pin resolved from /root/.tool-versions" "/root/.tool-versions" \
    podman run --rm --entrypoint sh "$IMAGE" -c 'cd /tmp && asdf current nodejs'
check "default pin version" "$NODE_VERSION" \
    podman run --rm --entrypoint sh "$IMAGE" -c 'cd /tmp && asdf current nodejs'

# 5. Project pin resolution: a project's .tool-versions wins over the default
PROJ="$SCRATCH/proj"
mkdir -p "$PROJ"
printf 'nodejs %s\n' "$NODE_VERSION" > "$PROJ/.tool-versions"
check "project .tool-versions wins" "/proj/.tool-versions" \
    podman run --rm -v "$PROJ:/proj" -w /proj --entrypoint sh "$IMAGE" \
        -c 'asdf current nodejs'

# 6. AGENTS.md policy install — replicates pi_setup.sh step 7 against a
#    scratch volume (real volumes are never touched)
POLICY_SNIPPET='
    if [ ! -f /root/.pi/agent/AGENTS.md ]; then
        cp /src/AGENTS.md /root/.pi/agent/AGENTS.md
        echo installed
    elif [ "$(sha256sum < /root/.pi/agent/AGENTS.md)" = "$(sha256sum < /src/AGENTS.md)" ]; then
        echo same
    else
        echo differs
    fi
'
check "policy installs into fresh agent volume" "installed" \
    podman run --rm -v "$AGENT_VOL:/root/.pi/agent" -v "$ROOT/agent:/src:ro" \
        --entrypoint sh "$IMAGE" -c "$POLICY_SNIPPET"
check "policy re-run is in sync" "same" \
    podman run --rm -v "$AGENT_VOL:/root/.pi/agent" -v "$ROOT/agent:/src:ro" \
        --entrypoint sh "$IMAGE" -c "$POLICY_SNIPPET"
podman run --rm -v "$AGENT_VOL:/a" --entrypoint sh "$IMAGE" \
    -c 'echo "# local edit" >> /a/AGENTS.md' >/dev/null
check "policy reports differing volume copy" "differs" \
    podman run --rm -v "$AGENT_VOL:/root/.pi/agent" -v "$ROOT/agent:/src:ro" \
        --entrypoint sh "$IMAGE" -c "$POLICY_SNIPPET"
check "policy never clobbers volume edits" "# local edit" \
    podman run --rm -v "$AGENT_VOL:/a" --entrypoint grep "$IMAGE" \
        "# local edit" /a/AGENTS.md

# 7. Fresh pi-asdf volume is seeded from the image with no network at all
#    (podman copies image content into a fresh empty volume; the entrypoint
#    then finds the pinned Node without any download)
check "fresh pi-asdf volume seeds offline" "$PI_VERSION" \
    podman run --rm --network none -v "$ASDF_VOL:/opt/asdf" "$IMAGE" --version

# 8. Setup guard (.setup-done) — host-side logic mirror + drift checks
GUARD_DIR="$SCRATCH/guard"
guard_warns() {
    [ ! -f "$GUARD_DIR/.setup-done" ] || [ "$GUARD_DIR/pi_setup.sh" -nt "$GUARD_DIR/.setup-done" ]
}
mkdir -p "$GUARD_DIR"
if guard_warns; then ok "guard warns when setup not run"; else fail "guard warns when setup not run"; fi
: > "$GUARD_DIR/pi_setup.sh"
touch "$GUARD_DIR/.setup-done"
if guard_warns; then fail "guard silent when setup is fresh"; else ok "guard silent when setup is fresh"; fi
touch "$GUARD_DIR/pi_setup.sh"
if guard_warns; then ok "guard warns when pi_setup.sh changed"; else fail "guard warns when pi_setup.sh changed"; fi

# Guard consistency: both scripts must reference the same marker file
grep -q "\.setup-done" "$ROOT/pi.sh" \
    && ok "pi.sh references .setup-done" \
    || fail "pi.sh references .setup-done"
grep -q "touch .*\.setup-done" "$ROOT/pi_setup.sh" \
    && ok "pi_setup.sh writes .setup-done" \
    || fail "pi_setup.sh writes .setup-done"

# 9. Version-literal consistency: the README must track the ARG pin
#    (pi bump keeps them in sync; this catches manual drift)
check "README badge tracks PI_VERSION" "pi-$PI_VERSION-blue" \
    sh -c "grep -o 'pi-[0-9][0-9.]*-blue' '$ROOT/README.org' | head -1"
check "README table tracks PI_VERSION" "pi $PI_VERSION (pinned)" \
    sh -c "grep -o 'pi [0-9][0-9.]* (pinned)' '$ROOT/README.org' | head -1"

# 10. Login-shell PATH: Debian's /etc/profile resets PATH for `bash -lc`;
#     /etc/profile.d restores the tool dirs (pi-web services spawn commands
#     through a non-interactive login shell, so node/npm/pi must resolve)
check "login shell finds node npm pi" "LOGIN_PATH_OK" \
    podman run --rm --entrypoint bash "$IMAGE" -lc \
        'command -v node >/dev/null && command -v npm >/dev/null && command -v pi >/dev/null && echo LOGIN_PATH_OK'

# 11. pi-web units (quadlets) consistency: the session daemon and web
#     server units each mount the sandbox volumes + pi-web-data and use the
#     entrypoint `--` passthrough; the web unit publishes loopback-only,
#     orders after the sessiond unit, and pi_setup.sh installs both
check "pi-web sessiond unit consistent (volumes, passthrough)" "PI_WEB_UNIT_OK" \
    sh -c "grep -q 'Volume=pi-agent-home:/root/.pi/agent' '$ROOT/pi-web-sessiond.container' \
        && grep -q 'Volume=pi-npm-global:/opt/npm-global' '$ROOT/pi-web-sessiond.container' \
        && grep -q 'Volume=pi-asdf:/opt/asdf' '$ROOT/pi-web-sessiond.container' \
        && grep -q 'Volume=pi-web-data:/root/.pi-web' '$ROOT/pi-web-sessiond.container' \
        && grep -q '^Exec=-- ' '$ROOT/pi-web-sessiond.container' \
        && echo PI_WEB_UNIT_OK"
check "pi-web web unit consistent (volumes, passthrough, port, ordering)" "PI_WEB_UNIT_OK" \
    sh -c "grep -q 'Volume=pi-agent-home:/root/.pi/agent' '$ROOT/pi-web.container' \
        && grep -q 'Volume=pi-npm-global:/opt/npm-global' '$ROOT/pi-web.container' \
        && grep -q 'Volume=pi-asdf:/opt/asdf' '$ROOT/pi-web.container' \
        && grep -q 'Volume=pi-web-data:/root/.pi-web' '$ROOT/pi-web.container' \
        && grep -q '^Exec=-- ' '$ROOT/pi-web.container' \
        && grep -q 'PublishPort=127.0.0.1:8504:8504' '$ROOT/pi-web.container' \
        && grep -q 'pi-web-sessiond.container' '$ROOT/pi-web.container' \
        && echo PI_WEB_UNIT_OK"
check "pi_setup.sh installs the pi-web units" "pi-web-sessiond" \
    sh -c "grep -q 'pi-web-sessiond.container' '$ROOT/pi_setup.sh' && echo pi-web-sessiond"

# 12. pi web subcommand wiring: dispatch case, health/status function,
#     completion entry, and help text all present
check "pi.sh exposes the pi web subcommand" "PI_WEB_SUBCMD_OK" \
    sh -c "grep -q '^    web)' '$ROOT/pi.sh' \
        && grep -q 'web_pi()' '$ROOT/pi.sh' \
        && grep -q 'bump build sync web help' '$ROOT/pi.sh' \
        && grep -q 'pi web <verb>' '$ROOT/pi.sh' \
        && echo PI_WEB_SUBCMD_OK"

# 13. fd for the @ file picker: Debian's fd-find ships the binary as
#     fdfind, which pi detects via systemBinaryNames
check "fd present for @ file picker" "fdfind" \
    podman run --rm --entrypoint sh "$IMAGE" -c 'command -v fdfind || command -v fd'

# 14. pi-web project mounts: no home mount in the units (opt-in hybrid),
#     and the registration (drop-in + allowlist) is wired into pi.sh and
#     pi_setup.sh
check "pi-web units mount no home by default" "NO_HOME_MOUNT" \
    sh -c "! grep -q 'Volume=%h' '$ROOT/pi-web.container' \
        && ! grep -q 'Volume=%h' '$ROOT/pi-web-sessiond.container' \
        && echo NO_HOME_MOUNT"
check "pi web project registration wired" "WEB_PROJECTS_OK" \
    sh -c "grep -q '50-projects.conf' '$ROOT/pi.sh' \
        && grep -qF '[Container]' '$ROOT/pi.sh' \
        && grep -q 'web_registry_add' '$ROOT/pi.sh' \
        && grep -q 'projects.json' '$ROOT/pi.sh' \
        && grep -q 'web_wait_health' '$ROOT/pi.sh' \
        && ! grep -q 'WEB_CFG_ADD' '$ROOT/pi.sh' \
        && grep -q 'container.d' '$ROOT/pi_setup.sh' \
        && echo WEB_PROJECTS_OK"

echo
echo "smoke: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
