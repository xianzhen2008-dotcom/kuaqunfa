#!/bin/zsh
# 重新编译 wcbot（改动 main.swift 后执行）
set -e
cd "$(dirname "$0")"
swiftc -O main.swift -o bin/wcbot
echo "编译完成：$(pwd)/bin/wcbot"
