# container on Intel (x86_64) Macs

This fork of [apple/container](https://github.com/apple/container) runs on Intel Macs with
macOS 26: Linux `amd64` containers on Virtualization.framework. Upstream supports Apple silicon
only. It uses the [soylent-io/containerization](https://github.com/soylent-io/containerization)
fork, whose `README.x86_64.md` and `openspec/reference/intel-host/` hold the details.

## Requirements

- An Intel Mac with hardware virtualization (`sysctl kern.hv_support` prints 1) and macOS 26.
  Tested on a 2020 MacBook Pro (Core i5) with macOS 26.7. macOS 15 is untested.
- Internet access on first start, to download the kernel (about 10 MB) and the images.

## Install

1. Download `container-<version>-x86_64-installer-signed.pkg` from the
   [releases](https://github.com/soylent-io/container/releases). It is signed and notarized.
2. Install it (double-click, or):
   ```sh
   sudo installer -pkg container-<version>-x86_64-installer-signed.pkg -target /
   ```
3. Start the system and install the default kernel:
   ```sh
   container system start --enable-kernel-install
   ```
4. Check: `container run --rm alpine uname -m` prints `x86_64`.

## What differs on Intel

| | Apple silicon | Intel |
|---|---|---|
| Default kernel | Linux 6.18.67 arm64, `vmlinux` | Linux 6.18.67 amd64, `vmlinuz` (bzImage) |
| Containers | `linux/arm64`; `linux/amd64` with Rosetta | `linux/amd64` only |
| `container build` | arm64; amd64 with Rosetta | amd64; other platforms (`--arch arm64`) with QEMU, slower |
| `[build] rosetta` | `true` | `false`; Rosetta does not exist on Intel |
| `--virtualization` (nested) | M3 and later | not available |

Images, on both: the init image `ghcr.io/soylent-io/containerization/vminit` and the builder
image `ghcr.io/soylent-io/container-builder-shim/builder`, both multi-platform. A custom kernel
on Intel must be a bzImage (`vmlinuz`): Virtualization.framework on Intel does not boot an ELF
`vmlinux`.

## Other changes from upstream

These apply on Apple silicon too.

- **Kernel with `CONFIG_INET_DIAG`.** The default kernel is Containerization's own
  (`kernel/config-*`, Linux 6.18.67), published with the
  [soylent-io/containerization](https://github.com/soylent-io/containerization/releases)
  `-multiarch` releases, instead of Kata's. Kata's lacks `CONFIG_INET_DIAG`, so Lima's guest
  agent finds no listening ports and forwards none (lima-vm/lima#5992). Upstream:
  apple/containerization#1046, apple/container#2632, kata-containers/kata-containers#14669.
  `container system start` installs a kernel only when none is installed: after upgrading, run
  `container system kernel set --recommended`. The old kernel stays in the kernels directory
  until you delete it. If your `[kernel]` config, merged across its files, sets `binaryPath` or
  `url`, it must set all three keys (`binaryPath`, `url`, `digest`): the defaults name the new
  archive.
- **vmnet bridges stay pinned** (apple/container#2357 by thomasjm, with fixes). Each network
  holds one vmnet interface for its lifetime, so vmnet doesn't destroy its bridge and reuse it
  for another network (apple/container#2051). A recycled bridge can wedge macOS Internet
  Sharing, after which every `container` command hangs until it is restarted
  (apple/container#2275). Idle networks keep their bridge, routes and NAT rules up. The network
  helper stops the interface on every exit, within a few seconds.

## Build

As upstream ([BUILDING.md](./BUILDING.md)), natively on the Intel Mac, with these differences:

- `make release` builds x86_64 binaries. The cluster plugin bundles `cluster-shim`, a Linux
  binary, built for the host's architecture by default: `make -C cluster-shim build-native` on
  an x86_64 Linux host with the Static Linux SDK (as the release workflow does),
  or `make -C cluster-shim build` in a Linux container. Pass
  `CLUSTER_SHIM_BINARY=cluster-shim/bin/cluster-shim` to `make release`.
- `make test` needs Swift Testing, which the Command Line Tools lack: use Xcode or a swift.org
  toolchain (`swiftly install 6.3`), e.g. `make test SWIFT=$HOME/.swiftly/bin/swift`.
- `make release-signed` builds a signed, notarized and stapled package. It needs Developer ID
  Application and Installer identities and an App Store Connect API key: copy `dot.env` to
  `.env` and fill it in. `scripts/push-signing-secrets.sh` uploads the same settings to GitHub
  Actions.

## Releases

Tags `<upstream version>-multiarch.N` (e.g. `1.7.1-multiarch.1`) run
`.github/workflows/release-intel.yml`: `cluster-shim` on GitHub-hosted Ubuntu, the package on
GitHub's `macos-15-intel` (Swift 6.3.3 from swift.org with Xcode's SDK), signed and notarized
when the signing secrets are set, and a draft prerelease with the package. A push to
`intel-host` builds unsigned, which fills the caches that tag runs restore.
