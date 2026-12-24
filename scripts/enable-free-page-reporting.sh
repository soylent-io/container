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
# ad hoc with com.apple.private.virtualization. Run it again after each install or update of container.
# macOS kills the program at launch, so no container starts, unless AMFI is off: this checks for that first.

set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-/usr/local}"
RUNTIME="$INSTALL_DIR/libexec/container/plugins/container-runtime-linux/bin/container-runtime-linux"
LIBRARY="/Library/Application Support/virtualization-madv-free/libvzunmap.dylib"

fail() { echo "Error: $*" >&2; exit 1; }

[ "$(uname -m)" = x86_64 ] || fail "free page reporting works only on Intel Macs"
[ -f "$RUNTIME" ] || fail "$RUNTIME not found: install container first"
[ -f "$LIBRARY" ] || fail "$LIBRARY not found: see https://github.com/soylent-io/virtualization-madv-free"
[ -w "$RUNTIME" ] || fail "can't write $RUNTIME: run this with sudo"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# What it's signed with, plus the private entitlement.
codesign -d --entitlements - --xml "$RUNTIME" > "$tmp/entitlements" 2>/dev/null
plutil -replace 'com\.apple\.private\.virtualization' -bool true "$tmp/entitlements"
cp "$RUNTIME" "$tmp/runtime"
codesign --force --sign - --preserve-metadata=identifier --entitlements "$tmp/entitlements" "$tmp/runtime"
"$tmp/runtime" --help >/dev/null 2>&1 || fail "macOS refuses to run the signed program: AMFI must be off. Nothing was changed"
install -m 755 "$tmp/runtime" "$RUNTIME.new"
mv "$RUNTIME.new" "$RUNTIME"
echo "Enabled. Containers started from now on can use --memory-reclaim report."
