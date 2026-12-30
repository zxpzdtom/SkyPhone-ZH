#!/bin/bash
# SkyPhone 中文版：测试直连请求与音频格式，不连接 Azure，不触发真实朗读。
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 Examples/CellUseDemo/MandarinVoice.swift Tests/ChineseVoice/verify.swift -o "$tmp/verify"
"$tmp/verify" "$@"
