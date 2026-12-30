#!/bin/sh
mkdir -p /viinovi/out/reads
for file in /viinovi/in/raw/*.fa; do
  cat "$file" > "/viinovi/out/reads/${file##*/}"
done
