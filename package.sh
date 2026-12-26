#!/bin/sh
# Copyright (C) 2026 Adam Sanchez
# SPDX-License-Identifier: GPL-3.0-or-later
# Pack the project, with the vendor/ that install.sh filled, into dist/.
set -eu
cd "$(dirname "$0")"
MAX_GLIBC=2.35            # What Servo itself needs; our programs must not need more.
version=$(sed -n 's/^;; Version: //p' servo.el)
name=emacs-servo-$version-linux-x86_64

for file in vendor/cellpage vendor/localbind.so vendor/servo/servoshell; do
  [ -f "$file" ] || { echo "$file is missing; run install.sh first" >&2; exit 1; }
  needs=$(objdump -T "$file" | grep -o 'GLIBC_[0-9.]*' | cut -d_ -f2 | sort -V | tail -1)
  [ "$(printf '%s\n' "$needs" "$MAX_GLIBC" | sort -V | tail -1)" = "$MAX_GLIBC" ] ||
    { echo "$file needs glibc $needs; build it on an older system" >&2; exit 1; }
done

rm -rf "dist/$name"
mkdir -p "dist/$name/vendor"
cp servo.el servo-layout.el servo-chrome.el servo-agent.el snapshot.js act.js cell.css README.md LICENSE "dist/$name/"
cp -R vendor/servo vendor/cellpage vendor/localbind.so "dist/$name/vendor/"
python3 third-party.py "dist/$name/THIRD-PARTY"

# The same input gives the same archive.
date=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || echo 946684800)}
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$date" \
  -C dist -cf - "$name" | gzip -9n >"dist/$name.tar.gz"
(cd dist && sha256sum "$name.tar.gz" >"$name.tar.gz.sha256")
rm -rf "dist/$name"
ls -l "dist/$name.tar.gz"
