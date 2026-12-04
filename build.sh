#!/bin/bash
# Build dispctl as one universal (Apple Silicon + Intel) binary that runs on macOS 13 and later.
# Needs the Xcode Command Line Tools (xcode-select --install) on the build Mac only.
set -euo pipefail
cd "$(dirname "$0")"

MIN_MACOS=13.0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for arch in arm64 x86_64; do
    echo "Building $arch…"
    swiftc -O -swift-version 5 -target "${arch}-apple-macos${MIN_MACOS}" -o "$tmp/dispctl-$arch" dispctl.swift
done

lipo -create -output dispctl "$tmp/dispctl-arm64" "$tmp/dispctl-x86_64"
codesign --force --sign - dispctl   # ad-hoc signature so it runs after scp on any Mac
lipo -info dispctl
ls -lh dispctl
