# Copyright (C) 2026 Adam Sanchez
# SPDX-License-Identifier: GPL-3.0-or-later
"""Write the licence notices of everything a release contains to the directory argv[1]."""

import json
import pathlib
import shutil
import subprocess
import sys

NOTICE = ("license", "licence", "copying", "copyright", "notice", "unlicense")


def notices(directory):
    return sorted(f for f in directory.iterdir() if f.is_file() and f.name.lower().startswith(NOTICE))


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


out = pathlib.Path(sys.argv[1])
out.mkdir()
index = ["This release contains, besides emacs-servo itself:", "",
         "Servo, unmodified official build, MPL-2.0.",
         "  Source: https://github.com/servo/servo/releases",
         "  Notices: vendor/servo/resources/resource_protocol/license.html.gz", "",
         "In vendor/cellpage:", ""]

sysroot = pathlib.Path(run("rustc", "--print", "sysroot").strip())
rust = notices(sysroot / "share/doc/rust")
if not rust:
    sys.exit("The notices of the Rust standard library were not found")
index.append("The Rust standard library, MIT OR Apache-2.0")
(out / "rust").mkdir()
for file in rust:
    shutil.copyfile(file, out / "rust" / file.name)

metadata = json.loads(run("cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform",
                          "x86_64-unknown-linux-gnu", "--manifest-path", "layout/Cargo.toml"))
for package in sorted(metadata["packages"], key=lambda p: p["name"]):
    if package["source"] is None:
        continue
    name = f"{package['name']}-{package['version']}"
    # Some packages come without their notice; those are kept in layout/notices.
    kept = pathlib.Path("layout/notices", package["name"])
    files = notices(pathlib.Path(package["manifest_path"]).parent) or (notices(kept) if kept.is_dir() else [])
    if not files:
        sys.exit(f"{name} ({package['license']}) has no licence file; add it to {kept}")
    index += [f"{name}, {package['license']}", f"  Source: https://crates.io/crates/{package['name']}/{package['version']}"]
    (out / name).mkdir()
    for file in files:
        shutil.copyfile(file, out / name / file.name)
(out / "README").write_text("\n".join(index) + "\n")
