#!/bin/sh
# Build a disposable initramfs from a static BusyBox.
set -eu
cd "$(dirname "$0")/.."
busybox=${BUSYBOX:-/usr/bin/busybox}
mkdir -p .build
root=$(mktemp -d .build/virtiofs-guest.XXXXXXXX)
mkdir -p "$root/bin" "$root/dev" "$root/proc" "$root/sys" "$root/usr/local/bin"
cp "$busybox" "$root/bin/busybox"
for command in sh mount umount sync mkdir cat poweroff; do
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
cat > "$root/usr/local/bin/stemma-step" <<'STEP'
#!/bin/sh
set -eu
case "$1" in
  clean)
    if (echo changed > /stemma/in/raw/a.fa); then exit 1; fi
    mkdir /stemma/out/reads
    cat /stemma/in/raw/a.fa > /stemma/out/reads/a.fa
    cat /stemma/in/raw/b.fa > /stemma/out/reads/b.fa
    ;;
  stats)
    test "$(cat /stemma/in/samples/a.fa)" = "$(printf '>raw\nACGT')"
    test "$(cat /stemma/in/samples/b.fa)" = "$(printf '>second\nTT')"
    printf 'count\n1\n' > /stemma/out/table
    ;;
  report)
    test "$(cat /stemma/in/data/a.fa)" = "$(printf '>raw\nACGT')"
    test "$(cat /stemma/in/data/b.fa)" = "$(printf '>second\nTT')"
    test "$(cat /stemma/in/table)" = "$(printf 'count\n1')"
    mkdir /stemma/out/results
    printf '{"count":1}' > /stemma/out/results/summary-42.json
    ;;
  *) exit 1 ;;
esac
STEP
chmod 755 "$root/init" "$root/usr/local/bin/stemma-step"
(cd "$root" && find . -print0 | cpio --quiet -o -H newc --null) | gzip > .build/virtiofs-smoke.cpio.gz
