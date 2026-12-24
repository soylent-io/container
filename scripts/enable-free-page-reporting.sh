#!/bin/bash
# Copyright © 2026 Apple Inc. and the container project authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Lets the installed container-runtime-linux use free page reporting (`--memory-reclaim report`), by signing it
# ad hoc with com.apple.private.virtualization. Run it again after each install or update of container, while the
# container services are stopped.
# container-network-vmnet is signed ad hoc too: macOS attaches a VM only to a network created by the same team.
# macOS kills the runtime at launch, so no container starts, unless AMFI is off: this checks for that first.

set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-/usr/local}"
PLUGINS="$INSTALL_DIR/libexec/container/plugins"
RUNTIME="$PLUGINS/container-runtime-linux/bin/container-runtime-linux"
NETWORK="$PLUGINS/container-network-vmnet/bin/container-network-vmnet"
LIBRARY="/Library/Application Support/virtualization-madv-free/libvzunmap.dylib"

fail() { echo "Error: $*" >&2; exit 1; }

[ "$(uname -m)" = x86_64 ] || fail "free page reporting works only on Intel Macs"
for program in "$RUNTIME" "$NETWORK"; do
    [ -f "$program" ] || fail "$program not found: install container first"
    [ -w "$program" ] || fail "can't write $program: run this with sudo"
done
[ -f "$LIBRARY" ] || fail "$LIBRARY not found: see https://github.com/soylent-io/virtualization-madv-free"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# sign <program> <copy> [option...]: signs a copy with the program's own identifier and entitlements.
sign() {
    codesign -d --entitlements - --xml "$1" > "$tmp/entitlements" 2>/dev/null
    [ "$1" != "$RUNTIME" ] || plutil -replace 'com\.apple\.private\.virtualization' -bool true "$tmp/entitlements"
    cp "$1" "$2"
    codesign --force --sign - --preserve-metadata=identifier --entitlements "$tmp/entitlements" "${@:3}" "$2"
    "$2" --help >/dev/null 2>&1 || fail "macOS refuses to run the signed $(basename "$1"): AMFI must be off. Nothing was changed"
}
sign "$RUNTIME" "$tmp/runtime"
sign "$NETWORK" "$tmp/network" --options runtime
# A running container-network-vmnet would keep its old signature, and new containers would have no network.
! pgrep -qf '/container-(apiserver|network-vmnet|runtime-linux)( |$)' || fail "stop the services first: container system stop"
install -m 755 "$tmp/runtime" "$RUNTIME.new"
install -m 755 "$tmp/network" "$NETWORK.new"
trap '' INT TERM HUP
{ mv "$NETWORK.new" "$NETWORK" && mv "$RUNTIME.new" "$RUNTIME"; } || fail "only partly installed, so containers have no network: run this again"
echo "Enabled. After container system start, containers can use --memory-reclaim report."
