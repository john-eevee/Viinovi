#!/bin/sh
# Build a disposable initramfs from a static BusyBox.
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
install -m 755 scripts/stemma-guest.sh "$root/usr/local/bin/stemma-guest"
cat > "$root/init" <<'INIT'
#!/bin/sh
export PATH=/bin
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
mount -t sysfs sysfs /sys
/usr/local/bin/stemma-guest
poweroff -f
INIT
chmod 755 "$root/init"
(cd "$root" && find . -print0 | cpio --quiet -o -H newc --null) | gzip > .build/virtiofs-smoke.cpio.gz
