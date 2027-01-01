#!/bin/sh
# Run the workflow and guest command tests from any working directory.
set -eu
cd "$(dirname "$0")/.."

if [ -z "${VIINOVI_VM_KERNEL:-}" ]; then
  release=$(uname -r)
  for image in "/usr/lib/modules/$release/vmlinuz" "/boot/vmlinuz-$release"; do
    if [ -f "$image" ] && [ -r "$image" ]; then
      VIINOVI_VM_KERNEL=$image
      break
    fi
  done
fi

VIINOVI_VIRTIOFS_SMOKE=${VIINOVI_VIRTIOFS_SMOKE:-1}
if [ "$VIINOVI_VIRTIOFS_SMOKE" != 1 ]; then
  echo "Set VIINOVI_VIRTIOFS_SMOKE=1 or unset it to run the guest tests." >&2
  exit 1
fi

# Reuse the checked paths, including executables discovered outside /usr/bin.
. ./Scripts/check-virtiofs-deps.sh
export BUSYBOX="$busybox" VIINOVI_VIRTIOFSD="$virtiofsd" VIINOVI_VM_KERNEL="$kernel"
export VIINOVI_VIRTIOFS_SMOKE

# The alignment test has its own archive and requires Minimap2.
MINIMAP2= sh Scripts/prepare-virtiofs-smoke.sh
mise run fingerprint
exec swift test --force-resolved-versions --filter 'virtioFSSmoke|guestCommandPreservesArguments'
