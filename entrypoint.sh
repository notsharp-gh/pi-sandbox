#!/bin/sh
# pi-sandbox entrypoint — guarantee pi's pinned Node, then exec pi.
#
# Normal case: podman seeds a fresh pi-asdf volume from the image's baked
# /opt/asdf (copy-on-first-use), so the pinned Node is already present and
# this script only execs pi.
#
# Bootstrap case (volume cleared, podman without copy-on-first-use, or the
# pin was bumped in an image rebuild): install the pinned Node into the
# volume first — network required, once; cached for every later session.
#
# Passthrough: arguments after a literal `--` run a command instead of pi,
# e.g. `podman run pi-sandbox -- node -e '...'` (used by pi_setup.sh).

set -eu

pinned_node="$(awk '$1 == "nodejs" { print $2; exit }' /root/.tool-versions)"
if [ -z "$pinned_node" ]; then
    echo "pi-sandbox: no nodejs pin found in /root/.tool-versions" >&2
    exit 1
fi

node_bin="${ASDF_DATA_DIR:-/opt/asdf}/installs/nodejs/${pinned_node}/bin/node"

if [ ! -x "$node_bin" ]; then
    echo "pi-sandbox: nodejs ${pinned_node} missing from asdf volume — installing (network, once)..." >&2
    asdf plugin add nodejs https://github.com/asdf-vm/asdf-nodejs.git 2>/dev/null || true
    asdf install nodejs "$pinned_node"
fi

if [ "${1:-}" = "--" ]; then
    shift
    exec "$@"
fi

# pi runs on the pinned Node, bypassing asdf shims on purpose: a project's
# .tool-versions selects runtimes for the session's node/npm — never for pi.
exec "$node_bin" /opt/pi/bin/pi "$@"
