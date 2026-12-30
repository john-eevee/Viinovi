#!/bin/sh
# Requires a shell with read -d (BusyBox ash or Bash).
set -eu
exec 3<>/dev/vport0p1
status=1
trap 'printf "%s\n" "$status" >&3' EXIT
IFS= read -r VIINOVI_STEP <&3
export VIINOVI_STEP
mkdir -p /viinovi/in /viinovi/out
mount -t virtiofs -o ro viinovi-in /viinovi/in
mount -t virtiofs viinovi-out /viinovi/out
set --
while IFS= read -r -d '' argument; do
  set -- "$@" "$argument"
done < /viinovi/in/.viinovi/argv
test "$#" -gt 0
result=0
"$@" 3>&- || result=$?
sync
umount /viinovi/out
umount /viinovi/in
status=$result
exit "$status"
