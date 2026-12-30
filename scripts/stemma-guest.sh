#!/bin/sh
# Requires a shell with read -d (BusyBox ash or Bash).
set -eu
exec 3<>/dev/vport0p1
status=1
trap 'printf "%s\n" "$status" >&3' EXIT
IFS= read -r STEMMA_STEP <&3
export STEMMA_STEP
mkdir -p /stemma/in /stemma/out
mount -t virtiofs -o ro stemma-in /stemma/in
mount -t virtiofs stemma-out /stemma/out
set --
while IFS= read -r -d '' argument; do
  set -- "$@" "$argument"
done < /stemma/in/.stemma/argv
test "$#" -gt 0
result=0
"$@" 3>&- || result=$?
sync
umount /stemma/out
umount /stemma/in
status=$result
exit "$status"
