#!/bin/bash
# 发送机一键部署：编译 → 权限引导 → 写 LaunchAgent 常驻控制服务 → 电源/息屏提示
# 用法： bash scripts/install.sh   （--dry-run 只打印步骤不改任何东西）
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "${ROOT}" || exit 1
BIN="${ROOT}/bin/wcbot"
CFG="${ROOT}/config.json"
TS_IP="$(command -v tailscale >/dev/null 2>&1 && tailscale ip -4 2>/dev/null | head -1 || true)"
LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
IP="${TS_IP:-${LAN_IP:-127.0.0.1}}"
probe_port() {
  python3 - "$1" "$2" <<'PY'
import http.server, socket, sys, threading
port, ip = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
try:
    srv = http.server.ThreadingHTTPServer((ip, port), H)
except Exception:
    print("busy"); sys.exit(0)
t = threading.Thread(target=srv.serve_forever, daemon=True); t.start()
try:
    s = socket.create_connection((ip, port), timeout=1.2); print("ok"); s.close()
except Exception:
    print("blocked")
finally:
    srv.shutdown()
PY
}
if [ -n "${WCBOT_PORT:-}" ]; then
  PORT="${WCBOT_PORT}"
else
  PORT=""
  for _p in 18900 18901 18902 18903 18904 18905 28900 28890 28891; do
    if lsof -nP -iTCP:"${_p}" -sTCP:LISTEN >/dev/null 2>&1; then continue; fi
    if [ "$(probe_port "${_p}" "${IP}")" = "ok" ]; then PORT="${_p}"; break; fi
  done
  PORT="${PORT:-18900}"
fi
LABEL="com.wcbot.daemon"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
UID_NUM="$(id -u)"
DRY=0; for a in "$@"; do [ "$a" = "--dry-run" ] && DRY=1; done

say(){ printf "%s\n" "$*"; }
if [ "$DRY" = "1" ]; then
  say "[dry-run] 计划执行："
  say "  1. swiftc -O main.swift -o bin/wcbot"
  say "  2. 确保 config.json（缺则复制 config.example.json）并写入 daemon.port=${PORT} / token"
  say "  3. 弹出「设备控制和数据访问（辅助功能）」「录屏与系统录音（屏幕录制）」设置页，把 ${BIN} 加进去，循环复检直到通过"
  say "  4. 写 ${PLIST} 并 launchctl bootstrap gui/${UID_NUM}（RunAtLoad+KeepAlive，崩溃自启、开机自启）"
  say "  5. 安全：默认只监听 Tailscale 或局域网私有 IP（拒绝 0.0.0.0/公网绑定），可选启用 pf 端口防火墙"
  say "  6. 可选 sudo pmset -a sleep 0 disksleep 0 displaysleep 1 womp 1（系统不睡、屏幕可熄）"
  say "  7. 注册终端命令 kqf（放到 /usr/local/bin 或 ~/.local/bin）"
  say "  8. 可选：远程访问向导（Tailscale 跨网络访问配置；也可在 Web 控制台「远程访问」页完成）"
  say "  9. 打印 Web 控制台地址与 kqf 命令（kqf web / kqf status / kqf help）"
  exit 0
fi

say "== 1/5 编译 =="
mkdir -p "${ROOT}/bin" "${ROOT}/data/logs"
if [ ! -x "${BIN}" ] || [ "${ROOT}/main.swift" -nt "${BIN}" ]; then
  if ! command -v swiftc >/dev/null 2>&1; then say "✗ 未找到 swiftc，请先安装 Xcode Command Line Tools：xcode-select --install"; exit 1; fi
  swiftc -O "${ROOT}/main.swift" -o "${BIN}" || { say "✗ 编译失败"; exit 1; }
  xattr -c "${BIN}" 2>/dev/null || true
  codesign --force --sign - "${BIN}" >/dev/null 2>&1 || true
fi
say "✓ ${BIN}"

say "== 2/5 配置与 Token =="
[ -f "${CFG}" ] || cp "${ROOT}/config.example.json" "${CFG}"
[ -f "${ROOT}/groups.txt" ] || printf '# 一行一个客户群全名\n' > "${ROOT}/groups.txt"
[ -f "${ROOT}/message.json" ] || cp "${ROOT}/message.example.json" "${ROOT}/message.json"
TOKEN="$(python3 - "${CFG}" "${PORT}" <<'PY'
import json, secrets, sys
p, port = sys.argv[1], int(sys.argv[2])
d = json.load(open(p, encoding="utf-8"))
dm = d.setdefault("daemon", {})
if not dm.get("token"):
    dm["token"] = secrets.token_hex(16)
dm["port"] = port
if dm.get("bind") in (None, "", "0.0.0.0", "*", "::"):
    dm["bind"] = "auto"
upd = d.setdefault("update", {})
if not str(upd.get("manifestUrl") or "").strip():
    upd["manifestUrl"] = "https://raw.githubusercontent.com/xianzhen2008-dotcom/kuaqunfa/main/update.json"
upd.setdefault("checkHours", 6)
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print(dm["token"])
PY
)"
say "✓ 端口 ${PORT}，token=${TOKEN:0:6}…（完整值在 ${CFG} 的 daemon.token）"

say "== 3/5 权限引导（macOS 不允许脚本绕过，需要你手动勾两下）=="
if ! "${BIN}" check >/dev/null 2>&1; then
  say "需要把下面这个文件加入「系统设置 → 隐私与安全性 → 设备控制和数据访问（辅助功能）」（点左下 + 或把它拖进列表）："
  say "    ${BIN}"
  open "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility" 2>/dev/null || true
  while ! "${BIN}" check >/dev/null 2>&1; do
    printf "勾选/拖入完成后按回车复检（Ctrl+C 退出）："; read -r _ || true
  done
fi
say "✓ 设备控制和数据访问（辅助功能）已授权"
if ! "${BIN}" shot "/tmp/wcbot_perm_check.png" >/dev/null 2>&1; then
  say "需要把同一个文件加入「录屏与系统录音（屏幕录制）」列表：${BIN}"
  open "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture" 2>/dev/null || true
  while ! "${BIN}" shot "/tmp/wcbot_perm_check.png" >/dev/null 2>&1; do
    printf "勾选/拖入后按回车复检（部分版本需要退出重开系统设置）："; read -r _ || true
  done
fi
rm -f /tmp/wcbot_perm_check.png
say "✓ 录屏与系统录音（屏幕录制）已授权"
say "注意：若你是从已授权「终端」里运行的，上面的自检可能借了终端的权限；为让 launchd 启动的 wcbot 也能操作，请务必按上面提示把 ${BIN} 本体也加入两个列表。"

say "== 4/5 安装常驻控制服务（LaunchAgent：${LABEL}）=="
mkdir -p "$HOME/Library/LaunchAgents" "${ROOT}/data/logs"
cat > "${PLIST}" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key><array>
    <string>${BIN}</string><string>daemon</string>
    <string>-c</string><string>${CFG}</string>
    <string>-g</string><string>${ROOT}/groups.txt</string>
    <string>--data</string><string>${ROOT}/data</string>
  </array>
  <key>WorkingDirectory</key><string>${ROOT}</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>${ROOT}/data/logs/daemon.out.log</string>
  <key>StandardErrorPath</key><string>${ROOT}/data/logs/daemon.err.log</string>
</dict></plist>
PLISTEOF
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 1
if launchctl bootstrap "gui/${UID_NUM}" "${PLIST}" 2>/dev/null; then
  launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
  launchctl kickstart -k "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
  sleep 1
  say "✓ LaunchAgent 已启动（崩溃/重启自动拉起）"
else
  say "⚠ launchctl bootstrap 失败（可稍后手动：launchctl bootstrap gui/${UID_NUM} ${PLIST}）"
fi

say "== 校验守护进程视角的系统授权（最准确：以 launchd 启动的 wcbot 进程为准）=="
verify_daemon_perm() {
  local url="http://${IP}:${PORT}" st ax scr i
  sleep 1.2
  st="$(curl --noproxy '*' -s --max-time 2 -H "X-Token: ${TOKEN}" "${url}/status" 2>/dev/null)"
  if ! printf '%s' "${st}" | grep -q '"service":"kuaqunfa"'; then say "⚠ 服务未响应（${url}），跳过授权校验"; return 0; fi
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    st="$(curl --noproxy '*' -s --max-time 2 -H "X-Token: ${TOKEN}" "${url}/status" 2>/dev/null)"
    ax="$(printf '%s' "${st}" | python3 -c 'import json,sys
try: print(1 if json.load(sys.stdin).get("perm",{}).get("ax") else 0)
except Exception: print(0)')"
    scr="$(printf '%s' "${st}" | python3 -c 'import json,sys
try: print(1 if json.load(sys.stdin).get("perm",{}).get("screen") else 0)
except Exception: print(0)')"
    if [ "${ax}" = "1" ] && [ "${scr}" = "1" ]; then
      say "✓ 守护进程授权通过：设备控制和数据访问（辅助功能） ✓  录屏与系统录音（屏幕录制） ✓"
      return 0
    fi
    say "守护进程当前：设备控制和数据访问（辅助功能） $([ "${ax}" = "1" ] && echo ✓ || echo ✗未授权)  录屏与系统录音（屏幕录制） $([ "${scr}" = "1" ] && echo ✓ || echo ✗未授权)"
    say "请打开 系统设置→隐私与安全性，把下面这个文件加入对应列表并勾选（点 + 选择它；若已在列表，先减号移除再重新添加）："
    say "    ${ROOT}/bin/wcbot"
    [ "${ax}" = "0" ] && open "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility" 2>/dev/null || true
    [ "${scr}" = "0" ] && open "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture" 2>/dev/null || true
    printf "加入并勾选后按回车复检（Ctrl+C 退出安装）："; read -r _ || true
    launchctl kickstart -k "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1 || true
    sleep 1.5
  done
  say "⚠ 授权仍未通过：请确认添加的是上面的真实路径；可稍后运行 kqf perm 再次引导"
}
verify_daemon_perm

say "== 注册终端命令 kqf =="
if [ -w /usr/local/bin ] || sudo -n true 2>/dev/null; then
  sudo ln -sf "${ROOT}/scripts/kqf" /usr/local/bin/kqf 2>/dev/null || ln -sf "${ROOT}/scripts/kqf" /usr/local/bin/kqf 2>/dev/null || true
  if [ -L /usr/local/bin/kqf ] || [ -x /usr/local/bin/kqf ]; then say "✓ 已安装命令：/usr/local/bin/kqf"; fi
fi
if [ ! -e /usr/local/bin/kqf ]; then
  mkdir -p "${HOME}/.local/bin"
  ln -sf "${ROOT}/scripts/kqf" "${HOME}/.local/bin/kqf"
  say "✓ 已安装命令：${HOME}/.local/bin/kqf（若提示找不到 kqf，把 export PATH=\"\$HOME/.local/bin:\$PATH\" 加到 ~/.zshrc 后重开终端）"
fi

say "== 远程访问配置（跨网络使用）=="
printf "是否现在配置跨网络远程访问（Tailscale，推荐；也可稍后在控制台「远程访问」页配置）？(y/N)："
read -r ansremote || true
if [ "${ansremote:-}" = "y" ] || [ "${ansremote:-}" = "Y" ]; then
  bash "${ROOT}/scripts/kqf" remote setup-tailscale || say "⚠ Tailscale 配置未完成：可稍后在 Web 控制台「远程访问」页按图文引导操作"
else
  say "已跳过：之后可在 Web 控制台左侧「远程访问」页查看地址/令牌、切换访问范围或按引导配置 Tailscale。"
fi

say "== 5/5 24 小时运行与息屏 =="
printf "把电源改为「系统不休眠、屏幕 1 分钟后熄灭」（需 sudo 密码）？(y/N)："
read -r ans || true
if [ "${ans:-}" = "y" ] || [ "${ans:-}" = "Y" ]; then
  sudo pmset -a sleep 0 disksleep 0 displaysleep 1 womp 1 && say "✓ 已设置（恢复默认：sudo pmset -a sleep 10 disksleep 10 displaysleep 10）"
fi
printf "启用 pf 端口防火墙（仅允许本机/私有网段/Tailscale 访问 ${PORT} 端口）？(y/N)："
read -r ansfw || true
if [ "${ansfw:-}" = "y" ] || [ "${ansfw:-}" = "Y" ]; then
  WCBOT_PORT="${PORT}" bash "${ROOT}/scripts/firewall.sh" on || say "⚠ pf 规则未启用（可稍后手动执行 bash scripts/firewall.sh on）"
  sleep 1
  if ! curl --noproxy '*' -s --max-time 3 "http://${IP}:${PORT}/health" | grep -q '"service":"kuaqunfa"'; then
    say "⚠ 启用防火墙后本机访问 ${IP}:${PORT} 不通，已自动回滚 pf 规则（服务本身不受影响）"
    WCBOT_PORT="${PORT}" bash "${ROOT}/scripts/firewall.sh" off >/dev/null 2>&1 || true
  fi
fi
cat <<'TIP'
还需手动确认两处，否则息屏会锁屏导致脚本点不到界面：
  · 系统设置 → 锁定屏幕：关闭「进入睡眠或开始屏幕保护后要求输入密码」（设永不/关闭）
  · 系统设置 → 电池/显示器：避免自动锁定；允许「屏幕熄灭」没关系（别让系统睡眠）
  · 若重启用 send 机且未开自动登录，需先手动登录企微；企微保持登录、窗口不要最小化
  · 脚本运行本身有 caffeinate -i，不会在任务期间睡；守护进程常驻由 LaunchAgent 保证
TIP

say "网络：$([ -n "${TS_IP}" ] && echo '检测到 Tailscale，服务将只监听 Tailscale 地址（公网与普通局域网均不可达）' || echo '未检测到 Tailscale，服务将只监听局域网私有地址；跨网远程建议安装 Tailscale 后重跑本脚本')"
say ""
say "==================== 完成 ===================="
say "打开控制台：kqf web    （本机自动免密；或浏览器访问 http://$IP:${PORT}/）"
say "远程连接令牌：kqf token"
say "全部终端命令：kqf help   （菜单 / 网页端 / 状态 / 启停 / 日志 / 更新 / 卸载）"
say "API 方式（Agent）：./bin/wcbot remote -H $IP:${PORT} -t ${TOKEN} status|start|stop|log"
say "卸载：kqf uninstall"
