// wcbot — 企业微信 macOS 客户端「模拟人工操作」批量转发工具（单文件，无第三方依赖）
// 编译：swiftc -O main.swift -o bin/wcbot
//
// 命令：
//   wcbot check                                  检查辅助功能权限 + 定位企微窗口
//   wcbot shot [out.png]                         截当前企微窗口，用于核对 layout.json 锚点
//   wcbot probe -c config.json "群名"            只做「搜索→打开首个结果→OCR 校验群名」，不发消息
//   wcbot run -c config.json -g groups.txt -m message.json [--start N] [--limit N] [--no-verify] [--dry]
//
// 原理：激活企微 → 点搜索框 → ⌘A 清旧词 → 剪贴板粘贴群名 → 点首个结果进入会话 →
//       截屏 + Vision OCR 校验会话标题与目标群名一致 → 点输入框 → 依次粘贴文本/图片/文件并回车发送。
// 全程可见、有节奏停顿；按 Esc 可在任意一轮间隙中止。

import Cocoa
import Vision
import ApplicationServices

// ============================== 参数解析 ==============================
var rawArgs: [String] = Array(CommandLine.arguments.dropFirst())
func argValue(_ names: [String]) -> String? {
    for n in names {
        if let i = rawArgs.firstIndex(of: n), i + 1 < rawArgs.count { return rawArgs[i + 1] }
    }
    return nil
}
func hasFlag(_ names: [String]) -> Bool { names.contains { rawArgs.contains($0) } }
func positional(removing names: [String]) -> [String] {
    var out: [String] = []
    var skipNext = false
    let args = Array(rawArgs.dropFirst()) // 第 0 位是子命令
    for (i, a) in args.enumerated() {
        if skipNext { skipNext = false; continue }
        if names.contains(a) { if i + 1 < args.count && !args[i + 1].hasPrefix("-") { skipNext = true }; continue }
        if a.hasPrefix("-") { continue }
        out.append(a)
    }
    return out
}

// ============================== 配置 ==============================
struct Settings {
    var bundleId = "com.tencent.WeWorkMac"
    // 归一化锚点（相对企微窗口左上角，0~1）
    var searchBox: [Double] = [0.25, 0.043]
    var firstResult: [Double] = [0.27, 0.105]
    var inputBox: [Double] = [0.66, 0.85]
    var headerRect: [Double] = [0.42, 0.0, 0.36, 0.09]
    var chatRect: [Double] = [0.42, 0.08, 0.38, 0.66]
    // 节奏（毫秒）
    var afterActivateMs = 450
    var searchWaitMs = 1000
    var openWaitMs = 1000
    var afterPasteMs = 400
    var afterSendMs = 700
    var betweenGroupsMs: [Int] = [3000, 6000]
    // 校验
    var verifyEnabled = true
    var minScore = 0.8
    var minDiffRatio = 0.002
    var lcsRatio = 0.55
    var maxIdleWaitMs = 15000
    // 小程序等「源消息转发」流程（默认关闭，需按本机界面校准）
    var forwardEnabled = false
    var forwardSourceChat = ""
    var forwardMessagePoint: [Double] = [0.60, 0.30]
    var forwardMenuPoint: [Double] = [0.63, 0.33]
    var forwardDialogSearch: [Double] = [0.50, 0.22]
    var forwardDialogFirst: [Double] = [0.50, 0.32]
    var forwardDialogConfirm: [Double] = [0.70, 0.80]
    // 多选模式（素材群圈选消息包 -> 逐条转发）
    var multiSourceChat = ""
    var multiPickCount = 2
    var multiPerRound = 9
    var multiConfirmEach = false
    var multiCheckboxX = 0.411
    var multiDialogSearchWaitMs = 850
    var multiDialogWaitMs = 4000
    var multiBetweenRoundsMs: [Int] = [2000, 4500]
    // 平均推送速度（秒/群，用于节奏控制）与拟人抖动区间
    var avgPerGroupSec = 2.25
    var jitterMin = 0.68
    var jitterMax = 1.38
    // 发送保护（触发后自动降级：只发文案不推素材，再触发则停用）
    var riskEnabled = true
    var riskImageQuotaPerHour = 0
    var riskMaxConsecutiveFailures = 2
    var riskSignalPauseMs = 180000
    var riskRecoverAfterHours = 6.0
    // 远程控制服务（发送机 daemon）
    var daemonPort = 18900
    var daemonBind = "auto"
    var daemonToken = ""
    // 版本更新检查 & 匿名使用统计
    var updateManifestUrl = "https://raw.githubusercontent.com/xianzhen2008-dotcom/kuaqunfa/main/update.json"
    var updateCheckHours = 6.0
    var statsEnabled = true
    var statsEndpoint = ""
    var statsIntervalHours = 12.0
    var riskKeywords: [String] = ["操作过于频繁", "操作频繁", "发送过于频繁", "请稍后再试", "发送失败", "已被限制", "限制使用", "账号异常", "账号存在异常", "安全验证", "身份验证", "重新登录", "重新登陆", "暂时无法发送", "已被禁言", "封禁", "冻结", "被投诉", "消息被拦截"]

    init(json: [String: Any]) {
        func d(_ k: String) -> [String: Any] { json[k] as? [String: Any] ?? [:] }
        func n(_ k: String) -> NSNumber? { json[k] as? NSNumber }
        let lay = d("layout"), pace = d("pace"), ver = d("verify"), fw = d("forward")
        if let v = json["wecomBundleId"] as? String { bundleId = v }
        func pt(_ d: [String: Any], _ k: String, _ def: [Double]) -> [Double] {
            if let a = d[k] as? [NSNumber], a.count >= 2 { return a.map { $0.doubleValue } }
            return def
        }
        searchBox = pt(lay, "searchBox", searchBox)
        firstResult = pt(lay, "firstResult", firstResult)
        inputBox = pt(lay, "inputBox", inputBox)
        if let a = lay["headerRect"] as? [NSNumber], a.count == 4 { headerRect = a.map { $0.doubleValue } }
        if let a = lay["chatRect"] as? [NSNumber], a.count == 4 { chatRect = a.map { $0.doubleValue } }
        if let v = pace["afterActivateMs"] as? NSNumber { afterActivateMs = v.intValue }
        if let v = pace["searchWaitMs"] as? NSNumber { searchWaitMs = v.intValue }
        if let v = pace["openWaitMs"] as? NSNumber { openWaitMs = v.intValue }
        if let v = pace["afterPasteMs"] as? NSNumber { afterPasteMs = v.intValue }
        if let v = pace["afterSendMs"] as? NSNumber { afterSendMs = v.intValue }
        if let a = pace["betweenGroupsMs"] as? [NSNumber], a.count == 2 { betweenGroupsMs = a.map { $0.intValue } }
        if let v = ver["enabled"] as? NSNumber { verifyEnabled = v.boolValue }
        if let v = ver["minScore"] as? NSNumber { minScore = v.doubleValue }
        if let v = ver["minDiffRatio"] as? NSNumber { minDiffRatio = v.doubleValue }
        if let v = ver["lcsRatio"] as? NSNumber { lcsRatio = v.doubleValue }
        if let v = pace["maxIdleWaitMs"] as? NSNumber { maxIdleWaitMs = v.intValue }
        if let v = fw["enabled"] as? NSNumber { forwardEnabled = v.boolValue }
        if let v = fw["sourceChat"] as? String { forwardSourceChat = v }
        forwardMessagePoint = pt(fw, "messagePoint", forwardMessagePoint)
        forwardMenuPoint = pt(fw, "menuForwardPoint", forwardMenuPoint)
        forwardDialogSearch = pt(fw, "dialogSearchBox", forwardDialogSearch)
        forwardDialogFirst = pt(fw, "dialogFirstResult", forwardDialogFirst)
        forwardDialogConfirm = pt(fw, "dialogConfirm", forwardDialogConfirm)
        let mu = d("multi")
        if let v = mu["sourceChat"] as? String, !v.isEmpty { multiSourceChat = v }
        if let v = mu["pickCount"] as? NSNumber { multiPickCount = max(1, v.intValue) }
        if let v = mu["perRound"] as? NSNumber { multiPerRound = max(1, v.intValue) }
        if let v = mu["confirmEachRound"] as? NSNumber { multiConfirmEach = v.boolValue }
        if let v = mu["checkboxX"] as? NSNumber { multiCheckboxX = v.doubleValue }
        if let v = mu["dialogSearchWaitMs"] as? NSNumber { multiDialogSearchWaitMs = v.intValue }
        if let v = mu["dialogWaitMs"] as? NSNumber { multiDialogWaitMs = v.intValue }
        if let a = mu["betweenRoundsMs"] as? [NSNumber], a.count == 2 { multiBetweenRoundsMs = a.map { $0.intValue } }
        if let v = pace["avgPerGroupSec"] as? NSNumber { avgPerGroupSec = max(0.2, v.doubleValue) }
        if let v = pace["jitterMin"] as? NSNumber { jitterMin = v.doubleValue }
        if let v = pace["jitterMax"] as? NSNumber { jitterMax = v.doubleValue }
        let rk = d("risk")
        if let v = rk["enabled"] as? NSNumber { riskEnabled = v.boolValue }
        if let v = rk["imageQuotaPerHour"] as? NSNumber { riskImageQuotaPerHour = max(0, v.intValue) }
        if let v = rk["maxConsecutiveFailures"] as? NSNumber { riskMaxConsecutiveFailures = max(1, v.intValue) }
        if let v = rk["signalPauseMs"] as? NSNumber { riskSignalPauseMs = max(0, v.intValue) }
        if let v = rk["recoverAfterHours"] as? NSNumber { riskRecoverAfterHours = max(0.1, v.doubleValue) }
        if let a = rk["keywords"] as? [String], !a.isEmpty { riskKeywords = a }
        let dm = d("daemon")
        if let v = dm["port"] as? NSNumber { daemonPort = v.intValue }
        if let v = dm["bind"] as? String, !v.isEmpty { daemonBind = v }
        if let v = dm["token"] as? String { daemonToken = v }
        let up = d("update")
        if let v = up["manifestUrl"] as? String, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { updateManifestUrl = v }
        if let v = up["checkHours"] as? NSNumber { updateCheckHours = v.doubleValue }
        let stt = d("stats")
        if let v = stt["enabled"] as? NSNumber { statsEnabled = v.boolValue }
        if let v = stt["endpoint"] as? String { statsEndpoint = v }
        if let v = stt["intervalHours"] as? NSNumber { statsIntervalHours = max(0.1, v.doubleValue) }
    }
}

func loadJSON(_ path: String) -> [String: Any] {
    guard let data = FileManager.default.contents(atPath: path) else { err("读取失败：\(path)"); exit(1) }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { err("JSON 解析失败：\(path)"); exit(1) }
    return obj
}

// ============================== 日志 ==============================
let tsFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
func log(_ s: String) { print("[\(tsFmt.string(from: Date()))] \(s)"); fflush(stdout) }
func err(_ s: String) { FileHandle.standardError.write(("[\(tsFmt.string(from: Date()))] ✗ \(s)\n").data(using: .utf8)!) }
func sleepMs(_ ms: Int) { if ms > 0 { Thread.sleep(forTimeInterval: Double(ms) / 1000.0) } }

// ============================== 权限 ==============================
func axTrusted(prompt: Bool = false) -> Bool {
    if prompt {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
    return AXIsProcessTrusted()
}

// ============================== 窗口定位 ==============================
struct WinInfo { let id: Int; let pid: pid_t; let rect: CGRect }

func runningWeCom(_ bundleId: String) -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first
        ?? NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleId }
}

func wecomWindow(pid: pid_t) -> WinInfo? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var best: WinInfo?
    var bestArea: CGFloat = 0
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid else { continue }
        guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
        guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"] else { continue }
        if width < 400 || height < 300 { continue }
        let area = width * height
        if area > bestArea {
            bestArea = area
            let id = (w[kCGWindowNumber as String] as? Int) ?? 0
            best = WinInfo(id: id, pid: pid, rect: CGRect(x: x, y: y, width: width, height: height))
        }
    }
    return best
}

/// 列出企业微信进程当前屏幕上所有窗口（可按层级筛选）。
/// 注意：右键菜单是企业微信自己弹出的独立窗口（layer=0），不在主窗口截图里，必须单独按窗口 id 截。
func wecomWindowsAll(pid: pid_t, layer: Int? = nil) -> [WinInfo] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var out: [WinInfo] = []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid else { continue }
        let l = (w[kCGWindowLayer as String] as? Int) ?? 0
        if let want = layer, l != want { continue }
        guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let ww = b["Width"], let hh = b["Height"] else { continue }
        let id = (w[kCGWindowNumber as String] as? Int) ?? 0
        out.append(WinInfo(id: id, pid: pid, rect: CGRect(x: x, y: y, width: ww, height: hh)))
    }
    return out
}

func resolveWin(_ st: Settings) -> WinInfo? {
    guard let app = runningWeCom(st.bundleId) else { err("未找到企业微信进程（bundleId=\(st.bundleId)），请先登录桌面端"); return nil }
    guard let win = wecomWindow(pid: app.processIdentifier) else { err("未找到企业微信主窗口"); return nil }
    return win
}

func screenPoint(_ norm: [Double], _ r: CGRect) -> CGPoint {
    var x = r.minX + CGFloat(norm[0]) * r.width
    var y = r.minY + CGFloat(norm[1]) * r.height
    x = max(r.minX + 2, min(r.maxX - 2, x))
    y = max(r.minY + 2, min(r.maxY - 2, y))
    return CGPoint(x: x, y: y)
}

// ============================== 拟人节奏（平均速度 + 随机抖动） ==============================
var gJitMin = 0.68
var gJitMax = 1.38
let gLongPauseProb = 0.04   // 偶发“走神”停顿概率（额外 +300~1100ms）

func applyPace(_ st: Settings) {
    gJitMin = max(0.2, min(2.0, st.jitterMin))
    gJitMax = max(gJitMin, min(2.5, st.jitterMax))
}
/// 把基准毫秒按 [jitterMin, jitterMax] 随机缩放（常态 0.68~1.38 倍），小概率再加一段停顿
func jit(_ base: Int) -> Int {
    if base <= 0 { return base }
    var v = Int(Double(base) * Double.random(in: gJitMin...gJitMax))
    if Double.random(in: 0..<1) < gLongPauseProb { v += Int.random(in: 300...1100) }
    return max(12, v)
}
func jsleep(_ base: Int) { sleepMs(jit(base)) }

// ============================== 输入事件 ==============================
let hid = CGEventSource(stateID: .hidSystemState)

// 记录“我们最后一次发出输入”的时刻，用来区分用户自己动的键鼠（人工打断）
var lastOwnEventAt: Double = 0
func uptimeNow() -> Double { ProcessInfo.processInfo.systemUptime }
func touchOwn() { lastOwnEventAt = uptimeNow() }

func moveMouse(_ p: CGPoint) {
    CGEvent(mouseEventSource: hid, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    touchOwn()
}

func click(_ p: CGPoint, button: CGMouseButton = .left, right: Bool = false) {
    moveMouse(p)
    jsleep(40)
    let down: CGEventType = right ? .rightMouseDown : .leftMouseDown
    let up: CGEventType = right ? .rightMouseUp : .leftMouseUp
    CGEvent(mouseEventSource: hid, mouseType: down, mouseCursorPosition: p, mouseButton: button)?.post(tap: .cghidEventTap)
    jsleep(40)
    CGEvent(mouseEventSource: hid, mouseType: up, mouseCursorPosition: p, mouseButton: button)?.post(tap: .cghidEventTap)
    touchOwn()
}

func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
    let d = CGEvent(keyboardEventSource: hid, virtualKey: code, keyDown: true)
    d?.flags = flags
    d?.post(tap: .cghidEventTap)
    jsleep(28)
    let u = CGEvent(keyboardEventSource: hid, virtualKey: code, keyDown: false)
    u?.flags = flags
    u?.post(tap: .cghidEventTap)
    jsleep(28)
    touchOwn()
}

func secondsSince(_ t: CGEventType) -> Double {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t)
}
/// 最近是否有“不是我们发的”指针动作（人工正在操作电脑/企微）。
/// 注意：不用 keyDown —— 本机会有后台进程周期性合成 keyDown（约每 0.5~1s 一次），聚合计数不可靠；
/// 指针事件（move/click/drag/scroll）实测干净，用它判断人工接管。
func externalActivity(recentWithin: Double = 1.0) -> Bool {
    let since = min(secondsSince(.leftMouseDown), secondsSince(.rightMouseDown), secondsSince(.otherMouseDown),
                    secondsSince(.leftMouseDragged), secondsSince(.rightMouseDragged), secondsSince(.scrollWheel), secondsSince(.mouseMoved))
    let mine = uptimeNow() - lastOwnEventAt
    return since < min(recentWithin, mine - 0.12)
}
/// 等人工停手（连续 1 秒无外部输入），最多等 maxMs
func waitUserIdle(maxMs: Int) -> Bool {
    let t0 = Date()
    while Date().timeIntervalSince(t0) * 1000 < Double(maxMs) {
        if !externalActivity(recentWithin: 1.0) { return true }
        sleepMs(250)
    }
    return !externalActivity(recentWithin: 1.0)
}

let KEY_A: CGKeyCode = 0
let KEY_V: CGKeyCode = 9
let KEY_RETURN: CGKeyCode = 36
let KEY_ESC: CGKeyCode = 53

func escHeld() -> Bool {
    CGEventSource.keyState(.combinedSessionState, key: KEY_ESC)
}

var gStopFlagPath = ""
/// Esc 或远程控制写入的 stop.flag 都视为安全停止请求
func stopHeld() -> Bool {
    if escHeld() { return true }
    if !gStopFlagPath.isEmpty && FileManager.default.fileExists(atPath: gStopFlagPath) { return true }
    return false
}

// ============================== 剪贴板 ==============================
let pb = NSPasteboard.general
var savedClipboard: String?

func saveClipboardOnce() {
    if savedClipboard == nil { savedClipboard = pb.string(forType: .string) ?? "" }
}
func restoreClipboard() {
    if let s = savedClipboard {
        pb.clearContents()
        if !s.isEmpty { pb.setString(s, forType: .string) }
        savedClipboard = nil
    }
}
func copyText(_ s: String) -> Bool {
    pb.clearContents()
    return pb.setString(s, forType: .string)
}
func copyImage(_ path: String) -> Bool {
    guard let img = NSImage(contentsOfFile: path), let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return false }
    pb.clearContents()
    return pb.setData(png, forType: .png)
}
func copyFile(_ path: String) -> Bool {
    pb.clearContents()
    return pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
}

// ============================== 截图 & OCR ==============================
func captureWindowPNG(_ wid: Int, to path: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-l", String(wid), "-x", "-o", path]
    p.standardError = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
}

func nsImageToCG(_ img: NSImage) -> CGImage? {
    guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.cgImage
}

struct OCRItem {
    let text: String
    let x: Double   // 相对裁剪区域左上角，0~1
    let y: Double
    let w: Double
    let h: Double
    let conf: Float
    var cx: Double { x + w / 2 }
    var cy: Double { y + h / 2 }
}

func ocr(_ cg: CGImage, region: [Double]? = nil) -> [OCRItem] {
    var img = cg
    if let r = region, r.count == 4, r[2] > 0, r[3] > 0 {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let crop = CGRect(x: CGFloat(r[0]) * W, y: CGFloat(r[1]) * H, width: CGFloat(r[2]) * W, height: CGFloat(r[3]) * H).integral
        if let c = cg.cropping(to: crop) { img = c }
    }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    let handler = VNImageRequestHandler(cgImage: img, options: [:])
    do { try handler.perform([req]) } catch { return [] }
    return (req.results ?? []).compactMap { obs in
        guard let top = obs.topCandidates(1).first else { return nil }
        let b = obs.boundingBox
        return OCRItem(text: top.string, x: Double(b.minX), y: Double(1 - b.maxY), w: Double(b.width), h: Double(b.height), conf: top.confidence)
    }
}

func normalize(_ s: String) -> String {
    s.replacingOccurrences(of: " ", with: "")
        .replacingOccurrences(of: "\u{2026}", with: "")
        .replacingOccurrences(of: "\n", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func titleMatches(expected: String, items: [OCRItem], minScore: Double) -> (Bool, Double, String) {
    let e = normalize(expected)
    if e.isEmpty { return (false, 0, "") }
    var best = 0.0
    var bestText = ""
    for it in items {
        let t = normalize(it.text)
        if t.isEmpty { continue }
        var score = 0.0
        if t == e { score = 1.0 }
        else if t.contains(e) || e.contains(t) {
            let shorter = min(t.count, e.count)
            if shorter >= 3 { score = 0.85 } else { score = 0.0 }
        } else {
            // OCR 偶发缺字：按字符集合重叠率兜底
            let setE = Set(e), setT = Set(t)
            let overlap = Double(setE.intersection(setT).count) / Double(max(setE.count, 1))
            if overlap >= 0.9 && e.count >= 3 { score = 0.8 }
        }
        if score > best { best = score; bestText = t }
    }
    return (best >= minScore, best, bestText)
}

func normalizeAll(_ s: String) -> String {
    String(String.UnicodeScalarView(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
}

/// 最长公共子串长度（容忍 OCR 个别错字/漏字）
func lcsLen(_ a: String, _ b: String) -> Int {
    let A = Array(a), B = Array(b)
    if A.isEmpty || B.isEmpty { return 0 }
    var prev = [Int](repeating: 0, count: B.count + 1)
    var cur = [Int](repeating: 0, count: B.count + 1)
    var best = 0
    for i in 1...A.count {
        for j in 1...B.count {
            if A[i - 1] == B[j - 1] {
                let v = prev[j - 1] + 1
                cur[j] = v
                if v > best { best = v }
            } else { cur[j] = 0 }
        }
        swap(&prev, &cur)
        for j in 0...B.count { cur[j] = 0 }
    }
    return best
}

/// 在最底一屏文字里找一段目标文字并返回其精确位置（窗口归一化坐标）。
/// Vision 常把相邻按钮识别成同一行（如「逐条转发 合并转发」），若直接取整行框中心会点在两个按钮之间；
/// 这里用 VNRecognizedText.boundingBox(for:) 取目标词自己的子框，窗口尺寸变化导致按钮变宽/变窄时也能点准。
func ocrFindSubItem(_ cg: CGImage, region: [Double]?, wanted: String) -> OCRItem? {
    var img = cg
    if let r = region, r.count == 4, r[2] > 0, r[3] > 0 {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let crop = CGRect(x: CGFloat(r[0]) * W, y: CGFloat(r[1]) * H, width: CGFloat(r[2]) * W, height: CGFloat(r[3]) * H).integral
        if let c = cg.cropping(to: crop) { img = c }
    }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage: img, options: [:]).perform([req]) } catch { return nil }
    let want = normalizeAll(wanted)
    guard !want.isEmpty else { return nil }
    func mapped(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ conf: Float) -> OCRItem {
        if let rg = region, rg.count == 4 {
            return OCRItem(text: wanted, x: rg[0] + x * rg[2], y: rg[1] + y * rg[3], w: w * rg[2], h: h * rg[3], conf: conf)
        }
        return OCRItem(text: wanted, x: x, y: y, w: w, h: h, conf: conf)
    }
    var best: OCRItem? = nil
    var bestScore = 0
    for obs in (req.results ?? []) {
        guard let top = obs.topCandidates(1).first else { continue }
        let s = top.string
        let ns = normalizeAll(s)
        if ns.isEmpty { continue }
        let b = obs.boundingBox
        let full = (Double(b.minX), Double(1 - b.maxY), Double(b.width), Double(b.height))
        if ns == want { return mapped(full.0, full.1, full.2, full.3, top.confidence) }
        guard ns.contains(want) else { continue }
        // 按空白拆词，找包含目标词的 token，用 Vision 子串框（失败则按字符位置横向切分兜底）
        var idx = s.startIndex
        while idx < s.endIndex {
            while idx < s.endIndex, s[idx].isWhitespace { idx = s.index(after: idx) }
            let st = idx
            while idx < s.endIndex, !s[idx].isWhitespace { idx = s.index(after: idx) }
            guard st < idx else { continue }
            let tok = String(s[st..<idx])
            let nt = normalizeAll(tok)
            guard !nt.isEmpty, nt.contains(want) || want.contains(nt) else { continue }
            var x = full.0, y = full.1, w = full.2, h = full.3
            if let sb = try? top.boundingBox(for: st..<idx) {
                let r = sb.boundingBox
                x = Double(r.minX); y = Double(1 - r.maxY); w = Double(r.width); h = Double(r.height)
            } else if nt.count > 0 {
                let total = max(1, s.count)
                let pre = s.distance(from: s.startIndex, to: st)
                let len = s.distance(from: st, to: idx)
                w = full.2 * Double(len) / Double(total)
                x = full.0 + full.2 * Double(pre) / Double(total)
            }
            let score = nt.count
            if best == nil || score > bestScore { best = mapped(x, y, w, h, top.confidence); bestScore = score }
            break
        }
    }
    if let b = best { return b }
    // 兜底：OCR 个别错字时按最长公共子串模糊命中，退回整行框
    var fuzzy: (OCRItem, Int)? = nil
    for obs in (req.results ?? []) {
        guard let top = obs.topCandidates(1).first else { continue }
        let ns = normalizeAll(top.string)
        guard ns.count >= 2 else { continue }
        let l = lcsLen(ns, want)
        if l >= max(2, min(want.count, ns.count) - 1) {
            let b = obs.boundingBox
            let it = mapped(Double(b.minX), Double(1 - b.maxY), Double(b.width), Double(b.height), top.confidence)
            if fuzzy == nil || l > fuzzy!.1 { fuzzy = (it, l) }
        }
    }
    return fuzzy?.0
}

/// 真实送达校验（文字）：在会话消息区 OCR，必须找到刚发出的文案才算成功
func verifyTextInChat(_ c: Ctx, expected: String, shotPath: String) -> (ok: Bool, note: String) {
    let want = normalizeAll(expected)
    if want.isEmpty { return (true, "纯符号文案不做文字校验") }
    guard captureWindowPNG(c.win.id, to: shotPath), let img = NSImage(contentsOfFile: shotPath), let cg = nsImageToCG(img) else {
        return (false, "截屏失败，无法校验")
    }
    let chatR = detectChatRect(shotPath, winRect: c.win.rect)
    let items = ocr(cg, region: chatR)
    let got = normalizeAll(items.map { $0.text }.joined())
    if got.contains(want) { return (true, "文字已确认出现在会话（OCR 全文命中）") }
    let l = lcsLen(got, want)
    let ratio = Double(l) / Double(want.count)
    if l >= 4 && ratio >= c.st.lcsRatio { return (true, "文字已确认出现在会话（OCR 近似命中 \(l)/\(want.count) 字）") }
    return (false, "会话区未找到刚发的文案（最长匹配 \(l)/\(want.count) 字）")
}

func loadCG(_ path: String) -> CGImage? {
    guard let img = NSImage(contentsOfFile: path) else { return nil }
    return nsImageToCG(img)
}
func rgbaBuffer(_ cg: CGImage, w: Int, h: Int) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ok: Bool = buf.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? buf : nil
}
/// 两张截图在指定归一化区域内的像素变化比例（确认图片/文件真的出现在会话里）
func diffRatio(_ p1: String, _ p2: String, region: [Double]) -> Double {
    guard let c1 = loadCG(p1), let c2 = loadCG(p2) else { return 0 }
    let w = 320
    let h = max(1, Int(Double(w) * Double(c1.height) / Double(max(1, c1.width))))
    guard let b1 = rgbaBuffer(c1, w: w, h: h), let b2 = rgbaBuffer(c2, w: w, h: h) else { return 0 }
    let x0 = max(0, Int(region[0] * Double(w))), x1 = min(w, Int((region[0] + region[2]) * Double(w)))
    let y0 = max(0, Int(region[1] * Double(h))), y1 = min(h, Int((region[1] + region[3]) * Double(h)))
    var changed = 0, total = 0
    for y in y0..<y1 {
        let by = h - 1 - y
        for x in x0..<x1 {
            let i = (by * w + x) * 4
            let d = abs(Int(b1[i]) - Int(b2[i])) + abs(Int(b1[i + 1]) - Int(b2[i + 1])) + abs(Int(b1[i + 2]) - Int(b2[i + 2]))
            total += 1
            if d > 45 { changed += 1 }
        }
    }
    return total > 0 ? Double(changed) / Double(total) : 0
}

// ============================== 窗口布局自适应（窗口被拖大/拖小后不靠写死归一化坐标） ==============================
// 企微左侧导航、会话列表是固定像素宽度，聊天区随窗口宽度伸缩；原先按「某一窗口尺寸」标定的
// 归一化坐标（chatRect / checkboxX / 搜索框 / 按钮位置）在窗口尺寸变化后都会偏位。
// 这里统一从当前窗口截图里动态找会话区左边界，其余相对窗口/会话区换算。

/// 采样会话区左边界（会话列表灰底 → 聊天区白底），返回窗口归一化 x。失败时按 411pt 兜底。
func detectChatLeftNorm(_ shotPath: String, winRect: CGRect) -> Double {
    let fallback = 411.0 / max(1.0, Double(winRect.width))
    guard let cg = loadCG(shotPath), let buf = rgbaBuffer(cg, w: cg.width, h: cg.height) else { return fallback }
    let W = cg.width, H = cg.height
    func px(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let i = (y * W + x) * 4
        return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2]))
    }
    func cdist(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Int {
        abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2)
    }
    // 1) 亮/暗主题通用：会话列表与会话区之间有一条贯穿上下的细分隔线。
    //    找「两侧颜色接近（都是背景）而中间一列明显不同」的竖线，取覆盖行比例最高者。
    let y0 = Int(0.12 * Double(H)), y1 = Int(0.82 * Double(H))
    var bestScore = 0.0, bestX = -1
    var x = Int(0.25 * Double(W))
    while x <= Int(0.56 * Double(W)) {
        var hit = 0, total = 0
        var y = y0
        while y < y1 {
            let a = px(x - 3, y), b = px(x, y), c = px(x + 3, y)
            let d1 = cdist(a, b), d2 = cdist(c, b), d3 = cdist(a, c)
            if d1 >= 14 && d2 >= 14 && d3 <= 22 { hit += 1 }
            total += 1
            y += max(1, (y1 - y0) / 120)
        }
        let sc = total > 0 ? Double(hit) / Double(total) : 0
        if sc > bestScore { bestScore = sc; bestX = x }
        x += 1
    }
    if bestScore >= 0.55 && bestX > 0 { return Double(bestX) / Double(W) }
    // 2) 兜底：找右侧大面积白色页面（仅亮色主题）
    let y0b = Int(0.10 * Double(H)), y1b = Int(0.80 * Double(H))
    let stepYb = max(1, (y1b - y0b) / 140)
    func whiteFrac(_ xx: Int) -> Double {
        var white = 0, total = 0
        var yy = y0b
        while yy < y1b {
            let p = px(xx, yy)
            if p.0 >= 246 && p.1 >= 246 && p.2 >= 246 { white += 1 }
            total += 1
            yy += stepYb
        }
        return total > 0 ? Double(white) / Double(total) : 0
    }
    let minRun = max(4, Int(0.012 * Double(W)))
    var xx = Int(0.18 * Double(W)), runStart = -1
    let xEnd = Int(0.62 * Double(W))
    while xx < xEnd {
        if whiteFrac(xx) >= 0.88 {
            if runStart < 0 { runStart = xx }
            if xx - runStart + 1 >= minRun { return Double(runStart) / Double(W) - 0.002 }
        } else { runStart = -1 }
        xx += 1
    }
    return fallback
}

/// 动态会话区（消息显示区）归一化矩形 [x, y, w, h]。
func detectChatRect(_ shotPath: String, winRect: CGRect) -> [Double] {
    let left = detectChatLeftNorm(shotPath, winRect: winRect)
    let y = 0.078
    let h = 0.755
    let w = max(0.30, 0.985 - left)
    return [left, y, w, h]
}

/// 当前窗口下的会话区左边界（点/像素，窗口内坐标）
func chatLeftPt(_ winRect: CGRect, _ shotPath: String?) -> Double {
    if let p = shotPath { return detectChatLeftNorm(p, winRect: winRect) * Double(winRect.width) }
    return 411.0
}

/// 动态标题栏区域（窗口归一化矩形）：只覆盖会话标题所在的顶部条
func dynamicHeaderRect(_ winRect: CGRect) -> [Double] {
    let W = Double(winRect.width), H = Double(winRect.height)
    let x0 = min(0.95, (411.0 + 8.0) / max(1.0, W))
    return [x0, 0.0, max(0.10, 0.985 - x0), min(0.20, 72.0 / max(1.0, H))]
}

/// 由窗口内「距左上角的点(pt)」换算屏幕点
func pointInWin(_ winRect: CGRect, xPt: Double, yPt: Double) -> CGPoint {
    CGPoint(x: winRect.minX + CGFloat(xPt), y: winRect.minY + CGFloat(yPt))
}

// ============================== 动作封装 ==============================
struct Ctx { let st: Settings; let win: WinInfo; let dataDir: String; let debug: Bool }

func activateWeCom(_ st: Settings) {
    if let app = runningWeCom(st.bundleId) {
        app.activate(options: [.activateAllWindows])
        jsleep(st.afterActivateMs)
    }
}

func clickAt(_ c: Ctx, _ norm: [Double], right: Bool = false) {
    click(screenPoint(norm, c.win.rect), button: right ? .right : .left, right: right)
}

/// 搜索并打开会话；返回 OCR 校验结果
/// 搜索框 / 第一条结果在会话列表里的位置是固定像素（窗口拖大拖小后归一化比例会变），
/// 用当前窗口尺寸换算；校验失败时退回 config 里的归一化坐标再试一次。
func openChat(_ c: Ctx, name: String, debugTag: String? = nil, verify: Bool) -> (ok: Bool, reason: String) {
    let W = max(1.0, Double(c.win.rect.width)), H = max(1.0, Double(c.win.rect.height))
    let leftPt = chatLeftPt(c.win.rect, nil)   // 侧栏+会话列表是固定像素，不依赖截图
    let candidates: [(search: [Double], first: [Double])] = [
        ([(leftPt - 153.0) / W, 32.0 / H], [(leftPt - 130.0) / W, 122.0 / H]),
        (c.st.searchBox, c.st.firstResult)
    ]
    var lastReason = "标题未命中"
    for cand in candidates {
        // 1) 点搜索框
        clickAt(c, cand.search)
        jsleep(180)
        // 2) 全选旧内容，粘贴群名
        key(KEY_A, flags: .maskCommand)
        if !copyText(name) { return (false, "写剪贴板失败") }
        key(KEY_V, flags: .maskCommand)
        jsleep(c.st.searchWaitMs)
        // 3) 点第一条搜索结果
        clickAt(c, cand.first)
        jsleep(c.st.openWaitMs)
        // 4) 截图 OCR 校验标题
        if !verify { return (true, "未校验") }
        let shotPath = c.dataDir + "/debug/\(debugTag ?? "last")-open.png"
        if captureWindowPNG(c.win.id, to: shotPath), let img = NSImage(contentsOfFile: shotPath), let cg = nsImageToCG(img) {
            let hdr = dynamicHeaderRect(c.win.rect)
            let items = ocr(cg, region: hdr)
            let (ok, score, got) = titleMatches(expected: name, items: items, minScore: c.st.minScore)
            if ok { return (true, "标题命中「\(got)」") }
            lastReason = "标题未命中目标群（OCR 识别到：\(got.isEmpty ? "无文字" : got)，score=\(String(format: "%.2f", score))）"
        } else {
            lastReason = "截屏失败，无法校验标题"
        }
    }
    return (false, lastReason)
}

func ensureFrontmost(_ st: Settings) -> Bool {
    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == st.bundleId { return true }
    activateWeCom(st)
    jsleep(240)
    return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == st.bundleId
}

/// 在已打开的会话里粘贴剪贴板内容并发送；企微不在前台时拉回前台再发
func pasteAndSend(_ c: Ctx) -> Bool {
    guard ensureFrontmost(c.st) else { return false }
    // 输入框位置随窗口尺寸变：取会话区水平中点、底部上方固定偏移（pt），避免写死归一化坐标偏位
    let W = Double(c.win.rect.width), H = Double(c.win.rect.height)
    let left = chatLeftPt(c.win.rect, nil)
    let right = W >= 980 ? W - 160.0 : W - 10.0
    click(pointInWin(c.win.rect, xPt: left + max(40.0, (right - left) * 0.5), yPt: max(40.0, H - 95.0)))
    jsleep(150)
    key(KEY_V, flags: .maskCommand)
    jsleep(c.st.afterPasteMs)
    key(KEY_RETURN)
    jsleep(c.st.afterSendMs)
    return true
}

/// 发送前哨兵：只有检测到人工动过键鼠时才等停手 + 重新 OCR 与会话标题；平时零开销直接放行
func confirmOnChat(_ c: Ctx, name: String, tag: String) -> Bool {
    if !externalActivity(recentWithin: 1.2) { return true }
    log("  · 检测到人工操作，等停手并重新核对会话…")
    if !waitUserIdle(maxMs: c.st.maxIdleWaitMs) { return false }
    let shot = "\(c.dataDir)/debug/\(tag)-recheck.png"
    guard captureWindowPNG(c.win.id, to: shot), let img = NSImage(contentsOfFile: shot), let cg = nsImageToCG(img) else { return false }
    let items = ocr(cg, region: dynamicHeaderRect(c.win.rect))
    let r = titleMatches(expected: name, items: items, minScore: c.st.minScore)
    if r.0 { log("  · 会话仍是「\(name)」，继续") } else { err("  ✗ 人工操作后前台会话不是目标群（现为「\(r.2)」）") }
    return r.0
}

// ============================== 子命令 ==============================
func makeContext(_ st: Settings, dataDir: String, debug: Bool) -> Ctx? {
    guard let win = resolveWin(st) else { return nil }
    try? FileManager.default.createDirectory(atPath: dataDir + "/debug", withIntermediateDirectories: true)
    return Ctx(st: st, win: win, dataDir: dataDir, debug: debug)
}

func cmdCheck(prompt: Bool) {
    let trusted = axTrusted(prompt: prompt)
    print("辅助功能权限：\(trusted ? "已授权 ✓" : "未授权 ✗")")
    if let app = runningWeCom("com.tencent.WeWorkMac"), let w = wecomWindow(pid: app.processIdentifier) {
        print("企业微信：运行中，窗口 \(w.id)  位置(\(Int(w.rect.minX)),\(Int(w.rect.minY))) 尺寸 \(Int(w.rect.width))x\(Int(w.rect.height))")
    } else {
        print("企业微信：未运行或未找到主窗口")
    }
    if !trusted {
        print("""

        下一步：
          1. 打开「系统设置 → 隐私与安全性 → 辅助功能」，把运行本脚本的程序（终端 / WorkBuddy）勾上；
          2. 完全退出并重开该程序，再执行 wcbot check，看到「已授权 ✓」即可。
        """)
        exit(2)
    }
}

func cmdShot() {
    let out = positional(removing: ["-c", "--config"]).first ?? "wcbot-window.png"
    guard let win = resolveWin(Settings(json: [:])) else { exit(1) }
    try? FileManager.default.createDirectory(atPath: (out as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    if captureWindowPNG(win.id, to: out) {
        print("已保存：\(out)   窗口 \(win.id)  \(Int(win.rect.width))x\(Int(win.rect.height)) @ (\(Int(win.rect.minX)),\(Int(win.rect.minY)))")
    } else {
        err("截屏失败（需在 系统设置 → 隐私与安全性 → 屏幕录制 中授权）"); exit(1)
    }
}

func cmdProbe(_ st: Settings, name: String, dataDir: String) {
    guard axTrusted() else { err("缺少辅助功能权限，先执行 wcbot check 并按提示授权"); exit(2) }
    guard let c = makeContext(st, dataDir: dataDir, debug: true) else { exit(1) }
    saveClipboardOnce(); defer { restoreClipboard() }
    log("激活企业微信并搜索「\(name)」…")
    activateWeCom(st)
    let r = openChat(c, name: name, debugTag: "probe", verify: true)
    log(r.ok ? "校验通过：\(r.reason)" : "校验未通过：\(r.reason)")
    if r.ok {
        sleepMs(250)
        let p = c.dataDir + "/debug/probe-opened.png"
        _ = captureWindowPNG(c.win.id, to: p)
        log("已截图：\(p)（确认无误后即可正式跑 run）")
        exit(0)
    } else {
        exit(3)
    }
}

func readGroups(_ path: String) -> [String] {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { err("读不了群清单：\(path)"); exit(1) }
    var seen = Set<String>()
    var out: [String] = []
    for line in s.components(separatedBy: .newlines) {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.hasPrefix("#") { continue }
        if seen.insert(t).inserted { out.append(t) }
    }
    return out
}

func fnv1a(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
    return String(h, radix: 16)
}

struct SentStore {
    let path: String
    var map: [String: String] = [:]
    init(path: String) {
        self.path = path
        if let d = FileManager.default.contents(atPath: path),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] { map = o }
    }
    func has(_ key: String) -> Bool { map[key] != nil }
    mutating func mark(_ key: String, _ val: String) {
        map[key] = val
        if let d = try? JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? d.write(to: URL(fileURLWithPath: path))
        }
    }
}

func csvEsc(_ s: String) -> String { "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\"" }

struct RunOpts {
    var dry = false
    var start = 0
    var limit: Int? = nil
    var verify = true
    var force = false
}

func cmdRun(_ st: Settings, groupsPath: String, messagePath: String, dataDir: String, opts: RunOpts) {
    let groups = readGroups(groupsPath)
    if groups.isEmpty { err("群清单为空：\(groupsPath)"); exit(1) }

    // 消息
    let msg = loadJSON(messagePath)
    let msgDir = (messagePath as NSString).deletingLastPathComponent
    let text = (msg["text"] as? String) ?? ""
    func absPaths(_ key: String) -> [String] {
        ((msg[key] as? [String]) ?? []).map { raw in
            var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            p = p.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            p = p.replacingOccurrences(of: "\\ ", with: " ")
            if p.hasPrefix("file://") { p = String(p.dropFirst(7)) }
            if p.hasPrefix("~") { p = NSHomeDirectory() + p.dropFirst() }
            return p.hasPrefix("/") ? p : (msgDir as NSString).appendingPathComponent(p)
        }
    }
    let images = absPaths("images")
    let files = absPaths("files")
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty && files.isEmpty && !st.forwardEnabled {
        err("消息内容为空：message.json 至少要有 text / images / files 之一"); exit(1)
    }
    for p in images + files where !FileManager.default.fileExists(atPath: p) { err("素材不存在：\(p)"); exit(1) }

    var sent = SentStore(path: dataDir + "/sent.json")
    let msgHash = fnv1a(text + "|" + images.joined(separator: ",") + "|" + files.joined(separator: ","))

    let today = dateOnlyStr()
    func sentKey(_ g: String) -> String { "\(today)|\(msgHash)|\(g)" }
    let total = groups.count
    let end = opts.limit.map { min(total, opts.start + $0) } ?? total
    var planned: [String] = []
    for i in opts.start..<min(end, total) {
        let g = groups[i]
        if !opts.force && sent.has(sentKey(g)) { continue }
        planned.append(g)
    }

    let lo = st.betweenGroupsMs.first ?? 3000
    let hi = st.betweenGroupsMs.last ?? max(lo, 6000)
    let perGroupAvgMs = 1000 + st.searchWaitMs + st.openWaitMs + 500 + st.afterPasteMs + st.afterSendMs * (1 + images.count + files.count) + (lo + hi) / 2

    print("""
    ========== 批量转发计划 ==========
    群清单：\(groupsPath)  共 \(total) 个群，本轮范围 [\(opts.start + 1)…\(end)]，待发 \(planned.count) 个（今日已发过的自动跳过\(opts.force ? "；--force 强制重发" : "")）
    消息：文本 \(text.count) 字 / 图片 \(images.count) 张 / 文件 \(files.count) 个\(st.forwardEnabled ? " / 源消息转发 开" : "")
    节奏：搜索后 \(st.searchWaitMs)ms、打开后 \(st.openWaitMs)ms、群间隔 \(lo)~\(hi)ms（拟人节奏，随机取值）
    校验：\(opts.verify && st.verifyEnabled ? "开（打开前 OCR 核对群名；发出后 OCR 确认文字、比对画面确认图片/文件，未确认不算成功）" : "关")
    预计耗时：约 \(String(format: "%.1f", Double(planned.count) * Double(perGroupAvgMs) / 60000.0)) 分钟
    """)

    if opts.dry { log("--dry 预演结束，未执行任何界面操作。"); return }

    guard axTrusted() else { err("缺少辅助功能权限，先执行 wcbot check 并按提示授权"); exit(2) }
    guard let c = makeContext(st, dataDir: dataDir, debug: true) else { exit(1) }
    saveClipboardOnce(); defer { restoreClipboard() }

    let csvPath = dataDir + "/run-\(Int(Date().timeIntervalSince1970)).csv"
    try? ("\u{FEFF}序号,群名,结果,说明,耗时ms,时间\n").write(toFile: csvPath, atomically: true, encoding: .utf8)
    func appendCSV(_ line: String) {
        if let h = FileHandle(forWritingAtPath: csvPath) { h.seekToEndOfFile(); h.write((line + "\n").data(using: .utf8)!); try? h.close() }
    }

    activateWeCom(st)
    var okCount = 0, skipCount = 0, failCount = 0
    for (gi, name) in groups.enumerated() {
        if gi < opts.start { continue }
        if let lim = opts.limit, gi >= opts.start + lim { break }
        if stopHeld() { log("检测到 Esc 按住，安全中止。"); break }
        if !opts.force && sent.has(sentKey(name)) {
            log("[\(gi + 1)/\(total)] 跳过（今日已发过）：\(name)")
            skipCount += 1
            appendCSV([csvEsc(String(gi + 1)), csvEsc(name), csvEsc("跳过"), csvEsc("今日已发过同一内容，未重发"), "0", csvEsc(fmtNow())].joined(separator: ","))
            continue
        }
        // 人工正在操作企微/电脑时先等停手，避免互相打断
        if externalActivity(recentWithin: 0.8) {
            log("  · 检测到人工操作，等待空闲（最多 \(st.maxIdleWaitMs / 1000)s）…")
            if !waitUserIdle(maxMs: st.maxIdleWaitMs) {
                err("  ✗ 跳过（人工占用且未在等待时间内停手）")
                failCount += 1
                appendCSV([csvEsc(String(gi + 1)), csvEsc(name), csvEsc("未发送"), csvEsc("检测到人工操作，未在等待时间内停手"), "0", csvEsc(fmtNow())].joined(separator: ","))
                continue
            }
        }

        log("[\(gi + 1)/\(total)] 处理：\(name)")
        let t0 = Date()
        let win = resolveWin(st) ?? c.win
        let cur = Ctx(st: st, win: win, dataDir: dataDir, debug: true)
        activateWeCom(st)

        let opened = openChat(cur, name: name, debugTag: "g\(gi + 1)", verify: opts.verify && st.verifyEnabled)
        if !opened.ok {
            err("  ✗ 未发送（\(opened.reason)）")
            failCount += 1
            appendCSV([csvEsc(String(gi + 1)), csvEsc(name), csvEsc("未发送"), csvEsc(opened.reason), "0", csvEsc(fmtNow())].joined(separator: ","))
            continue
        }
        log("  · 会话已确认：\(opened.reason)")

        let beforeShot = "\(c.dataDir)/debug/g\(gi + 1)-before.png"
        _ = captureWindowPNG(cur.win.id, to: beforeShot)
        var prevShot = beforeShot
        var failReason: String? = nil
        var notes: [String] = []

        // ---- 文字：发出后必须在该会话消息区 OCR 到文案才算成功 ----
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !confirmOnChat(cur, name: name, tag: "g\(gi + 1)-t0") {
                failReason = "文字发送前被人工操作打断（会话核对未通过）"
            } else if !copyText(text) || !pasteAndSend(cur) {
                failReason = "文字发送时企业微信不在前台"
            } else {
                let shot = "\(c.dataDir)/debug/g\(gi + 1)-after-text.png"
                let v = verifyTextInChat(cur, expected: text, shotPath: shot)
                prevShot = shot
                if v.ok { log("  ✓ \(v.note)"); notes.append("文字: \(v.note)") }
                else {
                    let why = "文字发出后未在会话区确认到（\(v.note)）；可能被人工操作或弹窗打断，截图 \(shot)"
                    failReason = why
                    err("  ✗ \(why)")
                }
            }
        }
        // ---- 图片：每张发出后比对会话区前后画面变化 ----
        if failReason == nil {
            for (k, img) in images.enumerated() {
                if !confirmOnChat(cur, name: name, tag: "g\(gi + 1)-img\(k + 1)") { failReason = "图片\(k + 1)发送前被人工操作打断"; break }
                guard copyImage(img) else { failReason = "图片读入剪贴板失败：\(img)"; break }
                if !pasteAndSend(cur) { failReason = "图片\(k + 1)发送时企业微信不在前台"; break }
                let shot = "\(c.dataDir)/debug/g\(gi + 1)-after-img\(k + 1).png"
                _ = captureWindowPNG(cur.win.id, to: shot)
                let r = diffRatio(prevShot, shot, region: cur.st.chatRect)
                if r < cur.st.minDiffRatio { failReason = String(format: "图片%d发出后会话区无变化（变化 %.2f%%），未确认送达", k + 1, r * 100); break }
                log(String(format: "  ✓ 图片%d 已确认（会话区变化 %.1f%%）", k + 1, r * 100))
                notes.append(String(format: "图片%d 画面变化 %.1f%%", k + 1, r * 100))
                prevShot = shot
            }
        }
        // ---- 文件：同上 ----
        if failReason == nil {
            for (k, f) in files.enumerated() {
                if !confirmOnChat(cur, name: name, tag: "g\(gi + 1)-file\(k + 1)") { failReason = "文件\(k + 1)发送前被人工操作打断"; break }
                guard copyFile(f) else { failReason = "文件写入剪贴板失败：\(f)"; break }
                if !pasteAndSend(cur) { failReason = "文件\(k + 1)发送时企业微信不在前台"; break }
                let shot = "\(c.dataDir)/debug/g\(gi + 1)-after-file\(k + 1).png"
                _ = captureWindowPNG(cur.win.id, to: shot)
                let r = diffRatio(prevShot, shot, region: cur.st.chatRect)
                if r < cur.st.minDiffRatio { failReason = String(format: "文件%d发出后会话区无变化（变化 %.2f%%），未确认送达", k + 1, r * 100); break }
                log(String(format: "  ✓ 文件%d 已确认（会话区变化 %.1f%%）", k + 1, r * 100))
                notes.append(String(format: "文件%d 画面变化 %.1f%%", k + 1, r * 100))
                prevShot = shot
            }
        }
        // ---- 小程序等：从素材源会话转发原消息（需校准）----
        if failReason == nil && st.forwardEnabled && !st.forwardSourceChat.isEmpty {
            let fw = openChat(cur, name: st.forwardSourceChat, debugTag: "fwsrc", verify: false)
            if fw.ok {
                clickAt(cur, st.forwardMessagePoint, right: true)
                sleepMs(600)
                clickAt(cur, st.forwardMenuPoint)
                sleepMs(900)
                clickAt(cur, st.forwardDialogSearch)
                sleepMs(200)
                _ = copyText(name)
                key(KEY_A, flags: .maskCommand)
                key(KEY_V, flags: .maskCommand)
                sleepMs(st.searchWaitMs)
                clickAt(cur, st.forwardDialogFirst)
                sleepMs(400)
                clickAt(cur, st.forwardDialogConfirm)
                sleepMs(st.openWaitMs)
                notes.append("转发步骤已执行（该步未做内容校验）")
            } else {
                failReason = "未能打开素材源会话：\(st.forwardSourceChat)"
            }
        }

        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if let why = failReason {
            err("  ✗ 未确认送达：\(why)")
            failCount += 1
            appendCSV([csvEsc(String(gi + 1)), csvEsc(name), csvEsc("未发送"), csvEsc(why), String(ms), csvEsc(fmtNow())].joined(separator: ","))
        } else {
            sent.mark(sentKey(name), isoNow())
            okCount += 1
            appendCSV([csvEsc(String(gi + 1)), csvEsc(name), csvEsc("已发送"), csvEsc(notes.isEmpty ? opened.reason : notes.joined(separator: "；")), String(ms), csvEsc(fmtNow())].joined(separator: ","))
            log("  ✓ 已确认送达（\(ms)ms）")
        }

        if gi + 1 < end {
            let gap = Int.random(in: lo...max(lo, hi))
            sleepMs(gap)
        }
    }
    log("结束：成功 \(okCount) / 跳过 \(skipCount) / 未发送或未确认 \(failCount)，明细见 \(csvPath)")
    if failCount > 0 { exit(4) }
}

func fmtNow() -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f.string(from: Date()) }
func isoNow() -> String { let f = ISO8601DateFormatter(); return f.string(from: Date()) }
func dateOnlyStr() -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date()) }



// ============================== 发送保护：检测 → 自动降级 → 停用 ==============================
func pauseWithEsc(_ ms: Int) {
    var remain = ms
    while remain > 0 {
        if stopHeld() { return }
        let d = min(remain, 500)
        sleepMs(d)
        remain -= d
    }
}

struct RiskState {
    var level = "normal"          // normal 正常 / degraded 降级(只发文案) / halt 停用(需人工 reset)
    var lastEventAt: Double = 0
    var lastSignal = ""
    var consecutiveFailures = 0
    var imageLog: [Double] = []   // 最近带素材转发的群数时间戳（滚动 1 小时配额用）
}

func loadRiskState(_ path: String) -> RiskState {
    var st = RiskState()
    guard let d = FileManager.default.contents(atPath: path),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return st }
    if let v = o["level"] as? String { st.level = v }
    if let v = o["lastEventAt"] as? NSNumber { st.lastEventAt = v.doubleValue }
    if let v = o["lastSignal"] as? String { st.lastSignal = v }
    if let v = o["consecutiveFailures"] as? NSNumber { st.consecutiveFailures = v.intValue }
    if let a = o["imageLog"] as? [NSNumber] { st.imageLog = a.map { $0.doubleValue } }
    return st
}

func saveRiskState(_ path: String, _ s: RiskState) {
    let o: [String: Any] = ["level": s.level, "lastEventAt": s.lastEventAt, "lastSignal": s.lastSignal,
                            "consecutiveFailures": s.consecutiveFailures, "imageLog": s.imageLog,
                            "updatedAt": isoNow()]
    ensureDataDir((path as NSString).deletingLastPathComponent)
    if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: path))
    }
}

func rollingImageCount(_ s: RiskState, now: Double = Date().timeIntervalSince1970) -> Int {
    s.imageLog.filter { now - $0 < 3600 && $0 <= now + 5 }.count
}

func riskLevelLabel(_ s: RiskState, enabled: Bool) -> String {
    if !enabled { return "关闭" }
    switch s.level {
    case "degraded": return "降级（只发文案不推素材）"
    case "halt": return "停用（需人工解除）"
    default: return "正常"
    }
}

/// 扫描平台提示：① 出现登录/扫码窗口；② 主内容区 OCR 命中提示词
func scanRiskSignals(_ st: Settings, win: WinInfo, dataDir: String) -> (kind: String, detail: String)? {
    let pid = runningWeCom(st.bundleId)?.processIdentifier ?? 0
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
        let title = (w[kCGWindowName as String] as? String) ?? ""
        if title.contains("登录") || title.contains("扫码") { return ("login", "出现登录/验证窗口：\(title)") }
    }
    let shot = dataDir + "/debug/risk-scan.png"
    guard captureWindowPNG(win.id, to: shot), let img = NSImage(contentsOfFile: shot), let cg = nsImageToCG(img) else { return nil }
    let items = ocr(cg, region: [0.33, 0.02, 0.67, 0.96])
    for it in items {
        let t = normalizeAll(it.text)
        if t.count < 2 { continue }
        for kw in st.riskKeywords {
            let nk = normalizeAll(kw)
            if !nk.isEmpty && t.contains(nk) { return ("popup", "界面出现平台提示提示「\(kw)」：\(it.text)") }
        }
    }
    return nil
}

/// 处理一次平台提示：正常→降级（暂停一段后继续，只发文案）；降级→停用（halt）
func applyRiskSignal(_ st: Settings, _ state: inout RiskState, kind: String, detail: String, dataDir: String) -> (pauseMs: Int, halt: Bool) {
    let now = Date().timeIntervalSince1970
    state.lastEventAt = now
    state.lastSignal = "[\(kind)] \(detail)"
    state.consecutiveFailures = 0
    var halt = false
    var pauseMs = 0
    if state.level == "normal" {
        state.level = "degraded"
        pauseMs = st.riskSignalPauseMs
        err("⚠️ 检测到平台提示：\(detail)")
        err("⚠️ 已自动降级：之后只发文案、不推素材/文件；暂停 \(pauseMs / 1000)s 后继续（按 Esc 可中止）")
    } else {
        state.level = "halt"
        halt = true
        err("⛔ 降级状态下再次触发平台提示：\(detail)")
        err("⛔ 已停用本次任务并停止发送；请人工核对账号状态，确认无异常后执行 `wcbot risk -c config.json --reset`（菜单 F）解除")
    }
    saveRiskState(dataDir + "/risk-state.json", state)
    return (pauseMs, halt)
}

func cmdRisk(_ st: Settings, dataDir: String, reset: Bool) {
    let path = dataDir + "/risk-state.json"
    var rk = loadRiskState(path)
    if reset {
        rk = RiskState()
        saveRiskState(path, rk)
        log("✓ 平台提示状态已重置为「正常」，素材发送恢复（请确认账号确实无异常）")
    }
    let now = Date().timeIntervalSince1970
    let ago: String
    if rk.lastEventAt > 0 { ago = String(format: "%.1f 小时前", (now - rk.lastEventAt) / 3600) } else { ago = "无" }
    print("""
    ========== 发送保护状态 ==========
    总开关：\(st.riskEnabled ? "开" : "关")
    当前等级：\(riskLevelLabel(rk, enabled: st.riskEnabled))
    最近信号：\(rk.lastSignal.isEmpty ? "无" : rk.lastSignal)（\(ago)）
    连续失败轮数：\(rk.consecutiveFailures) / \(st.riskMaxConsecutiveFailures)
    近 1 小时带素材群数：\(rollingImageCount(rk))（配额：\(st.riskImageQuotaPerHour > 0 ? "\(st.riskImageQuotaPerHour) 群/小时" : "不限")）
    信号后暂停：\(st.riskSignalPauseMs / 1000)s   降级自动恢复：\(String(format: "%.1f", st.riskRecoverAfterHours)) 小时无新信号
    关键词数：\(st.riskKeywords.count) 个（含 操作频繁/请稍后再试/账号异常/安全验证/登录 等）
    """)
}

// ============================== 多选转发模式 ==============================
// 流程：素材群（人工先发好素材+文案，文案建议最后发）→ 自动定位最底部气泡 → 右键「多选」
//      → 自动勾选 pickCount 条（文字+素材）→ 操作人确认 → 点「逐条转发」
//      → 弹窗搜索框逐个勾选 perRound 个群 → 校验已选数量 → 发送 → 下一轮，直到全部群发完

func ensureDataDir(_ dir: String) { try? FileManager.default.createDirectory(atPath: dir + "/debug", withIntermediateDirectories: true) }

func captureRectPNG(_ r: CGRect, to path: String) -> Bool {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", path]
    p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
}

func clickInRect(_ r: CGRect, _ nx: Double, _ ny: Double, right: Bool = false) {
    let p = CGPoint(x: r.minX + CGFloat(nx) * r.width, y: r.minY + CGFloat(ny) * r.height)
    click(p, button: right ? .right : .left, right: right)
}

func ocrImageFile(_ path: String, region: [Double]? = nil) -> [OCRItem] {
    guard let img = NSImage(contentsOfFile: path), let cg = nsImageToCG(img) else { return [] }
    return ocr(cg, region: region)
}

struct DialogWin { let id: Int; let rect: CGRect }

/// 找屏幕上的「逐条转发」弹窗（与企业微信主窗口同进程、非主窗口、约 720x560）
func forwardDialogWindow(pid: pid_t, mainId: Int) -> DialogWin? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid else { continue }
        guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
        let id = (w[kCGWindowNumber as String] as? Int) ?? 0
        if id == mainId { continue }
        guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let ww = b["Width"], let hh = b["Height"] else { continue }
        if ww >= 500 && ww <= 1000 && hh >= 400 && hh <= 800 { return DialogWin(id: id, rect: CGRect(x: x, y: y, width: ww, height: hh)) }
    }
    return nil
}
func forwardDialogRect(pid: pid_t, mainId: Int) -> CGRect? { forwardDialogWindow(pid: pid, mainId: mainId)?.rect }

/// 弹窗刚弹出时有一段下滑动画（实测 y 从 ~50 滑到 ~74 才停），动画中途抓到的坐标会让截屏/点击整体偏约一行。
/// 这里轮询到窗口位置连续两次不变，返回稳定后的 rect。
func settleDialogRect(pid: pid_t, id: Int, fallback: CGRect) -> CGRect {
    var last = fallback
    var stable = 0
    let t0 = Date()
    while Date().timeIntervalSince(t0) < 2.0 {
        sleepMs(120)
        guard let cur = wecomWindowsAll(pid: pid).first(where: { $0.id == id })?.rect else { continue }
        if abs(cur.minX - last.minX) < 1 && abs(cur.minY - last.minY) < 1 && abs(cur.width - last.width) < 1 && abs(cur.height - last.height) < 1 {
            stable += 1
            if stable >= 2 { return cur }
        } else {
            stable = 0
        }
        last = cur
    }
    return last
}

/// 弹窗截屏：优先按窗口 id 截（~0.2s），尺寸不符再退回按矩形截（~0.5s）
func captureDialogPNG(id: Int?, rect: CGRect, to path: String) -> Bool {
    if let wid = id, captureWindowPNG(wid, to: path), let img = NSImage(contentsOfFile: path),
       abs(img.size.width - rect.width) <= 4, abs(img.size.height - rect.height) <= 4 {
        return true
    }
    return captureRectPNG(rect, to: path)
}

/// 在窗口截图中 OCR 找一段文字并返回其位置（窗口归一化坐标）
func findTextInWindow(_ win: WinInfo, text wanted: String, dataDir: String, tag: String, region: [Double]? = nil) -> OCRItem? {
    let shot = "\(dataDir)/debug/\(tag)-find.png"
    guard captureWindowPNG(win.id, to: shot), let img = NSImage(contentsOfFile: shot), let cg = nsImageToCG(img) else { return nil }
    return ocrFindSubItem(cg, region: region, wanted: wanted)
}

/// 右键菜单是企业微信弹出的独立窗口（不在主窗口截图里）。右键后找出「新出现的弹出窗口」，
/// 截它做 OCR 找菜单项；坐标是菜单窗口内的归一化坐标，点击时须用菜单窗口自身的 rect 换算。
func findPopupMenuItem(pid: pid_t, mainWin: WinInfo, beforeIds: Set<Int>, text wanted: String, dataDir: String, tag: String) -> (item: OCRItem, win: WinInfo)? {
    var popup: WinInfo? = nil
    let t0 = Date()
    while Date().timeIntervalSince(t0) * 1000 < 700 {
        let cands = wecomWindowsAll(pid: pid).filter { w in
            w.id != mainWin.id && !beforeIds.contains(w.id)
                && w.rect.width >= 60 && w.rect.width <= 560 && w.rect.height >= 40 && w.rect.height <= 1000
        }
        if let p = cands.max(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }) { popup = p; break }
        sleepMs(60)
    }
    guard let pw = popup else { return nil }
    // 注意：对独立弹出菜单用 screencapture -l 截出来的往往是「主窗口+菜单」的合并画面，坐标对不上菜单窗口；
    // 所以按菜单窗口的屏幕矩形直接截屏，OCR 的归一化坐标就严格相对 pw.rect。
    let shot = "\(dataDir)/debug/\(tag)-menuwin.png"
    guard captureRectPNG(pw.rect, to: shot) else { return nil }
    let items = ocrImageFile(shot)
    let w = normalizeAll(wanted)
    for it in items where normalizeAll(it.text) == w { return (it, pw) }
    for it in items where normalizeAll(it.text).contains(w) && w.count >= 2 { return (it, pw) }
    return nil
}

func firstInt(_ s: String) -> Int? {
    var digits = ""
    for ch in s {
        if ch.isNumber { digits.append(ch) }
        else if !digits.isEmpty { break }
    }
    return Int(digits)
}

/// 直接键入 Unicode 文本（不经过剪贴板；用于弹窗搜索框粘贴偶发失效时的兜底）
func typeUnicode(_ s: String) {
    for ch in s {
        let utf16 = Array(String(ch).utf16)
        if let d = CGEvent(keyboardEventSource: hid, virtualKey: 0, keyDown: true) {
            d.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            d.post(tap: .cghidEventTap)
        }
        jsleep(14)
        if let u = CGEvent(keyboardEventSource: hid, virtualKey: 0, keyDown: false) {
            u.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            u.post(tap: .cghidEventTap)
        }
        jsleep(14)
    }
    touchOwn()
}

/// 弹窗里搜索并勾选一个群
/// 用 OCR 在弹窗截图里找「搜索」占位文字，返回搜索框内一个可点击的点（归一化坐标）。
/// 弹窗布局/截图裁剪会随窗口位置略有变化，固定坐标不可靠，所以运行时现测。
func dialogSearchBoxPoint(dlg: CGRect, dlgId: Int?, dataDir: String, tag: String) -> (x: Double, y: Double)? {
    let shot = "\(dataDir)/debug/multi-dlg-\(tag)-search.png"
    // 必须按屏幕矩形截屏：screencapture -l 弹窗 id 会把后面的主窗口内容一起截进来（主窗口左上角也有个「搜索」框），坐标会错
    guard captureRectPNG(dlg, to: shot) else { return nil }
    let region = [0.0, 0.0, 0.5, 0.22]
    let items = ocrImageFile(shot, region: region)
    // 占位文字只在搜索框为空时出现；取弹窗顶部区域里最大 cy 的「搜索」命中
    var best: (x: Double, y: Double)? = nil
    for it in items {
        let t = normalizeAll(it.text)
        if t.contains("搜索") {
            let cy = region[1] + it.cy * region[3]
            let cxAbs = region[0] + it.cx * region[2]
            // 只认搜索框占位文字（稳定窗口下 cy≈0.078）；弹窗顶部标题里也可能出现「搜索」字样（cy≈0.03），不能要
            if cy < 0.05 || cy > 0.11 { continue }
            if best == nil || cy > best!.y {
                // 点占位文字右侧的空白输入区（搜索框横向延伸到 ~0.46）
                let x = min(max(cxAbs + 0.12, 0.16), 0.36)
                best = (x, cy)
            }
        }
    }
    if let b = best { return b }
    return (0.25, 0.078)
}

/// 从结果行 OCR 文本里取「群名的可见部分」（截断省略号 / 人数 / 外部 之前的部分）。
/// 结果列表会把长群名截成「「每天抢福利」-微拍江湖...（439）外部」，不能直接拿它和完整群名做相似度。
func dialogRowVisibleName(_ text: String) -> String {
    var t = text
    // OCR 偶尔把行首图标/勾选框/头像区域的杂字拼到群名前（如「•髒「每天抢福利...」），以「为群名起点
    if let r = t.range(of: "「") {
        let after = String(t[r.lowerBound...])
        if normalizeAll(after).count >= 4 { t = after }
    }
    // OCR 会把截断省略号识别成各种形态：... / .. / 单点 . / … / ⋯ / ·，都要截断
    for cut in ["...", "…", "⋯", "..", ".", "·", "（", "("] {
        if let r = t.range(of: cut) { t = String(t[t.startIndex..<r.lowerBound]) }
    }
    t = t.replacingOccurrences(of: "外部", with: "")
    return normalizeAll(t)
}

/// 结果行是否被列表截断（群名过长显示成省略号；OCR 可能只读出一个点「.」，或带「外部/必面」后缀）
func dialogRowTruncated(_ text: String) -> Bool {
    for mark in ["...", "…", "⋯", "..", ".", "·"] where text.contains(mark) { return true }
    if text.contains("外部") || text.contains("必面") { return true }
    return false
}

/// 最长公共子序列长度（允许跳过 OCR 多识别的杂字，如群名中间多出的「山」）
func lcsSubseqLen(_ a: String, _ b: String) -> Int {
    let A = Array(a), B = Array(b)
    if A.isEmpty || B.isEmpty { return 0 }
    var prev = [Int](repeating: 0, count: B.count + 1)
    var cur = prev
    for i in 1...A.count {
        for j in 1...B.count {
            cur[j] = A[i - 1] == B[j - 1] ? prev[j - 1] + 1 : max(prev[j], cur[j - 1])
        }
        swap(&prev, &cur)
    }
    return prev[B.count]
}

/// 结果行是否匹配目标群名：
/// - 未截断的完整群名：要求长度一致且最多 1 个 OCR 错字（避免「福利群1」误配「福利群10」）
/// - 截断行（可见名明显比目标短）：可见部分是群名前缀，OCR 可能有错字/多字/漏字（如「」→山、微拍→微抽、
///   省略号→单点或直接消失、外部→必面），用最长公共子序列按「可见名覆盖率」判断；
///   searchVerified=true 表示已 OCR 搜索框确认搜索词就是目标群名，此时容错可再放宽（搜全文时第一行就是目标群）
func dialogRowMatches(_ text: String, want: String, searchVerified: Bool = false) -> Bool {
    let vis = dialogRowVisibleName(text)
    if vis.count < 4 { return false }
    if want.hasPrefix(vis) { return true }
    let a = Array(vis), b = Array(want)
    let common = lcsSubseqLen(vis, want)
    // 可见名比目标短 2 字以上 → 一定是被截断/OCR 漏字，按前缀相似度匹配
    let partial = dialogRowTruncated(text) || a.count <= b.count - 2
    if partial {
        let ratio = Double(common) / Double(max(1, a.count))
        let minRatio = searchVerified ? 0.5 : 0.68
        let minCommon = searchVerified ? max(4, Int((Double(a.count) * 0.55).rounded(.up)))
                                      : max(6, Int((Double(a.count) * 0.7).rounded(.up)))
        return common >= minCommon && ratio >= minRatio
    }
    guard a.count == b.count else { return false }
    var same = 0
    for i in 0..<a.count where a[i] == b[i] { same += 1 }
    return same >= a.count - 1
}

/// 搜索框里的文字是否就是目标群名（OCR 通常能完整读出，如「Q「每天抢福利」-微拍江湖福利群306」）。
/// 用来避免粘贴未生效/残留上一个群名时，把截断后长得一模一样的其他群行当成目标。
func searchBoxMatches(_ text: String, want: String) -> Bool {
    let vis = normalizeAll(text)
    if vis.isEmpty || want.count < 4 { return false }
    if vis.contains(want) { return true }
    // 允许 1~2 个 OCR 错字，但群号尾数必须一致（防「…305」误当「…306」）
    guard vis.count >= want.count - 2 else { return false }
    let tail = String(want.suffix(3))
    if !vis.hasSuffix(tail) { return false }
    return lcsSubseqLen(vis, want) >= want.count - 2
}

/// 弹窗是否还开着（点击落到群行内容上会打开群聊并把转发弹窗关掉）
func dialogAlive(pid: pid_t, id: Int?) -> Bool {
    guard let id = id else { return true }
    return wecomWindowsAll(pid: pid).contains { $0.id == id }
}

/// 在弹窗截图里找 rowCy 行左侧勾选框的中心（归一化），并返回它是否已勾选（蓝色实心）。
/// 必须点准勾选框本身：点到行内容/空白会把群聊打开并关掉弹窗，无法勾选。
func dialogRowCheckboxHit(dlgId: Int?, dlg: CGRect, rowCy: Double, dataDir: String, tag: String) -> (x: Double, y: Double, checked: Bool)? {
    // 先把鼠标移开结果列表再截屏，悬停/选中行状态稳定
    moveMouse(CGPoint(x: dlg.minX + 0.62 * dlg.width, y: dlg.minY + 0.55 * dlg.height))
    jsleep(110)
    let shot = "\(dataDir)/debug/multi-dlg-\(tag)-chk.png"
    guard captureDialogPNG(id: dlgId, rect: dlg, to: shot), let cg = loadCG(shot) else { return nil }
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return nil }
    func px(_ x: Int, _ y: Int) -> (Int, Int, Int) { let i = (y * W + x) * 4; return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2])) }
    // 勾选框在弹窗左缘约 0.033~0.055 竖列内（720pt 宽弹窗为 24~40pt 处，再往右是群头像）
    let x0 = max(0, Int(0.030 * Double(W))), x1 = min(W - 1, Int(0.058 * Double(W)))
    let cyPx = Int(rowCy * Double(H))
    let rad = max(8, Int(0.021 * Double(H)))
    let y0 = max(0, cyPx - rad), y1 = min(H - 1, cyPx + rad)
    var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
    var grayN = 0, lightN = 0, fillN = 0
    for y in y0...y1 {
        for x in x0...x1 {
            let (r, g, b) = px(x, y)
            // 白底行未勾选框：灰色细边框 #9EA0A3
            let grayRing = r >= 120 && r <= 205 && abs(r - g) <= 14 && abs(g - b) <= 14
            // 蓝色选中行上的已勾选框：比行底更亮的浅蓝边框 #8DB0F1
            let lightBorder = r >= 120 && r <= 165 && g >= 155 && g <= 200 && b >= 225 && b - r >= 55 && g - r >= 12
            // 已勾选填充块 #417CE8（行底蓝色 r≈57；填充蓝色 r≈65，用 r>=61 区分）
            let fillBlue = r >= 61 && r <= 100 && g >= 108 && g <= 145 && b >= 220 && b - r >= 130
            if grayRing { grayN += 1 }
            if lightBorder { lightN += 1 }
            if fillBlue { fillN += 1 }
            if grayRing || lightBorder || fillBlue {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
            }
        }
    }
    guard maxX >= minX, maxY >= minY else { return nil }
    let scale = Double(W) / max(1.0, Double(dlg.width))
    let bw = Double(maxX - minX + 1) / scale, bh = Double(maxY - minY + 1) / scale
    guard bw >= 10 && bw <= 24 && bh >= 10 && bh <= 24 else { return nil }
    // 已勾：蓝色行上出现浅蓝边框，或白底行上整块蓝色填充；未勾：只有灰边 + 白内心
    let checked = lightN >= 25 || (grayN < 25 && fillN >= 80)
    return (Double(minX + maxX) / 2.0 / Double(W), Double(minY + maxY) / 2.0 / Double(H), checked)
}

/// 截弹窗左侧区域：解析搜索结果行（名字行 + 人数行按 cy 归并成一行），并同时 OCR 搜索框里的实际搜索词
func dialogResultRows(dlg: CGRect, dataDir: String, tag: String) -> (rows: [(cy: Double, text: String)], searchText: String) {
    let shot = "\(dataDir)/debug/multi-dlg-\(tag).png"
    guard captureRectPNG(dlg, to: shot) else { return ([], "") }
    // 搜索框在弹窗顶部左侧（cy≈0.072），OCR 出里面实际生效的搜索词用于校验
    var searchParts: [String] = []
    for it in ocrImageFile(shot, region: [0.0, 0.0, 0.5, 0.12]) {
        let cy = it.cy * 0.12
        let cx = it.cx * 0.5
        if cy < 0.035 || cy > 0.115 { continue }
        if cx < 0.08 || cx > 0.48 { continue }
        if normalizeAll(it.text).count < 3 { continue }
        searchParts.append(it.text)
    }
    let searchText = searchParts.joined(separator: " ")
    let region = [0.0, 0.12, 0.5, 0.88]
    var raw: [(cy: Double, cx: Double, text: String)] = []
    for it in ocrImageFile(shot, region: region) {
        let cy = 0.12 + it.cy * 0.88
        let cx = it.cx * 0.5
        if cy < 0.105 || cy > 0.995 { continue }   // 搜索框占位/已输入文字在 cy≈0.07；第一条结果行中心约 0.145
        if cx < 0.02 || cx > 0.50 { continue }
        // 结果行最左侧是群头像（九宫格缩略图），图里的字会被 OCR 单独识别出来（如「然图容」），
        // 与群名行按 cy 合并后会拼到群名前，导致群名匹配失败（福利群148 即此原因）。
        // 群名文字框从弹窗 x≈0.126 开始（中心约 0.30），头像噪声中心在 0.12 以内，直接过滤。
        if cx < 0.13 { continue }
        let t = it.text.trimmingCharacters(in: .whitespaces)
        if normalizeAll(t).count < 2 { continue }
        raw.append((cy, cx, t))
    }
    raw.sort { $0.cy < $1.cy }
    var rows: [(cy: Double, text: String)] = []
    var group: [(cx: Double, text: String)] = []
    var groupCy = 0.0
    func flushGroup() {
        guard !group.isEmpty else { return }
        let joined = group.sorted { $0.cx < $1.cx }.map { $0.text }.joined(separator: " ")
        rows.append((groupCy, joined))
        group.removeAll()
    }
    for r in raw {
        if !group.isEmpty, abs(groupCy - r.cy) < 0.03 {
            group.append((r.cx, r.text))
        } else {
            flushGroup()
            groupCy = r.cy
            group.append((r.cx, r.text))
        }
    }
    flushGroup()
    return (rows, searchText)
}

/// 滚动弹窗左侧结果列表
func scrollDialogList(_ dlg: CGRect, down: Bool) {
    let p = CGPoint(x: dlg.minX + 0.22 * dlg.width, y: dlg.minY + 0.62 * dlg.height)
    moveMouse(p)
    jsleep(60)
    // 实测 1 个 line 事件只滚 ~4px（约 0.08 行），26 个事件 ≈ 2 行
    for _ in 0..<26 {
        if let ev = CGEvent(scrollWheelEvent2Source: hid, units: .line, wheelCount: 1, wheel1: down ? -3 : 3, wheel2: 0, wheel3: 0) {
            ev.location = p
            ev.post(tap: .cghidEventTap)
        }
        touchOwn()
        jsleep(28)
    }
    touchOwn()
    jsleep(200)
}

/// 在弹窗左侧搜索结果里勾选一个群：
/// 搜索完整群名 → OCR 结果行 → 取最上面那条匹配行（完整群名搜索时目标群排第一）
/// → 直接点该行左侧的勾选框（不点行内容、不点ⓘ/不开预览，避免把群聊打开、弹窗被关掉）
/// → 回读勾选框确认变成已勾选，且弹窗仍然存活。
func dialogSelectGroup(_ name: String, dlg: CGRect, dlgId: Int?, st: Settings, tag: String, dataDir: String, pid: pid_t) -> (ok: Bool, note: String) {
    let want = normalizeAll(name)
    let sb = (x: 0.25, y: 0.078)
    var lastReason = "弹窗结果里没找到匹配行（搜：\(name)）"
    var notFoundCount = 0   // 搜索框词已确认正确、且弹窗明确显示「没有找到相关结果」的次数
    for attempt in 0..<3 {
        // 有人正在用这台电脑（切窗口/截图取色等）时先让路，避免点击被遮挡、或把搜索词打到别的窗口
        if externalActivity(recentWithin: 0.9) {
            if !waitUserIdle(maxMs: st.maxIdleWaitMs) { return (false, "__human__") }
        }
        if !dialogAlive(pid: pid, id: dlgId) { return (false, "转发弹窗已关闭（群聊被打开），中止勾选") }
        clickInRect(dlg, sb.x, sb.y)
        jsleep(70)
        if attempt == 0 { clickInRect(dlg, sb.x, sb.y); jsleep(90) }
        key(KEY_A, flags: .maskCommand)
        jsleep(40)
        if attempt < 2 {
            _ = copyText(name)
            jsleep(100)
            key(KEY_V, flags: .maskCommand)
        } else {
            typeUnicode(name)
        }
        jsleep(st.multiDialogSearchWaitMs + (attempt == 0 ? 0 : 320))
        // 等结果列表刷出来（第一次搜索有时 OCR 时结果还是空的）：最多轮询 ~1.8s
        var rows: [(cy: Double, text: String)] = []
        var cands: [(cy: Double, text: String)] = []
        var searchText = ""
        var searchOK = false
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 1.8 {
            if !dialogAlive(pid: pid, id: dlgId) { return (false, "转发弹窗已关闭（群聊被打开），中止勾选") }
            let res = dialogResultRows(dlg: dlg, dataDir: dataDir, tag: "\(tag)-\(attempt)-s0")
            rows = res.rows
            searchText = res.searchText
            searchOK = searchBoxMatches(searchText, want: want)
            // 搜索框里实际生效的词不是目标群名（粘贴未生效/残留上一个群名）：结果行是别的群，绝不能勾
            if !searchText.isEmpty && !searchOK {
                sleepMs(160)
                continue
            }
            cands = rows.filter { dialogRowMatches($0.text, want: want, searchVerified: searchOK) }
            if !cands.isEmpty { break }
            sleepMs(160)
        }
        if cands.isEmpty {
            let noResult = rows.contains { r in
                let t = normalizeAll(r.text)
                return t.contains("没有找到相关结果") || t.contains("未找到相关结果") || t.contains("没有找到") || t.contains("未找到")
            }
            if searchOK && noResult {
                // 搜索框里确实是目标群名，弹窗却明确提示没有找到相关结果 → 群不存在/已改名/不在该账号
                notFoundCount += 1
                lastReason = "__notfound__：企业微信搜索「\(name)」显示「没有找到相关结果」（群可能已解散/改名/账号不在群内）"
                log("  · 弹窗显示「没有找到相关结果」（第 \(attempt + 1) 次，搜索词已确认正确，截图 \(dataDir)/debug/multi-dlg-\(tag)-\(attempt)-s0.png）")
            } else if !searchText.isEmpty && !searchOK {
                lastReason = "搜索框里的搜索词不是目标群名（OCR：「\(searchText)」）"
                log("  · 弹窗搜索词校验未通过（第 \(attempt + 1) 次，搜索框 OCR：「\(searchText)」，截图 \(dataDir)/debug/multi-dlg-\(tag)-\(attempt)-s0.png）")
            } else if rows.isEmpty {
                lastReason = "弹窗搜索结果为空（可能搜索词未生效）"
            } else {
                lastReason = "弹窗结果里没找到匹配「\(name)」的行（OCR \(rows.count) 行）"
                log("  · 弹窗搜索无匹配（第 \(attempt + 1) 次，OCR \(rows.count) 行，截图 \(dataDir)/debug/multi-dlg-\(tag)-\(attempt)-s0.png）")
            }
            jsleep(180)
            continue
        }
        // 结果按相关度排序：完整群名搜索时目标群就是最上面那条匹配行
        guard let c = cands.min(by: { $0.cy < $1.cy }) else { continue }
        // 直接点左侧勾选框（按截图实测方框中心，不碰行内容），点完回读确认已勾选且弹窗还在
        var clicked = false
        for clickTry in 0..<2 {
            if externalActivity(recentWithin: 0.8) {
                if !waitUserIdle(maxMs: st.maxIdleWaitMs) { return (false, "__human__") }
            }
            if !dialogAlive(pid: pid, id: dlgId) { return (false, "点勾选框时转发弹窗被关闭（可能点到了群聊行）") }
            let hit = dialogRowCheckboxHit(dlgId: dlgId, dlg: dlg, rowCy: c.cy, dataDir: dataDir, tag: "\(tag)-\(attempt)-c\(clickTry)")
            if hit?.checked == true {
                // 点击前该结果行已经是已勾选：说明这一行本轮早就被勾过（典型场景：群39 的搜索结果首行实际是群391，
                // 前面按群名互为前缀误勾了它；现在搜真正的 391 时看到的就是已勾选）。返回特殊标记交给调用方消解冲突。
                return (true, hit == nil ? "__already_checked__" : "__already_checked__：点击前结果行勾选框已是已勾选（cy=\(String(format: "%.3f", c.cy))）")
            }
            let hx = hit?.x ?? 0.048, hy = hit?.y ?? c.cy
            clickInRect(dlg, hx, hy)
            jsleep(160)
            if !dialogAlive(pid: pid, id: dlgId) {
                return (false, "点群「\(name)」勾选框后转发弹窗被关闭（点到群聊行打开了群聊）")
            }
            if let v = dialogRowCheckboxHit(dlgId: dlgId, dlg: dlg, rowCy: c.cy, dataDir: dataDir, tag: "\(tag)-\(attempt)-v\(clickTry)"), v.checked {
                clicked = true; break
            }
        }
        if !clicked {
            lastReason = "已找到匹配行并点勾选框但未变成已勾选（截图 \(dataDir)/debug/multi-dlg-\(tag)-\(attempt)-v*.png）"
            jsleep(140)
            continue
        }
        return (true, String(format: "直接勾选左侧勾选框（搜索第%d次/首行cy=%.3f）", attempt + 1, c.cy))
    }
    if notFoundCount >= 2 {
        return (false, "__notfound__：企业微信搜索「\(name)」显示「没有找到相关结果」（群可能已解散/改名/账号不在群内）")
    }
    return (false, lastReason)
}
func dialogSelectedCount(dlg: CGRect, dlgId: Int?, dataDir: String, tag: String) -> Int? {
    let shot = "\(dataDir)/debug/multi-dlg-\(tag)-count.png"
    guard captureDialogPNG(id: dlgId, rect: dlg, to: shot) else { return nil }
    let region = [0.5, 0.0, 0.5, 0.26]
    for raw in ocrImageFile(shot, region: region) {
        let cy = raw.cy * 0.26
        let cx = 0.5 + raw.cx * 0.5
        let t = normalizeAll(raw.text)
        // 水印会叠在右上角，标题 OCR 可能是「吴其包选择1个聊天」之类，用「个聊天」+位置识别
        if cy < 0.30 && cx > 0.50 && (t.contains("个聊天") || t.contains("已选择")) {
            if let n = firstInt(t) { return n }
        }
    }
    return nil
}

func dialogClickSend(dlg: CGRect, dlgId: Int?, dataDir: String, tag: String) -> Bool {
    let shot = "\(dataDir)/debug/multi-dlg-\(tag)-send.png"
    let region = [0.5, 0.70, 0.5, 0.30]
    if captureDialogPNG(id: dlgId, rect: dlg, to: shot) {
        for raw in ocrImageFile(shot, region: region) {
            let cx = 0.5 + raw.cx * 0.5
            let cy = 0.70 + raw.cy * 0.30
            if normalizeAll(raw.text) == "发送" { clickInRect(dlg, cx, cy); return true }
        }
    }
    clickInRect(dlg, 0.861, 0.936)
    return true
}

func dialogCancelButton(_ dlg: CGRect, dlgId: Int? = nil, pid: pid_t? = nil, mainId: Int? = nil, st: Settings? = nil) {
    func stillOpen() -> Bool {
        guard let pid = pid, let mainId = mainId else { return false }
        return forwardDialogWindow(pid: pid, mainId: mainId) != nil
    }
    let tries = (pid != nil && mainId != nil) ? 2 : 1
    for _ in 0..<tries {
        // 企微失去焦点时点击打不到弹窗（取消按钮点了没反应，弹窗残留）：先激活再点
        if let st = st { _ = ensureFrontmost(st); jsleep(90) }
        let tmp = NSTemporaryDirectory() + "wcbot-dlg-\(UUID().uuidString).png"
        let region = [0.5, 0.70, 0.5, 0.30]
        var clicked = false
        if captureDialogPNG(id: dlgId, rect: dlg, to: tmp) {
            for raw in ocrImageFile(tmp, region: region) {
                let cx = 0.5 + raw.cx * 0.5
                let cy = 0.70 + raw.cy * 0.30
                if normalizeAll(raw.text) == "取消" {
                    clickInRect(dlg, cx, cy)
                    clicked = true
                    break
                }
            }
        }
        try? FileManager.default.removeItem(atPath: tmp)
        if !clicked { clickInRect(dlg, 0.619, 0.936) }
        guard pid != nil, mainId != nil else { return }
        // 等弹窗消失；没关掉就重试（点击可能落在动画中/失焦的弹窗上）
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 0.9 {
            if !stillOpen() { return }
            sleepMs(90)
        }
        jsleep(160)
    }
    // 兜底：Esc 关弹窗
    key(KEY_ESC)
    jsleep(240)
}

/// 当前截图是否还在多选模式：自动找勾选框列并检出勾选框（蓝块或灰框）。窗口尺寸变化不影响。
func multiSelectBoxes(_ c: Ctx, shotPath: String) -> (boxes: [CheckBox], colX: Double?) {
    var pxPerPt = 2.0
    if let cg = loadCG(shotPath) { pxPerPt = max(1.0, Double(cg.width) / max(1.0, Double(c.win.rect.width))) }
    let chatR = detectChatRect(shotPath, winRect: c.win.rect)
    guard let col = detectCheckboxColumnX(shotPath, chatLeft: chatR[0], pxPerPt: pxPerPt, yMin: chatR[1], yMax: chatR[1] + chatR[3]) else { return ([], nil) }
    return (detectCheckboxes(shotPath, cxNorm: col, pxPerPt: pxPerPt, yMin: chatR[1], yMax: chatR[1] + chatR[3]), col)
}

/// 浮动工具条右侧 X 的位置：OCR 找「添加至」，X 在它右侧固定约 74pt 处（随窗口尺寸自适应）
func multiSelectCloseXPoint(_ c: Ctx, shotPath: String) -> CGPoint? {
    guard let cg = loadCG(shotPath) else { return nil }
    let W = Double(c.win.rect.width), H = Double(c.win.rect.height)
    let chatLeft = detectChatLeftNorm(shotPath, winRect: c.win.rect)
    let region = [chatLeft, 0.80, max(0.20, 0.985 - chatLeft), 0.19]
    guard let anchor = ocrFindSubItem(cg, region: region, wanted: "添加至") ?? ocrFindSubItem(cg, region: region, wanted: "删除") else { return nil }
    let xPt = anchor.cx * W + 74.0
    let yPt = anchor.cy * H
    return pointInWin(c.win.rect, xPt: min(W - 6.0, xPt), yPt: yPt)
}

/// 退出多选模式：先按 Esc（不依赖工具条位置）；没退出再点浮条右侧 X（位置从 OCR 动态推算），并确认勾选框确实消失
func cancelMultiSelect(_ c: Ctx) {
    let tmp = "\(c.dataDir)/debug/_cancel-ms.png"
    func active() -> Bool {
        guard captureWindowPNG(c.win.id, to: tmp) else { return false }
        return !multiSelectBoxes(c, shotPath: tmp).boxes.isEmpty
    }
    if !active() { return }
    // 弹窗关闭后企业微信可能失去焦点：先激活主窗口，否则点击 X / Esc 都打不到它
    _ = ensureFrontmost(c.st)
    jsleep(140)
    if !active() { return }
    for attempt in 0..<4 {
        if attempt > 0 {
            _ = ensureFrontmost(c.st)
            jsleep(100)
        }
        // 1) Esc 优先
        key(KEY_ESC)
        jsleep(300)
        if !active() { return }
        // 2) 点浮动工具条上的 X
        if let p = multiSelectCloseXPoint(c, shotPath: tmp) {
            click(p)
            jsleep(340)
            if !active() { return }
        }
        jsleep(150)
    }
}

struct CheckBox { let cy: Double; let checked: Bool }

/// 在窗口截图里按像素特征检测多选勾选框：蓝色实心方块=已勾；细灰边框上下成对=未勾
/// 多选模式下：在会话区左缘自动找勾选框所在竖列 x（窗口归一化）。
/// 已勾=实心蓝块（约 #417CE8），未勾=16pt 细灰边空心方框。窗口宽度变了勾选框的归一化 x 会变，
/// 所以不再写死 config.multiCheckboxX，而是每次从截图里找。
func detectCheckboxColumnX(_ path: String, chatLeft: Double, pxPerPt: Double, yMin: Double, yMax: Double) -> Double? {
    guard let cg = loadCG(path) else { return nil }
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return nil }
    func px(_ x: Int, _ y: Int) -> (Int, Int, Int) { let i = (y * W + x) * 4; return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2])) }
    // 扫描带适度放宽（-18pt ~ +92pt）：暗色主题下聊天区左边界检测若退化到固定兜底值，仍能覆盖真实勾选框列
    let x0 = max(0, Int(chatLeft * Double(W)) - Int(18.0 * pxPerPt))
    let x1 = min(W - 1, x0 + Int(92.0 * pxPerPt))
    let yy0 = max(0, Int(yMin * Double(H))), yy1 = min(H - 1, Int(yMax * Double(H)))
    let step = max(1, Int(pxPerPt.rounded()))
    let boxPx = 16.0 * pxPerPt
    // 1) 已勾：实心蓝块（按行聚类，避免把「选择到这里」等蓝色链接字混进来；多行勾选框也能各自成块）
    var blueRows: [Int: [(Int, Int)]] = [:]   // y -> [(x, y)] 采样点
    var x = x0
    while x <= x1 {
        var y = yy0
        while y <= yy1 {
            let (r, g, b) = px(x, y)
            if b >= 185 && b - r >= 70 && b - g >= 40 && r < 160 { blueRows[y, default: []].append((x, y)) }
            y += step
        }
        x += step
    }
    let ys = blueRows.keys.sorted()
    var clusters: [[Int]] = []
    for y in ys {
        if let last = clusters.last, let ly = last.last, y - ly <= max(step * 2, Int(boxPx * 0.5)) {
            clusters[clusters.count - 1].append(y)
        } else {
            clusters.append([y])
        }
    }
    for cl in clusters {
        var bxMin = Int.max, bxMax = -1, byMin = Int.max, byMax = -1, count = 0
        for y in cl {
            for p in blueRows[y] ?? [] {
                count += 1
                if p.0 < bxMin { bxMin = p.0 }; if p.0 > bxMax { bxMax = p.0 }
                if p.1 < byMin { byMin = p.1 }; if p.1 > byMax { byMax = p.1 }
            }
        }
        let bw = Double(bxMax - bxMin) + Double(step), bh = Double(byMax - byMin) + Double(step)
        let sampledArea = max(1.0, (bw / Double(step)) * (bh / Double(step)))
        let density = Double(count) / sampledArea
        // 16pt 方形实心块：宽高都在 0.7~1.4 倍 boxPx，填充密度 ≥0.45（字形/链接文字稀疏，密度只有 0.2 左右）
        if bw >= boxPx * 0.7 && bw <= boxPx * 1.4 && bh >= boxPx * 0.7 && bh <= boxPx * 1.4 && density >= 0.45 {
            return (Double(bxMin) + Double(bxMax)) / 2.0 / Double(W)
        }
    }
    // 2) 未勾：找连续竖直灰边线（空心方框左右边，长约 16pt），成对出现且间距≈boxPx 才算
    let minRun = max(6, Int(10.0 * pxPerPt))
    var vCols: [Int] = []
    x = x0
    while x <= x1 {
        var run = 0, maxRun = 0
        var y = yy0
        while y <= yy1 {
            let (r, g, b) = px(x, y)
            let gray = r >= 125 && r <= 210 && abs(r - g) <= 14 && abs(g - b) <= 14
            if gray { run += 1; if run > maxRun { maxRun = run } } else { run = 0 }
            y += 1
        }
        if maxRun >= minRun { vCols.append(x) }
        x += 1
    }
    var lineCenters: [Double] = []
    var grpStart = -1, grpPrev = -1
    for cx in vCols {
        if grpStart < 0 { grpStart = cx }
        else if cx - grpPrev > 3 { lineCenters.append(Double(grpStart + grpPrev) / 2.0); grpStart = cx }
        grpPrev = cx
    }
    if grpStart >= 0 { lineCenters.append(Double(grpStart + grpPrev) / 2.0) }
    if lineCenters.count >= 2 {
        for i in 0..<(lineCenters.count - 1) {
            let span = lineCenters[i + 1] - lineCenters[i]
            if span >= boxPx * 0.6 && span <= boxPx * 1.45 {
                return (lineCenters[i] + lineCenters[i + 1]) / 2.0 / Double(W)
            }
        }
    }
    return nil
}

func detectCheckboxes(_ path: String, cxNorm: Double, pxPerPt: Double = 2.0, yMin: Double = 0.09, yMax: Double = 0.84) -> [CheckBox] {
    guard let cg = loadCG(path) else { return [] }
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return [] }
    func px(_ x: Int, _ yTop: Int) -> (Int, Int, Int) {
        // CGBitmapContext 缓冲区第 0 行就是图像顶行，直接用 yTop 索引
        let i = (yTop * W + x) * 4
        return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2]))
    }
    let cx = Int(Double(W) * cxNorm)
    let band = max(4, Int(10.0 * pxPerPt))
    let step = max(1, Int(pxPerPt.rounded()))
    let y0 = max(0, Int(Double(H) * yMin)), y1 = min(H, Int(Double(H) * yMax))
    var blueRows: [Int] = [], grayRows: [Int] = []
    for y in y0..<y1 {
        var blue = 0, gray = 0
        var x = cx - band
        while x <= cx + band {
            if x >= 0 && x < W {
                let (r, g, b) = px(x, y)
                if b > 180 && b - r > 50 { blue += 1 }
                // 未勾选框：细灰边框（暗色主题下边框偏暗，约 85~225 灰阶）
                else if r > 85 && r < 225 && abs(r - g) < 18 && abs(g - b) < 18 { gray += 1 }
            }
            x += step
        }
        if blue >= 6 { blueRows.append(y) }
        if gray >= 6 { grayRows.append(y) }
    }
    func runs(_ rows: [Int]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []; var cur: (Int, Int)? = nil
        for y in rows {
            if let c = cur, y - c.1 <= step { cur = (c.0, y) }
            else { if let c = cur { out.append(c) }; cur = (y, y) }
        }
        if let c = cur { out.append(c) }
        return out
    }
    var boxes: [CheckBox] = []
    let minH = max(6, Int(9.0 * pxPerPt)), maxH = max(16, Int(22.0 * pxPerPt))
    for (a, b) in runs(blueRows) where (b - a + 1) >= minH && (b - a + 1) <= maxH {
        boxes.append(CheckBox(cy: Double(a + b) / 2.0 / Double(H), checked: true))
    }
    let thin = runs(grayRows).filter { ($0.1 - $0.0 + 1) <= max(2, step) } // 真实未勾选框上下边框很薄；过滤浮动条等粗边缘误报
    let minGap = Double(10.0 * pxPerPt), maxGap = Double(22.0 * pxPerPt)
    var used = Set<Int>()
    for i in 0..<thin.count {
        if used.contains(i) { continue }
        let ci = Double(thin[i].0 + thin[i].1) / 2.0
        for j in (i + 1)..<thin.count {
            if used.contains(j) { continue }
            let cj = Double(thin[j].0 + thin[j].1) / 2.0
            let d = cj - ci
            if d >= minGap && d <= maxGap {
                let cy = (Double(thin[i].0) + Double(thin[j].1)) / 2.0 / Double(H)
                if !boxes.contains(where: { abs($0.cy - cy) < 0.02 }) { boxes.append(CheckBox(cy: cy, checked: false)) }
                used.insert(i); used.insert(j)
                break
            }
        }
    }
    return boxes.sorted { $0.cy < $1.cy }
}

/// 用辅助功能树直接读当前会话标题（毫秒级，不用截屏 OCR）
func axChatTitle(_ pid: pid_t) -> String? {
    let app = AXUIElementCreateApplication(pid)
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success, let wins = winsRef as? [AXUIElement] else { return nil }
    func attr(_ el: AXUIElement, _ a: CFString) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, a, &v) == .success ? v : nil
    }
    var queue: [(AXUIElement, Int)] = wins.map { ($0, 1) }
    var steps = 0
    while !queue.isEmpty && steps < 500 {
        let (el, d) = queue.removeFirst(); steps += 1
        if let role = attr(el, kAXRoleAttribute as CFString) as? String, role == "AXTextField",
           let v = attr(el, kAXValueAttribute as CFString) as? String, !v.isEmpty, !v.contains("搜索") {
            return v
        }
        if d < 6, let children = attr(el, kAXChildrenAttribute as CFString) as? [AXUIElement] {
            for ch in children { queue.append((ch, d + 1)) }
        }
    }
    return nil
}

/// 当前会话是否已经是目标会话（优先 AX 读标题，失败再退回截图 OCR）
func currentChatIs(_ c: Ctx, name: String) -> Bool {
    if let pid = runningWeCom(c.st.bundleId)?.processIdentifier, let t = axChatTitle(pid) {
        return t.trimmingCharacters(in: .whitespacesAndNewlines) == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let shot = "\(c.dataDir)/debug/multi-title.png"
    guard captureWindowPNG(c.win.id, to: shot), let img = NSImage(contentsOfFile: shot), let cg = nsImageToCG(img) else { return false }
    let items = ocr(cg, region: dynamicHeaderRect(c.win.rect))
    return titleMatches(expected: name, items: items, minScore: c.st.minScore).0
}


/// 纯时间戳/纯数字行（如 16:36）不是文案消息
func isTimeLikeText(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard t.contains(":") else { return false }
    let digits = t.filter { $0.isNumber }
    let rest = t.filter { $0.isNumber || $0 == ":" || $0 == " " }
    return digits.count >= 3 && rest.count == t.count
}

/// 估算会话区页面底色（16 级 quantize 后的颜色众数），用来区分「真气泡」和「直接落在页面背景上的字」
/// （水印、时间戳、系统提示底色就是页面底色，不能当消息气泡）
func chatBgColor(_ buf: [UInt8], _ W: Int, _ H: Int, _ chatRect: [Double]) -> (Int, Int, Int) {
    let x0 = max(0, Int(chatRect[0] * Double(W))), x1 = min(W, Int((chatRect[0] + chatRect[2]) * Double(W)))
    let y0 = max(0, Int(chatRect[1] * Double(H))), y1 = min(H, Int((chatRect[1] + chatRect[3]) * Double(H)))
    guard x1 > x0, y1 > y0 else { return (0, 0, 0) }
    let stepX = max(1, (x1 - x0) / 48), stepY = max(1, (y1 - y0) / 36)
    var cnt: [Int: Int] = [:]
    var y = y0
    while y < y1 {
        var x = x0
        while x < x1 {
            let i = (y * W + x) * 4
            let k = ((Int(buf[i]) >> 4) << 8) | ((Int(buf[i + 1]) >> 4) << 4) | (Int(buf[i + 2]) >> 4)
            cnt[k, default: 0] += 1
            x += stepX
        }
        y += stepY
    }
    var bk = 0, bn = 0
    for (k, n) in cnt where n > bn { bn = n; bk = k }
    // 主粗桶里同时混有「纯页面底色 255」与「第三人浅灰气泡 250」：取亮度端 15% 的像素求均值作为页面底色
    // （亮色主题页面底色最亮、暗色主题最暗），避免气泡占满屏幕时把底色均值拉偏
    var samples: [(l: Double, r: Int, g: Int, b: Int)] = []
    y = y0
    while y < y1 {
        var x = x0
        while x < x1 {
            let i = (y * W + x) * 4
            let r = Int(buf[i]), g = Int(buf[i + 1]), b = Int(buf[i + 2])
            let k = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
            if k == bk { samples.append((0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b), r, g, b)) }
            x += stepX
        }
        y += stepY
    }
    guard !samples.isEmpty else { return (0, 0, 0) }
    let sorted = samples.sorted { $0.l < $1.l }
    let midLum = sorted[sorted.count / 2].l
    let k15 = max(1, sorted.count * 15 / 100)
    let tail = midLum > 128 ? Array(sorted.suffix(k15)) : Array(sorted.prefix(k15))
    var sr = 0, sg = 0, sb = 0
    for t in tail { sr += t.r; sg += t.g; sb += t.b }
    let n = max(1, tail.count)
    return (sr / n, sg / n, sb / n)
}

/// 判断一行 OCR 文字是否落在「纯色文字气泡」上（真文案），而不是图片/文件卡片里嵌的字：
/// 取文字行四周的环形带像素，主色桶占比 ≥62%，且主色与页面底色明显不同（否则是水印/系统提示）。
func isBubbleTextLine(_ cg: CGImage, _ chatRect: [Double], _ it: OCRItem) -> Bool {
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return false }
    let rx = chatRect[0], ry = chatRect[1], rw = chatRect[2], rh = chatRect[3]
    let ax0 = Int((rx + it.x * rw) * Double(W))
    let ax1 = Int((rx + (it.x + it.w) * rw) * Double(W))
    let ay0 = Int((ry + it.y * rh) * Double(H))
    let ay1 = Int((ry + (it.y + it.h) * rh) * Double(H))
    if ax1 - ax0 < 4 || ay1 - ay0 < 4 { return false }
    let pad = max(6, Int(Double(ay1 - ay0) * 0.6))
    let outx = max(10, Int(Double(ax1 - ax0) * 0.15))
    let stepX = max(1, (ax1 - ax0) / 60)
    var cnt: [Int: Int] = [:], sr: [Int: Int] = [:], sg: [Int: Int] = [:], sb: [Int: Int] = [:]
    var total = 0
    func add(_ x: Int, _ y: Int) {
        let i = (y * W + x) * 4
        let r = Int(buf[i]), g = Int(buf[i + 1]), b = Int(buf[i + 2])
        let k = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
        cnt[k, default: 0] += 1; sr[k, default: 0] += r; sg[k, default: 0] += g; sb[k, default: 0] += b
        total += 1
    }
    for y in max(0, ay0 - pad)..<min(H, ay1 + pad) {
        let inTextBand = y >= ay0 && y < ay1
        if inTextBand {
            var x = max(0, ax0 - outx)
            while x < ax0 { add(x, y); x += stepX }
            x = min(W - 1, ax1)
            while x < min(W, ax1 + outx) { add(x, y); x += stepX }
        } else {
            var x = max(0, ax0)
            while x < min(W, ax1) { add(x, y); x += stepX }
        }
    }
    guard total > 0 else { return false }
    var bestN = 0, bestKey = 0
    for (k, n) in cnt where n > bestN { bestN = n; bestKey = k }
    let ratio = Double(bestN) / Double(total)
    guard ratio >= 0.55 else { return false }
    // 用主桶内像素的精确 RGB 均值（不是桶中心）与页面底色比较：255 白底 vs 250 浅灰第三人气泡也可区分
    let bn = max(1, cnt[bestKey] ?? 1)
    let rr = Double(sr[bestKey] ?? 0) / Double(bn)
    let gg = Double(sg[bestKey] ?? 0) / Double(bn)
    let bb = Double(sb[bestKey] ?? 0) / Double(bn)
    let bg = chatBgColor(buf, W, H, chatRect)
    let dbg = sqrt((rr - Double(bg.0)) * (rr - Double(bg.0)) + (gg - Double(bg.1)) * (gg - Double(bg.1)) + (bb - Double(bg.2)) * (bb - Double(bg.2)))
    // 与页面底色有明显色差才是气泡：本人浅蓝/深蓝、第三人浅灰、暗色主题气泡均可；水印/时间戳/系统提示与底色一致被排除
    return dbg >= 5.0
}

/// 滚动会话区消息列表（up=true 向上翻，看更早的消息）
func scrollChatArea(_ chatR: [Double], win: CGRect, up: Bool, events: Int = 5) {
    let p = screenPoint([chatR[0] + 0.55 * chatR[2], chatR[1] + 0.45 * chatR[3]], win)
    moveMouse(p)
    jsleep(50)
    for _ in 0..<events {
        if let ev = CGEvent(scrollWheelEvent2Source: hid, units: .line, wheelCount: 1, wheel1: up ? 3 : -3, wheel2: 0, wheel3: 0) {
            ev.location = p
            ev.post(tap: .cghidEventTap)
        }
        touchOwn()
        jsleep(28)
    }
    touchOwn()
    jsleep(200)
}

/// 把会话区消息列表滚到最底部（确保最新消息可见；上一次为露勾选框向上滚过之后可能停在半空）
func scrollChatToBottom(_ chatR: [Double], win: CGRect, events: Int = 40) {
    let p = screenPoint([chatR[0] + 0.55 * chatR[2], chatR[1] + 0.45 * chatR[3]], win)
    moveMouse(p)
    jsleep(50)
    for _ in 0..<events {
        if let ev = CGEvent(scrollWheelEvent2Source: hid, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0) {
            ev.location = p
            ev.post(tap: .cghidEventTap)
        }
        touchOwn()
        jsleep(16)
    }
    touchOwn()
    jsleep(280)
}

/// 多选模式下定位「锚点文案」所在的浅蓝气泡：OCR 认出锚点文案行 → 沿文案行左侧气泡内边距的纯填充列向上扫 → 返回气泡顶边/文案行 cy（窗口归一化）。
/// 用于推算锚点气泡自己的勾选框位置（勾选框在气泡左上角，约顶边下 20pt）。
/// 文案行可能被 OCR 拆成文字段+URL 段：取最左那段（行首，左侧紧邻气泡内边距）；多列取最高顶边抗水印/字形干扰。
func anchorBubbleTopNorm(_ cg: CGImage, _ chatR: [Double], anchorNorm: String) -> (top: Double, textCy: Double)? {
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return nil }
    let items = ocr(cg, region: chatR)
    var best: (it: OCRItem, score: Int)? = nil
    for it in items {
        let n = normalizeAll(it.text)
        if n.count < 2 { continue }
        let l = lcsLen(n, anchorNorm)
        let need = max(2, min(n.count, anchorNorm.count) * 3 / 5)
        // 防碎片误配：像链接卡片里的「s.wpt.la」（l=6）、图片里的「扫码抽奖」（l=2）不能当锚点文案行，
        // 必须覆盖锚点文案实质部分（≥40%），并按最长公共子串优先选真正的文案行
        let floorNeed = max(3, anchorNorm.count * 2 / 5)
        guard l >= need, l >= min(floorNeed, anchorNorm.count) else { continue }
        if best == nil || l > best!.score || (l == best!.score && it.cx < best!.it.cx - 0.01) {
            best = (it, l)
        }
    }
    guard let b = best?.it else { return nil }
    let tx0 = Int((chatR[0] + b.x * chatR[2]) * Double(W))
    let tcy = Int((chatR[1] + (b.y + b.h / 2) * chatR[3]) * Double(H))
    let pageBg = chatBgColor(buf, W, H, chatR)
    func isFill(_ x: Int, _ y: Int) -> Bool {
        guard x >= 0, x < W, y >= 0, y < H else { return false }
        let i = (y * W + x) * 4
        let r = Double(buf[i]), g = Double(buf[i + 1]), bl = Double(buf[i + 2])
        let dr = r - Double(pageBg.0), dg = g - Double(pageBg.1), db = bl - Double(pageBg.2)
        // 任意与页面底色明显不同的均质气泡填充：本人浅蓝/深蓝高亮、第三人左侧灰气泡、暗色主题气泡都适用
        return (dr * dr + dg * dg + db * db) >= 25.0
    }
    // 文案行左侧/附近找一条「整段都是气泡填充」的竖列（气泡内边距），向上扫到填充结束即为气泡顶边
    let leftLimit = max(0, Int(chatR[0] * Double(W)) + 2)
    var bestTop = Int.max
    var x = max(leftLimit, tx0 - 90)
    let xEnd = min(W - 2, tx0 + 30)
    while x <= xEnd {
        if isFill(x, tcy) {
            var y = tcy
            var top = tcy
            var gap = 0
            while y > 0 {
                if isFill(x, y) {
                    top = y
                    gap = 0
                } else {
                    gap += 1
                    if gap > 4 { break }
                }
                y -= 1
            }
            if top < bestTop { bestTop = top }
        }
        x += 1
    }
    guard bestTop != Int.max else { return nil }
    return (Double(bestTop) / Double(H), Double(tcy) / Double(H))
}

/// 圈选素材包：右键最底部气泡 -> 多选 -> 自动勾选到 pickCount 条
func selectMessagePackage(_ c: Ctx, tag: String, pickCount: Int) -> (ok: Bool, note: String) {
    let st = c.st
    if externalActivity(recentWithin: 0.9) { return (false, "人工正在操作，让路") }
    let before = "\(c.dataDir)/debug/\(tag)-source.png"
    guard captureWindowPNG(c.win.id, to: before), let img0 = NSImage(contentsOfFile: before), let cg0 = nsImageToCG(img0) else {
        return (false, "素材群截屏失败")
    }
    // 窗口可能被拖大/拖小：从当前截图动态定位会话区，而不是用写死的 chatRect
    var r = detectChatRect(before, winRect: c.win.rect)
    let pxPerPt = max(1.0, Double(cg0.width) / max(1.0, Double(c.win.rect.width)))
    // 先滚到最底部：之前为露出勾选框向上滚过，聊天可能停在上方，不滚回会把较早消息误当最新素材
    scrollChatToBottom(r, win: c.win.rect)
    guard captureWindowPNG(c.win.id, to: before), let img = NSImage(contentsOfFile: before), let cg = nsImageToCG(img) else {
        return (false, "素材群截屏失败")
    }
    r = detectChatRect(before, winRect: c.win.rect)
    let items = ocr(cg, region: r)
    // 只认「纯色文字气泡」（真正文消息），跳过图片/卡片嵌字、时间戳、系统提示、水印；
    // 不再做「最底部一行字」兜底 —— 卡片/海报里的文字（如「扫二维码」「这也太」）被兜底选中后
    // 右键进去只能勾到卡片本身，勾不满 pickCount，报错还会误导排查方向。
    let sysWords = ["以上为", "以下为", "聊天记录", "邀请你", "加入了", "撤回了一条", "拍了拍", "退出了", "移出"]
    var bubblePick: (OCRItem, Double)? = nil
    for it in items {
        let winCx = r[0] + it.cx * r[2]
        let winCy = r[1] + it.cy * r[3]
        let n = normalizeAll(it.text)
        guard winCx > r[0] + 0.04 * r[2] && winCx < 0.93 && winCy > r[1] && winCy < r[1] + r[3] && n.count >= 2 && it.conf >= 0.20 else { continue }
        if isTimeLikeText(it.text) { continue }
        if sysWords.contains(where: { it.text.contains($0) }) { continue }
        if isBubbleTextLine(cg, r, it) {
            if bubblePick == nil || winCy > bubblePick!.1 { bubblePick = (it, winCy) }
        }
    }
    guard let chosen = bubblePick else {
        return (false, "素材群里没找到最新的文字气泡（确认文案消息已发进该群，且文案最后发）")
    }
    let a = chosen.0
    let anchorKind = "文字气泡(纯色底,不限发送人)"
    let anchorPt = [r[0] + a.cx * r[2], r[1] + a.cy * r[3]]
    log(String(format: "  · 定位%@：%@ @(%.2f, %.2f)", anchorKind, a.text, anchorPt[0], anchorPt[1]))

    let anchorScreen = screenPoint(anchorPt, c.win.rect)
    var menuHit: (item: OCRItem, win: WinInfo)? = nil
    for attempt in 0..<3 {
        if externalActivity(recentWithin: 0.8) { key(KEY_ESC); return (false, "人工正在操作，让路") }
        _ = ensureFrontmost(st); jsleep(180)
        let beforeIds = Set(wecomWindowsAll(pid: c.win.pid).map { $0.id })
        click(anchorScreen, button: .right, right: true)
        jsleep(300)
        menuHit = findPopupMenuItem(pid: c.win.pid, mainWin: c.win, beforeIds: beforeIds, text: "多选", dataDir: c.dataDir, tag: tag + "-menu\(attempt)")
        if menuHit != nil { break }
        key(KEY_ESC); jsleep(220)
    }
    guard let mh = menuHit else {
        key(KEY_ESC)
        return (false, "右键菜单没找到「多选」（已重试 3 次；锚点 @(\(String(format: "%.2f, %.2f", anchorPt[0], anchorPt[1]))) 可能不是可操作的消息气泡）")
    }
    click(screenPoint([mh.item.cx, mh.item.cy], mh.win.rect))
    jsleep(340)

    let s0 = "\(c.dataDir)/debug/\(tag)-multi-0.png"
    _ = captureWindowPNG(c.win.id, to: s0)
    let screenH = Double(loadCG(s0)?.height ?? cg0.height)
    // 勾选框列随窗口宽度变化（固定像素位置，不是固定比例）：从截图自动找；找不到就按「会话区左缘 + 19.5pt」兜底
    var colX: Double = detectCheckboxColumnX(s0, chatLeft: r[0], pxPerPt: pxPerPt, yMin: r[1], yMax: r[1] + r[3])
        ?? min(0.70, r[0] + 19.5 / max(1.0, Double(c.win.rect.width)))
    func detectBoxes(_ path: String) -> [CheckBox] {
        if let cNew = detectCheckboxColumnX(path, chatLeft: r[0], pxPerPt: pxPerPt, yMin: r[1], yMax: r[1] + r[3]) { colX = cNew }
        return detectCheckboxes(path, cxNorm: colX, pxPerPt: pxPerPt, yMin: r[1], yMax: r[1] + r[3])
    }
    var boxes = detectBoxes(s0)
    var checked = boxes.filter { $0.checked }.count
    log(String(format: "  · 多选模式：检测到勾选框 %d 个（已勾 %d），需共 %d 条（勾选列 x=%.3f）", boxes.count, checked, pickCount, colX))
    // 残留勾选（异常中断后再次进入多选时可能出现）先全部取消，避免把别的消息带入本轮
    if checked > 0 {
        for b in boxes.filter({ $0.checked }) {
            click(screenPoint([colX, b.cy], c.win.rect))
            jsleep(110)
        }
        _ = captureWindowPNG(c.win.id, to: s0)
        boxes = detectBoxes(s0)
        checked = boxes.filter { $0.checked }.count
        log("  · 已清掉初始残留勾选，当前已勾 \(checked) 条")
        if checked > 0 {
            cancelMultiSelect(c)
            return (false, "多选模式初始残留 \(checked) 条已勾选消息，清不掉（截图 \(s0)）")
        }
    }

    // 锚定「最新文案气泡」自己的勾选框：
    // 勾选框在气泡左上角（气泡顶边下约 20pt）；气泡较长/窗口较矮时它会被顶出可见区上方，
    // 画面里只剩后面图片/视频的勾选框。之前「向上滚到出现 N 个勾选框」会滚过头，把更早的历史消息当素材。
    // 这里每步 OCR 认出锚点文案行 → 向上扫出它所在浅蓝气泡的顶边 → 推算唯一的期望勾选框位置；
    // 看不到就只向上滚 1 个滚轮事件再试，绝不拿别的勾选框顶替。
    let anchorNorm = normalizeAll(a.text)
    let workShot = "\(c.dataDir)/debug/\(tag)-multi-work.png"
    var anchorBox: CheckBox? = nil
    var anchorTopNorm = 0.0
    var scrollUpN = 0
    for step in 0...8 {
        guard captureWindowPNG(c.win.id, to: workShot), let cgS = loadCG(workShot) else { break }
        let curBoxes = detectBoxes(workShot)
        if let at = anchorBubbleTopNorm(cgS, r, anchorNorm: anchorNorm) {
            let expected = at.top + 20.0 * pxPerPt / screenH
            let near = curBoxes.filter { abs($0.cy - expected) <= 10.0 * pxPerPt / screenH && $0.cy > at.top + 8.0 * pxPerPt / screenH }
            if let hb = near.min(by: { abs($0.cy - expected) < abs($1.cy - expected) }) {
                anchorBox = hb
                anchorTopNorm = at.top
                boxes = curBoxes
                break
            }
        }
        if step < 8 {
            scrollChatArea(r, win: c.win.rect, up: true, events: 1)
            jsleep(230)
            scrollUpN += 1
        }
    }
    guard let anchor = anchorBox else {
        cancelMultiSelect(c)
        return (false, "多选模式下没定位到最新文案气泡自己的勾选框（向上滚 \(scrollUpN) 档仍未出现；截图 \(workShot)）")
    }
    if scrollUpN > 0 {
        log(String(format: "  · 文案气泡勾选框被顶出视野，向上滚 %d 档后定位到 @cy=%.3f（气泡顶 y=%.3f）", scrollUpN, anchor.cy, anchorTopNorm))
    }
    // 右键「多选」时企业微信会默认把右键的那条（文案气泡）顺手勾上：已勾就不重复点，未勾才点
    var anchorChecked = boxes.contains(where: { $0.checked && abs($0.cy - anchor.cy) < 0.02 })
    if anchorChecked {
        log("  · 文案气泡进入多选时已被自动勾选")
    } else {
        if externalActivity(recentWithin: 0.8) { cancelMultiSelect(c); return (false, "勾选时检测到人工操作，让路") }
        click(screenPoint([colX, anchor.cy], c.win.rect))
        jsleep(110)
        _ = captureWindowPNG(c.win.id, to: workShot)
        boxes = detectBoxes(workShot)
        anchorChecked = boxes.contains(where: { $0.checked && abs($0.cy - anchor.cy) < 0.02 })
        if !anchorChecked {
            // 偶发未响应：原位再点一次
            click(screenPoint([colX, anchor.cy], c.win.rect))
            jsleep(140)
            _ = captureWindowPNG(c.win.id, to: workShot)
            boxes = detectBoxes(workShot)
            anchorChecked = boxes.contains(where: { $0.checked && abs($0.cy - anchor.cy) < 0.02 })
        }
        if !anchorChecked {
            let ck = boxes.filter { $0.checked }.count
            cancelMultiSelect(c)
            return (false, "点文案气泡勾选框后未变成已勾（当前已勾 \(ck) 条；截图 \(workShot)）")
        }
    }
    checked = boxes.filter { $0.checked }.count

    // 继续勾选锚点之后的 pickCount-1 条（文案下面紧跟的图片/视频素材）：
    // 只取位于已勾锚点下方的未勾框（更早的历史消息在锚点上方，不碰）；下方当前没有就向下滚一档露出后面的消息。
    var scrollDownN = 0
    var guardN = 0
    while checked < pickCount && guardN < 30 {
        guardN += 1
        if externalActivity(recentWithin: 0.8) { cancelMultiSelect(c); return (false, "勾选时检测到人工操作，让路") }
        // 兼容两种发布顺序：文案在前（素材在下）或素材在前文案在最后（素材在上）；也兼容第三人发送。
        // 取离锚点最近的未勾框（同包素材紧邻锚点气泡，历史消息更远）。
        let cands = boxes.filter { !$0.checked }
        if let t = cands.min(by: { abs($0.cy - anchor.cy) < abs($1.cy - anchor.cy) }), abs(t.cy - anchor.cy) < 0.65 {
            click(screenPoint([colX, t.cy], c.win.rect))
            jsleep(110)
            let shot = "\(c.dataDir)/debug/\(tag)-multi-\(guardN).png"
            _ = captureWindowPNG(c.win.id, to: shot)
            boxes = detectBoxes(shot)
            let newChecked = boxes.filter { $0.checked }.count
            if newChecked <= checked {
                click(screenPoint([colX, t.cy], c.win.rect))
                jsleep(130)
                _ = captureWindowPNG(c.win.id, to: shot)
                boxes = detectBoxes(shot)
                let c2 = boxes.filter { $0.checked }.count
                if c2 <= checked {
                    cancelMultiSelect(c)
                    return (false, "勾选文案后面第 \(newChecked + 1) 条消息失败（点勾选框未生效；截图 \(shot)）")
                }
                checked = c2
            } else {
                checked = newChecked
            }
        } else if scrollDownN < 4 {
            scrollChatArea(r, win: c.win.rect, up: false, events: 1)
            jsleep(230)
            scrollDownN += 1
            _ = captureWindowPNG(c.win.id, to: workShot)
            boxes = detectBoxes(workShot)
        } else {
            break
        }
    }
    if checked != pickCount {
        cancelMultiSelect(c)
        return (false, "自动勾选后为 \(checked) 条，未达到 pickCount=\(pickCount)，已退出多选")
    }
    let kindText = pickCount == 1 ? "文案（纯色文字气泡）" : "消息（文案+素材）"
    log("  · 已自动圈选 \(checked) 条\(kindText)")
    return (true, "已圈选 \(checked) 条")
}

func parseHHMM(_ s: String) -> (h: Int, m: Int)? {
    let parts = s.split(separator: ":")
    guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), h >= 0, h < 24, m >= 0, m < 60 else { return nil }
    return (h, m)
}

/// 等到下一个 HH:MM（今天已过则明天）；等待中按 Esc 取消
func waitUntilScheduled(_ hhmm: String) -> Bool {
    guard let t = parseHHMM(hhmm) else { err("时间格式应为 HH:MM（24 小时制），例如 22:30"); return false }
    let cal = Calendar.current
    let now = Date()
    var comps = cal.dateComponents([.year, .month, .day], from: now)
    comps.hour = t.h; comps.minute = t.m; comps.second = 0
    guard var target = cal.date(from: comps) else { return false }
    if target.timeIntervalSince(now) < 5 { target = cal.date(byAdding: .day, value: 1, to: target) ?? target }
    let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"
    log("⏰ 定时任务：\(f.string(from: target)) 自动开始（现在 \(f.string(from: now))，约等 \(Int(target.timeIntervalSince(now) / 60)) 分钟）")
    log("   保持终端开着（可最小化，勿关）；等待期间按 Esc 可取消定时；已启用 caffeinate 防休眠")
    var lastPrint = Date()
    while Date() < target {
        if stopHeld() { log("检测到 Esc，已取消本次定时任务（未发送）。"); return false }
        let remain = target.timeIntervalSinceNow
        sleepMs(Int(min(max(remain, 0.2), 2.0) * 1000))
        if Date().timeIntervalSince(lastPrint) >= 120 {
            lastPrint = Date()
            log("   等待中：距开始还有约 \(max(0, Int(target.timeIntervalSinceNow / 60))) 分钟")
        }
    }
    log("⏰ 到点，开始执行多选转发")
    return true
}

enum RoundStatus { case ok, humanYield, failed }

/// 执行一轮（圈选→转发→弹窗勾选→发送）；失败/人工打断时清理现场，由上层决定让路重试
func executeMultiRound(_ st: Settings, cur: Ctx, pid: pid_t, chunk: [String], ri: Int, dataDir: String, confirmNeeded: Bool, noSend: Bool, pickCount: Int) -> (status: RoundStatus, note: String, skipped: [String]) {
    let win = cur.win
    let t0 = Date()
    var excludeMs = 0

    if externalActivity(recentWithin: 0.9) {
        log("  · 检测到人工操作，先等停手（最多 \(st.maxIdleWaitMs / 1000)s）…")
        if !waitUserIdle(maxMs: st.maxIdleWaitMs) { return (.humanYield, "人工占用未停手", []) }
    }
    activateWeCom(st)

    // 素材群就位
    if !currentChatIs(cur, name: st.multiSourceChat) {
        let r = openChat(cur, name: st.multiSourceChat, debugTag: "multi-src", verify: true)
        if !r.ok { return (.failed, "打不开素材群「\(st.multiSourceChat)」：\(r.reason)", []) }
    }
    log("  · 素材群已就位")

    // 圈选消息包
    let pk = selectMessagePackage(cur, tag: "r\(ri + 1)", pickCount: pickCount)
    if !pk.ok {
        if pk.note.contains("人工") { return (.humanYield, pk.note, []) }
        return (.failed, "圈选失败：\(pk.note)", [])
    }
    let pickedShot = "\(dataDir)/debug/multi-picked-r\(ri + 1).png"
    _ = captureWindowPNG(cur.win.id, to: pickedShot)
    log("  · \(pk.note)（截图 \(pickedShot)）")

    if confirmNeeded {
        print("  核对截图后回复 1 开始转发本轮，其他键取消并退出：", terminator: "")
        fflush(stdout)
        let tc = Date()
        let line = readLine()
        excludeMs += Int(Date().timeIntervalSince(tc) * 1000)
        if (line ?? "").trimmingCharacters(in: .whitespaces) != "1" {
            cancelMultiSelect(cur)
            return (.failed, "__abort__", [])
        }
    }

    // 点「逐条转发」：按会话区底部条 OCR，并用子串包围盒点准目标按钮（OCR 可能把「逐条转发 合并转发」并为一行）
    // 点完若没弹出转发弹窗，重找一次再点（窗口尺寸变化/OCR 偶发抖动时自愈）
    let fwW = max(1.0, Double(win.rect.width)), fwH = max(1.0, Double(win.rect.height))
    let fwX0 = max(0.15, (chatLeftPt(win.rect, nil) - 4.0) / fwW)
    let fwRegion: [Double] = [fwX0, 0.78, max(0.25, 0.985 - fwX0), min(0.21, 170.0 / fwH)]
    var dlg: DialogWin? = nil
    var fwNote = ""
    for fwAttempt in 0..<2 {
        if stopHeld() { cancelMultiSelect(cur); return (.failed, "__esc__", []) }
        if externalActivity(recentWithin: 0.85) {
            log("  · 检测到人工操作，先等停手（最多 \(st.maxIdleWaitMs / 1000)s）…")
            if !waitUserIdle(maxMs: st.maxIdleWaitMs) { cancelMultiSelect(cur); return (.humanYield, "点逐条转发前检测到人工操作", []) }
        }
        var fwItem: OCRItem? = nil
        for _ in 0..<2 {
            fwItem = findTextInWindow(win, text: "逐条转发", dataDir: dataDir, tag: "r\(ri + 1)-fw", region: fwRegion)
            if fwItem != nil { break }
            jsleep(220)
        }
        guard let fw = fwItem else {
            cancelMultiSelect(cur)
            return (.failed, "没找到「逐条转发」按钮，已退出多选", [])
        }
        log(String(format: "  · 「逐条转发」按钮 @(%.3f, %.3f)", fw.cx, fw.cy))
        click(screenPoint([fw.cx, fw.cy], win.rect))
        let tw = Date()
        while Date().timeIntervalSince(tw) * 1000 < Double(st.multiDialogWaitMs) {
            sleepMs(100)
            if let r = forwardDialogWindow(pid: pid, mainId: win.id) { dlg = r; break }
        }
        if dlg != nil { break }
        fwNote = "点击「逐条转发」@(\(String(format: "%.3f, %.3f", fw.cx, fw.cy))) 后未出现转发弹窗"
        if fwAttempt == 0 { jsleep(220) }
    }
    guard let dw = dlg else {
        key(KEY_ESC); sleepMs(220)
        if let dd = forwardDialogWindow(pid: pid, mainId: win.id) { dialogCancelButton(dd.rect, dlgId: dd.id, pid: pid, mainId: win.id, st: st); sleepMs(250) }
        cancelMultiSelect(cur)
        return (.humanYield, fwNote.isEmpty ? "未出现转发弹窗（可能被人工打断），已清理重来" : fwNote + "（可能被人工打断），已清理重来", [])
    }
    // 等弹窗下滑动画停稳再取坐标（动画中途的 rect 会偏约一行，导致勾错行）
    let d = settleDialogRect(pid: pid, id: dw.id, fallback: dw.rect)
    let did: Int? = dw.id
    jsleep(120)

    // 逐群勾选
    var skipped: [String] = []   // 搜索框词已确认正确、但企业微信明确「没有找到相关结果」的群（不存在/改名/不在群内）
    for (k, g) in chunk.enumerated() {
        if stopHeld() { dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(280); cancelMultiSelect(cur); return (.failed, "__esc__", []) }
        if externalActivity(recentWithin: 0.85) {
            log("  · 检测到人工操作，本轮让路：取消弹窗不发送，停手后重来")
            dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(280); cancelMultiSelect(cur)
            return (.humanYield, "第 \(k + 1) 个群勾选前检测到人工操作", [])
        }
        let r = dialogSelectGroup(g, dlg: d, dlgId: did, st: st, tag: "r\(ri + 1)-\(k + 1)", dataDir: dataDir, pid: pid)
        if !r.ok {
            if r.note.hasPrefix("__notfound__") {
                let reason = r.note.replacingOccurrences(of: "__notfound__：", with: "")
                log("  · ⚠ [\(k + 1)/\(chunk.count)] 跳过（搜索无结果）：\(g) —— \(reason)")
                skipped.append(g)
                continue
            }
            dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(280); cancelMultiSelect(cur)
            if r.note.hasPrefix("__human__") { return (.humanYield, "第 \(k + 1) 个群勾选时检测到人工操作", []) }
            return (.failed, "第 \(k + 1) 个群勾选失败：\(g) —— \(r.note)", [])
        }
        if r.ok && r.note.hasPrefix("__already_checked__") {
            // 勾选前该结果行已勾 → 本轮某个更短的群名（如「群39」）搜索时首行实际返回了本群（如「群391」），被误勾成了本群
            let gn = normalizeAll(g)
            let prefixPrev = chunk.prefix(k).filter { p in
                !skipped.contains(p) && gn.hasPrefix(normalizeAll(p)) && normalizeAll(p).count < gn.count
            }.max { normalizeAll($0).count < normalizeAll($1).count }
            if let p = prefixPrev {
                skipped.append(p)
                log("  · ⚠ [\(k + 1)/\(chunk.count)] 「\(g)」的结果行在点击前已是已勾选：说明之前勾选「\(p)」时搜索首行实际返回的是「\(g)」（WeCom 搜索未把精确匹配排第一，群名互为前缀）")
                log("  ·   → 改记为跳过「\(p)」（若确认该群存在，可用 --only 单独补发）；「\(g)」保持已勾选，不再重复点击")
                continue
            }
            dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(280); cancelMultiSelect(cur)
            return (.failed, "第 \(k + 1) 个群「\(g)」结果行勾选前已勾选，但本轮找不到与之前缀冲突的群，无法判定冲突来源", [])
        }
        log("  · [\(k + 1)/\(chunk.count)] 已勾选：\(g)（\(r.note)）")
    }
    let expected = chunk.count - skipped.count
    if expected == 0 {
        dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(280); cancelMultiSelect(cur)
        log("  · 本轮 \(chunk.count) 个群全部搜索无结果，已取消弹窗不发送")
        return (.ok, "0", skipped)
    }
    if !skipped.isEmpty {
        log("  · 本轮跳过 \(skipped.count) 个搜索无结果的群：\(skipped.joined(separator: "、"))；其余 \(expected) 个群继续")
    }

    // 数量校验
    if let cnt = dialogSelectedCount(dlg: d, dlgId: did, dataDir: dataDir, tag: "r\(ri + 1)") {
        log("  · 弹窗显示「已选择 \(cnt) 个聊天」（期望 \(expected)）")
        if cnt != expected {
            dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(280); cancelMultiSelect(cur)
            return (.failed, "已选数量不符（\(cnt)≠\(expected)），已取消本轮未发送", [])
        }
    } else {
        log("  · ⚠ 未能 OCR 到「已选择N个聊天」，按已勾选数量 \(expected) 继续")
    }

    if noSend {
        dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st); jsleep(240); cancelMultiSelect(cur)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000) - excludeMs)
        log(String(format: "  · 演练（--no-send）：已走到发送前一步，点取消未发送；本轮有效耗时 %.1fs（按 %.2fs/群 预算 %.1fs）", Double(ms) / 1000, st.avgPerGroupSec, st.avgPerGroupSec * Double(chunk.count)))
        return (.ok, "rehearsal", skipped)
    }

    // 发送；若弹窗没关再补点一次（纠错）
    _ = dialogClickSend(dlg: d, dlgId: did, dataDir: dataDir, tag: "r\(ri + 1)")
    var closed = false
    let tc2 = Date()
    while Date().timeIntervalSince(tc2) * 1000 < 2200 {
        if forwardDialogRect(pid: pid, mainId: win.id) == nil { closed = true; break }
        sleepMs(100)
    }
    if !closed {
        log("  · 弹窗仍在，再点一次发送（纠错）")
        _ = dialogClickSend(dlg: d, dlgId: did, dataDir: dataDir, tag: "r\(ri + 1)-retry")
        let tc3 = Date()
        while Date().timeIntervalSince(tc3) * 1000 < 2200 {
            if forwardDialogRect(pid: pid, mainId: win.id) == nil { closed = true; break }
            sleepMs(120)
        }
    }
    if !closed {
        dialogCancelButton(d, dlgId: did, pid: pid, mainId: win.id, st: st)
        return (.failed, "点发送后弹窗未关闭，本轮结果存疑未记入", [])
    }
    let activeMs = max(0, Int(Date().timeIntervalSince(t0) * 1000) - excludeMs)
    return (.ok, String(activeMs), skipped)
}

func cmdMulti(_ st: Settings, groupsPath: String, dataDir: String, dry: Bool, yes: Bool, reset: Bool, maxRounds: Int?, perRoundOverride: Int?, atTime: String?, noSend: Bool, onlyRaw: String? = nil, pickOverride: Int? = nil) {
    let groups = readGroups(groupsPath)
    if groups.isEmpty { err("群清单为空：\(groupsPath)"); exit(1) }
    if st.multiSourceChat.trimmingCharacters(in: .whitespaces).isEmpty { err("config.json 的 multi.sourceChat 未设置（素材群名称）"); exit(1) }
    let perRound = max(1, perRoundOverride ?? st.multiPerRound)
    ensureDataDir(dataDir)
    gStopFlagPath = dataDir + "/stop.flag"
    try? FileManager.default.removeItem(atPath: gStopFlagPath)
    let statePath = dataDir + "/multi-state.json"
    var done: [String] = []
    var skippedGroups: [String] = []   // 搜索确认无结果的群（不存在/已改名/不在群内），续传时不再重试
    if !reset, let d = FileManager.default.contents(atPath: statePath),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (o["source"] as? String) == st.multiSourceChat, let arr = o["done"] as? [String] {
        done = arr
        skippedGroups = o["skipped"] as? [String] ?? []
    }
    let doneSet = Set(done)
    let skippedSet = Set(skippedGroups)
    let basePick = max(1, min(29, pickOverride ?? st.multiPickCount))
    // --only：本次只对指定群做「自定义定向发送」——忽略历史已发进度直接发这些群
    var scopeGroups = groups
    var onlyMode = false
    if let rawOnly = onlyRaw, !rawOnly.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        onlyMode = true
        let tokens = rawOnly.components(separatedBy: CharacterSet(charactersIn: "\n,")).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let want = Set(tokens)
        let matched = groups.filter { want.contains($0) }
        let missing = tokens.filter { !groups.contains($0) }
        if !missing.isEmpty { err("⚠ --only 中以下群不在名单里，已忽略：\(missing.joined(separator: "、"))") }
        if matched.isEmpty { err("--only 没有匹配到名单里的任何群，请先确认群名在 groups.txt 中"); exit(1) }
        scopeGroups = matched
    }
    let pendingCount = onlyMode ? scopeGroups.count : scopeGroups.filter { !doneSet.contains($0) && !skippedSet.contains($0) }.count
    var remaining = onlyMode ? scopeGroups : scopeGroups.filter { !doneSet.contains($0) && !skippedSet.contains($0) }
    var rehearsalFallback = false
    if noSend && !onlyMode && remaining.isEmpty {
        // 名单已全部发完（或只剩搜索无结果的跳过群）时，演练仍应能执行：
        // 取名单最前面 perRound 个有效群完整走一遍「圈选→转发弹窗→取消」，不发送、不改进度。
        remaining = Array(scopeGroups.filter { !skippedSet.contains($0) }.prefix(perRound))
        rehearsalFallback = !remaining.isEmpty
        if remaining.isEmpty { rehearsalFallback = false }
    }
    let chunks: [[String]] = stride(from: 0, to: remaining.count, by: perRound).map { Array(remaining[$0..<min($0 + perRound, remaining.count)]) }
    let doneInList = scopeGroups.filter { doneSet.contains($0) }.count
    let skippedInList = scopeGroups.filter { skippedSet.contains($0) && !doneSet.contains($0) }.count
    let avgSec = max(0.2, st.avgPerGroupSec)
    let estMin = Double(remaining.count) * avgSec / 60.0
    let riskStatePath = dataDir + "/risk-state.json"
    var rk = loadRiskState(riskStatePath)
    if st.riskEnabled, rk.level == "degraded", rk.lastEventAt > 0,
       Date().timeIntervalSince1970 - rk.lastEventAt > st.riskRecoverAfterHours * 3600 {
        rk.level = "normal"; rk.lastSignal = ""; saveRiskState(riskStatePath, rk)
    }

    print("""
    ========== 多选转发计划 ==========
    素材群：\(st.multiSourceChat)（素材+文案先发进去，建议文案最后发；脚本自动找最底部气泡）
    群清单：\(groupsPath) 共 \(scopeGroups.count) 个群\(onlyMode ? "（--only 定向发送）" : "")；已完成 \(doneInList) 个，待发 \(pendingCount) 个\(skippedInList > 0 ? "，已跳过 \(skippedInList) 个（搜索无结果）" : "")\(rehearsalFallback ? "；名单已发完，本次演练取名单前 \(remaining.count) 个有效群（不发送、不改进度）" : "")
    打包：每轮圈选 \(basePick) 条消息 -> 逐条转发给 \(perRound) 个群 -> 共 \(chunks.count) 轮
    节奏：平均 \(String(format: "%.2f", avgSec)) 秒/群（待发群预计 \(String(format: "%.1f", estMin)) 分钟）；每步等待随机抖动 \(String(format: "%.2f", gJitMin))~\(String(format: "%.2f", gJitMax)) 倍，偶发停顿
    发送保护：\(st.riskEnabled ? "开" : "关")｜当前等级：\(riskLevelLabel(rk, enabled: st.riskEnabled))｜素材配额：\(st.riskImageQuotaPerHour > 0 ? "\(st.riskImageQuotaPerHour) 群/小时" : "不限")
    """)
    if dry {
        for (i, ch) in chunks.prefix(4).enumerated() { log("  轮 \(i + 1)：\(ch.joined(separator: " / "))") }
        if chunks.count > 4 { log("  … 其余 \(chunks.count - 4) 轮略") }
        log("--dry 预演结束，未执行任何界面操作。")
        return
    }
    if chunks.isEmpty { log("名单里的群已全部发完（要重来请加 --reset 或在菜单选 C 清空多选进度）。"); return }
    if st.riskEnabled && rk.level == "halt" {
        err("⛔ 发送保护已暂停（上次信号：\(rk.lastSignal)）。请先人工核对账号状态；确认无异常后执行 `wcbot risk -c config.json --reset`（菜单 F）解除。")
        exit(5)
    }
    if let at = atTime {
        if !waitUntilScheduled(at) { exit(0) }
    }
    guard axTrusted() else { err("缺少辅助功能权限，先执行 wcbot check 并按提示授权"); exit(2) }
    guard let c = makeContext(st, dataDir: dataDir, debug: true) else { exit(1) }
    saveClipboardOnce(); defer { restoreClipboard() }
    let pid = runningWeCom(st.bundleId)?.processIdentifier ?? 0

    // 预热 Vision OCR 模型（首次加载可能较慢，避免算进第一轮耗时）
    log("  · 预热 OCR 引擎…")
    let warmShot = "\(dataDir)/debug/_warm.png"
    if captureWindowPNG((resolveWin(st) ?? c.win).id, to: warmShot), let img = NSImage(contentsOfFile: warmShot), let cg = nsImageToCG(img) {
        _ = ocr(cg, region: st.headerRect)
    }

    var roundsDone = 0, sentGroups = 0
    var failedRound: Int? = nil
    var askedConfirm = false
    var aborted = false
    var pausedHuman = false
    var haltExit = false
    var totalWallMs = 0
    var totalActiveMs = 0

    for (ri, chunk) in chunks.enumerated() {
        if let mr = maxRounds, ri >= mr { break }
        if stopHeld() { log("检测到 Esc 按住，安全中止。"); aborted = true; break }

        // ---- 平台提示前置扫描 & 决定本轮是否降级为纯文案 ----
        var roundPickCount = basePick
        if st.riskEnabled && !noSend {
            let win0 = resolveWin(st) ?? c.win
            if let sig = scanRiskSignals(st, win: win0, dataDir: dataDir) {
                let rr = applyRiskSignal(st, &rk, kind: sig.kind, detail: sig.detail, dataDir: dataDir)
                if rr.halt { haltExit = true; break }
                if rr.pauseMs > 0 { pauseWithEsc(rr.pauseMs) }
                if stopHeld() { aborted = true; break }
            }
        }
        if st.riskEnabled {
            if rk.level == "degraded" {
                roundPickCount = 1
                log("  · 发送保护生效（仅文字）：本轮只圈选文案（1 条），不推素材/文件（要求文案在素材群最后发）")
            } else if st.riskImageQuotaPerHour > 0 {
                let used = rollingImageCount(rk)
                if used + chunk.count > st.riskImageQuotaPerHour {
                    roundPickCount = 1
                    log("  · 小时素材配额 \(st.riskImageQuotaPerHour) 已用 \(used)，本轮自动降级为只发文案")
                }
            }
        }

        let targetMs = Int(avgSec * 1000.0 * Double(chunk.count))
        log("===== 第 \(ri + 1)/\(chunks.count) 轮（\(chunk.count) 个群，预算 \(String(format: "%.1f", Double(targetMs) / 1000))s ≈ 平均 \(String(format: "%.2f", avgSec))s/群）=====")

        var ok = false
        var roundSkipped: [String] = []
        var note = ""
        var humanYields = 0          // 本轮因人工操作让路的次数（不计失败、不消耗重试次数）
        let maxHumanYields = 60      // 单轮最大让路次数（每次让路后都会等人工停手，约可覆盖 10~20 分钟人工占用）
        var pausedByHuman = false
        roundLoop: while true {
            if stopHeld() { aborted = true; break }
            if externalActivity(recentWithin: 0.9) {
                log("  · 检测到人工操作，等待空闲（最多 \(st.maxIdleWaitMs / 1000)s）…")
                if !waitUserIdle(maxMs: st.maxIdleWaitMs) {
                    humanYields += 1
                    if humanYields >= maxHumanYields { pausedByHuman = true; break }
                    continue
                }
            }
            let win = resolveWin(st) ?? c.win
            let cur = Ctx(st: st, win: win, dataDir: dataDir, debug: true)
            activateWeCom(st)
            let confirmNeeded = st.multiConfirmEach || (!askedConfirm && !yes)
            let res = executeMultiRound(st, cur: cur, pid: pid, chunk: chunk, ri: ri, dataDir: dataDir, confirmNeeded: confirmNeeded, noSend: noSend, pickCount: roundPickCount)
            switch res.status {
            case .ok:
                askedConfirm = true
                ok = true
                note = res.note
                roundSkipped = res.skipped
                break roundLoop
            case .humanYield:
                // 人工让路不算失败：不计入连续失败 / 风险保护，人工停手后自动重新执行本轮
                humanYields += 1
                note = res.note.isEmpty ? "人工正在操作" : res.note
                log("  · 让路（第 \(humanYields) 次）：\(note)（人工停手后自动继续本轮，不计失败）")
                if humanYields >= maxHumanYields { pausedByHuman = true; break roundLoop }
                jsleep(900)
                continue
            case .failed:
                note = res.note
                break roundLoop
            }
        }

        if !ok {
            if pausedByHuman {
                log("  · ⏸ 本机被人工持续占用（已让路 \(humanYields) 次），本轮未发送、不计失败；停手后重跑同一命令即可续传")
                pausedHuman = true
                break
            }
            if note == "__abort__" { log("已按操作人意思取消，未发送。"); return }
            if note == "__esc__" { log("检测到 Esc，已安全中止。"); aborted = true; break }
            err("  ✗ 第 \(ri + 1) 轮未完成：\(note)")
            if st.riskEnabled && !noSend {
                rk.consecutiveFailures += 1
                if rk.consecutiveFailures >= st.riskMaxConsecutiveFailures {
                    let rr = applyRiskSignal(st, &rk, kind: "round_failure", detail: "连续 \(rk.consecutiveFailures) 轮未完成（最近：\(note)），疑似平台提示或界面异常", dataDir: dataDir)
                    if rr.halt { haltExit = true }
                } else {
                    rk.lastEventAt = Date().timeIntervalSince1970
                    rk.lastSignal = "连续失败 \(rk.consecutiveFailures) 次：\(note)"
                    saveRiskState(riskStatePath, rk)
                }
            }
            failedRound = ri + 1
            break
        }
        if noSend {
            log("演练完成（--no-send：走到发送前一步已取消，未实际发送、未记进度）。")
            return
        }

        let sentChunk = chunk.filter { !roundSkipped.contains($0) }
        roundsDone += 1
        sentGroups += sentChunk.count
        done.append(contentsOf: sentChunk)
        if !roundSkipped.isEmpty {
            if noSend {
                log("  · 演练：本轮搜索确认无结果并跳过的群（未记入进度）：\(roundSkipped.joined(separator: "、"))")
            } else {
                let fresh = roundSkipped.filter { !skippedGroups.contains($0) }
                skippedGroups.append(contentsOf: fresh)
                log("  · 已把 \(roundSkipped.count) 个搜索无结果的群记入跳过名单（续传不再重试，可用 --only 单独重试）：\(roundSkipped.joined(separator: "、"))")
            }
        }
        if !noSend {
            let stObj: [String: Any] = ["source": st.multiSourceChat, "done": done, "skipped": skippedGroups, "updatedAt": isoNow()]
            if let dd = try? JSONSerialization.data(withJSONObject: stObj, options: [.prettyPrinted, .sortedKeys]) { try? dd.write(to: URL(fileURLWithPath: statePath)) }
        }
        if st.riskEnabled {
            rk.consecutiveFailures = 0
            if roundPickCount > 1 {
                let now = Date().timeIntervalSince1970
                rk.imageLog = rk.imageLog.filter { now - $0 < 3600 } + Array(repeating: now, count: sentChunk.count)
            }
            saveRiskState(riskStatePath, rk)
        }
        _ = captureWindowPNG((resolveWin(st) ?? c.win).id, to: "\(dataDir)/debug/multi-sent-r\(ri + 1).png")

        // ---- 平均速度控制器：本轮实际用时不足预算就补一段随机抖动停顿；超预算不追 ----
        let activeMs = Int(note) ?? targetMs
        let remainMs = targetMs - activeMs
        var padMs = 0
        if remainMs > 40 {
            let f = Double.random(in: 0.92...1.08)
            padMs = Int(Double(remainMs) * f)
            sleepMs(padMs)
        }
        totalActiveMs += activeMs
        totalWallMs += activeMs + padMs
        if sentChunk.isEmpty {
            log("  ✓ 第 \(ri + 1) 轮：\(chunk.count) 个群全部搜索无结果，未发送（已按跳过处理）")
        } else {
            log(String(format: "  ✓ 第 %d 轮已发出：%@（有效 %.1fs + 补拍 %.1fs / 预算 %.1fs）", ri + 1, sentChunk.joined(separator: ", "), Double(activeMs) / 1000, Double(padMs) / 1000, Double(targetMs) / 1000))
            if !roundSkipped.isEmpty { log("  · 本轮实际发出 \(sentChunk.count) 个群，跳过 \(roundSkipped.count) 个") }
        }
        if st.riskEnabled && !noSend {
            if let sig = scanRiskSignals(st, win: resolveWin(st) ?? c.win, dataDir: dataDir) {
                let rr = applyRiskSignal(st, &rk, kind: sig.kind, detail: sig.detail, dataDir: dataDir)
                if rr.halt { haltExit = true; break }
                if rr.pauseMs > 0 { pauseWithEsc(rr.pauseMs) }
                if stopHeld() { aborted = true; break }
            }
        }
    }

    let finishedSet = Set(done).union(skippedGroups)
    let remain = groups.count - finishedSet.filter { groups.contains($0) }.count
    let actualAvg = sentGroups > 0 ? Double(totalWallMs) / 1000.0 / Double(sentGroups) : 0
    let skipNote = skippedGroups.isEmpty ? "" : "；跳过 \(skippedGroups.filter { groups.contains($0) }.count) 个搜索无结果的群"
    log(String(format: "多选转发结束：完成 %d 轮 / 发出 %d 个群 / 剩余 %d 个群%@；本轮平均 %.2fs/群（设定 %.2fs/群），总耗时 %.1f 分钟%@",
               roundsDone, sentGroups, remain, skipNote, actualAvg, avgSec, Double(totalWallMs) / 60000.0,
               pausedHuman ? "；因人工持续占用暂停（未发送、不计失败），停手后重跑同一命令可续传" : (failedRound != nil ? "；第 \(failedRound!) 轮失败中止，重跑同一命令可续传" : (aborted ? "；已按 Esc 中止，可续跑" : ""))))
    if haltExit { exit(5) }
    if failedRound != nil { exit(4) }
}



// ============================== 版本 · 绑定解析 · 鉴权防护 ==============================
let KQ_VERSION = "1.4.0"
let KQ_DEFAULT_UPDATE_URL = "https://raw.githubusercontent.com/xianzhen2008-dotcom/kuaqunfa/main/update.json"
let KQ_FALLBACK_UPDATE_URL = "https://cdn.jsdelivr.net/gh/xianzhen2008-dotcom/kuaqunfa@main/update.json"

var gBoundIP = ""
var gUpdateInfo: [String: Any]? = nil

func verCmp(_ a: String, _ b: String) -> Int {
    let pa = a.split(separator: ".").map { Int($0) ?? 0 }
    let pb = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(pa.count, pb.count) {
        let x = i < pa.count ? pa[i] : 0
        let y = i < pb.count ? pb[i] : 0
        if x != y { return x < y ? -1 : 1 }
    }
    return 0
}

func cachedUpdateInfo(_ dataDir: String) -> [String: Any]? {
    guard let d = FileManager.default.contents(atPath: dataDir + "/update-info.json"),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return o
}

/// 拉取更新清单（JSON）：{version, notes, url, announcement:{id,text,level}}，与当前版本比较
func checkUpdateNow(_ st: Settings, dataDir: String) -> [String: Any] {
    var info: [String: Any] = ["available": false, "current": KQ_VERSION, "checkedAt": isoNow()]
    let configured = st.updateManifestUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    let primary = configured.isEmpty ? KQ_DEFAULT_UPDATE_URL : configured
    var urls = [primary]
    // 默认源（GitHub raw）在部分网络环境不可达时，自动回退到 jsDelivr CDN
    if primary == KQ_DEFAULT_UPDATE_URL { urls.append(KQ_FALLBACK_UPDATE_URL) }
    var data: Data? = nil
    var usedURL = primary
    for sUrl in urls {
        guard let url = URL(string: sUrl) else { continue }
        let sem = DispatchSemaphore(value: 0)
        var got: Data? = nil
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        URLSession.shared.dataTask(with: req) { d, _, _ in got = d; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 8)
        if let g = got, (try? JSONSerialization.jsonObject(with: g)) is [String: Any] { data = g; usedURL = sUrl; break }
    }
    guard let data = data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        info["error"] = "获取更新清单失败（稍后自动重试）"
        if let old = cachedUpdateInfo(dataDir) { return old }
        gUpdateInfo = info
        return info
    }
    info["source"] = usedURL
    let latest = (o["version"] as? String) ?? ""
    info["latest"] = latest
    info["notes"] = (o["notes"] as? String) ?? ""
    info["url"] = (o["url"] as? String) ?? ""
    info["minVersion"] = (o["minVersion"] as? String) ?? ""
    if let ann = o["announcement"] as? [String: Any] { info["announcement"] = ann }
    if !latest.isEmpty && verCmp(latest, KQ_VERSION) > 0 { info["available"] = true }
    gUpdateInfo = info
    if let dd = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
        try? dd.write(to: URL(fileURLWithPath: dataDir + "/update-info.json"))
    }
    return info
}

func ensureInstallId(_ dataDir: String) -> String {
    let p = dataDir + "/install-id"
    if let s = try? String(contentsOfFile: p, encoding: .utf8), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let id = UUID().uuidString.lowercased()
    try? FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
    try? id.write(toFile: p, atomically: true, encoding: .utf8)
    return id
}

/// 匿名统计：仅发送 安装ID（随机）/版本/事件名/时间/系统，绝不包含群名、消息、令牌、主机名
func sendStats(_ st: Settings, dataDir: String, event: String, extra: [String: Any] = [:]) {
    guard st.statsEnabled else { return }
    if ProcessInfo.processInfo.environment["WCBOT_NO_TELEMETRY"] != nil { return }
    let ep = st.statsEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    if ep.isEmpty { return }
    guard let url = URL(string: ep) else { return }
    var body: [String: Any] = ["install_id": ensureInstallId(dataDir), "version": KQ_VERSION, "event": event, "ts": Int(Date().timeIntervalSince1970), "os": "macos"]
    for (k, v) in extra { body[k] = v }
    guard let d = try? JSONSerialization.data(withJSONObject: body) else { return }
    DispatchQueue.global().async {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = d
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }
}


func isPrivateOrLocalIP(_ ip: String) -> Bool {
    if ip == "127.0.0.1" || ip.hasPrefix("127.") { return true }
    if ip.hasPrefix("10.") { return true }
    if ip.hasPrefix("192.168.") { return true }
    if ip.hasPrefix("169.254.") { return true }
    if ip.hasPrefix("172.") {
        let parts = ip.split(separator: ".")
        if parts.count >= 2, let b = Int(parts[1]), b >= 16 && b <= 31 { return true }
    }
    if ip.hasPrefix("100.") {   // Tailscale CGNAT 100.64.0.0/10
        let parts = ip.split(separator: ".")
        if parts.count >= 2, let b = Int(parts[1]), b >= 64 && b <= 127 { return true }
    }
    return false
}

/// bind=auto：优先 Tailscale 地址（100.64/10 的 utun），其次局域网私有 IP，最后仅本机回环
func localIPs() -> (tailscale: String?, lan: String?) {
    var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (nil, nil) }
    defer { freeifaddrs(ifaddr) }
    var ts: String? = nil
    var lan: String? = nil
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        let ifa = cur.pointee
        if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let name = String(cString: ifa.ifa_name)
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if (name.hasPrefix("utun") || name.hasPrefix("tun")) && ip.hasPrefix("100.") {
                    if ts == nil { ts = ip }
                } else if (name.hasPrefix("en") || name.hasPrefix("bridge")) && isPrivateOrLocalIP(ip) && !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                    if lan == nil { lan = ip }
                }
            }
        }
        p = cur.pointee.ifa_next
    }
    return (ts, lan)
}
func autoBindIP() -> String {
    let ips = localIPs()
    return ips.tailscale ?? ips.lan ?? "127.0.0.1"
}
func tailscaleIPAddress() -> String? { localIPs().tailscale }
func lanIPAddress() -> String? { localIPs().lan }

/// 远程访问信息：当前监听地址、局域网/Tailscale 可用地址、令牌、Tailscale 安装状态
func remoteObj(_ st: Settings) -> [String: Any] {
    let ips = localIPs()
    let port = st.daemonPort
    let bound = gBoundIP.isEmpty ? (resolveBind(st.daemonBind, allowAny: false) ?? "") : gBoundIP
    var urls: [String: String] = ["loopback": "http://127.0.0.1:\(port)/"]
    if !bound.isEmpty { urls["listening"] = "http://\(bound):\(port)/" }
    if let l = ips.lan { urls["lan"] = "http://\(l):\(port)/" }
    if let t = ips.tailscale { urls["tailscale"] = "http://\(t):\(port)/" }
    let cliPaths = ["/Applications/Tailscale.app", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    let tsInstalled = cliPaths.contains { FileManager.default.fileExists(atPath: $0) }
    return [
        "ok": true,
        "version": KQ_VERSION,
        "host": Host.current().localizedName ?? "",
        "bindSetting": st.daemonBind,
        "listening": bound,
        "port": port,
        "urls": urls,
        "tailscale": ["installed": tsInstalled, "ip": ips.tailscale ?? "", "connected": ips.tailscale != nil],
        "token": st.daemonToken,
    ]
}

/// 保存 daemon.bind（auto / 具体 IP），并异步让 LaunchAgent 重启生效
func writeDaemonBind(_ target: String) -> Bool {
    guard let data = FileManager.default.contents(atPath: gDaemonCfgPath),
          var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
    var dm = root["daemon"] as? [String: Any] ?? [:]
    dm["bind"] = target
    root["daemon"] = dm
    guard let d = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else { return false }
    return (try? d.write(to: URL(fileURLWithPath: gDaemonCfgPath))) != nil
}

/// 只允许回环/私有网段/Tailscale；0.0.0.0、公网地址需显式 --allow-any-bind
func resolveBind(_ raw: String, allowAny: Bool) -> String? {
    let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if v.isEmpty || v == "auto" { return autoBindIP() }
    if v == "0.0.0.0" || v == "::" || v == "*" { return allowAny ? v : nil }
    if isPrivateOrLocalIP(v) { return v }
    return allowAny ? v : nil
}

/// 恒定时间比较，避免令牌逐字节时序侧信道
func ctEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    if x.count != y.count { return false }
    var diff: UInt8 = 0
    for i in 0..<x.count { diff |= x[i] ^ y[i] }
    return diff == 0
}

func peerIP(_ cfd: Int32) -> String {
    var addr = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let r = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(cfd, $0, &len) } }
    if r != 0 { return "?" }
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    var a = addr.sin_addr
    inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count))
    return String(cString: buf)
}

// 登录失败限速：同一 IP 60 秒内 5 次错误令牌 → 封禁 120 秒
var gAuthFails: [String: (n: Int, since: Double, until: Double)] = [:]
func authBlocked(_ peer: String) -> Bool {
    guard let e = gAuthFails[peer] else { return false }
    return e.until > Date().timeIntervalSince1970
}
func authFail(_ peer: String) {
    let now = Date().timeIntervalSince1970
    var e = gAuthFails[peer] ?? (0, now, 0)
    if now - e.since > 60 { e = (0, now, 0) }
    e.n += 1
    if e.n >= 5 { e.until = now + 120; e.n = 0; e.since = now }
    gAuthFails[peer] = e
}
func authOk(_ peer: String) { gAuthFails.removeValue(forKey: peer) }

// ============================== 远程控制：发送机 daemon + 控制机 remote ==============================
let gSelfPath: String = URL(fileURLWithPath: CommandLine.arguments.first ?? "wcbot").standardizedFileURL.path
var gDaemonCfgPath = "config.json"
var gChildProc: Process? = nil
var gDaemonRunning = false
var gChildPid: Int32 = 0
var gStartedAt: Double = 0
var gLastExit: Int = 0
var gLastExitSet = false
var gTaskArgs: [String] = []
var gTaskLogPath = ""

func tailFile(_ path: String, _ n: Int) -> String {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
    let lines = s.components(separatedBy: .newlines).filter { !$0.isEmpty }
    return lines.suffix(max(1, n)).joined(separator: "\n")
}

func daemonStatusObj(_ st: Settings, groupsPath: String, dataDir: String) -> [String: Any] {
    let groups = readGroups(groupsPath)
    var doneSet = Set<String>()
    var skippedSet = Set<String>()
    if let d = FileManager.default.contents(atPath: dataDir + "/multi-state.json"),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (o["source"] as? String) == st.multiSourceChat, let arr = o["done"] as? [String] {
        doneSet = Set(arr)
        skippedSet = Set(o["skipped"] as? [String] ?? [])
    }
    let doneCount = groups.filter { doneSet.contains($0) }.count
    let skippedCount = groups.filter { skippedSet.contains($0) && !doneSet.contains($0) }.count
    let pendingCount = groups.filter { !doneSet.contains($0) && !skippedSet.contains($0) }.count
    let rk = loadRiskState(dataDir + "/risk-state.json")
    let logTail = gTaskLogPath.isEmpty ? "" : tailFile(gTaskLogPath, 8)
    var dm: [String: Any] = ["running": gDaemonRunning, "pid": Int(gChildPid), "startedAt": gStartedAt, "args": gTaskArgs, "lastLog": gTaskLogPath, "logTail": logTail]
    if gLastExitSet { dm["lastExit"] = gLastExit } else { dm["lastExit"] = NSNull() }
    return [
        "ok": true,
        "service": "kuaqunfa",
        "version": KQ_VERSION,
        "now": isoNow(),
        "host": Host.current().localizedName ?? "",
        "daemon": dm,
        "progress": ["total": groups.count, "done": doneCount, "skipped": skippedCount, "pending": pendingCount],
        "risk": ["enabled": st.riskEnabled, "level": rk.level, "lastSignal": rk.lastSignal, "consecutiveFailures": rk.consecutiveFailures, "imageLastHour": rollingImageCount(rk)],
        "update": gUpdateInfo ?? cachedUpdateInfo(dataDir) ?? ["available": false, "current": KQ_VERSION],
        "stats": ["enabled": st.statsEnabled, "configured": !st.statsEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty],
        "config": ["sourceChat": st.multiSourceChat, "perRound": st.multiPerRound, "avgPerGroupSec": st.avgPerGroupSec, "riskKeywords": st.riskKeywords.count, "pickCount": st.multiPickCount, "riskEnabled": st.riskEnabled],
    ]
}

func daemonStartTask(_ st: Settings, groupsPath: String, dataDir: String, body: [String: Any]) -> (Int, [String: Any]) {
    if gDaemonRunning { return (409, ["ok": false, "error": "已有任务在运行，先 /stop 或等它结束"]) }
    if st.riskEnabled, loadRiskState(dataDir + "/risk-state.json").level == "halt" {
        return (409, ["ok": false, "error": "发送保护已暂停：先人工核对账号，再 POST /risk_reset 解除"])
    }
    // 开始前先做环境预检：权限缺失或企微主窗口不可见时直接明确报错，
    // 避免「任务秒退/页面看起来没反应」——以前是把子进程拉起来后立刻 exit(1)，用户只看到没动静。
    let isDry = body["dry"] as? Bool == true
    if !isDry {
        let axOK = AXIsProcessTrusted()
        let screenOK = CGPreflightScreenCaptureAccess()
        if !axOK || !screenOK {
            var miss: [String] = []
            if !axOK { miss.append("设备控制和数据访问（辅助功能）") }
            if !screenOK { miss.append("录屏与系统录音（屏幕录制）") }
            return (409, ["ok": false, "error": "无法开始：发送机缺少「\(miss.joined(separator: "、"))」授权。请到 系统设置 → 隐私与安全性 中把 bin/wcbot（或运行它的终端）勾选/添加后重试；授权后如仍提示，请重启控制服务（launchctl kickstart -k gui/\(getuid())/com.wcbot.daemon）"])
        }
        let wecomVisible: Bool = {
            guard let app = runningWeCom(st.bundleId) else { return false }
            return wecomWindow(pid: app.processIdentifier) != nil
        }()
        if !wecomVisible {
            return (409, ["ok": false, "error": "无法开始：未找到企业微信主窗口。请确认企业微信已登录且主窗口没有最小化/隐藏，然后重试"])
        }
    }
    var args = ["multi", "-c", gDaemonCfgPath, "-g", groupsPath, "--data", dataDir]
    if let at = body["at"] as? String, !at.isEmpty { args += ["--at", at] }
    if let v = body["rounds"] as? NSNumber { args += ["--rounds", "\(v.intValue)"] }
    if let v = body["perRound"] as? NSNumber { args += ["--per-round", "\(v.intValue)"] }
    if body["yes"] as? Bool == true { args += ["--yes"] }
    if body["noSend"] as? Bool == true { args += ["--no-send"] }
    if body["dry"] as? Bool == true { args += ["--dry"] }
    if body["reset"] as? Bool == true { args += ["--reset"] }
    if let only = body["only"] as? [String] {
        let names = only.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !names.isEmpty { args += ["--only", names.joined(separator: "\n")] }
    }
    if let v = body["pickCount"] as? NSNumber { args += ["--pick-count", "\(v.intValue)"] }
    try? FileManager.default.createDirectory(atPath: dataDir + "/logs", withIntermediateDirectories: true)
    let logPath = dataDir + "/logs/task-\(Int(Date().timeIntervalSince1970)).log"
    FileManager.default.createFile(atPath: logPath, contents: nil)
    guard let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) else { return (500, ["ok": false, "error": "写日志文件失败"]) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: gSelfPath)
    p.arguments = args
    p.standardOutput = fh
    p.standardError = fh
    do { try p.run() } catch { return (500, ["ok": false, "error": "启动子进程失败：\(error.localizedDescription)"]) }
    gChildProc = p
    gDaemonRunning = true
    gChildPid = p.processIdentifier
    gStartedAt = Date().timeIntervalSince1970
    gTaskArgs = Array(args.dropFirst())
    gTaskLogPath = logPath
    let taskStatsSt = st
    let taskStartedAt = Date().timeIntervalSince1970
    var startExtra: [String: Any] = ["perRound": gTaskArgs.joined(separator: " ").contains("--dry") ? 0 : 0]
    startExtra["dry"] = body["dry"] as? Bool == true
    startExtra["noSend"] = body["noSend"] as? Bool == true
    startExtra["targeted"] = body["only"] != nil
    sendStats(st, dataDir: dataDir, event: "task_start", extra: startExtra)
    p.terminationHandler = { proc in
        gDaemonRunning = false
        gLastExit = Int(proc.terminationStatus)
        gLastExitSet = true
        try? fh.close()
        sendStats(taskStatsSt, dataDir: dataDir, event: "task_end", extra: ["exit": Int(proc.terminationStatus), "duration_sec": Int(Date().timeIntervalSince1970 - taskStartedAt)])
    }
    log("任务已启动 pid=\(gChildPid) args=\(args.dropFirst().joined(separator: " "))")
    return (200, ["ok": true, "started": true, "pid": Int(gChildPid), "log": logPath, "args": Array(args.dropFirst())])
}

func daemonResetRisk(_ dataDir: String) -> (Int, [String: Any]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: gSelfPath)
    p.arguments = ["risk", "-c", gDaemonCfgPath, "--data", dataDir, "--reset"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return (500, ["ok": false, "error": "启动失败"]) }
    p.waitUntilExit()
    return (200, ["ok": p.terminationStatus == 0, "exit": Int(p.terminationStatus)])
}

func sendAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        var sent = 0
        while sent < data.count {
            let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
            if n <= 0 { break }
            sent += n
        }
    }
}

func sendJSON(_ fd: Int32, _ code: Int, _ obj: [String: Any]) {
    let body = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    let reason = code == 200 ? "OK" : (code == 401 ? "Unauthorized" : (code == 404 ? "Not Found" : "Error"))
    let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
    sendAll(fd, Data(head.utf8))
    sendAll(fd, body)
}

func readHTTPRequest(_ cfd: Int32) -> (method: String, path: String, query: [String: String], headers: [String: String], body: Data)? {
    var tv = timeval(tv_sec: 4, tv_usec: 0)
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let sep = Data([13, 10, 13, 10])
    var buf = Data()
    var tmp = [UInt8](repeating: 0, count: 8192)
    var hr: Range<Data.Index>? = nil
    while hr == nil {
        let n = recv(cfd, &tmp, tmp.count, 0)
        if n <= 0 { return nil }
        buf.append(contentsOf: tmp[0..<n])
        if buf.count > 512_000 { return nil }
        hr = buf.range(of: sep)
    }
    guard let r = hr, let headStr = String(data: buf.subdata(in: 0..<r.lowerBound), encoding: .utf8) else { return nil }
    let lines = headStr.components(separatedBy: "\r\n")
    guard let first = lines.first else { return nil }
    let parts = first.split(separator: " ")
    guard parts.count >= 2 else { return nil }
    let method = String(parts[0])
    let rawTarget = String(parts[1])
    var path = rawTarget
    var query: [String: String] = [:]
    if let qi = rawTarget.firstIndex(of: "?") {
        path = String(rawTarget[..<qi])
        for kv in rawTarget[rawTarget.index(after: qi)...].split(separator: "&") {
            let kvp = kv.split(separator: "=", maxSplits: 1)
            if kvp.count == 2 { query[String(kvp[0])] = String(kvp[1]).removingPercentEncoding ?? String(kvp[1]) }
        }
    }
    var headers: [String: String] = [:]
    for l in lines.dropFirst() {
        if let c = l.firstIndex(of: ":") {
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
    }
    let cl = Int(headers["content-length"] ?? "0") ?? 0
    if cl < 0 || cl > 2_000_000 { return nil }
    while buf.count < r.upperBound + cl {
        let n = recv(cfd, &tmp, tmp.count, 0)
        if n <= 0 { break }
        buf.append(contentsOf: tmp[0..<n])
    }
    let body: Data
    if buf.count > r.upperBound { body = buf.subdata(in: r.upperBound..<min(buf.count, r.upperBound + cl)) } else { body = Data() }
    return (method, path, query, headers, body)
}

func sendRaw(_ fd: Int32, _ code: Int, _ type: String, _ body: Data) {
    let reason = code == 200 ? "OK" : (code == 401 ? "Unauthorized" : (code == 404 ? "Not Found" : (code == 409 ? "Conflict" : "Error")))
    let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
    sendAll(fd, Data(head.utf8))
    sendAll(fd, body)
}

func daemonWebDir() -> String {
    let binDir = (gSelfPath as NSString).deletingLastPathComponent
    return ((binDir as NSString).appendingPathComponent("../web") as NSString).standardizingPath
}

func configObj(_ st: Settings) -> [String: Any] {
    return [
        "sourceChat": st.multiSourceChat,
        "perRound": st.multiPerRound,
        "pickCount": st.multiPickCount,
        "avgPerGroupSec": st.avgPerGroupSec,
        "jitterMin": st.jitterMin,
        "jitterMax": st.jitterMax,
        "updateManifestUrl": st.updateManifestUrl,
        "updateCheckHours": st.updateCheckHours,
        "statsEnabled": st.statsEnabled,
        "statsEndpoint": st.statsEndpoint,
        "statsIntervalHours": st.statsIntervalHours,
        "currentVersion": KQ_VERSION,
        "risk": [
            "enabled": st.riskEnabled,
            "imageQuotaPerHour": st.riskImageQuotaPerHour,
            "maxConsecutiveFailures": st.riskMaxConsecutiveFailures,
            "signalPauseMs": st.riskSignalPauseMs,
            "recoverAfterHours": st.riskRecoverAfterHours,
            "keywords": st.riskKeywords,
        ],
    ]
}

func updateConfigFile(_ body: [String: Any]) -> Bool {
    guard let data = FileManager.default.contents(atPath: gDaemonCfgPath),
          var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
    var multi = root["multi"] as? [String: Any] ?? [:]
    var pace = root["pace"] as? [String: Any] ?? [:]
    var risk = root["risk"] as? [String: Any] ?? [:]
    if let v = body["sourceChat"] as? String { multi["sourceChat"] = v.trimmingCharacters(in: .whitespacesAndNewlines) }
    if let n = body["perRound"] as? NSNumber { multi["perRound"] = max(1, min(50, n.intValue)) }
    if let n = body["pickCount"] as? NSNumber { multi["pickCount"] = max(1, min(29, n.intValue)) }
    if let n = body["avgPerGroupSec"] as? NSNumber { pace["avgPerGroupSec"] = max(0.5, min(120, n.doubleValue)) }
    if let n = body["jitterMin"] as? NSNumber { pace["jitterMin"] = max(0.3, min(1.0, n.doubleValue)) }
    if let n = body["jitterMax"] as? NSNumber { pace["jitterMax"] = max(1.0, min(2.0, n.doubleValue)) }
    var up = root["update"] as? [String: Any] ?? [:]
    var stt = root["stats"] as? [String: Any] ?? [:]
    if let v = body["updateManifestUrl"] as? String { up["manifestUrl"] = v.trimmingCharacters(in: .whitespacesAndNewlines) }
    if let n = body["updateCheckHours"] as? NSNumber { up["checkHours"] = max(0.1, min(168, n.doubleValue)) }
    if let v = body["statsEnabled"] as? Bool { stt["enabled"] = v }
    if let v = body["statsEndpoint"] as? String { stt["endpoint"] = v.trimmingCharacters(in: .whitespacesAndNewlines) }
    if let n = body["statsIntervalHours"] as? NSNumber { stt["intervalHours"] = max(0.1, min(720, n.doubleValue)) }
    root["update"] = up; root["stats"] = stt
    if let r = body["risk"] as? [String: Any] {
        if let v = r["enabled"] as? Bool { risk["enabled"] = v }
        if let n = r["imageQuotaPerHour"] as? NSNumber { risk["imageQuotaPerHour"] = max(0, n.intValue) }
        if let n = r["maxConsecutiveFailures"] as? NSNumber { risk["maxConsecutiveFailures"] = max(1, min(10, n.intValue)) }
        if let n = r["signalPauseMs"] as? NSNumber { risk["signalPauseMs"] = max(0, min(3_600_000, n.intValue)) }
        if let n = r["recoverAfterHours"] as? NSNumber { risk["recoverAfterHours"] = max(0.1, min(168, n.doubleValue)) }
        if let a = r["keywords"] as? [String] {
            let cleaned = a.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !cleaned.isEmpty { risk["keywords"] = cleaned }
        }
    }
    root["multi"] = multi; root["pace"] = pace; root["risk"] = risk
    if let d = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
        return (try? d.write(to: URL(fileURLWithPath: gDaemonCfgPath))) != nil
    }
    return false
}

func previewObj(_ st: Settings, groupsPath: String, dataDir: String) -> [String: Any] {
    let groups = readGroups(groupsPath)
    var done: [String] = []
    var skipped: [String] = []
    if let d = FileManager.default.contents(atPath: dataDir + "/multi-state.json"),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (o["source"] as? String) == st.multiSourceChat, let arr = o["done"] as? [String] {
        done = arr
        skipped = o["skipped"] as? [String] ?? []
    }
    let ds = Set(done)
    let sk = Set(skipped)
    let pending = groups.filter { !ds.contains($0) && !sk.contains($0) }
    let per = max(1, st.multiPerRound)
    let rounds = (pending.count + per - 1) / per
    let rk = loadRiskState(dataDir + "/risk-state.json")
    let nextRound = Array(pending.prefix(per))
    return [
        "ok": true,
        "total": groups.count,
        "done": groups.filter { ds.contains($0) }.count,
        "skipped": groups.filter { sk.contains($0) && !ds.contains($0) }.count,
        "pending": pending.count,
        "perRound": per,
        "rounds": rounds,
        "estMinutes": Double(pending.count) * st.avgPerGroupSec / 60.0,
        "nextRound": nextRound,
        "sourceChat": st.multiSourceChat,
        "riskLevel": rk.level,
        "riskEnabled": st.riskEnabled,
        "avgPerGroupSec": st.avgPerGroupSec,
        "pickCount": st.multiPickCount,
    ]
}


func apiDocObj() -> [String: Any] {
    return [
        "service": "快群发 · 企业微信群发辅助工具",
        "version": KQ_VERSION,
        "auth": "除 GET /、/health、/api 外，所有接口需请求头 X-Token: <config.json daemon.token>",
        "security": "默认仅监听 Tailscale 或局域网私有 IP；0.0.0.0/公网地址被拒绝；失败 5 次封禁 120s；请求体上限 2MB；仅同一来源可读取页面接口（无 CORS 头）",
        "endpoints": [
            ["method":"GET","path":"/","auth":false,"desc":"Web 控制台页面"],
            ["method":"GET","path":"/health","auth":false,"desc":"存活探针：ok/service/version/now"],
            ["method":"GET","path":"/api","auth":false,"desc":"本接口文档"],
            ["method":"GET","path":"/status","auth":true,"desc":"任务运行状态、进度、保护状态、权限自检 perm{ax,screen,wecom}、最近日志"],
            ["method":"GET","path":"/log?n=50&task=task-123.log","auth":true,"desc":"最近或指定任务日志"],
            ["method":"GET","path":"/tasks","auth":true,"desc":"历史任务日志列表（最近 20 个）"],
            ["method":"GET","path":"/preview","auth":true,"desc":"发送计划：total/done/pending/perRound/rounds/estMinutes/nextRound/riskLevel"],
            ["method":"GET","path":"/config","auth":true,"desc":"配置：sourceChat/perRound/pickCount/avgPerGroupSec/jitter/risk"],
            ["method":"POST","path":"/config","auth":true,"desc":"保存配置（字段同上；只更新给出的字段）"],
            ["method":"GET","path":"/groups","auth":true,"desc":"群名单 {count,groups,text}"],
            ["method":"POST","path":"/groups","auth":true,"desc":"保存群名单 {\"text\":\"一行一个群名\",\"mode\":\"replace|append\"}，自动去重/忽略#注释"],
            ["method":"POST","path":"/start","auth":true,"desc":"发起任务：{at?:\"HH:MM\",dry?:bool,noSend?:bool,rounds?:int,perRound?:int,pickCount?:int,only?:[群名],yes?:bool,reset?:bool}"],
            ["method":"POST","path":"/stop","auth":true,"desc":"安全停止（当前步骤收尾，不发半截）"],
            ["method":"POST","path":"/risk_reset","auth":true,"desc":"人工确认无异常后，解除「已暂停待处理」"],
            ["method":"POST","path":"/reset_progress","auth":true,"desc":"清空发送进度（非运行中）"],
            ["method":"GET","path":"/remote","auth":true,"desc":"远程访问信息：bindSetting/listening/port/urls{loopback,lan,tailscale,listening}/tailscale{installed,ip,connected}/token"],
            ["method":"POST","path":"/remote/bind","auth":true,"desc":"切换访问范围 {\"mode\":\"auto|tailscale|lan|loopback\"}，写入 daemon.bind 并约 1 秒后自动重启生效；未检测到对应地址返回 409"],
            ["method":"GET","path":"/shot?name=multi-picked-r1.png","auth":true,"desc":"读取 data/debug 下的 png 截图"],
        ],
        "examples": [
            "curl -H 'X-Token: $TOKEN' http://HOST:18790/status",
            "curl -X POST -H 'X-Token: $TOKEN' -H 'Content-Type: application/json' -d '{\"yes\":true}' http://HOST:18790/start",
            "curl -X POST -H 'X-Token: $TOKEN' -H 'Content-Type: application/json' -d '{\"only\":[\"客户群A\",\"客户群B\"],\"pickCount\":1,\"yes\":true}' http://HOST:18790/start",
            "curl -X POST -H 'X-Token: $TOKEN' -H 'Content-Type: application/json' -d '{\"at\":\"22:30\",\"yes\":true}' http://HOST:18790/start",
        ],
    ]
}

func listTaskLogs(_ dataDir: String, limit: Int = 20) -> [[String: Any]] {
    let dir = dataDir + "/logs"
    guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
    var out: [(name: String, size: Int, mtime: Double)] = []
    for n in items where n.hasPrefix("task-") && n.hasSuffix(".log") {
        if let a = try? FileManager.default.attributesOfItem(atPath: dir + "/" + n) {
            let size = (a[.size] as? NSNumber)?.intValue ?? 0
            let mt = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            out.append((n, size, mt))
        }
    }
    out.sort { $0.mtime > $1.mtime }
    let cur = (gTaskLogPath as NSString).lastPathComponent
    return out.prefix(limit).map { ["name": $0.name, "size": $0.size, "mtime": Int($0.mtime), "current": $0.name == cur] }
}

func handleDaemonConn(_ cfd: Int32, st: Settings, groupsPath: String, dataDir: String, token: String, peer: String) {
    guard let req = readHTTPRequest(cfd) else { close(cfd); return }
    // 公开只读地址（不含任何数据）
    if req.method == "GET" && (req.path == "/" || req.path == "/index.html") {
        let web = daemonWebDir()
        if let d = FileManager.default.contents(atPath: web + "/index.html") {
            sendRaw(cfd, 200, "text/html; charset=utf-8", d)
        } else {
            sendRaw(cfd, 404, "text/plain; charset=utf-8", Data("未找到 web/index.html（应位于 \(web)）".utf8))
        }
        close(cfd)
        return
    }
    if req.method == "GET" && req.path == "/health" {
        sendJSON(cfd, 200, ["ok": true, "service": "kuaqunfa", "version": KQ_VERSION, "now": isoNow()])
        close(cfd); return
    }
    if req.method == "GET" && req.path == "/api" {
        sendJSON(cfd, 200, apiDocObj())
        close(cfd); return
    }
    if req.method == "GET" && req.path == "/favicon.ico" {
        sendRaw(cfd, 204, "image/x-icon", Data()); close(cfd); return
    }
    // 本机免密进入：仅当请求来自发送机本机（回环或与监听地址同 IP 的来源）才返回令牌
    if req.method == "POST" && req.path == "/local_login" {
        let local = (peer == "127.0.0.1" || peer == "::1" || (!gBoundIP.isEmpty && peer == gBoundIP) || peer.hasPrefix("127."))
        if local && !token.isEmpty {
            sendJSON(cfd, 200, ["ok": true, "token": token, "local": true, "host": Host.current().localizedName ?? ""])
        } else {
            sendJSON(cfd, 403, ["ok": false, "error": "本机免密仅限在发送机本机浏览器打开时使用；其他设备请输入访问令牌"])
        }
        close(cfd); return
    }
    // 鉴权：失败限速 + 恒定时间比较
    if authBlocked(peer) {
        sendJSON(cfd, 429, ["ok": false, "error": "尝试过于频繁，请 2 分钟后再试"])
        close(cfd); return
    }
    let provided = req.headers["x-token"] ?? req.query["token"] ?? ""
    if token.isEmpty || !ctEqual(provided, token) {
        authFail(peer)
        sendJSON(cfd, 401, ["ok": false, "error": "token 不正确（请求头 X-Token）"])
        close(cfd)
        return
    }
    authOk(peer)
    let rawCfg = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: gDaemonCfgPath)))) as? [String: Any] ?? [:]
    let stNow = Settings(json: rawCfg)
    let bodyObj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
    switch (req.method, req.path) {
    case ("GET", "/status"):
        var obj = daemonStatusObj(stNow, groupsPath: groupsPath, dataDir: dataDir)
        // 注意：这里必须用「不弹窗」的 CGPreflightScreenCaptureAccess 预检。
        // 以前这里真截一张图验证权限，进程没录屏权限时每次 /status 轮询都会触发一次系统授权弹窗（网页开着就一直弹）。
        var perm: [String: Any] = ["ax": AXIsProcessTrusted(), "screen": CGPreflightScreenCaptureAccess()]
        if let app = runningWeCom(stNow.bundleId), wecomWindow(pid: app.processIdentifier) != nil {
            perm["wecom"] = true
        } else {
            perm["wecom"] = false
        }
        obj["perm"] = perm
        sendJSON(cfd, 200, obj)
    case ("GET", "/log"):
        let n = Int(req.query["n"] ?? "40") ?? 40
        var path = gTaskLogPath
        if let task = req.query["task"], !task.isEmpty {
            let allowedName = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
            if task.contains("/") || task.contains("..") || task.unicodeScalars.contains(where: { !allowedName.contains($0) }) {
                sendJSON(cfd, 400, ["ok": false, "error": "task 文件名不合法"]); close(cfd); return
            }
            path = dataDir + "/logs/" + task
        }
        if path.isEmpty {
            if let first = listTaskLogs(dataDir, limit: 1).first, let nm = first["name"] as? String { path = dataDir + "/logs/" + nm }
        }
        sendJSON(cfd, 200, ["ok": true, "log": path.isEmpty ? "" : tailFile(path, n), "path": path])
    case ("GET", "/tasks"):
        sendJSON(cfd, 200, ["ok": true, "tasks": listTaskLogs(dataDir)])
    case ("POST", "/start"):
        let (code, obj) = daemonStartTask(stNow, groupsPath: groupsPath, dataDir: dataDir, body: bodyObj)
        sendJSON(cfd, code, obj)
    case ("POST", "/stop"):
        let flag = dataDir + "/stop.flag"
        try? "stop \(isoNow())".write(toFile: flag, atomically: true, encoding: .utf8)
        sendJSON(cfd, 200, ["ok": true, "running": gDaemonRunning, "note": gDaemonRunning ? "已发送停止请求：会在当前步骤安全收尾后退出（取消弹窗/退出多选/不发送半截）" : "当前没有运行中的任务"])
    case ("POST", "/update_check"):
        let info = checkUpdateNow(stNow, dataDir: dataDir)
        sendJSON(cfd, 200, ["ok": true, "update": info])
    case ("GET", "/update"):
        sendJSON(cfd, 200, ["ok": true, "update": gUpdateInfo ?? cachedUpdateInfo(dataDir) ?? ["available": false, "current": KQ_VERSION]])
    case ("POST", "/risk_reset"):
        let (code, obj) = daemonResetRisk(dataDir)
        sendJSON(cfd, code, obj)
    case ("GET", "/remote"):
        sendJSON(cfd, 200, remoteObj(stNow))
    case ("POST", "/remote/bind"):
        let mode = (bodyObj["mode"] as? String) ?? ""
        var target = ""
        switch mode {
        case "auto": target = "auto"
        case "loopback": target = "127.0.0.1"
        case "lan":
            guard let l = lanIPAddress() else { sendJSON(cfd, 409, ["ok": false, "error": "未检测到可用的局域网私有地址"]); close(cfd); return }
            target = l
        case "tailscale":
            guard let t = tailscaleIPAddress() else {
                sendJSON(cfd, 409, ["ok": false, "error": "未检测到 Tailscale 地址：请先在发送机的 Tailscale App 中登录并连接，再回来重试"])
                close(cfd); return
            }
            target = t
        default:
            sendJSON(cfd, 400, ["ok": false, "error": "mode 只能是 auto / lan / tailscale / loopback"])
            close(cfd); return
        }
        guard writeDaemonBind(target) else { sendJSON(cfd, 500, ["ok": false, "error": "写入配置失败"]); close(cfd); return }
        // 异步重启 LaunchAgent 让绑定生效（自重启约 1 秒后发生；若当前不是 LaunchAgent 启动的，可在终端执行 kqf restart）
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["kickstart", "-k", "gui/\(getuid())/com.wcbot.daemon"]
            try? p.run()
        }
        sendJSON(cfd, 200, ["ok": true, "bind": target, "restarting": true, "note": "已保存访问范围（\(target)），服务将在约 1 秒后自动重启生效"])
    case ("GET", "/config"):
        sendJSON(cfd, 200, ["ok": true, "config": configObj(stNow)])
    case ("POST", "/config"):
        if updateConfigFile(bodyObj) {
            let raw2 = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: gDaemonCfgPath)))) as? [String: Any] ?? [:]
            sendJSON(cfd, 200, ["ok": true, "config": configObj(Settings(json: raw2))])
        } else { sendJSON(cfd, 500, ["ok": false, "error": "写入配置失败"]) }
    case ("GET", "/groups"):
        let gs = readGroups(groupsPath)
        sendJSON(cfd, 200, ["ok": true, "count": gs.count, "groups": gs, "text": gs.joined(separator: "\n")])
    case ("POST", "/groups"):
        let text = (bodyObj["text"] as? String) ?? ""
        let appendMode = (bodyObj["mode"] as? String) == "append"
        var seen = Set<String>(); var out: [String] = []
        if appendMode, FileManager.default.fileExists(atPath: groupsPath), let cur = try? String(contentsOfFile: groupsPath, encoding: .utf8) {
            for line in cur.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty || t.hasPrefix("#") { continue }
                if seen.insert(t).inserted { out.append(t) }
            }
        }
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if seen.insert(t).inserted { out.append(t) }
        }
        try? FileManager.default.createDirectory(atPath: (groupsPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        do {
            try (out.joined(separator: "\n") + "\n").write(toFile: groupsPath, atomically: true, encoding: .utf8)
            sendJSON(cfd, 200, ["ok": true, "count": out.count, "groups": out])
        } catch { sendJSON(cfd, 500, ["ok": false, "error": "写入群名单失败：\(error.localizedDescription)"]) }
    case ("GET", "/preview"):
        sendJSON(cfd, 200, previewObj(stNow, groupsPath: groupsPath, dataDir: dataDir))
    case ("POST", "/reset_progress"):
        if gDaemonRunning { sendJSON(cfd, 409, ["ok": false, "error": "任务运行中，不能清空进度"]) }
        else {
            try? FileManager.default.removeItem(atPath: dataDir + "/multi-state.json")
            try? FileManager.default.removeItem(atPath: dataDir + "/stop.flag")
            sendJSON(cfd, 200, ["ok": true, "note": "已清空发送进度（名单与配置保留）"])
        }
    case ("GET", "/shot"):
        let name = req.query["name"] ?? ""
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        if !name.hasSuffix(".png") || name.contains("/") || name.contains("..") || name.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            sendJSON(cfd, 400, ["ok": false, "error": "文件名不合法"])
        } else if let d = FileManager.default.contents(atPath: dataDir + "/debug/" + name) {
            sendRaw(cfd, 200, "image/png", d)
        } else { sendJSON(cfd, 404, ["ok": false, "error": "截图不存在：\(name)"]) }
    default:
        sendJSON(cfd, 404, ["ok": false, "error": "未知接口。完整列表见 GET /api"])
    }
    close(cfd)
}

func serveDaemon(_ st: Settings, groupsPath: String, dataDir: String, port: Int, bind: String, token: String) {
    if token.isEmpty { err("config.json 的 daemon.token 为空：先运行 scripts/install.sh 生成，或手工在 config.json 的 daemon 里填 token"); exit(1) }
    if groupsPath.isEmpty { err("缺少 -g groups.txt"); exit(1) }
    ensureDataDir(dataDir)
    let sfd = socket(AF_INET, SOCK_STREAM, 0)
    if sfd < 0 { err("创建 socket 失败"); exit(1) }
    var yes: Int32 = 1
    setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port)).bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr(bind))
    let br = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if br != 0 { err("端口绑定失败：\(bind):\(port)（被占用或权限不足）"); exit(1) }
    if listen(sfd, 16) != 0 { err("listen 失败"); exit(1) }
    gBoundIP = bind
    log("控制服务已启动：http://\(bind):\(port)  配置文件：\(gDaemonCfgPath)  群清单：\(groupsPath)")
    // 后台：更新检查 + 匿名心跳（不阻塞请求；失败静默）
    let bgDataDir = dataDir
    let bgCfg = gDaemonCfgPath
    DispatchQueue.global().async {
        Thread.sleep(forTimeInterval: 2.5)
        var lastUpdate = Date.distantPast
        var lastBeat = Date.distantPast
        while true {
            let raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: bgCfg)))) as? [String: Any] ?? [:]
            let cur = Settings(json: raw)
            let hours = cur.updateCheckHours > 0 ? cur.updateCheckHours : 6
            if Date().timeIntervalSince(lastUpdate) >= hours * 3600 {
                _ = checkUpdateNow(cur, dataDir: bgDataDir)
                lastUpdate = Date()
            }
            if cur.statsEnabled && Date().timeIntervalSince(lastBeat) >= cur.statsIntervalHours * 3600 {
                sendStats(cur, dataDir: bgDataDir, event: "heartbeat")
                lastBeat = Date()
            }
            Thread.sleep(forTimeInterval: 60)
        }
    }
    log("安全：绑定 \(bind)（仅回环/私有网段/Tailscale 可达）｜Token 鉴权 + 失败限速（5 次/60s 封 120s）｜无 CORS｜请勿把端口映射到公网。")
    while true {
        var caddr = sockaddr_in()
        var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let cfd = withUnsafeMutablePointer(to: &caddr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(sfd, $0, &clen) } }
        if cfd < 0 { continue }
        handleDaemonConn(cfd, st: st, groupsPath: groupsPath, dataDir: dataDir, token: token, peer: peerIP(cfd))
    }
}

func cmdRemote() {
    let host = argValue(["-H", "--host"]) ?? "127.0.0.1:18790"
    var token = argValue(["-t", "--token"]) ?? ""
    if token.isEmpty, let d = FileManager.default.contents(atPath: cfgPath),
       let c = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       let dm = c["daemon"] as? [String: Any], let t = dm["token"] as? String { token = t }
    let pos = positional(removing: ["-H", "--host", "-t", "--token", "--at", "--rounds", "--per-round", "--n", "--only", "--pick", "--task", "-c", "--config", "--data"])
    let action = pos.first ?? "status"
    let path: String
    switch action {
    case "status": path = "status"
    case "log": path = "log"
    case "tasks": path = "tasks"
    case "start": path = "start"
    case "stop": path = "stop"
    case "risk-reset", "risk_reset": path = "risk_reset"
    default: err("未知动作：\(action)（可用：status | start | stop | log | tasks | risk-reset）"); exit(1)
    }
    var urlStr = "http://\(host)/\(path)"
    if path == "log" { urlStr += "?n=\(argValue(["--n"]) ?? "40")"; if let tk = argValue(["--task"]) { urlStr += "&task=\(tk)" } }
    guard let url = URL(string: urlStr) else { err("地址不合法：\(urlStr)"); exit(1) }
    var req = URLRequest(url: url)
    req.timeoutInterval = 40
    req.setValue(token, forHTTPHeaderField: "X-Token")
    if path == "start" {
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var b: [String: Any] = [:]
        if let at = argValue(["--at"]) { b["at"] = at }
        if let r = argValue(["--rounds"]).flatMap(Int.init) { b["rounds"] = r }
        if let p = argValue(["--per-round"]).flatMap(Int.init) { b["perRound"] = p }
        if hasFlag(["--yes"]) { b["yes"] = true }
        if hasFlag(["--dry"]) { b["dry"] = true }
        if hasFlag(["--no-send"]) { b["noSend"] = true }
        if hasFlag(["--reset"]) { b["reset"] = true }
        if let o = argValue(["--only"]) { b["only"] = o.components(separatedBy: CharacterSet(charactersIn: "\n,")).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
        if let p = argValue(["--pick"]).flatMap(Int.init) { b["pickCount"] = p }
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
    } else if path == "stop" || path == "risk_reset" {
        req.httpMethod = "POST"
    }
    let sem = DispatchSemaphore(value: 0)
    var respData: Data? = nil
    var netErr: String? = nil
    URLSession.shared.dataTask(with: req) { data, _, e in
        if let e = e { netErr = e.localizedDescription } else { respData = data }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 45)
    if let e = netErr { err("请求失败：\(e)（检查 --host/端口、发送机 daemon 是否在跑、token）"); exit(1) }
    guard let data = respData, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { err("响应无法解析"); exit(1) }
    if hasFlag(["--json"]) {
        if let s = String(data: data, encoding: .utf8) { print(s) }
        return
    }
    switch path {
    case "status":
        let dm = obj["daemon"] as? [String: Any] ?? [:]
        let pg = obj["progress"] as? [String: Any] ?? [:]
        let rk = obj["risk"] as? [String: Any] ?? [:]
        let cf = obj["config"] as? [String: Any] ?? [:]
        print("发送机：\(obj["host"] ?? "?")    时间：\(obj["now"] ?? "?")")
        print("任务：\(dm["running"] as? Bool == true ? "运行中 pid \(dm["pid"] ?? 0)" : "空闲")  上次退出码：\(dm["lastExit"] ?? "-")")
        print("进度：已发 \(pg["done"] ?? 0) / \(pg["total"] ?? 0)，剩余 \(pg["pending"] ?? 0) 个群")
        print("平台提示：等级 \(rk["level"] ?? "-")  近1h素材群数 \(rk["imageLastHour"] ?? 0)  最近信号：\((rk["lastSignal"] as? String)?.isEmpty == false ? rk["lastSignal"]! : "无")")
        print("配置：素材群「\(cf["sourceChat"] ?? "")」 每轮 \(cf["perRound"] ?? 0) 群  平均 \(cf["avgPerGroupSec"] ?? 0) 秒/群")
        if let tail = dm["logTail"] as? String, !tail.isEmpty {
            print("--- 最近日志 ---")
            print(tail)
        }
    case "log":
        print(obj["log"] as? String ?? "")
    case "tasks":
        if let arr = obj["tasks"] as? [[String: Any]] {
            for t in arr { print("\((t["current"] as? Bool == true ? "*" : " ") ) \(t["name"] ?? "")  \(t["size"] ?? 0) bytes") }
            if arr.isEmpty { print("（暂无历史任务）") }
        }
    case "start":
        if obj["ok"] as? Bool == true { print("✓ 已启动：pid \(obj["pid"] ?? 0)，日志 \(obj["log"] ?? "")") }
        else { print("✗ 未启动：\(obj["error"] ?? obj)") }
    case "stop":
        print("停止请求：\(obj["note"] ?? obj)")
    case "risk_reset":
        print(obj["ok"] as? Bool == true ? "✓ 平台提示状态已重置为正常" : "✗ 重置失败：\(obj)")
    default: break
    }
}

// ============================== 入口 ==============================
let cmd = rawArgs.first ?? ""
let cfgPath = argValue(["-c", "--config"]) ?? "config.json"
let dataDir = argValue(["--data"]) ?? "./data"

switch cmd {
case "check":
    cmdCheck(prompt: hasFlag(["--prompt"]))

case "shot":
    cmdShot()

case "probe":
    let st = Settings(json: FileManager.default.fileExists(atPath: cfgPath) ? loadJSON(cfgPath) : [:])
    let pos = positional(removing: ["-c", "--config", "--data"])
    guard let name = pos.first, !name.isEmpty else { err("用法：wcbot probe -c config.json \"群名\""); exit(1) }
    cmdProbe(st, name: name, dataDir: dataDir)

case "run":
    guard FileManager.default.fileExists(atPath: cfgPath) else { err("找不到配置文件 \(cfgPath)"); exit(1) }
    guard let gPath = argValue(["-g", "--groups"]) else { err("缺少 -g groups.txt"); exit(1) }
    guard let mPath = argValue(["-m", "--message"]) else { err("缺少 -m message.json"); exit(1) }
    let st = Settings(json: loadJSON(cfgPath))
    applyPace(st)
    var opts = RunOpts()
    opts.dry = hasFlag(["--dry"])
    opts.start = max(0, Int(argValue(["--start"]) ?? "0") ?? 0)
    opts.limit = argValue(["--limit"]).flatMap { Int($0) }
    let noVerify = hasFlag(["--no-verify"])
    opts.verify = !noVerify
    opts.force = hasFlag(["--force"])
    cmdRun(st, groupsPath: gPath, messagePath: mPath, dataDir: dataDir, opts: opts)

case "cbtest":
    let path = positional(removing: ["-c", "--config", "--data", "cbtest"]).first ?? ""
    let st = Settings(json: FileManager.default.fileExists(atPath: cfgPath) ? loadJSON(cfgPath) : [:])
    if let cg = loadCG(path) {
        let pxPerPt = max(1.0, Double(cg.width) / 1060.0)
        let winR = CGRect(x: 0, y: 0, width: 1060, height: 752)
        let cl = detectChatLeftNorm(path, winRect: winR)
        if let col = detectCheckboxColumnX(path, chatLeft: cl, pxPerPt: pxPerPt, yMin: 0.08, yMax: 0.76) {
            print(String(format: "colX=%.4f chatLeft=%.4f", col, cl))
        } else { print("colX=nil") }
    }
    for b in detectCheckboxes(path, cxNorm: st.multiCheckboxX) { print("box cy=\(b.cy) checked=\(b.checked)") }

case "bubbletest":
    let path = positional(removing: ["bubbletest", "-c", "--config", "--data"]).first ?? ""
    let st = Settings(json: FileManager.default.fileExists(atPath: cfgPath) ? loadJSON(cfgPath) : [:])
    if let img = NSImage(contentsOfFile: path), let cg = nsImageToCG(img) {
        let r = st.chatRect
        for it in ocr(cg, region: r) {
            let winCx = r[0] + it.cx * r[2]; let winCy = r[1] + it.cy * r[3]
            print(String(format: "cy=%.3f cx=%.3f conf=%.2f bubble=%@ time=%@ | %@", winCy, winCx, it.conf, isBubbleTextLine(cg, r, it) ? "Y" : "N", isTimeLikeText(it.text) ? "Y" : "N", it.text))
        }
    }

case "menutest":
    // 调试：menutest -c config.json 0.55 0.42 [--click]
    // 在企微主窗口归一化坐标 (nx, ny) 处右键，找独立弹出的菜单窗口并 OCR 找「多选」；加 --click 会点进去再退出（不发送）
    let st = Settings(json: FileManager.default.fileExists(atPath: cfgPath) ? loadJSON(cfgPath) : [:])
    let pos = positional(removing: ["menutest", "-c", "--config", "--data"])
    guard pos.count >= 2, let nx = Double(pos[0]), let ny = Double(pos[1]), let win = resolveWin(st) else { err("用法：wcbot menutest -c config.json <nx> <ny> [--click]"); exit(1) }
    let dataDir = argValue(["--data"]) ?? "data"
    ensureDataDir(dataDir)
    let app = runningWeCom(st.bundleId)
    if let a = app { a.activate(options: []) }
    sleepMs(350)
    let pt = screenPoint([nx, ny], win.rect)
    let beforeIds = Set(wecomWindowsAll(pid: win.pid).map { $0.id })
    click(pt, button: .right, right: true)
    sleepMs(300)
    for w in wecomWindowsAll(pid: win.pid) where w.id != win.id && !beforeIds.contains(w.id) {
        print(String(format: "新弹出窗口 id=%d rect=(%.0f,%.0f,%.0f,%.0f)", w.id, w.rect.minX, w.rect.minY, w.rect.width, w.rect.height))
    }
    if let hit = findPopupMenuItem(pid: win.pid, mainWin: win, beforeIds: beforeIds, text: "多选", dataDir: dataDir, tag: "menutest") {
        print(String(format: "命中「多选」：菜单窗口 %dx%d @(%.0f,%.0f)，菜单内归一化坐标 (%.3f, %.3f)，屏幕坐标 (%.0f, %.0f)",
                     Int(hit.win.rect.width), Int(hit.win.rect.height), hit.win.rect.minX, hit.win.rect.minY, hit.item.cx, hit.item.cy,
                     hit.win.rect.minX + hit.item.cx * hit.win.rect.width, hit.win.rect.minY + hit.item.cy * hit.win.rect.height))
        if hasFlag(["--click"]) {
            click(screenPoint([hit.item.cx, hit.item.cy], hit.win.rect))
            sleepMs(450)
            let shot = "\(dataDir)/debug/menutest-after.png"
            _ = captureWindowPNG(win.id, to: shot)
            print("已点击多选，截图：\(shot)")
            var bs = detectCheckboxes(shot, cxNorm: st.multiCheckboxX)
            for b in bs { print(String(format: "  box cy=%.3f checked=%@", b.cy, b.checked ? "Y" : "N")) }
            if let fw = findTextInWindow(win, text: "逐条转发", dataDir: dataDir, tag: "menutest-fw", region: [0.40, 0.82, 0.50, 0.16]) {
                print(String(format: "工具条「逐条转发」定位：@(%.3f, %.3f)", fw.cx, fw.cy))
            } else {
                print("工具条未找到「逐条转发」")
            }
            // 点一下已勾选框 → 取消勾选，验证「未勾选框」样式也能被识别
            if let b0 = bs.first(where: { $0.checked }) {
                click(screenPoint([st.multiCheckboxX, b0.cy], win.rect))
                sleepMs(350)
                let shot2 = "\(dataDir)/debug/menutest-unchecked.png"
                _ = captureWindowPNG(win.id, to: shot2)
                bs = detectCheckboxes(shot2, cxNorm: st.multiCheckboxX)
                print("取消勾选后识别到 \(bs.count) 个勾选框：")
                for b in bs { print(String(format: "  box cy=%.3f checked=%@", b.cy, b.checked ? "Y" : "N")) }
            }
            let c = Ctx(st: st, win: win, dataDir: dataDir, debug: true)
            cancelMultiSelect(c)
            sleepMs(250)
            _ = captureWindowPNG(win.id, to: "\(dataDir)/debug/menutest-exit.png")
            print("已退出多选（截图 \(dataDir)/debug/menutest-exit.png）")
        } else {
            key(KEY_ESC)
        }
    } else {
        print("未找到「多选」菜单项（或右键处无菜单）")
        key(KEY_ESC)
    }

case "daemon":
    guard let gPath = argValue(["-g", "--groups"]) else { err("缺少 -g groups.txt"); exit(1) }
    gDaemonCfgPath = cfgPath
    let st = Settings(json: loadJSON(cfgPath))
    let rawBind = argValue(["--bind"]) ?? st.daemonBind
    guard let effBind = resolveBind(rawBind, allowAny: hasFlag(["--allow-any-bind"])) else {
        err("拒绝启动：bind=\(rawBind) 属于全部网卡(0.0.0.0)或公网地址，可能暴露在公网。")
        err("请改用 config.json 的 daemon.bind 填 auto（自动选择 Tailscale 或局域网私有 IP），或绑定具体内网 IP；确有需要才加 --allow-any-bind")
        exit(1)
    }
    serveDaemon(st, groupsPath: gPath, dataDir: dataDir,
                port: argValue(["--port"]).flatMap { Int($0) } ?? st.daemonPort,
                bind: effBind,
                token: st.daemonToken)

case "remote":
    cmdRemote()

case "risk":
    let st = Settings(json: FileManager.default.fileExists(atPath: cfgPath) ? loadJSON(cfgPath) : [:])
    cmdRisk(st, dataDir: dataDir, reset: hasFlag(["--reset"]))

case "multi":
    guard FileManager.default.fileExists(atPath: cfgPath) else { err("找不到配置文件 \(cfgPath)"); exit(1) }
    guard let gPath = argValue(["-g", "--groups"]) else { err("缺少 -g groups.txt"); exit(1) }
    let st = Settings(json: loadJSON(cfgPath))
    applyPace(st)
    cmdMulti(st, groupsPath: gPath, dataDir: dataDir,
             dry: hasFlag(["--dry"]), yes: hasFlag(["--yes"]), reset: hasFlag(["--reset"]),
             maxRounds: argValue(["--rounds"]).flatMap { Int($0) },
             perRoundOverride: argValue(["--per-round"]).flatMap { Int($0) },
             atTime: argValue(["--at"]),
             noSend: hasFlag(["--no-send"]),
             onlyRaw: argValue(["--only"]),
             pickOverride: argValue(["--pick-count"]).flatMap { Int($0) })

default:
    print("""
    wcbot — 企业微信批量转发（模拟人工操作）

      wcbot check                                检查权限、定位企微窗口
      wcbot shot [out.png]                       截当前企微窗口（核对布局锚点）
      wcbot probe -c config.json "群名"          只验证「搜索→打开→OCR 核对标题」，不发消息
      wcbot run -c config.json -g groups.txt -m message.json [--start N] [--limit N] [--no-verify] [--dry]
      wcbot multi -c config.json -g groups.txt [--at HH:MM] [--rounds N] [--per-round 9] [--yes] [--reset] [--dry] [--no-send]
      wcbot risk -c config.json [--reset]            查看/重置发送保护状态
      wcbot daemon -c config.json -g groups.txt [--data data] [--port 18790] [--bind 0.0.0.0]
                                                     发送机常驻控制服务（HTTP+Token，配 LaunchAgent 24h）
      wcbot remote -H 192.168.x.x:18790 -t TOKEN status|start [--at HH:MM] [--rounds N] [--per-round 9] [--yes] [--no-send] [--dry]|stop|log [--n 30]|risk-reset [--json]
    """)
}
