#!/bin/bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT_DIR"
TEST_ARCH="${NTFS_TEST_ARCH:-$(uname -m)}"
case "$TEST_ARCH" in
  arm64|x86_64) ;;
  *) echo '测试架构仅支持 arm64 或 x86_64。' >&2; exit 2 ;;
esac
OUT="build/core-tests/$TEST_ARCH"
mkdir -p "$OUT"
xcrun swiftc -target "$TEST_ARCH-apple-macos13.0" -swift-version 6 -warnings-as-errors \
  -import-objc-header Sources/HelperShared/DiskEject.h \
  Sources/Core/VolumeRecord.swift Sources/HelperShared/NTFSPartitionProbe.swift \
  Tests/Core/NTFSPartitionProbeTests.swift -o "$OUT/只读分区探测验证"
arch "-$TEST_ARCH" "$OUT/只读分区探测验证"
