#!/bin/sh
# Build a disposable initramfs from a static BusyBox and optionally Minimap2.
set -eu
cd "$(dirname "$0")/.."
busybox=${BUSYBOX:-/usr/bin/busybox}
mkdir -p .build
root=$(mktemp -d .build/virtiofs-guest.XXXXXXXX)
mkdir -p "$root/bin" "$root/dev" "$root/proc" "$root/sys" "$root/usr/local/bin"
cp "$busybox" "$root/bin/busybox"
for command in sh mount umount sync mkdir cat poweroff awk grep; do
  "$busybox" --list | grep -qx "$command"
  ln -s busybox "$root/bin/$command"
done
install -m 755 Scripts/viinovi-guest.sh "$root/usr/local/bin/viinovi-guest"
archive=.build/virtiofs-smoke.cpio.gz
if [ -n "${MINIMAP2:-}" ]; then
  archive=.build/virtiofs-alignment.cpio.gz
  install -m 755 "$MINIMAP2" "$root/bin/minimap2"
  # The upstream Linux executable uses the host's dynamic loader and libraries.
  if ldd "$MINIMAP2" > "$root.libs" 2>&1; then
    if grep -q 'not found' "$root.libs"; then
      cat "$root.libs" >&2
      exit 1
    fi
    awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' "$root.libs" |
      while read -r library; do
        cp -L --parents "$library" "$root"
      done
    # glibc loads the unwinder at pthread_exit, so ldd alone misses it.
    unwind=$(ldconfig -p | awk '$1 == "libgcc_s.so.1" && /x86-64/ {print $NF; exit}')
    cp -L --parents "${unwind:?missing libgcc_s.so.1}" "$root"
  elif ! grep -Eq 'statically linked|not a dynamic executable' "$root.libs"; then
    cat "$root.libs" >&2
    exit 1
  fi
fi
cat > "$root/init" <<'INIT'
#!/bin/sh
export PATH=/bin
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
mount -t sysfs sysfs /sys
/usr/local/bin/viinovi-guest
poweroff -f
INIT
chmod 755 "$root/init"
(cd "$root" && find . -print0 | cpio --quiet -o -H newc --null) | gzip > "$archive"
