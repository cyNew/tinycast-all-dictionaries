#!/bin/sh
# Builds the dictionary helper as a universal (Apple silicon + Intel) binary into assets/.
# The binary is committed: Tinycast and Raycast run `ray build`, which doesn't compile Swift.
set -e
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
swiftc -O -target arm64-apple-macos14 helper/dict-lookup.swift -o "$tmp/arm64"
swiftc -O -target x86_64-apple-macos14 helper/dict-lookup.swift -o "$tmp/x86_64"
lipo -create "$tmp/arm64" "$tmp/x86_64" -output assets/dict-lookup
rm -r "$tmp"
