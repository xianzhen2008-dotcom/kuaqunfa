#!/bin/bash
# 可选：用 macOS pf 防火墙把服务端口限制为「仅私有网段 / Tailscale / 本机」可访问（需 sudo）
# 用法： bash scripts/firewall.sh on|off|status
set -u
PORT="${WCBOT_PORT:-18900}"
ANCHOR_NAME="com.wcbot"
ANCHOR_FILE="/etc/pf.anchors/${ANCHOR_NAME}"
PF_CONF="/etc/pf.conf"
BACKUP="/etc/pf.conf.wcbot.bak"
cmd="${1:-status}"
case "$cmd" in
  on)
    sudo -v || exit 1
    sudo mkdir -p /etc/pf.anchors
    # 注意顺序：pf 自上而下匹配，放行规则必须写在 block 之前（block 不能加 quick 在最前）
    {
      echo "pass in quick proto tcp from 127.0.0.0/8 to any port ${PORT}"
      echo "pass in quick proto tcp from 10.0.0.0/8 to any port ${PORT}"
      echo "pass in quick proto tcp from 172.16.0.0/12 to any port ${PORT}"
      echo "pass in quick proto tcp from 192.168.0.0/16 to any port ${PORT}"
      echo "pass in quick proto tcp from 100.64.0.0/10 to any port ${PORT}"
      echo "block drop in proto tcp from any to any port ${PORT}"
    } | sudo tee "${ANCHOR_FILE}" >/dev/null
    if [ ! -f "${BACKUP}" ]; then sudo cp "${PF_CONF}" "${BACKUP}"; fi
    if ! grep -q "anchor \"${ANCHOR_NAME}\"" "${PF_CONF}"; then
      printf '\nanchor "%s"\nload anchor "%s" from "%s"\n' "${ANCHOR_NAME}" "${ANCHOR_NAME}" "${ANCHOR_FILE}" | sudo tee -a "${PF_CONF}" >/dev/null
    fi
    sudo pfctl -f "${PF_CONF}" >/dev/null 2>&1 || true
    sudo pfctl -a "${ANCHOR_NAME}" -f "${ANCHOR_FILE}" >/dev/null 2>&1 || true
    sudo pfctl -e >/dev/null 2>&1 || true
    sudo pfctl -a "${ANCHOR_NAME}" -sr 2>/dev/null | head -8
    echo "✓ 已启用 pf 规则：端口 ${PORT} 仅允许 本机/私有网段/Tailscale 访问（重启后 pf 会按 /etc/pf.conf 自动加载）"
    ;;
  off)
    sudo -v || exit 1
    if [ -f "${BACKUP}" ]; then sudo cp "${BACKUP}" "${PF_CONF}"; else sudo sed -i '' "/anchor \"${ANCHOR_NAME}\"/d;/load anchor \"${ANCHOR_NAME}\"/d" "${PF_CONF}" 2>/dev/null || true; fi
    sudo rm -f "${ANCHOR_FILE}"
    sudo pfctl -f "${PF_CONF}" >/dev/null 2>&1 || true
    echo "✓ 已移除 pf 端口限制规则"
    ;;
  status)
    echo "anchor 文件：${ANCHOR_FILE}"
    sudo pfctl -a "${ANCHOR_NAME}" -sr 2>/dev/null | head -8 || echo "（未加载或需要 sudo）"
    ;;
  *)
    echo "用法： bash scripts/firewall.sh on|off|status"; exit 1;;
esac
