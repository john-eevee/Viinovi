#!/bin/sh
# Check the host prerequisites for the real-microVM smoke tests and print
# OS-specific installation hints for anything that is missing.
set -eu

problems=0
need_os_packages=0
need_toolchain=0
need_kvm=0
need_kernel=0
need_newer_virtiofsd=0
busybox=""
virtiofsd=""

say() { printf '%s\n' "$*"; }
ok() { printf '  ok       %s\n' "$*"; }
missing() { printf '  missing  %s\n' "$*"; problems=$((problems + 1)); }
note() { printf '           %s\n' "$*"; }

host_os=$(uname -s 2>/dev/null || echo unknown)
host_arch=$(uname -m 2>/dev/null || echo unknown)
distro_name=""
distro_id=""
distro_like=""
if [ "$host_os" = "Linux" ] && [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  distro_name=${PRETTY_NAME:-${NAME:-Linux}}
  distro_id=${ID:-}
  distro_like=${ID_LIKE:-}
fi

family=unknown
case "$distro_id $distro_like" in
  *debian* | *ubuntu* | *linuxmint* | *pop*) family=debian ;;
  *arch* | *cachyos* | *manjaro* | *endeavouros*) family=arch ;;
  *fedora* | *rhel* | *centos* | *rocky* | *almalinux*) family=fedora ;;
esac

say "Checking real-microVM smoke-test prerequisites..."

if [ "$host_os" = "Darwin" ]; then
  missing "Linux x86-64 host (this is macOS)"
  note "The real-microVM smoke test needs KVM, which macOS does not provide."
  note "Run it on a Linux x86-64 machine, or an x86-64 Linux VM with nested virtualization."
  say ""
  say "Nothing can be installed on macOS to provide KVM for this test."
  exit 1
fi

if [ "$host_os" != "Linux" ]; then
  missing "Linux x86-64 host (found $host_os)"
  exit 1
fi

if [ "$host_arch" != "x86_64" ]; then
  missing "x86-64 architecture (found $host_arch)"
  exit 1
fi
ok "Linux x86-64 host (${distro_name:-Linux})"

if [ ! -e /dev/kvm ]; then
  missing "/dev/kvm"
  need_kvm=1
elif [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  missing "read/write access to /dev/kvm"
  need_kvm=1
else
  ok "/dev/kvm"
fi

if [ -x /usr/bin/qemu-system-x86_64 ]; then
  ok "/usr/bin/qemu-system-x86_64"
else
  if command -v qemu-system-x86_64 >/dev/null 2>&1; then
    missing "/usr/bin/qemu-system-x86_64 (found $(command -v qemu-system-x86_64); the smoke test uses /usr/bin/qemu-system-x86_64)"
  else
    missing "/usr/bin/qemu-system-x86_64"
  fi
  need_os_packages=1
fi

if [ -n "${VIINOVI_VIRTIOFSD:-}" ]; then
  if [ -x "$VIINOVI_VIRTIOFSD" ]; then
    virtiofsd=$VIINOVI_VIRTIOFSD
  else
    missing "executable virtiofsd at VIINOVI_VIRTIOFSD=$VIINOVI_VIRTIOFSD"
    note "Point VIINOVI_VIRTIOFSD at the virtiofsd executable."
    need_os_packages=1
  fi
else
  for candidate in /usr/lib/virtiofsd /usr/libexec/virtiofsd /usr/bin/virtiofsd \
    "$(command -v virtiofsd 2>/dev/null || true)"; do
    [ -n "$candidate" ] || continue
    if [ -x "$candidate" ]; then
      virtiofsd=$candidate
      break
    fi
  done
  if [ -z "$virtiofsd" ]; then
    missing "virtiofsd"
    note "Install virtiofsd, or set VIINOVI_VIRTIOFSD if it is not in /usr/lib or /usr/libexec."
    note "The smoke test needs --readonly and namespace isolation; Ubuntu 24.04's 1.10 package lacks --readonly."
    need_os_packages=1
  fi
fi

if [ -n "$virtiofsd" ]; then
  virtiofsd_help=$("$virtiofsd" --help 2>&1 || true)
  if printf '%s\n' "$virtiofsd_help" | grep -q -- '--readonly' &&
    printf '%s\n' "$virtiofsd_help" | grep -q 'namespace'; then
    ok "virtiofsd with --readonly and namespace isolation: $virtiofsd"
  else
    missing "virtiofsd with --readonly and namespace isolation (found $virtiofsd)"
    need_newer_virtiofsd=1
  fi
fi

if [ -z "${BUSYBOX:-}" ]; then
  if [ -x /usr/bin/busybox ]; then
    busybox=/usr/bin/busybox
  elif command -v busybox >/dev/null 2>&1; then
    busybox=$(command -v busybox)
  fi
else
  busybox=$BUSYBOX
fi

if [ -z "$busybox" ] || [ ! -x "$busybox" ]; then
  missing "static BusyBox (set BUSYBOX or install it at /usr/bin/busybox)"
  need_os_packages=1
  busybox=""
else
  missing_applets=""
  for applet in sh mount umount sync mkdir cat poweroff awk grep; do
    if ! "$busybox" --list 2>/dev/null | grep -qx "$applet"; then
      missing_applets="$missing_applets $applet"
    fi
  done
  if [ -n "$missing_applets" ]; then
    missing "BusyBox applets:$missing_applets"
    need_os_packages=1
  else
    ldd_output=$(ldd "$busybox" 2>&1 || true)
    case "$ldd_output" in
      *"not a dynamic executable"* | *"statically linked"* | *"Not a valid dynamic program"* | "")
        ok "static BusyBox: $busybox"
        ;;
      *)
        missing "static BusyBox (found a dynamic BusyBox at $busybox)"
        note "The initramfs copies only BusyBox itself; install a static build (for example busybox-static)."
        need_os_packages=1
        ;;
    esac
  fi
fi

for tool in cpio gzip; do
  if command -v "$tool" >/dev/null 2>&1; then
    ok "$tool: $(command -v "$tool")"
  else
    missing "$tool"
    need_os_packages=1
  fi
done

if [ -f /usr/include/sqlite3.h ] || pkg-config --exists sqlite3 2>/dev/null; then
  ok "SQLite development headers"
else
  missing "SQLite development headers (sqlite3.h)"
  need_os_packages=1
fi

for tool in swift cargo pkl; do
  if command -v "$tool" >/dev/null 2>&1; then
    ok "$tool: $(command -v "$tool")"
  else
    missing "$tool"
    need_toolchain=1
  fi
done

kernel=${VIINOVI_VM_KERNEL:-}
if [ -z "$kernel" ]; then
  missing "VIINOVI_VM_KERNEL (point it at a guest kernel with devtmpfs, virtio PCI, virtio console, FUSE and virtiofs built in)"
  need_kernel=1
elif [ ! -f "$kernel" ] || [ ! -r "$kernel" ]; then
  missing "readable guest kernel at VIINOVI_VM_KERNEL=$kernel"
  need_kernel=1
else
  ok "guest kernel: $kernel"
fi

if [ "$problems" -gt 0 ]; then
  say ""
  say "$problems prerequisite(s) missing."
  if [ "$need_os_packages" -gt 0 ]; then
    case "$family" in
      debian)
        say "Ubuntu/Debian:"
        say "  sudo apt-get update"
        say "  sudo apt-get install qemu-system-x86 virtiofsd busybox-static cpio gzip libsqlite3-dev"
        ;;
      arch)
        say "Arch Linux:"
        say "  sudo pacman -S --needed qemu-system-x86 virtiofsd busybox cpio gzip sqlite"
        ;;
      fedora)
        say "Fedora:"
        say "  sudo dnf install qemu-system-x86 virtiofsd busybox cpio gzip sqlite-devel"
        ;;
      *)
        say "Linux packages:"
        say "  Install qemu-system-x86_64, virtiofsd, static BusyBox, cpio, gzip and SQLite development headers with your package manager."
        ;;
    esac
  fi
  if [ "$need_toolchain" -gt 0 ]; then
    say "Development toolchain (Swift, Rust, Pkl):"
    say "  The repository pins versions in mise.toml."
    say "  curl https://mise.run | sh"
    say "  # restart your shell, then:"
    say "  mise install"
  fi
  if [ "$need_kvm" -gt 0 ]; then
    say "/dev/kvm:"
    say "  Enable virtualization in firmware, then load kvm_intel or kvm_amd."
    say '  If /dev/kvm is not writable, add your user: sudo usermod -aG kvm "$USER" (then log out and back in).'
  fi
  if [ "$need_newer_virtiofsd" -gt 0 ]; then
    say "virtiofsd version:"
    say "  The smoke test needs --readonly and namespace isolation."
    say "  Ubuntu 24.04 ships virtiofsd 1.10 without --readonly; use a newer virtiofsd build or another distribution."
  fi
  if [ "$need_kernel" -gt 0 ]; then
    say "Guest kernel:"
    say "  Set VIINOVI_VM_KERNEL to a Linux x86-64 kernel with devtmpfs, virtio PCI, virtio console, FUSE and virtiofs built in."
  fi
  exit 1
fi

say ""
say "All prerequisites found. Build the initramfs and run the smoke test:"
say "  BUSYBOX=$busybox sh Scripts/prepare-virtiofs-smoke.sh"
say "  VIINOVI_VIRTIOFS_SMOKE=1 \\"
say "    VIINOVI_VM_KERNEL=$kernel \\"
say "    VIINOVI_VIRTIOFSD=$virtiofsd \\"
say "    swift test --force-resolved-versions --filter virtioFSSmoke"
