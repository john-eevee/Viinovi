#!/bin/sh
mkdir -p /stemma/out/reads
for file in /stemma/in/raw/*.fa; do
  cat "$file" > "/stemma/out/reads/${file##*/}"
done
