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
    var multiCheckboxX = 0.447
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
    var updateManifestUrl = ""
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
        if let v = up["manifestUrl"] as? String { updateManifestUrl = v }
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

/// 真实送达校验（文字）：在会话消息区 OCR，必须找到刚发出的文案才算成功
func verifyTextInChat(_ c: Ctx, expected: String, shotPath: String) -> (ok: Bool, note: String) {
    let want = normalizeAll(expected)
    if want.isEmpty { return (true, "纯符号文案不做文字校验") }
    guard captureWindowPNG(c.win.id, to: shotPath), let img = NSImage(contentsOfFile: shotPath), let cg = nsImageToCG(img) else {
        return (false, "截屏失败，无法校验")
    }
    let items = ocr(cg, region: c.st.chatRect)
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
            if d > 28 { changed += 1 }
        }
    }
    return total > 0 ? Double(changed) / Double(total) : 0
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
func openChat(_ c: Ctx, name: String, debugTag: String? = nil, verify: Bool) -> (ok: Bool, reason: String) {
    // 1) 点搜索框
    clickAt(c, c.st.searchBox)
    jsleep(180)
    // 2) 全选旧内容，粘贴群名
    key(KEY_A, flags: .maskCommand)
    if !copyText(name) { return (false, "写剪贴板失败") }
    key(KEY_V, flags: .maskCommand)
    jsleep(c.st.searchWaitMs)
    // 3) 点第一条搜索结果
    clickAt(c, c.st.firstResult)
    jsleep(c.st.openWaitMs)
    // 4) 截图 OCR 校验标题
    guard verify else { return (true, "未校验") }
    let shotPath = c.dataDir + "/debug/\(debugTag ?? "last")-open.png"
    if captureWindowPNG(c.win.id, to: shotPath), let img = NSImage(contentsOfFile: shotPath), let cg = nsImageToCG(img) {
        let items = ocr(cg, region: c.st.headerRect)
        let (ok, score, got) = titleMatches(expected: name, items: items, minScore: c.st.minScore)
        if ok { return (true, "标题命中「\(got)」") }
        return (false, "标题未命中目标群（OCR 识别到：\(got.isEmpty ? "无文字" : got)，score=\(String(format: "%.2f", score))）")
    }
    return (false, "截屏失败，无法校验标题")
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
    clickAt(c, c.st.inputBox)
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
    let items = ocr(cg, region: c.st.headerRect)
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
    guard captureWindowPNG(win.id, to: shot) else { return nil }
    let raw = ocrImageFile(shot, region: region)
    let items: [OCRItem]
    if let rg = region {
        items = raw.map { OCRItem(text: $0.text, x: rg[0] + $0.x * rg[2], y: rg[1] + $0.y * rg[3], w: $0.w * rg[2], h: $0.h * rg[3], conf: $0.conf) }
    } else { items = raw }
    let w = normalizeAll(wanted)
    for it in items where normalizeAll(it.text) == w { return it }
    for it in items where normalizeAll(it.text).contains(w) && w.count >= 2 { return it }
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

/// 弹窗里搜索并勾选一个群
func dialogSelectGroup(_ name: String, dlg: CGRect, dlgId: Int?, st: Settings, tag: String, dataDir: String) -> (ok: Bool, note: String) {
    let leftRegion = [0.0, 0.12, 0.5, 0.86]
    var lastReason = ""
    for attempt in 0..<2 {
        clickInRect(dlg, 0.248, 0.070)
        jsleep(55)
        key(KEY_A, flags: .maskCommand)
        _ = copyText(name)
        key(KEY_V, flags: .maskCommand)
        jsleep(attempt == 0 ? st.multiDialogSearchWaitMs : st.multiDialogSearchWaitMs + 320)
        let shot = "\(dataDir)/debug/multi-dlg-\(tag).png"
        guard captureDialogPNG(id: dlgId, rect: dlg, to: shot) else { return (false, "弹窗截屏失败") }
        let items = ocrImageFile(shot, region: leftRegion)
        let want = normalizeAll(name)
        var best: (score: Double, cy: Double, text: String)? = nil
        for raw in items {
            let cy = 0.12 + raw.cy * 0.86
            let cx = raw.cx * 0.5
            if cy < 0.15 || cy > 0.86 || cx > 0.5 { continue }
            let got = normalizeAll(raw.text)
            if got.count < 2 { continue }
            let l = lcsLen(got, want)
            let denom = Double(max(1, min(got.count, want.count)))
            var score = Double(l) / denom
            if got == want { score = 1.0 }
            if score > 0.72 && (best == nil || score > best!.score) { best = (score, cy, raw.text) }
        }
        if let m = best {
            clickInRect(dlg, 0.047, m.cy)
            jsleep(70)
            return (true, String(format: "命中「%@」%.2f", m.text, m.score))
        }
        lastReason = "弹窗结果里没找到匹配行（搜：\(name)）"
        jsleep(180) // 失误修正：清空重搜一次
    }
    return (false, lastReason + "，已重搜 1 次仍无匹配")
}

/// 读弹窗右上角「已选择N个聊天」（只 OCR 右上小块）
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

func dialogCancelButton(_ dlg: CGRect, dlgId: Int? = nil) {
    let tmp = NSTemporaryDirectory() + "wcbot-dlg-\(UUID().uuidString).png"
    let region = [0.5, 0.70, 0.5, 0.30]
    if captureDialogPNG(id: dlgId, rect: dlg, to: tmp) {
        for raw in ocrImageFile(tmp, region: region) {
            let cx = 0.5 + raw.cx * 0.5
            let cy = 0.70 + raw.cy * 0.30
            if normalizeAll(raw.text) == "取消" {
                clickInRect(dlg, cx, cy)
                try? FileManager.default.removeItem(atPath: tmp)
                return
            }
        }
    }
    try? FileManager.default.removeItem(atPath: tmp)
    clickInRect(dlg, 0.619, 0.936)
}

/// 退出多选模式（点左下角浮动工具条的 X）
func cancelMultiSelect(_ c: Ctx) {
    click(screenPoint([0.8046, 0.899], c.win.rect))
    jsleep(300)
    key(KEY_ESC)
    jsleep(200)
}

struct CheckBox { let cy: Double; let checked: Bool }

/// 在窗口截图里按像素特征检测多选勾选框：蓝色实心方块=已勾；细灰边框上下成对=未勾
func detectCheckboxes(_ path: String, cxNorm: Double) -> [CheckBox] {
    guard let cg = loadCG(path) else { return [] }
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return [] }
    func px(_ x: Int, _ yTop: Int) -> (Int, Int, Int) {
        // CGBitmapContext 缓冲区第 0 行就是图像顶行，直接用 yTop 索引
        let i = (yTop * W + x) * 4
        return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2]))
    }
    let cx = Int(Double(W) * cxNorm)
    let band = max(6, Int(Double(W) * 0.0115))
    let step = max(1, W / 1060)
    let y0 = Int(Double(H) * 0.10), y1 = Int(Double(H) * 0.82)
    var blueRows: [Int] = [], edgeRows: [Int] = []
    let refOff = band + max(8, step * 6)
    let samplesPerRow = max(1, (2 * band) / step + 1)
    let edgeReq = max(6, samplesPerRow / 2)
    for y in y0..<y1 {
        // 该行左右两侧的页面底色参考（亮/暗主题均适用）
        let (r1, g1, b1) = px(max(0, cx - refOff), y)
        let (r2, g2, b2) = px(min(W - 1, cx + refOff), y)
        let br = (r1 + r2) / 2, bgc = (g1 + g2) / 2, bbc = (b1 + b2) / 2
        var blue = 0, edge = 0
        var x = cx - band
        while x <= cx + band {
            let (r, g, b) = px(x, y)
            let dist = abs(r - br) + abs(g - bgc) + abs(b - bbc)
            if b >= 140 && b - r > 35 && dist > 30 { blue += 1 }   // 蓝色实心方块=已勾（亮/暗主题蓝都覆盖）
            if dist > 34 { edge += 1 }                              // 与页面底色不同的边缘像素=未勾选框边框
            x += step
        }
        if blue >= 6 { blueRows.append(y) }
        if edge >= edgeReq { edgeRows.append(y) }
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
    let minH = max(8, Int(Double(H) * 0.010)), maxH = max(16, Int(Double(H) * 0.034))
    for (a, b) in runs(blueRows) where (b - a + 1) >= minH && (b - a + 1) <= maxH {
        boxes.append(CheckBox(cy: Double(a + b) / 2.0 / Double(H), checked: true))
    }
    let thin = runs(edgeRows).filter { ($0.1 - $0.0 + 1) <= max(2, step) } // 真实未勾选框的上下边框很薄（2x 下 2px），过滤「选择到这里」等较粗 UI 边缘
    let minGap = Double(H) * 0.013, maxGap = Double(H) * 0.028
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
    let items = ocr(cg, region: c.st.headerRect)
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

/// 判断一行 OCR 文字是否落在「纯色文字气泡」上（真文案），而不是图片/文件卡片里嵌的字：
/// 取文字行四周的环形带像素，主色桶占比 ≥62% 且主色不是纯白页面背景。
func isBubbleTextLine(_ cg: CGImage, _ chatRect: [Double], _ it: OCRItem) -> Bool {
    let W = cg.width, H = cg.height
    guard let buf = rgbaBuffer(cg, w: W, h: H) else { return false }
    let rx = chatRect[0], ry = chatRect[1], rw = chatRect[2], rh = chatRect[3]
    let ax0 = Int((rx + it.x * rw) * Double(W))
    let ax1 = Int((rx + (it.x + it.w) * rw) * Double(W))
    let ay0 = Int((ry + it.y * rh) * Double(H))
    let ay1 = Int((ry + (it.y + it.h) * rh) * Double(H))
    if ax1 - ax0 < 4 || ay1 - ay0 < 4 { return false }
    // 统计聊天区左侧留白带（0.012~0.06 宽）的众数颜色作为页面底色：亮色主题=白/浅灰，暗色主题=深灰黑
    // 用众数而非固定点，避免个别水印/左侧消息卡片干扰
    var bgHist: [Int: Int] = [:]
    for fy in stride(from: 0.06, through: 0.80, by: 0.02) {
        for fx in [0.012, 0.028, 0.045, 0.060] {
            let sx = Int((rx + fx * rw) * Double(W)), sy = Int((ry + fy * rh) * Double(H))
            if sx >= 0 && sx < W && sy >= 0 && sy < H {
                let i = (sy * W + sx) * 4
                let k = ((Int(buf[i]) >> 4) << 8) | ((Int(buf[i + 1]) >> 4) << 4) | (Int(buf[i + 2]) >> 4)
                bgHist[k, default: 0] += 1
            }
        }
    }
    guard let bgEntry = bgHist.max(by: { $0.value < $1.value }) else { return false }
    let bgKey = bgEntry.key
    let medR = ((bgKey >> 8) & 0xF) * 16 + 8, medG = ((bgKey >> 4) & 0xF) * 16 + 8, medB = (bgKey & 0xF) * 16 + 8
    let pad = max(6, Int(Double(ay1 - ay0) * 0.6))
    let outx = max(10, Int(Double(ax1 - ax0) * 0.15))
    let stepX = max(1, (ax1 - ax0) / 60)
    var buckets: [Int: Int] = [:]
    var total = 0
    for y in max(0, ay0 - pad)..<min(H, ay1 + pad) {
        let inTextBand = y >= ay0 && y < ay1
        if inTextBand {
            var x = max(0, ax0 - outx)
            while x < ax0 { let i = (y * W + x) * 4; let k = ((Int(buf[i]) >> 4) << 8) | ((Int(buf[i + 1]) >> 4) << 4) | (Int(buf[i + 2]) >> 4); buckets[k, default: 0] += 1; total += 1; x += stepX }
            x = min(W - 1, ax1)
            while x < min(W, ax1 + outx) { let i = (y * W + x) * 4; let k = ((Int(buf[i]) >> 4) << 8) | ((Int(buf[i + 1]) >> 4) << 4) | (Int(buf[i + 2]) >> 4); buckets[k, default: 0] += 1; total += 1; x += stepX }
        } else {
            var x = max(0, ax0)
            while x < min(W, ax1) { let i = (y * W + x) * 4; let k = ((Int(buf[i]) >> 4) << 8) | ((Int(buf[i + 1]) >> 4) << 4) | (Int(buf[i + 2]) >> 4); buckets[k, default: 0] += 1; total += 1; x += stepX }
        }
    }
    guard total > 0 else { return false }
    var bestN = 0, bestKey = 0
    for (k, n) in buckets where n > bestN { bestN = n; bestKey = k }
    let ratio = Double(bestN) / Double(total)
    guard ratio >= 0.55 else { return false }
    let rr = ((bestKey >> 8) & 0xF) * 16 + 8
    let gg = ((bestKey >> 4) & 0xF) * 16 + 8
    let bb = (bestKey & 0xF) * 16 + 8
    // 与页面底色明显不同才算气泡：亮色主题=蓝底 vs 白底；暗色主题=深蓝/深灰气泡 vs 深色页面
    let dist = abs(rr - medR) + abs(gg - medG) + abs(bb - medB)
    return dist > 20
}

/// 圈选素材包：右键最底部气泡 -> 多选 -> 自动勾选到 pickCount 条
func selectMessagePackage(_ c: Ctx, tag: String, pickCount: Int) -> (ok: Bool, note: String) {
    let st = c.st
    if externalActivity(recentWithin: 0.9) { return (false, "人工正在操作，让路") }
    let r = st.chatRect
    let before = "\(c.dataDir)/debug/\(tag)-source.png"
    guard captureWindowPNG(c.win.id, to: before), let img = NSImage(contentsOfFile: before), let cg = nsImageToCG(img) else {
        return (false, "素材群截屏失败")
    }
    let items = ocr(cg, region: r)
    // 优先找「纯色文字气泡」（真正文消息），跳过图片/文件里嵌的促销字、时间戳、系统白底
    var bubblePick: (OCRItem, Double)? = nil
    var loosePick: (OCRItem, Double)? = nil
    for it in items {
        let winCx = r[0] + it.cx * r[2]
        let winCy = r[1] + it.cy * r[3]
        let n = normalizeAll(it.text)
        // 不限发送人：本人（右侧蓝/浅灰气泡）与第三人（左侧灰气泡/卡片）都算候选；只排除页面纯文本（水印/时间/昵称）
        guard winCx > 0.44 && winCx < 0.90 && winCy > 0.10 && winCy < 0.84 && n.count >= 2 && it.conf >= 0.20 else { continue }
        if isTimeLikeText(it.text) { continue }
        if isBubbleTextLine(cg, r, it) {
            if bubblePick == nil || winCy > bubblePick!.1 { bubblePick = (it, winCy) }
        } else if n.count >= 3 && winCy > 0.15 && it.conf >= 0.45 {
            if loosePick == nil || winCy > loosePick!.1 { loosePick = (it, winCy) }
        }
    }
    guard let chosen = bubblePick ?? loosePick else {
        return (false, "素材群里没找到最新的气泡文字（确认素材已发进该群）")
    }
    let a = chosen.0
    let anchorY = chosen.1
    let anchorKind = bubblePick != nil ? "文字气泡(纯色底,不限发送人)" : "兜底(最底部文字,非纯色底)"
    if bubblePick == nil { log("  · ⚠ 未识别到纯色文字气泡，使用兜底定位（可能落在图片文字上）") }
    let anchorPt = [r[0] + a.cx * r[2], r[1] + a.cy * r[3]]
    log(String(format: "  · 定位%@：%@ @(%.2f, %.2f)", anchorKind, a.text, anchorPt[0], anchorPt[1]))

    var mi: OCRItem? = nil
    for attempt in 0..<3 {
        if externalActivity(recentWithin: 0.8) { key(KEY_ESC); return (false, "人工正在操作，让路") }
        _ = ensureFrontmost(st); jsleep(200)
        click(screenPoint(anchorPt, c.win.rect), button: .right, right: true)
        jsleep(310)
        mi = findTextInWindow(c.win, text: "多选", dataDir: c.dataDir, tag: tag + "-menu\(attempt)", region: [0.66, 0.10, 0.34, 0.90])
        if mi != nil { break }
        key(KEY_ESC); jsleep(200)
    }
    guard let menuItem = mi else {
        key(KEY_ESC)
        return (false, "右键菜单没找到「多选」（已重试 3 次）")
    }
    click(screenPoint([menuItem.cx, menuItem.cy], c.win.rect))
    jsleep(340)

    let s0 = "\(c.dataDir)/debug/\(tag)-multi-0.png"
    _ = captureWindowPNG(c.win.id, to: s0)
    var boxes = detectCheckboxes(s0, cxNorm: st.multiCheckboxX)
    var checked = boxes.filter { $0.checked }.count
    log("  · 多选模式：检测到勾选框 \(boxes.count) 个（已勾 \(checked)），需共 \(pickCount) 条")
    if checked > pickCount {
        cancelMultiSelect(c)
        return (false, "初始已勾数(\(checked))超过 pickCount(\(pickCount))，已退出多选")
    }
    if boxes.count < pickCount {
        cancelMultiSelect(c)
        return (false, "只检测到 \(boxes.count) 个勾选框，少于 pickCount=\(pickCount)（截图：\(s0)）")
    }
    var guardN = 0
    while checked < pickCount && guardN < 30 {
        guardN += 1
        let unchecked = boxes.filter { !$0.checked }.sorted { abs($0.cy - anchorY) < abs($1.cy - anchorY) }
        guard let t = unchecked.first else { break }
        if externalActivity(recentWithin: 0.8) { cancelMultiSelect(c); return (false, "勾选时检测到人工操作，让路") }
        click(screenPoint([st.multiCheckboxX, t.cy], c.win.rect))
        jsleep(90)
        let shot = "\(c.dataDir)/debug/\(tag)-multi-\(guardN).png"
        _ = captureWindowPNG(c.win.id, to: shot)
        boxes = detectCheckboxes(shot, cxNorm: st.multiCheckboxX)
        checked = boxes.filter { $0.checked }.count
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
func executeMultiRound(_ st: Settings, cur: Ctx, pid: pid_t, chunk: [String], ri: Int, dataDir: String, confirmNeeded: Bool, noSend: Bool, pickCount: Int) -> (status: RoundStatus, note: String) {
    let win = cur.win
    let t0 = Date()
    var excludeMs = 0

    if externalActivity(recentWithin: 0.9) {
        log("  · 检测到人工操作，先等停手（最多 \(st.maxIdleWaitMs / 1000)s）…")
        if !waitUserIdle(maxMs: st.maxIdleWaitMs) { return (.humanYield, "人工占用未停手") }
    }
    activateWeCom(st)

    // 素材群就位
    if !currentChatIs(cur, name: st.multiSourceChat) {
        let r = openChat(cur, name: st.multiSourceChat, debugTag: "multi-src", verify: true)
        if !r.ok { return (.failed, "打不开素材群「\(st.multiSourceChat)」：\(r.reason)") }
    }
    log("  · 素材群已就位")

    // 圈选消息包
    let pk = selectMessagePackage(cur, tag: "r\(ri + 1)", pickCount: pickCount)
    if !pk.ok {
        if pk.note.contains("人工") { return (.humanYield, pk.note) }
        return (.failed, "圈选失败：\(pk.note)")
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
            return (.failed, "__abort__")
        }
    }

    // 点「逐条转发」
    var fwItem: OCRItem? = nil
    for _ in 0..<2 {
        if externalActivity(recentWithin: 0.85) { cancelMultiSelect(cur); return (.humanYield, "点逐条转发前检测到人工操作") }
        fwItem = findTextInWindow(win, text: "逐条转发", dataDir: dataDir, tag: "r\(ri + 1)-fw", region: [0.40, 0.82, 0.50, 0.16])
        if fwItem != nil { break }
        jsleep(240)
    }
    guard let fw = fwItem else { cancelMultiSelect(cur); return (.failed, "没找到「逐条转发」按钮，已退出多选") }
    click(screenPoint([fw.cx, fw.cy], win.rect))
    var dlg: DialogWin? = nil
    let tw = Date()
    while Date().timeIntervalSince(tw) * 1000 < Double(st.multiDialogWaitMs) {
        sleepMs(100)
        if let r = forwardDialogWindow(pid: pid, mainId: win.id) { dlg = r; break }
    }
    guard let dw = dlg else {
        key(KEY_ESC); sleepMs(220)
        if let dd = forwardDialogWindow(pid: pid, mainId: win.id) { dialogCancelButton(dd.rect, dlgId: dd.id); sleepMs(250) }
        cancelMultiSelect(cur)
        return (.humanYield, "未出现转发弹窗（可能被人工打断），已清理重来")
    }
    let d = dw.rect
    let did: Int? = dw.id
    jsleep(150)

    // 逐群勾选
    for (k, g) in chunk.enumerated() {
        if stopHeld() { dialogCancelButton(d, dlgId: did); jsleep(280); cancelMultiSelect(cur); return (.failed, "__esc__") }
        if externalActivity(recentWithin: 0.85) {
            log("  · 检测到人工操作，本轮让路：取消弹窗不发送，停手后重来")
            dialogCancelButton(d, dlgId: did); jsleep(280); cancelMultiSelect(cur)
            return (.humanYield, "第 \(k + 1) 个群勾选前检测到人工操作")
        }
        let r = dialogSelectGroup(g, dlg: d, dlgId: did, st: st, tag: "r\(ri + 1)-\(k + 1)", dataDir: dataDir)
        if !r.ok {
            dialogCancelButton(d, dlgId: did); jsleep(280); cancelMultiSelect(cur)
            return (.failed, "第 \(k + 1) 个群勾选失败：\(g) —— \(r.note)")
        }
        log("  · [\(k + 1)/\(chunk.count)] 已勾选：\(g)（\(r.note)）")
    }

    // 数量校验
    if let cnt = dialogSelectedCount(dlg: d, dlgId: did, dataDir: dataDir, tag: "r\(ri + 1)") {
        log("  · 弹窗显示「已选择 \(cnt) 个聊天」（期望 \(chunk.count)）")
        if cnt != chunk.count {
            dialogCancelButton(d, dlgId: did); jsleep(280); cancelMultiSelect(cur)
            return (.failed, "已选数量不符（\(cnt)≠\(chunk.count)），已取消本轮未发送")
        }
    } else {
        log("  · ⚠ 未能 OCR 到「已选择N个聊天」，按已勾选数量 \(chunk.count) 继续")
    }

    if noSend {
        dialogCancelButton(d, dlgId: did); jsleep(240); cancelMultiSelect(cur)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000) - excludeMs)
        log(String(format: "  · 演练（--no-send）：已走到发送前一步，点取消未发送；本轮有效耗时 %.1fs（按 %.2fs/群 预算 %.1fs）", Double(ms) / 1000, st.avgPerGroupSec, st.avgPerGroupSec * Double(chunk.count)))
        return (.ok, "rehearsal")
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
        dialogCancelButton(d, dlgId: did)
        return (.failed, "点发送后弹窗未关闭，本轮结果存疑未记入")
    }
    let activeMs = max(0, Int(Date().timeIntervalSince(t0) * 1000) - excludeMs)
    return (.ok, String(activeMs))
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
    if !reset, let d = FileManager.default.contents(atPath: statePath),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (o["source"] as? String) == st.multiSourceChat, let arr = o["done"] as? [String] {
        done = arr
    }
    let doneSet = Set(done)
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
    let remaining = onlyMode ? scopeGroups : scopeGroups.filter { !doneSet.contains($0) }
    let chunks: [[String]] = stride(from: 0, to: remaining.count, by: perRound).map { Array(remaining[$0..<min($0 + perRound, remaining.count)]) }
    let doneInList = scopeGroups.filter { doneSet.contains($0) }.count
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
    群清单：\(groupsPath) 共 \(scopeGroups.count) 个群\(onlyMode ? "（--only 定向发送）" : "")；已完成 \(doneInList) 个，待发 \(remaining.count) 个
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
        var note = ""
        var attempt = 0
        while attempt < 3 {
            attempt += 1
            if attempt > 1 { log("  · 第 \(attempt) 次尝试本轮") }
            if externalActivity(recentWithin: 0.9) {
                log("  · 检测到人工操作，等待空闲（最多 \(st.maxIdleWaitMs / 1000)s）…")
                if !waitUserIdle(maxMs: st.maxIdleWaitMs) { note = "人工占用未在等待时间内停手"; break }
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
            case .humanYield:
                log("  · 让路：\(res.note)（停手后自动重来本轮）")
                jsleep(900)
                continue
            case .failed:
                note = res.note
            }
            break
        }

        if !ok {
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

        roundsDone += 1
        sentGroups += chunk.count
        done.append(contentsOf: chunk)
        let stObj: [String: Any] = ["source": st.multiSourceChat, "done": done, "updatedAt": isoNow()]
        if let dd = try? JSONSerialization.data(withJSONObject: stObj, options: [.prettyPrinted, .sortedKeys]) { try? dd.write(to: URL(fileURLWithPath: statePath)) }
        if st.riskEnabled {
            rk.consecutiveFailures = 0
            if roundPickCount > 1 {
                let now = Date().timeIntervalSince1970
                rk.imageLog = rk.imageLog.filter { now - $0 < 3600 } + Array(repeating: now, count: chunk.count)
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
        log(String(format: "  ✓ 第 %d 轮已发出：%@（有效 %.1fs + 补拍 %.1fs / 预算 %.1fs）", ri + 1, chunk.joined(separator: ", "), Double(activeMs) / 1000, Double(padMs) / 1000, Double(targetMs) / 1000))
        if st.riskEnabled && !noSend {
            if let sig = scanRiskSignals(st, win: resolveWin(st) ?? c.win, dataDir: dataDir) {
                let rr = applyRiskSignal(st, &rk, kind: sig.kind, detail: sig.detail, dataDir: dataDir)
                if rr.halt { haltExit = true; break }
                if rr.pauseMs > 0 { pauseWithEsc(rr.pauseMs) }
                if stopHeld() { aborted = true; break }
            }
        }
    }

    let remain = groups.count - Set(done).filter { groups.contains($0) }.count
    let actualAvg = sentGroups > 0 ? Double(totalWallMs) / 1000.0 / Double(sentGroups) : 0
    log(String(format: "多选转发结束：完成 %d 轮 / 发出 %d 个群 / 剩余 %d 个群；本轮平均 %.2fs/群（设定 %.2fs/群），总耗时 %.1f 分钟%@",
               roundsDone, sentGroups, remain, actualAvg, avgSec, Double(totalWallMs) / 60000.0,
               failedRound != nil ? "；第 \(failedRound!) 轮失败中止，重跑同一命令可续传" : (aborted ? "；已按 Esc 中止，可续跑" : "")))
    if haltExit { exit(5) }
    if failedRound != nil { exit(4) }
}



// ============================== 版本 · 绑定解析 · 鉴权防护 ==============================
let KQ_VERSION = "1.2.1"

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
    let urlStr = st.updateManifestUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if urlStr.isEmpty {
        info["note"] = "未配置更新源（config.json → update.manifestUrl）"
        gUpdateInfo = info
        return info
    }
    guard let url = URL(string: urlStr) else { info["error"] = "更新源地址不合法"; gUpdateInfo = info; return info }
    let sem = DispatchSemaphore(value: 0)
    var got: Data? = nil
    var req = URLRequest(url: url)
    req.timeoutInterval = 6
    req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    URLSession.shared.dataTask(with: req) { d, _, _ in got = d; sem.signal() }.resume()
    _ = sem.wait(timeout: .now() + 8)
    guard let data = got, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        info["error"] = "获取更新清单失败（稍后自动重试）"
        if let old = cachedUpdateInfo(dataDir) { return old }
        gUpdateInfo = info
        return info
    }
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
func autoBindIP() -> String {
    var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "127.0.0.1" }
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
    return ts ?? lan ?? "127.0.0.1"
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
    var doneCount = 0
    if let d = FileManager.default.contents(atPath: dataDir + "/multi-state.json"),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (o["source"] as? String) == st.multiSourceChat, let arr = o["done"] as? [String] {
        let ds = Set(arr)
        doneCount = groups.filter { ds.contains($0) }.count
    }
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
        "progress": ["total": groups.count, "done": doneCount, "pending": groups.count - doneCount],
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
    if let d = FileManager.default.contents(atPath: dataDir + "/multi-state.json"),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (o["source"] as? String) == st.multiSourceChat, let arr = o["done"] as? [String] { done = arr }
    let ds = Set(done)
    let pending = groups.filter { !ds.contains($0) }
    let per = max(1, st.multiPerRound)
    let rounds = (pending.count + per - 1) / per
    let rk = loadRiskState(dataDir + "/risk-state.json")
    let nextRound = Array(pending.prefix(per))
    return [
        "ok": true,
        "total": groups.count,
        "done": groups.filter { ds.contains($0) }.count,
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
        var perm: [String: Any] = ["ax": AXIsProcessTrusted()]
        if let app = runningWeCom(stNow.bundleId), let win = wecomWindow(pid: app.processIdentifier) {
            perm["wecom"] = true
            let tmp = dataDir + "/debug/_perm_check.png"
            ensureDataDir(dataDir)
            perm["screen"] = captureWindowPNG(win.id, to: tmp)
            try? FileManager.default.removeItem(atPath: tmp)
        } else {
            perm["wecom"] = false
            perm["screen"] = false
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
