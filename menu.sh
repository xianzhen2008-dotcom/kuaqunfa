#!/bin/bash
# 企业微信客户群批量转发 · 傻瓜式操作台
# 用法：双击「企微群发助手.command」（桌面），或在终端执行：
#   cd ~/wecom-group-rpa && ./一键运行.command
set -u

DIR="$(cd "$(dirname "$0")" && pwd -P)"
cd "$DIR" || exit 1
BIN="$DIR/bin/wcbot"
G="$DIR/groups.txt"
M="$DIR/message.json"

B=$'\033[1m'; D=$'\033[2m'; R=$'\033[31m'; Gc=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'; N=$'\033[0m'

# ---------- 初始化默认文件 ----------
[ -f config.json ] || cp config.example.json config.json
[ -f message.json ] || cp message.example.json message.json
[ -f groups.txt ] || printf '# 一行写一个客户群全名（不要写「群主」「群人数」，只写群名）\n' > "$G"
mkdir -p data/debug

count_groups() { grep -v -E '^[[:space:]]*(#|$)' "$G" 2>/dev/null | wc -l | tr -d ' '; }
msg_is_placeholder() { grep -q '替换成你要发的文案' "$M" 2>/dev/null; }
msg_summary() {
  python3 - "$M" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    pics = len(d.get("images") or [])
    t = (d.get("text") or "").strip().replace("\n", " ")
    print('%s ｜ %d 张图' % ((t[:16] + "…") if len(t) > 16 else (t or "（无文字）"), pics))
except Exception:
    print("（无法解析，请重新选 4 设置）")
PY
}
perm_ok() { "$BIN" check >/dev/null 2>&1; }
multi_source() {
  python3 - "$DIR/config.json" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    print((d.get("multi") or {}).get("sourceChat", "") or "")
except Exception:
    print("")
PY
}
save_multi_source() {
  python3 - "$DIR/config.json" "$1" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d.setdefault("multi", {})["sourceChat"] = sys.argv[2].strip()
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
PY
}
multi_avg() {
  python3 - "$DIR/config.json" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    print(("%.2f" % float((d.get("pace") or {}).get("avgPerGroupSec", 2.25))).rstrip("0").rstrip("."))
except Exception:
    print("2.25")
PY
}
risk_level_text() {
  python3 - "$DIR/config.json" "$DIR/data/risk-state.json" <<'PY' 2>/dev/null
import json, sys
try:
    c = json.load(open(sys.argv[1], encoding="utf-8"))
    if not (c.get("risk") or {}).get("enabled", True):
        print("关闭"); raise SystemExit
except Exception:
    pass
try:
    s = json.load(open(sys.argv[2], encoding="utf-8"))
    print({"normal": "正常", "degraded": "降级(只发文案)", "halt": "停用(需解除)"}.get(s.get("level", "normal"), s.get("level")))
except Exception:
    print("正常")
PY
}
multi_done_n() {
  python3 - "$DIR/data/multi-state.json" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    print(len(d.get("done") or []))
except Exception:
    print(0)
PY
}

pause() { printf "\n${D}按回车返回菜单…${N}"; read -r _ || true; }

banner() {
  clear 2>/dev/null || true
  local p="${R}未授权${N}"; perm_ok && p="${Gc}已授权${N}"
  local m="未设置"; msg_is_placeholder || m="已设置"
  local msrc; msrc="$(multi_source)"
  cat <<EOF
${C}${B}══════════════════════════════════════════════════${N}
${C}${B}   企业微信客户群 · 批量转发助手${N}
${D}   $DIR${N}
${C}${B}══════════════════════════════════════════════════${N}
  群名单：${B}$(count_groups)${N} 个群      辅助功能权限：$p
  消息内容：${B}$m${N}   $( [ "$m" = "已设置" ] && msg_summary || echo "${D}（先选 4 设置）${N}" )
  多选素材群：${B}${msrc:-（未设置）}${N} ｜ 多选已发 ${B}$(multi_done_n)${N}/${B}$(count_groups)${N} 个群
  多选节奏：平均 ${B}$(multi_avg)s/群${N}（每步随机抖动，约 $(( $(count_groups) * 22 / 10 / 60 )) 分钟跑完当前名单）
  风控守护：${B}$(risk_level_text)${N}
${D}──────────────────────────────────────────────────${N}
  ${B}1${N}) 检测权限与环境（第一次先点这个）
  ${B}2${N}) 截屏看当前企微窗口（校准界面位置用）
  ${B}3${N}) 探测一个群（只验证能否打开目标群，不发消息）
  ${B}4${N}) 设置要发的内容（文案 + 图片）
  ${B}5${N}) 编辑群名单（groups.txt）
  ${B}6${N}) 预演：只看发送计划，不动企微
  ${B}7${N}) 试跑 3 个群 ${Y}（会真的发出去）${N}
  ${B}8${N}) 全量运行全部群 ${Y}（会真的发出去）${N}
  ${B}9${N}) 查看最近一次结果表
  ${D}──── 800 群推荐：多选转发（素材群 → 自动圈选 → 每轮 9 群）────${N}
  ${B}A${N}) 多选转发：预演（只看会分几轮）
  ${B}B${N}) 多选转发：开始 ${Y}（会真的发出去）${N}
  ${B}C${N}) 清空多选进度
  ${B}D${N}) 定时多选转发（输入 HH:MM，到点自动跑，${Y}会真的发${N}）
  ${B}E${N}) 设置平均推送速度（秒/群，默认 2.25 ≈ 800 群 30 分钟）
  ${B}F${N}) 风控状态 / 解除降级停用（提示频繁、发送失败自动进这里看）
  ${B}0${N}) 退出
${D}──────────────────────────────────────────────────${N}
  ${D}终端命令：kqf（菜单）｜kqf web（打开网页面板）｜kqf status｜kqf help 全部命令${N}
EOF
}

ensure_ready() {
  if [ "$(count_groups)" -eq 0 ]; then
    printf "\n${Y}✗ 群名单还是空的：先选 5) 编辑 groups.txt（一行一个群名），保存后回来。${N}\n"; return 1
  fi
  if msg_is_placeholder; then
    printf "\n${Y}✗ 消息内容还是示例文案：先选 4) 设置要发的内容。${N}\n"; return 1
  fi
  if ! perm_ok; then
    printf "\n${Y}✗ 还没拿到辅助功能权限：先选 1) 检测权限与环境，按提示勾选后重开终端。${N}\n"; return 1
  fi
  return 0
}

do_check() {
  echo
  if perm_ok; then
    "$BIN" check
    printf "\n${Gc}✓ 权限就绪${N}：接着可以选 3) 探测一个群。\n"
  else
    "$BIN" check || true
    printf "\n${Y}正在打开 系统设置 → 隐私与安全性${N}：\n"
    printf "  ① 在「辅助功能」列表里把「${B}终端${N}」勾上；\n"
    printf "  ② 在「屏幕录制」列表里把「${B}终端${N}」也勾上；\n"
    printf "  ③ 回到本窗口，重新选 1) 复检（仍不行就 ⌘Q 退出终端再双击运行）。\n"
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
  fi
}

do_shot() {
  echo
  if "$BIN" shot "$DIR/data/debug/calib.png"; then
    open "$DIR/data/debug/calib.png"
    cat <<EOF

已打开截图（会存到 data/debug/calib.png）。它用于核对 config.json 里四个锚点是否对得上当前界面：
  searchBox    左上聊天列表的「搜索」框
  firstResult  搜索后结果第一行
  inputBox     右侧会话底部的输入区
  headerRect   右侧会话顶部的群名标题区（OCR 校验）
如果探针（3）能打开正确目标群，一般不用改；要改就用文本编辑打开 config.json 微调数值（0~1 比例）。
EOF
    open -e "$DIR/config.json" 2>/dev/null || true
  else
    printf "\n${Y}✗ 截屏失败：在 系统设置 → 隐私与安全性 → 屏幕录制 里把「终端」勾上后重试。${N}\n"
  fi
}

do_probe() {
  echo
  printf "输入一个${B}测试客户群的全名${N}（企微搜索框能搜到、点第一条就是它的群）：\n> "
  read -r name || true
  [ -z "${name:-}" ] && { echo "未输入，已取消。"; return; }
  if ! perm_ok; then printf "\n${Y}✗ 先选 1) 完成授权。${N}\n"; return; fi
  echo
  "$BIN" probe -c config.json "$name"
  local rc=$?
  if [ $rc -eq 0 ]; then
    printf "\n${Gc}✓ 成功打开「%s」并核对到标题——核心流程没问题。${N}\n" "$name"
    open "$DIR/data/debug/probe-opened.png" 2>/dev/null || true
  else
    printf "\n${R}✗ 没成功（返回码 %s）${N}\n" "$rc"
    cat <<EOF
排查：
  · 看 data/debug/probe-open.png：如果打开的是别的会话，说明「第一条结果」位置偏了——
    用文本编辑打开 config.json，把 layout.firstResult 的第二个数调大/小 0.02 再试；
  · 若提示标题未命中，但截图里群名是对的：多为长群名换行，把 headerRect 的 w 调大（如 0.5）；
  · 若企微没反应：回 1) 确认权限已授权、企微主窗口没被最小化。
EOF
    open "$DIR/data/debug/probe-open.png" 2>/dev/null || true
  fi
}

do_set_message() {
  echo
  printf "${B}—— 设置要发的内容 ——${N}\n"
  printf "1) 粘贴文案（单行；只发图不发字就留空直接回车）\n"
  printf "${D}   建议先把文案在其他地方写好 ⌘C，再到这里的「文案>」后 ⌘V 粘贴，回车${N}\n文案> "
  IFS= read -r text || text=""
  # 去掉首尾空白（含拖拽/输入法可能带进来的空格）
  text="${text#"${text%%[![:space:]]*}"}"; text="${text%"${text##*[![:space:]]}"}"
  if [ -n "$text" ]; then
    printf "   ${D}已读入文案：${N}%s\n" "$text"
  else
    printf "   ${Y}（文案为空：将只发图片/文件，不发文字）${N}\n"
  fi
  echo
  printf "2) 逐张加图片：把图片文件从访达${B}拖进本窗口${N}，回车；没有就再按一次回车\n"
  printf "${D}   终端拖文件会自动在路径末尾加一个空格，脚本已自动去掉，不用手改${N}\n"
  local imgs=()
  while :; do
    printf "图片%d> " $(( ${#imgs[@]} + 1 ))
    IFS= read -r p || break
    [ -z "${p:-}" ] && break
    imgs+=("$p")
  done
  python3 - "$M" "$text" ${imgs[@]+"${imgs[@]}"} <<'PY'
import json, os, sys

def clean_path(p):
    p = p.strip().strip('"').strip("'").strip()
    p = p.replace('\\ ', ' ')          # 拖拽/自动补全转义的空格
    if p.startswith("file://"): p = p[7:]
    p = os.path.expanduser(p).strip()
    return p

out, text = sys.argv[1], sys.argv[2].strip()
imgs = [q for q in (clean_path(a) for a in sys.argv[3:]) if q]
data = {"text": text, "images": imgs, "files": []}
json.dump(data, open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("\n已保存 message.json：文案 %d 字，图片 %d 张" % (len(text), len(imgs)))
if text: print("  文案：%s" % (text if len(text) <= 40 else text[:40] + "…"))
for p in imgs:
    print(("  ✓ %s" % p) if os.path.exists(p) else ("  ⚠ 文件不存在：%s（请重新选 4，这次把文件直接拖进终端不要手打路径）" % p))
if not text and not imgs:
    print("  ⚠ 文案和图片都是空的，发不出去，请重新选 4 设置。")
PY
}

do_edit_groups() {
  echo
  printf "已用文本编辑打开 ${B}groups.txt${N}。一行写一个群的全名（例：示例客户群1），保存关闭后回来。\n"
  open -e "$G" 2>/dev/null || true
  pause
  printf "当前群名单：${B}%s${N} 个群\n" "$(count_groups)"
}

do_dry() {
  ensure_ready || return
  echo
  "$BIN" run --dry -c config.json -g groups.txt -m message.json --data data
}

do_run() {
  local limit_args="$1" title="$2"
  ensure_ready || return
  echo
  local total; total="$(count_groups)"
  local dry_out pending
  dry_out="$("$BIN" run --dry -c config.json -g groups.txt -m message.json --data data ${limit_args} 2>&1)"
  pending="$(printf '%s\n' "$dry_out" | sed -n 's/.*待发 \([0-9][0-9]*\) 个.*/\1/p' | head -1)"
  [ -z "$pending" ] && pending="$total"
  printf "%s：${B}%s${N} 个群，消息：%s\n" "$title" "$total" "$(msg_summary)"
  local force=""
  if [ "$pending" -eq 0 ]; then
    printf "\n${Y}名单里这些群今天都已发过同一内容（自动跳过，不会重发）。${N}\n"
    printf "要${B}强制重发${N}，回复 ${B}1${N}；其他任意键取消："
    read -r c1 || true
    [ "${c1:-}" = "1" ] || { echo "已取消（未重发）。"; return; }
    force="--force"
  else
    printf "今天还可发 ${B}%s${N} 个群（今日已发过的会自动跳过）。\n" "$pending"
    printf "${Y}运行期间电脑不能动鼠标键盘；按住 Esc 可在当前群发完后安全停止；中断后重跑会接着发剩下的。${N}\n"
    printf "确认开始，回复 ${B}1${N}（其他任意键取消）："
    read -r c2 || true
    [ "${c2:-}" = "1" ] || { echo "已取消。"; return; }
  fi
  echo
  "$BIN" run -c config.json -g groups.txt -m message.json --data data $limit_args $force
  local rc=$?
  echo
  local f; f="$(ls -t "$DIR"/data/run-*.csv 2>/dev/null | head -1)"
  if [ $rc -eq 0 ]; then
    printf "${Gc}✓ 本轮结束${N}（结果表：%s，菜单 9 可查看）\n" "${f##*/}"
  else
    printf "${Y}本轮有未发送/失败的群（返回码 %s），结果表：%s，先看上面日志${N}\n" "$rc" "${f##*/}"
  fi
}

do_report() {
  local f; f="$(ls -t "$DIR"/data/run-*.csv 2>/dev/null | head -1)"
  if [ -z "$f" ]; then echo "还没有结果文件（data/run-*.csv）。"; return; fi
  echo; echo "最近一次结果：$f"; echo
  cat "$f"
  open -e "$f" 2>/dev/null || true
}

ensure_groups_perm() {
  if [ "$(count_groups)" -eq 0 ]; then
    printf "\n${Y}✗ 群名单还是空的：先选 5) 编辑 groups.txt（一行一个群名），保存后回来。${N}\n"; return 1
  fi
  if ! perm_ok; then
    printf "\n${Y}✗ 还没拿到辅助功能权限：先选 1) 检测权限与环境，按提示勾选后重开终端。${N}\n"; return 1
  fi
  return 0
}

ensure_source() {
  local cur; cur="$(multi_source)"
  if [ -n "$cur" ]; then
    printf "素材群：${B}%s${N}（直接回车沿用；输入新群名则更换）：" "$cur"
  else
    printf "输入${B}素材群名称${N}（先在企微建好素材群并把它发消息进去）："
  fi
  read -r ns || true
  ns="${ns:-}"
  if [ -n "$ns" ]; then
    save_multi_source "$ns"
    printf "已保存素材群：${B}%s${N}\n" "$(multi_source)"
  elif [ -z "$cur" ]; then
    echo "没有素材群名，已取消。"
    return 1
  fi
  return 0
}

do_multi() {
  local mode="$1"
  ensure_groups_perm || return
  ensure_source || return
  echo
  if [ "$mode" = "dry" ]; then
    "$BIN" multi -c config.json -g groups.txt --data data --dry
  else
    printf "多选转发：素材群「${B}%s${N}」，名单 ${B}$(count_groups)${N} 个群，已发 ${B}$(multi_done_n)${N} 个\n" "$(multi_source)"
    printf "${D}脚本会自动：右键最底部气泡→多选→自动圈选消息包→等你回复 1 确认→逐条转发→弹窗逐个勾选群→发送。运行中别动键鼠，按住 Esc 可安全停，重跑会续传。${N}\n"
    caffeinate -i "$BIN" multi -c config.json -g groups.txt --data data
    local rc=$?
    if [ $rc -eq 0 ]; then
      printf "${Gc}✓ 多选转发结束${N}（进度已存 data/multi-state.json，已发 %s/%s 个群）\n" "$(multi_done_n)" "$(count_groups)"
    else
      printf "${Y}本轮中止（返回码 %s）：看上面 ✗ 提示；修好后重选 B 会从没发的群续传${N}\n" "$rc"
    fi
  fi
}

do_multi_schedule() {
  ensure_groups_perm || return
  ensure_source || return
  printf "定时时间（24 小时制 HH:MM，例如 22:30）："
  read -r t || true
  t="${t:-}"
  if ! printf '%s' "$t" | grep -Eq '^([01]?[0-9]|2[0-3]):[0-5][0-9]$'; then
    echo "时间格式不对（要 HH:MM，如 22:30），已取消。"; return
  fi
  echo
  printf "已设定：今天/明天最近的 ${B}%s${N} 自动执行多选转发（素材群：%s，名单 %s 个群，已发 %s 个）。\n" "$t" "$(multi_source)" "$(count_groups)" "$(multi_done_n)"
  printf "${D}★ 请保持本终端窗口开着（可最小化，不能关）；脚本已带 caffeinate 防休眠。等待中按 Esc 可取消定时。${N}\n\n"
  caffeinate -i "$BIN" multi -c config.json -g groups.txt --data data --at "$t"
  local rc=$?
  if [ $rc -eq 0 ]; then
    printf "\n${Gc}✓ 定时任务结束${N}（已发 %s/%s 个群）\n" "$(multi_done_n)" "$(count_groups)"
  else
    printf "\n${Y}定时任务中止/未完成（返回码 %s），看上面 ✗ 提示；重跑会续传${N}\n" "$rc"
  fi
}

do_set_speed() {
  printf "当前平均推送速度：${B}%s 秒/群${N}（800 群约 %.1f 分钟）\n" "$(multi_avg)" "$(echo "$(multi_avg) * 800 / 60" | bc -l 2>/dev/null || echo 30)"
  printf "输入新的平均速度（秒/群，如 2.25；越小越快，但每步随机抖动+UI 实际耗时会兜底）："
  read -r v || true
  v="${v:-}"
  python3 - "$DIR/config.json" "$v" <<'PY'
import json, sys
p, v = sys.argv[1], sys.argv[2].strip()
try:
    x = float(v)
    if not (0.5 <= x <= 120): raise ValueError
except Exception:
    print("无效数值（要在 0.5~120 之间），未修改。"); sys.exit(0)
d = json.load(open(p, encoding="utf-8")); d.setdefault("pace", {})["avgPerGroupSec"] = x
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("已保存：平均 %.2f 秒/群（800 群约 %.1f 分钟）" % (x, x * 800 / 60))
PY
}

do_risk() {
  echo
  "$BIN" risk -c config.json --data data
  printf "\n回复 ${B}1${N} 把风控状态重置为「正常」（确认账号确实无异常后再做）；其他键返回："
  read -r c || true
  if [ "${c:-}" = "1" ]; then "$BIN" risk -c config.json --data data --reset; fi
}

do_multi_reset() {
  printf "清空多选进度（之后会从名单第 1 个群重新发）？回复 ${B}1${N} 确认，其他键取消："
  read -r c || true
  if [ "${c:-}" = "1" ]; then
    rm -f "$DIR/data/multi-state.json"
    echo "已清空多选进度。"
  else
    echo "已取消。"
  fi
}

# ---------- 主循环 ----------
while :; do
  banner
  printf "请选择 [0-9 / A-F]: "
  read -r choice || break
  case "${choice:-}" in
    1) do_check; pause ;;
    2) do_shot; pause ;;
    3) do_probe; pause ;;
    4) do_set_message; pause ;;
    5) do_edit_groups ;;
    6) do_dry; pause ;;
    7) do_run "--limit 3" "试跑" ""; pause ;;
    8) do_run "" "全量运行" ""; pause ;;
    9) do_report; pause ;;
    a|A) do_multi dry; pause ;;
    b|B) do_multi run; pause ;;
    c|C) do_multi_reset; pause ;;
    d|D) do_multi_schedule; pause ;;
    e|E) do_set_speed; pause ;;
    f|F) do_risk; pause ;;
    0) echo "已退出。"; exit 0 ;;
    *) echo "请输入 0~9 或 A-F。"; sleep 1 ;;
  esac
done
