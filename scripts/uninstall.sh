#!/bin/bash
# 卸载发送机 LaunchAgent 常驻服务（保留配置与进度数据）
set -u
LABEL="com.wcbot.daemon"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
UID_NUM="$(id -u)"
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
rm -f "${PLIST}"
if [ -f "$ROOT/scripts/firewall.sh" ] && [ "$(id -u)" = "0" ]; then :; fi
echo "✓ 已停止并移除 ${LABEL}（config.json / data/ 保留，电源设置未改；恢复默认：sudo pmset -a sleep 10 disksleep 10 displaysleep 10）"
for f in /usr/local/bin/kqf "${HOME}/.local/bin/kqf"; do
  if [ -L "$f" ] && readlink "$f" | grep -q "scripts/kqf"; then sudo rm -f "$f" 2>/dev/null || rm -f "$f"; echo "✓ 已移除命令 $f"; fi
done
