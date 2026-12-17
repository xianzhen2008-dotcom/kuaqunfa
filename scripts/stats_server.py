#!/usr/bin/env python3
# 快群发 · 匿名使用统计接收端（标准库，无第三方依赖）
# 用法： python3 scripts/stats_server.py --port 8787 [--token 可选请求头校验]
# 接收：POST /heartbeat  JSON {install_id, version, event: heartbeat|task_start|task_end, ts, os, ...}
# 查看： GET /summary  (JSON)    GET /  (网页看板)
import argparse, json, os, threading, time
from collections import defaultdict
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA_FILE = os.environ.get("KQ_STATS_FILE", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "stats-data.jsonl"))
TOKEN = ""
LOCK = threading.Lock()

def load_events():
    rows = []
    if os.path.exists(DATA_FILE):
        with open(DATA_FILE, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rows.append(json.loads(line))
                except Exception:
                    continue
    return rows

def summary():
    rows = load_events()
    now = time.time()
    installs = {}
    by_version = defaultdict(int)
    tasks_started = 0
    tasks_ended = 0
    tasks_ok = 0
    days = defaultdict(set)
    for r in rows:
        iid = str(r.get("install_id") or "")
        if not iid:
            continue
        ts = float(r.get("ts") or 0)
        ver = str(r.get("version") or "?")
        ev = r.get("event")
        info = installs.setdefault(iid, {"first": ts, "last": ts, "version": ver})
        info["first"] = min(info["first"], ts)
        if ts >= info["last"]:
            info["last"] = ts
            info["version"] = ver
        by_version[ver] += 0  # 下面按 install 累计
        if ev == "task_start":
            tasks_started += 1
        elif ev == "task_end":
            tasks_ended += 1
            if r.get("exit") == 0:
                tasks_ok += 1
        day = datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%d")
        days[day].add(iid)
    for i in installs.values():
        by_version[i["version"]] += 1
    week = {}
    for i in range(6, -1, -1):
        d = datetime.fromtimestamp(now - i * 86400, timezone.utc).strftime("%Y-%m-%d")
        week[d] = len(days.get(d, set()))
    return {
        "total_installs": len(installs),
        "active_24h": sum(1 for i in installs.values() if i["last"] >= now - 86400),
        "active_7d": sum(1 for i in installs.values() if i["last"] >= now - 7 * 86400),
        "active_30d": sum(1 for i in installs.values() if i["last"] >= now - 30 * 86400),
        "by_version": dict(sorted(by_version.items())),
        "tasks_started": tasks_started,
        "tasks_ended": tasks_ended,
        "tasks_succeeded": tasks_ok,
        "daily_active_7d": week,
        "last_event_at": max([i["last"] for i in installs.values()], default=0),
        "updated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }

HTML = """<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>快群发 · 使用统计</title><style>
body{margin:0;background:#f4f6fb;font-family:-apple-system,"PingFang SC","Microsoft YaHei",sans-serif;color:#0f172a}
.wrap{max-width:980px;margin:0 auto;padding:36px 22px}h1{font-size:22px;margin:0 0 4px}.sub{color:#64748b;font-size:13px;margin-bottom:20px}
.grid{display:grid;grid-template-columns:repeat(4,1fr);gap:12px;margin-bottom:18px}.c{background:#fff;border:1px solid #e6eaf2;border-radius:14px;padding:16px 18px}
.k{font-size:12px;color:#64748b}.v{font-size:26px;font-weight:750;margin-top:4px}
table{width:100%;border-collapse:collapse;background:#fff;border:1px solid #e6eaf2;border-radius:14px;overflow:hidden;margin-bottom:18px}
th,td{padding:10px 14px;border-bottom:1px solid #eef1f7;text-align:left;font-size:13.5px}th{background:#fafbfd;color:#64748b;font-size:12.5px}
.card{background:#fff;border:1px solid #e6eaf2;border-radius:14px;padding:18px;margin-bottom:18px}.bar{display:flex;align-items:flex-end;gap:10px;height:120px;padding-top:8px}
.bar div{flex:1;background:linear-gradient(180deg,#3b82f6,#93c5fd);border-radius:6px 6px 0 0;min-height:2px;position:relative}
.bar span{position:absolute;top:-18px;left:0;right:0;text-align:center;font-size:11px;color:#475569}
.bar b{display:block;text-align:center;font-size:11px;color:#64748b;font-weight:500;margin-top:4px}
@media(max-width:700px){.grid{grid-template-columns:repeat(2,1fr)}}
</style></head><body><div class="wrap"><h1>快群发 · 安装与使用统计</h1><div class="sub" id="ts">加载中…</div>
<div class="grid"><div class="c"><div class="k">累计安装（独立设备）</div><div class="v" id="v1">-</div></div>
<div class="c"><div class="k">24 小时活跃</div><div class="v" id="v2">-</div></div>
<div class="c"><div class="k">7 天活跃</div><div class="v" id="v3">-</div></div>
<div class="c"><div class="k">30 天活跃</div><div class="v" id="v4">-</div></div></div>
<div class="card"><b>最近 7 天日活（按事件 UTC 日期）</b><div class="bar" id="bar"></div><div id="days" style="display:flex;gap:10px;font-size:11px;color:#64748b;margin-top:2px"></div></div>
<table><thead><tr><th>指标</th><th>数值</th></tr></thead><tbody id="tb"></tbody></table>
<table><thead><tr><th>版本分布</th><th>安装数</th></tr></thead><tbody id="ver"></tbody></table></div>
<script>
fetch('/summary').then(function(r){return r.json()}).then(function(d){
  document.getElementById('ts').textContent='更新于 '+d.updated_at+' · 每 15 秒自动刷新';
  var m=[d.total_installs,d.active_24h,d.active_7d,d.active_30d]; for(var i=0;i<4;i++) document.getElementById('v'+(i+1)).textContent=m[i];
  var days=Object.keys(d.daily_active_7d), vals=days.map(function(k){return d.daily_active_7d[k]});
  var mx=Math.max.apply(null,vals.concat([1])); var bar=document.getElementById('bar'), dl=document.getElementById('days'); bar.innerHTML=''; dl.innerHTML='';
  days.forEach(function(k,i){ var e=document.createElement('div'); e.style.height=Math.max(3,Math.round(vals[i]/mx*110))+'px'; var s=document.createElement('span'); s.textContent=vals[i]; e.appendChild(s); bar.appendChild(e); var b=document.createElement('b'); b.textContent=k.slice(5); dl.appendChild(b); });
  var rows=[['任务开始次数',d.tasks_started],['任务结束次数',d.tasks_ended],['任务成功完成',d.tasks_succeeded],['最近事件时间',d.last_event_at?new Date(d.last_event_at*1000).toLocaleString():'-']];
  document.getElementById('tb').innerHTML=rows.map(function(r){return '<tr><td>'+r[0]+'</td><td>'+r[1]+'</td></tr>'}).join('');
  document.getElementById('ver').innerHTML=Object.keys(d.by_version).map(function(v){return '<tr><td>'+v+'</td><td>'+d.by_version[v]+'</td></tr>'}).join('')||'<tr><td colspan=2>暂无数据</td></tr>';
}).catch(function(){document.getElementById('ts').textContent='加载失败'}); setInterval(function(){location.reload()},15000);
</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        b = body if isinstance(body, bytes) else str(body).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)
    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/summary":
            self._send(200, json.dumps(summary(), ensure_ascii=False))
        elif path in ("/", "/index.html"):
            self._send(200, HTML, "text/html; charset=utf-8")
        else:
            self._send(404, json.dumps({"ok": False, "error": "not found"}))
    def do_POST(self):
        if TOKEN and self.headers.get("X-Stats-Token") != TOKEN:
            self._send(401, json.dumps({"ok": False, "error": "bad token"})); return
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except Exception:
            n = 0
        if n <= 0 or n > 65536:
            self._send(400, json.dumps({"ok": False, "error": "bad body"})); return
        try:
            obj = json.loads(self.rfile.read(n).decode("utf-8"))
            if not isinstance(obj, dict) or not obj.get("install_id"):
                raise ValueError
        except Exception:
            self._send(400, json.dumps({"ok": False, "error": "invalid json"})); return
        # 只保留最少字段，不存 IP、主机名等
        keep = {k: obj.get(k) for k in ("install_id", "version", "event", "ts", "os", "dry", "noSend", "targeted", "exit", "duration_sec") if k in obj}
        with LOCK:
            with open(DATA_FILE, "a", encoding="utf-8") as f:
                f.write(json.dumps(keep, ensure_ascii=False) + "\n")
        self._send(200, json.dumps({"ok": True}))

def main():
    global DATA_FILE, TOKEN
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8787)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--token", default="")
    ap.add_argument("--data", default="")
    args = ap.parse_args()
    TOKEN = args.token
    if args.data:
        DATA_FILE = args.data
    DATA_FILE = os.path.abspath(DATA_FILE)
    print(f"快群发统计接收端已启动： http://{args.bind}:{args.port}/  （数据：{DATA_FILE}）")
    ThreadingHTTPServer((args.bind, args.port), Handler).serve_forever()

if __name__ == "__main__":
    main()
