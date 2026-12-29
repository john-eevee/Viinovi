#!/bin/sh
# Run as root after devtmpfs is mounted, with the two virtiofs devices attached.
set -eu
exec 3<>/dev/vport0p1
status=1
trap 'printf "%s\n" "$status" >&3' EXIT
IFS= read -r step <&3
mkdir -p /stemma/in /stemma/out
mount -t virtiofs -o ro stemma-in /stemma/in
mount -t virtiofs stemma-out /stemma/out
result=0
/usr/local/bin/stemma-step "$step" 3>&- || result=$?
sync
umount /stemma/out
umount /stemma/in
status=$result
exit "$status"
