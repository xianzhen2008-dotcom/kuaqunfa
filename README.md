# 快群发 · 企业微信群发辅助工具

一款运行在 macOS 上的企业微信群发辅助工具：在**企业微信桌面端自己的界面里**，按正常人工操作路径，自动完成「把一组文案与素材逐条转发给指定客户群」的重复工作——打开素材群自动圈选文案与素材、多选逐条转发、弹窗逐个勾选目标群、核对数量后发送、记录进度。**不修改客户端、不改动网络协议、不注入进程**；内置发送前预演、人工确认、随时停止、发送节奏与保护机制，把运营同学从几百次重复点击里解放出来。

- **Web 控制台**：浏览器打开 `http://发送机IP:18900/`，输入令牌即可按「新手引导」6 步完成配置并开始；支持控制台查看进度/开始/停止/定时、群名单管理、参数设置、运行日志、部署指南。
- **双机隔离**：发送机（专用 Mac，只跑企业微信 + 本工具后台服务，无需人守）+ 控制机（日常电脑，浏览器或命令行远程指挥）。
- **发送保护**：按平均节奏随机波动执行；界面出现平台提示词或连续异常时，自动切换为「仅文字模式」并暂停，再次出现则暂停等待人工确认后恢复。
- **部署简单**：`bash scripts/install.sh` 一步完成编译、生成令牌、引导系统授权、安装常驻服务（LaunchAgent）与电源/息屏提示。

> **使用须知**：本工具通过桌面端界面操作辅助完成重复转发，请遵守企业微信服务协议与群发频率规则，仅向同意接收消息的客户群发送，合理控制发送时段与频率，避免诱导分享、虚假夸大或骚扰性内容。企业微信服务协议对第三方自动化操作有相应限制，是否适用于你的场景请自行评估，使用风险自担。本工具不含绕过平台规则的能力，检测到平台提示会自动降级或暂停。

## 800 群推荐：多选转发模式（菜单 A / B）

针对 800 个群，不再逐群搜索发送，改为「素材群圈选一次 → 逐条转发给 9 个群 → 重复约 89 轮」：

1. 在企微建一个专门发素材的群（下称 **素材群**），把本轮内容按顺序发进去：**先发素材（图片/文件/小程序卡片），最后发文案文字**（脚本会自动定位最底部的文字气泡作为锚点）。
2. 菜单选 **B) 多选转发：开始**（先选 A 预演看分轮）。首次会让你输入素材群名称。
3. 脚本每一轮自动做这些事：
   - 打开素材群 → 右键最底部气泡 → 点「多选」→ 按像素特征自动识别勾选框，勾到 `multi.pickCount` 条（默认 2＝1 条文案 + 1 张图；**素材多一张就把 pickCount 加 1**）；
   - 停下等你**回复 `1`** 确认圈选（首轮必确认，截图在 `data/debug/multi-picked-r1.png`）；
   - 点「逐条转发」→ 弹窗搜索框按名单顺序逐个搜群名 → OCR 核对结果行 → 勾选该行 → 每轮最多 `multi.perRound` 个群（默认 9）；
   - OCR 校验弹窗「已选择 N 个聊天」数量与预期一致才点「发送」；不一致就点「取消」退出并被记为失败轮，**绝不发半截**；
   - 发送后把本轮 9 个群记入 `data/multi-state.json`，停顿 2~4.5 秒进入下一轮；进度可断点续传，菜单 **C** 可清空重来。
4. 窗口要求：企业微信主窗口保持默认尺寸 1060×752 不移动（锚点是比例值，但按当前布局校准）。

命令行等价：`./bin/wcbot multi -c config.json -g groups.txt --data data [--dry | --rounds N | --per-round 9 | --yes | --reset]`

实测：素材群内 1 条文案 + 1 张图 → 自动圈选 2 条 → 逐条转发勾选 1 个群 → 弹窗已选数量核对通过 → 发送成功。按每轮 9 群估算：单轮约 25~40 秒，800 群（89 轮）约 40~60 分钟。

## 定时推送 · 平均速度 · 人工让路（菜单 D / E）

- **定时**：菜单 `D) 定时多选转发` 输入 `HH:MM`（24 小时制），到点自动开跑（今天已过则等明天）；等待中按 **Esc 取消**。等待与运行由 `caffeinate -i` 防休眠，**保持终端窗口开着（可最小化，不能关）**。命令行：`./bin/wcbot multi -c config.json -g groups.txt --data data --at 22:30`。到点后自动沿用已有进度续传。
- **平均推送速度**：`pace.avgPerGroupSec`（默认 `2.25` 秒/群，数学上 800 群 = 30 分钟；菜单 `E` 可改）。执行时每一段等待（点按停留、按键间隔、搜索等待、OCR 前后）在 `[jitterMin, jitterMax]` 默认 **0.68~1.38 倍**内随机缩放，并有 4% 概率额外"走神"停顿 0.3~1.1 秒；每轮结束按 `预算(平均秒/群×本轮群数) − 本轮有效耗时` 补一段 `0.92~1.08` 倍随机停顿，让长期均值贴住设定值。**界面真实耗时高于预算时不追赶、如实变慢**，结束时打印实际平均（本次实测：1 群整轮演练 10.6~13.3 秒含固定开销，推算 9 群/轮约 24~28 秒，800 群约 34~40 分钟；想压进 30 分钟可把 `--per-round` 调到 10~12，或先做键盘勾选提速）。
- **人工让路（人机不打架）**：脚本每轮、每个群勾选前都检测"非脚本产生的指针动作"（鼠标移动/点击/拖拽/滚动）；**检测到人工操作立刻取消本轮（不发送半截）、点取消退出多选/弹窗、等停手（最多 `pace.maxIdleWaitMs` 15 秒）后自动重来本轮**，最多 3 次。注：本机存在后台周期性合成 `keyDown`（约每 0.5~1 秒一次），聚合按键计数不可靠，所以人工检测只看指针；若你只用键盘在别的程序打字，脚本感知不到，会抢回企微焦点——运行期间请尽量别操作电脑。
- **为什么不做"独立虚拟鼠标"**：已实测 `CGEvent.postToPid`（把鼠标/键盘事件只发给企微进程、不动系统光标），企微 5.0.16 的 Chromium/Qt 界面**完全忽略** pid 定向事件（点击列表不切换会话、搜索框收不到粘贴，光标虽不动但无效）。macOS 单会话只有一个硬件光标；真正与真人鼠标隔离需要第二个登录用户会话或虚拟机（8GB 机器不现实）。当前用"人工优先让路"达到等效的防冲突效果。
- **失误修正**：右键菜单找不到「多选」→ 自动重试最多 3 次；弹窗搜不到匹配行 → 清空重搜 1 次（仍不行则取消本轮不发送）；勾选框自动勾选不足 → 取消重来；点发送后弹窗未关 → 再点一次；异常路径都会点「取消」并退出多选，保证不发半截；被人工打断的轮不计入进度，重跑续传。

## 发送保护：检测提示 → 自动降级（只发文案）→ 暂停待确认（菜单 F / `wcbot risk`）

> 定位：做的是**风控信号的感知、降级与止损**（少发、换轻量内容、停下让人核对），不是绕过平台检测。平台风控是黑盒多维打分，脚本不能保证"不被识别"；要彻底合规仍推荐官方群发接口（见 `../企微800客户群批量转发方案研究.html`）。

### 公开资料里的企微风控关注点（第三方经验，非官方承诺值）

| 维度 | 公开经验口径 | 对本脚本的启示 |
|---|---|---|
| 频率突增 | 短时间高频批量发送是最典型机器特征；单号单日主动触达建议数百条以内、峰值每分钟个位数；单次群发别一次超 2000 群/人；官方硬规则：每客户/客户群每月最多当月天数条、默认每天 1 条 | 匀速 + 抖动（已做）；触发信号立即降级/停用 |
| 内容重复度 | 大批量逐字相同文案、连发同链接最易判营销轰炸；建议多版本、少链接、带服务信息 | 活动文案做 2–3 版；脚本不做内容改写，降级时只发纯文案 |
| 素材/图片/链接 | 图片、视频、小程序、文件合附件上限 9 个；外链与图片是拦截重灾区；有"操作频繁/请稍后再试/发送失败"提示 | 素材配额 + 命中提示词自动降级为纯文案（不推素材） |
| 投诉/拉黑/退群 | 客户拉黑、投诉率超约 3% 会限流加人/群发能力（第三方口径）；"客户已拒收"是拒收信号 | 发后核对；出现拒收/失败增多即降级；文案避诱导、夸大、违规词 |
| 账号与行为 | 新号前 30 天观察期；加好友单日几十、间隔 ≥120 秒；外挂/多开/群控直接封号；本脚本属 UI 自动化，**本身即平台明令禁止类** | 用老号/实名号，别叠高频加好友；出异常就停，不换号硬顶 |
| 频次硬上限提示 | 群发助手提示"已达上限"/成员端收到违规提示/部分客户发送失败 | 归入风控提示词，命中即降级/停用 |

来源（2026-12 检索）：微盛《企微信群发怎么用不违规》college.wshoto.com/a/322117.html；有机云《企微群发会限流吗》weiqunxiaoke.com/article/skill/41048；启域/微印《企微账号违规限制》weixinsiwei.com/?id=9712；CSDN《腾讯处罚20万+企微账号！7月风控再升级》blog.csdn.net/WSYUNYAO/article/details/163104509；有机云《防封群发底层通道稳定性》fenyai.com/topic/wecom-anti-block-mass-send.html；FlowBot《企微群发不触发限流》blog.gitcode.com。

### 异常情况 → 系统对应措施

| 异常/信号 | 检测方式 | 系统动作 |
|---|---|---|
| 界面出现风控提示（操作过于频繁/请稍后再试/发送失败/账号异常/安全验证/重新登录/已被禁言/封禁/冻结/被投诉/消息被拦截 等 19 词，可 `risk.keywords` 增删） | 每轮开始前 + 每轮发出后 OCR 主内容区 + 检测登录/扫码窗口 | **正常 → 降级**：写 `data/risk-state.json`，暂停 `risk.signalPauseMs`（默认 180s，按 Esc 可中止），之后每轮 `pickCount=1` 只圈选文案、不推素材/文件；**降级状态下再命中 → 停用**（`halt`），立即停止、退出码 5，需人工核对后 `wcbot risk --reset`（菜单 F）解除 |
| 连续多轮未完成（勾选失败/弹窗未关/发送未确认等，`risk.maxConsecutiveFailures` 默认 2） | 轮失败计数（成功一轮清零） | 达到阈值按同上走降级；降级下再失败 → 停用 |
| 图片/素材发送过于频繁 | 滚动 1 小时素材配额 `risk.imageQuotaPerHour`（默认 0 不限；建议 120~240），超出部分自动改纯文案 | 每轮记录带素材群数时间戳 `imageLog`；`已用 + 本轮群数 > 配额` 时本轮自动 `pickCount=1` |
| 单群文案发送失败/被拦截 | 既有发送后 OCR 校验 + 图片画面比对 | 未确认 → 不写进度、不标已发；失败轮进入上面连续失败计数 |
| 进入停用态后还想跑 | 启动时与每轮开始前检查 `risk-state.json` | `halt` 直接拒绝运行（退出码 5）并提示解除方法；`degraded` 仍可跑但只发文案；`degraded` 超 `risk.recoverAfterHours`（默认 6h）无新信号自动回正常 |
| 人工操作电脑 | 指针活动检测（已有） | 立刻取消本轮不发送，等停手后自动重来（≤3 次） |

命令：`./bin/wcbot risk -c config.json [--data data] [--reset]` 查看/重置；菜单 `F`。配置块见 `config.example.json → risk`。

**支持第三人消息（21:45 升级）**：素材群里由同事账号（第三人）发送的文案/素材同样可转发——锚点不再限制「右侧本人气泡」，改为取任意发送人最新的一条纯色文字气泡（左侧灰色气泡/链接卡片也可识别）；多选模式下他人消息的勾选框与本人同列（x=0.447），右侧/左侧消息一视同仁。

**智能锚点（16:50 升级）**：脚本不再按「最底部一行 OCR 字」选消息，而是用**气泡底色平坦度**判断哪条是真文字消息——取每行文字四周环形带像素，主色占比 ≥62% 且主色不是纯白页面（时间戳 / 文件白卡 / 图片内嵌促销字全部被排除），以右侧最新的「纯色文字气泡」为锚点。所以无论文案在素材前还是后，圈选 2 条都会命中「文案 + 相邻素材」；**降级为纯文案时只圈选文字气泡那 1 条，不会再误发图片**（实测截图 `data/debug/degraded-pick-text-only.png`：只有文字气泡被 ✓，图片未选）。仅当主题把气泡底色改成与页面白色完全一致时才会退回兜底（日志会打 ⚠），那种情况才需要把文案放在最后发。


> **主题兼容（v1.2.1）**：企业微信浅色/深色界面均支持——文字气泡识别改为「与页面底色做相对色差」（页面底色取聊天区留白带的众数颜色），多选框检测按行内背景相对色差判定蓝色勾选/边框，图片画面比对阈值也做了适配。已用深色主题模拟截图回归验证。

## 一句话安装引导词

> 从 GitHub 克隆本项目并执行 `bash scripts/install.sh`，完成后运行 `kqf web` 打开控制台，按新手引导操作。

```bash
git clone https://github.com/xianzhen2008-dotcom/kuaqunfa.git && cd kuaqunfa && bash scripts/install.sh && ./scripts/kqf web
```

## 终端命令 `kqf`（安装后全局可用）

| 命令 | 作用 |
|---|---|
| `kqf` | 进入交互式菜单（素材群 / 群名单 / 预演 / 发送 / 定时 / 日志） |
| `kqf web` | 打开 Web 控制台（本机浏览器自动免密进入；`kqf web --print` 只打印地址） |
| `kqf status` | 运行状态：任务、进度、授权自检、发送保护、Web 地址 |
| `kqf start` / `kqf stop` / `kqf restart` | 启停 / 重启后台常驻服务 |
| `kqf token` | 查看访问令牌（远程连接 Web 用） |
| `kqf remote [status]` | 查看远程访问信息：当前监听地址、局域网/Tailscale 地址、令牌、Tailscale 是否已连接 |
| `kqf remote setup-tailscale` | 跨网络远程访问引导：自动安装 Tailscale（官方 macOS 安装包解压到 `/Applications`，失败用 Homebrew cask 兜底）→ 引导登录（同一账号，可输入 `s` 跳过）→ 访问范围设为 `auto` 并重启服务 → 打印控制机/手机连接地址与令牌 |
| `kqf remote install-tailscale` | 仅自动安装 Tailscale（供 `install.sh` 与排查使用） |
| `kqf logs [n]` | 查看最近任务日志（默认 40 行） |
| `kqf check` | 检查环境与系统授权（设备控制和数据访问（辅助功能） / 录屏与系统录音（屏幕录制） / 企业微信） |
| `kqf update` | 拉取最新代码、重新编译并重启服务 |
| `kqf uninstall` | 卸载后台服务（保留配置、名单与进度） |
| `kqf help` | 显示完整中文命令行引导 |

首次安装脚本会自动选择空闲端口（默认 18900 起，避开本机已占用端口）并把 `kqf` 链接到 `/usr/local/bin`（无权限时放 `~/.local/bin`）。

## 远程端口安全（默认不暴露公网）

| 风险 | 措施 |
|---|---|
| 监听在全网卡/公网 IP | `daemon.bind` 默认 `auto`：优先监听 **Tailscale 地址（100.64/10）**，没有则监听**局域网私有 IP**，都没有则仅 `127.0.0.1`；对 `0.0.0.0`、`::`、公网 IP 直接**拒绝启动**（仅显式加 `--allow-any-bind` 才放行，不建议） |
| Wi-Fi 抓包窃取令牌 | 建议在发送机/控制机安装 **Tailscale**（WireGuard 加密、设备级身份），`auto` 会自动只绑定 Tailscale 地址，公网与普通局域网都不可达；也可 `bind=127.0.0.1` + `ssh -L` 隧道。纯 HTTP 仅用于可信局域网/Tailscale 内 |
| 暴力猜令牌 | 令牌为 `scripts/install.sh` 生成的 128 位随机十六进制（`secrets.token_hex(16)`）；比较用恒定时间函数防时序侧信道；同一 IP 60 秒内错 5 次 → 封禁 120 秒（HTTP 429） |
| 公网扫描/映射 | 不要把 18900 映射到公网、不要开路由器端口转发；`scripts/firewall.sh on`（可选）用 pf 规则把端口限制为 仅本机/10·172.16·192.168/100.64 网段可达 |
| 浏览器跨站盗用 | 接口不返回 CORS 头（跨站 fetch 读不到响应），只允许 `X-Token` 请求头鉴权，不用 Cookie；响应带 `X-Frame-Options: DENY`、`nosniff`、`no-referrer`、`no-store` |
| 超大请求/路径穿越 | 请求体上限 2MB；`/shot` 与 `/log?task=` 仅允许白名单文件名，拒绝 `..` 与 `/` |
| 接口越权操作 | 配置接口只接受白名单字段（素材群/节奏/保护参数），不能改令牌、不能执行任意命令；令牌轮换 = 改 `config.json → daemon.token` 后重启服务（`launchctl kickstart -k gui/$(id -u)/com.wcbot.daemon`） |
| 页面被误暴露 | `GET /` 只返回静态 HTML（不含任何数据/令牌），所有数据接口仍需令牌；令牌只保存在自己浏览器 localStorage |

## 远程访问配置（v1.4.0）：控制台「远程访问」页 + 跨网络用 Tailscale

之前远程配置散落在配置文件、命令行和部署文档里，控制台里既看不到当前地址也没有操作入口。v1.4.0 把它收进控制台左侧 **「远程访问」** 页（工作区分组内），一页完成「看状态 → 拿地址和令牌 → 切访问范围 → 按引导配跨网络」：

- **访问状态一眼看清**：顶部结论条直接说明当前谁能连进来（「已通过 Tailscale 提供访问」「当前仅局域网可访问，不在同一网络还连不上」「当前仅本机可访问」等），下面逐行列出 **Tailscale 地址 / 局域网地址 / 本机地址 / 访问令牌**，每行可一键复制，另有「复制远程连接信息」（地址 + 令牌 + 用法一句话，直接发给控制机粘贴）。
- **访问范围（绑定）可切换**：四张卡片「自动（推荐） / 仅 Tailscale / 仅局域网 / 仅本机」，当前项带「当前」徽标；未检测到对应地址时禁用并标注原因（「需先连接 Tailscale」「未检测到局域网」）。点击后经确认弹窗提示「服务约 1 秒后自动重启、本页会短暂断开」，随后自动等待服务恢复并刷新状态。底层调用 `POST /remote/bind`，写入 `config.json → daemon.bind` 并 `launchctl kickstart -k` 重启 LaunchAgent。
- **跨网络引导内置在页面里**：三步说明（发送机与控制机都安装 Tailscale 并登录同一账号 → 回本页刷新确认 Tailscale 地址出现、访问范围保持「自动」或选「仅 Tailscale」 → 控制机浏览器打开 `http://100.x.x.x:端口/` 并粘贴访问令牌），带 Tailscale 连接状态徽标（已连接/未连接/未安装）、备用命令 `kqf remote setup-tailscale` 与「连不上？按顺序排查」折叠说明。
- **安装时自动装好 Tailscale 并引导登录**：`scripts/install.sh` 在服务启动后自动执行 `kqf remote setup-tailscale`——未安装则自动安装 Tailscale（下载 `https://pkgs.tailscale.com/stable/Tailscale-latest-macos.zip` 解压并复制到 `/Applications`，管理员账号免密码；无写入权限时提示 sudo；下载失败再回退 `brew install --cask tailscale-app`），随后打印登录引导（Sign in → 浏览器授权 → 确认 Connected → 允许 VPN 配置/系统扩展），循环等待检测到 100.x 地址后自动把访问范围设为 `auto` 并重启服务；登录步骤可输入 `s` 跳过，稍后在控制台「远程访问」页或 `kqf remote setup-tailscale` 继续。安装最后输出「环境部署清单」（服务、系统授权、Tailscale 状态、监听地址、控制台地址、控制机与手机连接方式），并给出控制机/手机端的连接步骤。
- **入口不再难找**：控制台新手引导页底部、欢迎页「远程连接」卡片、部署指南「两台机器分工 / 远程访问卡片 / 安全表 / 常见问题」均增加了指向「远程访问」页的入口或说明。
- **接口**：`GET /remote` 返回 `{bindSetting, listening, port, urls:{loopback,lan,tailscale,listening}, tailscale:{installed,ip,connected}, token}`；`POST /remote/bind` 请求体 `{"mode":"auto|tailscale|lan|loopback"}`，成功返回 `{ok:true, bind, restarting:true, note}`，未检测到对应地址返回 409，非法 mode 返回 400。两个接口都需要 `X-Token`。
- **说明**：绑定非 `auto` 的具体 IP 是静态的，换 Wi-Fi / Tailscale 重新分配地址后可能与新环境不符；日常建议保持 `auto`，它会按「Tailscale 优先 → 局域网私有 IP → 127.0.0.1」自动选择。切换访问范围后如果当前页面用旧地址打开会断开，需按页面提示改用新地址重新打开并输入令牌。

## 首次使用体验：本机免密 + 欢迎引导（v1.2.0）

- **不再一上来索要令牌**：打开 `http://发送机IP:18900/` 时，页面会先调用 `POST /local_login`（服务端仅当来源 IP 是回环或等于监听地址时返回令牌，即发送机本机浏览器）→ **本机用户自动免密进入**，直接进入 6 步新手引导。
- 从**另一台电脑**打开时自动落到欢迎页：左侧「本机使用（推荐）」说明 + 右侧「远程连接」表单（服务地址、访问令牌、令牌获取命令一键可复制），底部有部署步骤入口；连接后才进入 6 步引导。即使此前已保存过令牌，失效/连不上时也会回到这个欢迎页而不是死循环。
- 令牌获取指引直接写在欢迎页：`python3 -c "import json;print(json.load(open('config.json'))['daemon']['token'])"`。

## 版本更新提示推送 + 常驻提示

1. 你维护一个 `update.json` 放到任意 HTTPS 地址（推荐 GitHub 仓库根目录 / raw 地址 / Releases 资产），格式见 `update.example.json`：
   `{"version":"1.3.0","notes":"更新说明","url":"详情链接","announcement":{"id":"2026-12-18-01","text":"公告内容","level":"info"}}`
2. 发送机 `config.json → update.manifestUrl` 填该地址（Web「参数设置 → 更新与统计」可改），`update.checkHours` 默认 6 小时自动拉取；`POST /update_check`（侧栏「检查更新」/ `wcbot remote` 可触发）立即检查。
3. 所有已安装的发送机拉取到更高版本后：**页面顶部出现常驻更新提示条**（「发现新版本 vX → 查看更新说明」，含更新命令）并在每次版本首次出现时**弹窗提示**；`announcement` 有内容时还会出现**常驻公告条**并一次性弹窗（按 id 去重）。`GET /status` 返回 `update` 字段，第三方 Agent 也可据此提醒。
4. 一键「推送」= 修改并发布仓库根目录的 `update.json`（本仓库默认源：`https://raw.githubusercontent.com/xianzhen2008-dotcom/kuaqunfa/main/update.json`，拉取失败自动回退 jsDelivr CDN `https://cdn.jsdelivr.net/gh/xianzhen2008-dotcom/kuaqunfa@main/update.json`）；已装用户最迟在下一个检查周期（默认 6 小时）收到页面常驻更新条、公告条与弹窗提示。更新方式：`kqf update`（等价 `git pull` + 重编译 + 重启，不清除名单/进度/令牌）。
5. **v1.3.1 起**：程序内置上述默认更新源（`config.json` 的 `update.manifestUrl` 留空也会用默认源），`scripts/install.sh` 与 `config.example.json` 会自动写入。**v1.2.x 及更早的已安装机器**如果配置里 `update.manifestUrl` 为空，不会自动检查，需要一次性执行 `kqf update` 或重跑 `bash scripts/install.sh` 接入推送，之后所有版本更新均可自动收到提示。
6. **更新后授权**：重新编译会改变二进制签名，macOS 可能收回已授予的辅助功能/录屏权限（实测本机更新后 `perm.ax/screen` 变为 false）。`kqf update` 结束会自动检测并提示「运行 kqf perm」；`kqf perm` 会重写 plist、打开两个设置页并循环复检，重新勾选一次即可。
7. 发布新版本流程：改 `main.swift` 的 `KQ_VERSION` → 更新根目录 `update.json`（version/notes/announcement.id 必须变）→ `git push` 并打 tag / 发 Release（可选）。

## 安装与使用统计、监控（匿名）

- 后端：发送机 daemon 在启动与每 `stats.intervalHours`（默认 12h）向 `stats.endpoint` 发一次 `heartbeat`，任务开始/结束时发 `task_start` / `task_end`；内容**仅有**：随机安装 ID（`data/install-id`）、版本号、事件名、时间戳、系统标识、任务是否演练/定向/退出码/耗时，**不含群名、消息内容、令牌、主机名**；`stats.enabled:false` 或环境变量 `WCBOT_NO_TELEMETRY=1` 可完全关闭。
- 接收端：`python3 scripts/stats_server.py --port 8787 [--token xxx] [--data stats.jsonl]`（标准库单文件，无依赖）；`GET /summary` 输出 JSON，`GET /` 是每 15 秒刷新的网页看板：累计安装（按安装 ID 去重）、24h/7d/30d 活跃、最近 7 天日活柱状、版本分布、任务开始/结束/成功次数、最近事件时间。
- 部署：把 `scripts/stats_server.py` 跑在你的服务器（或任意云主机/容器），把公网 HTTPS 地址（或内网地址）填到 `config.json → stats.endpoint`（如 `https://stats.example.com/heartbeat`）；`install.sh` 摘要与 README 均会提示统计已启用及关闭方法，发布前请在你的用户文档里说明该匿名统计。

## Web 控制台（快群发界面）

- 打开方式：终端执行 `kqf web`（本机浏览器自动免密进入）；或浏览器访问 `http://发送机IP:18900/`；首次进入输入访问令牌（`config.json → daemon.token`），令牌保存在浏览器本地。
- 页面结构：左侧导航「开始 · 新手引导 / 工作区 · 控制台、群名单、参数设置、远程访问、运行日志 / 部署 · 部署指南」，顶栏实时显示「空闲/运行中」与发送保护状态。
- **新手引导 6 步**（每步自动检测完成状态，当前步骤才展开操作）：
  1. 连接发送机（自动完成，显示发送机名与地址）
  2. 环境自检：企业微信运行、设备控制和数据访问（辅助功能）授权、录屏与系统录音（屏幕录制）授权三项实时徽章 + 未通过时的授权指引与「重新检测」
  3. 设置素材群名称（保存到配置）
  4. 导入群名单（粘贴或上传 txt，保存自动去重）
  5. 预演发送计划（待发群数 / 分几轮 / 预计耗时 / 首轮名单）
  6. 演练一轮（不发送）：完整走一遍圈选→逐条转发→点取消，展示日志与圈选截图供核对；完成后进入控制台
- **控制台**：发送进度条（已发/总数/百分比/预计剩余）、开始发送（弹窗确认摘要）、预演、演练、停止、定时发送（时间选择）、发送保护状态卡（等级/最近提示/连续异常/近1小时带素材数，暂停时一键「已核实，恢复发送」）、最近运行日志。
- **群名单**：在线编辑/导入 txt、统计已发与剩余、清空发送进度（不动名单与配置）。
- **参数设置**：素材群、每轮群数、平均节奏（实时显示名单预计耗时）、圈选条数、随机波动范围、发送保护（开关、每小时带素材群数上限、连续异常阈值、触发后暂停秒数、自动恢复小时、提示词列表）。
- **远程访问**：当前访问状态结论、Tailscale / 局域网 / 本机地址与访问令牌（可显示、复制）、一键复制远程连接信息、访问范围四选一切换（自动 / 仅 Tailscale / 仅局域网 / 仅本机）、跨网络 Tailscale 三步图文引导与排查说明。
- **运行日志**：最近任务明细自动刷新，支持复制。
- **部署指南**：图文步骤、常见问题表、可一键复制给第三方 Agent 的部署说明段落、合规使用提示。
- 界面文件：`web/index.html`（单文件、无外部依赖、离线可用，由 daemon 在 `GET /` 直接提供，页面本身不含数据；所有接口仍需 `X-Token`）。

### 新增接口（均需请求头 `X-Token`；`GET /` 静态页面除外）

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/` | Web 控制台页面（无需令牌，仅静态 HTML） |
| GET | `/config` | 当前配置（素材群、每轮群数、节奏、保护设置、关键词） |
| POST | `/config` | 保存配置：`{"sourceChat","perRound","avgPerGroupSec","pickCount","jitterMin","jitterMax","risk":{...}}` |
| GET | `/groups` | 群名单 `{count, groups, text}` |
| POST | `/groups` | `{"text":"一行一个群名"}` 保存（去重、忽略 # 注释），返回数量 |
| GET | `/preview` | 发送计划：`{total,done,pending,perRound,rounds,estMinutes,nextRound,riskLevel}` |
| POST | `/reset_progress` | 清空发送进度（运行中返回 409） |
| GET | `/shot?name=multi-picked-r1.png` | 读取 `data/debug/` 下的 png 截图（文件名白名单校验） |
| GET | `/status` | 任务状态 + 进度 + 保护状态 + `perm:{ax,screen,wecom}` + `version` |
| POST | `/local_login` | **本机免密**：仅当来源 IP 为回环或服务监听地址时返回令牌，其他来源 403 |
| POST | `/update_check` / GET `/update` | 立即检查更新 / 读取缓存的更新与公告信息 |
| GET | `/remote` | 远程访问信息：`{bindSetting, listening, port, urls:{loopback,lan,tailscale,listening}, tailscale:{installed,ip,connected}, token}` |
| POST | `/remote/bind` | 切换访问范围：`{"mode":"auto|tailscale|lan|loopback"}`；写 `daemon.bind` 并约 1 秒后自动重启服务；未检测到对应地址 409，非法值 400 |
| GET | `/health` | 公开存活探针（无令牌）：`{ok,service,version,now}` |
| GET | `/api` | 公开接口文档 JSON（给第三方 Agent 自发现用） |
| GET | `/tasks` | 历史任务日志列表（最近 20 个，标注当前） |
| GET | `/log?n=50&task=task-123.log` | 当前或指定历史任务日志 |
| POST | `/groups` | 支持 `{"text":"...","mode":"append"}` 追加合并 |
| POST | `/start` | 新增可选字段：`only:["群A","群B"]` 定向发送（忽略历史进度，直接发这些群）、`pickCount:N`（本次圈选条数，1=只发文案） |

## 两台电脑隔离：发送机（常驻服务） + 控制机（远程指挥）

```
控制机（你的日常电脑）                         发送机（专用 Mac，企微单独登录、不动键鼠）
  wcbot remote status/start/stop/log  ──HTTP──▶  wcbot daemon（LaunchAgent 常驻，端口 18900 + Token）
                                                 └─ 子进程 wcbot multi（本机 GUI 会话里操作企微）
```

- **为什么这样隔离**：发送机只跑企微 + wcbot daemon，没有人工碰键鼠，就不会出现「人工操作打断/误触」；控制机随时发指令。发送机 24 小时开着，任务按 `--at` 定时或随时 `start`。
- **发送机部署（一键）**：把项目放到发送机后执行 `bash scripts/install.sh`（先 `--dry-run` 看步骤）。它会：① 编译；② 初始化 config/token（`config.json → daemon.token` 随机生成）；③ 打开系统设置引导你把 `bin/wcbot` 加入「设备控制和数据访问（辅助功能）」「录屏与系统录音（屏幕录制）」并循环复检；④ 写入 `~/Library/LaunchAgents/com.wcbot.daemon.plist`（`RunAtLoad + KeepAlive`，崩溃/重启自动拉起）；⑤ 可选 `sudo pmset -a sleep 0 disksleep 0 displaysleep 1 womp 1`（系统不休眠、屏幕可熄灭）；⑥ 打印控制机连接命令。卸载：`bash scripts/uninstall.sh`。
- **控制机用法**（把项目拷过去，或用同一个 `bin/wcbot`；token 从发送机 `config.json` 的 `daemon.token` 拿）：

```bash
# 查看发送机状态：任务是否在跑、进度 done/total、风控等级、最近日志
./bin/wcbot remote -H 192.168.1.20:18900 -t <TOKEN> status
# 立刻开跑（--at 22:30 定时；--rounds 1 只跑一轮；--per-round 9；--yes 跳过首轮人工确认；--dry 只看计划；--no-send 演练不发）
./bin/wcbot remote -H 192.168.1.20:18900 -t <TOKEN> start --at 22:30
./bin/wcbot remote -H 192.168.1.20:18900 -t <TOKEN> start
# 看日志 / 安全停止（写 stop.flag：当前步骤收尾、点取消、退出多选，不发半截）
./bin/wcbot remote -H 192.168.1.20:18900 -t <TOKEN> log --n 40
./bin/wcbot remote -H 192.168.1.20:18900 -t <TOKEN> stop
# 人工确认账号无异常后，解除风控 halt 停用
./bin/wcbot remote -H 192.168.1.20:18900 -t <TOKEN> risk-reset
# 需要原始 JSON 加 --json（给脚本/看板用）
```

- **发送机 HTTP 接口**（`curl -H "X-Token: <TOKEN>"`）：`GET /status`、`GET /log?n=40`、`POST /start`（JSON：`{"at":"22:30","rounds":1,"perRound":9,"yes":true,"dry":false,"noSend":false,"reset":false}`）、`POST /stop`、`POST /risk_reset`、`GET /remote`、`POST /remote/bind`。无/错 Token 一律 401；`daemon.bind` 默认 `auto`（优先 Tailscale 地址 → 局域网私有 IP → `127.0.0.1`，拒绝 `0.0.0.0` 与公网 IP），可在控制台「远程访问」页直接切换。**不要把这个端口映射到公网**。
- **24 小时息屏运行要点**：① 系统设置 → 锁定屏幕：关闭「进入睡眠或屏幕保护后要求输入密码」（否则息屏=锁屏，合成键鼠送不到界面）；② 允许屏幕 1 分钟熄灭（`pmset displaysleep 1`），系统永不休眠（`sleep 0`）；③ 任务期间脚本自带 `caffeinate -i` 防睡；④ LaunchAgent 开机/崩溃自拉起，但重启后需已登录（企微登录态 + 用户会话还在；开了 FileVault/未自动登录则要人工登录一次）；⑤ 发送机别装自动锁屏/勿扰勿扰无关，保持企微窗口可见（不要最小化）。`wcbot check` 可随时验证设备控制和数据访问（辅助功能）权限和企微窗口状态。
- **关于「自动获得权限」**：macOS 的设备控制和数据访问（辅助功能）/录屏与系统录音（屏幕录制）属 TCC 隐私授权，**任何脚本都不能自动勾选**（也不是脚本该绕的东西）；`install.sh` 能做的是打开对应设置页、给出要拖入的精确路径、循环自检直到通过。要真正无人值守批量化，正规做法是用企业 MDM 的 PPPC 配置描述文件下发权限（需公司 IT 配合）。
- **GitHub 打包发布清单**（已就绪）：`.gitignore` 已排除 `config.json`、`groups.txt`、`message.json`、`data/`、日志与本地编译产物（**内含 token/群名单/消息记录/客户数据，绝不能提交**）；仓库保留 `main.swift`、`bin` 构建脚本、`config.example.json`、`message.example.json`、`groups.example.txt`、`menu.sh`、`scripts/install.sh`、`scripts/uninstall.sh`、README 即可。他人 clone 后：`bash scripts/install.sh` 一步完成编译+配置+权限引导+常驻服务。发布前建议 `git init && git add . && git status` 核对无敏感文件，再决定是否加 LICENSE；另外在 README 顶部保留合规提示：本工具是 UI 自动化脚本，可能违反企业微信服务协议并有封号风险，仅限自有账号测试/研究，使用后果自负。
- **限制与提醒**：两台机需在同一局域网或 Tailscale；daemon 以当前用户 GUI 会话运行（LaunchAgent 的 GUI domain），所以发送机要处于已登录桌面（可锁屏关闭密码但不要注销/关机）；如果重启后未自动登录，daemon 拉起的任务会因无 GUI 会话/未登录企微而失败，`status` 里能看到日志。

## 最省事：双击图标，按数字选

- 桌面图标：`~/Desktop/企微群发助手.command`（双击打开终端菜单）
- 或终端里：`cd ~/wecom-group-rpa && ./一键运行.command`（`~/wecom-group-rpa` 是软链，指向本目录）

菜单顺序（逐群模式，适合少量群/测试）：`1 检测权限` → `3 探测一个群`（不发消息）→ `4 设置内容（文案+拖入图片）` → `5 编辑群名单` → `6 预演` → `7 试跑 3 个群` → `8 全量`。
**800 群请走多选模式**：`5 编辑群名单` → `B 多选转发：开始`（按上面「800 群推荐」步骤）。每一步都有中文提示，缺什么会拦住并告诉你先点哪一项。

## 目录

```
wecom-group-rpa/
├── main.swift            源码（单文件，仅系统框架：AppKit / Vision / ApplicationServices）
├── bin/wcbot             已编译可执行文件（arm64）
├── build.sh              改源码后重编译
├── config.example.json   界面锚点、节奏、校验配置
├── message.example.json  消息内容（text + images + files）
├── groups.example.txt    群名单（一行一个群名）
├── assets/banner.png     示例图片素材
└── data/                 运行产物：run-*.csv 明细、sent.json 去重状态、debug/*.png 每步截图
```

## 一、一次性准备

1. 登录企业微信桌面端，主窗口保持打开（不要最小化）。
2. **授权设备控制和数据访问（辅助功能）**：`系统设置 → 隐私与安全性 → 设备控制和数据访问（辅助功能）`，勾选运行本工具的程序（把 `bin/wcbot` 拖进去，或在「终端」里跑就勾「终端」）；`录屏与系统录音（屏幕录制）` 同样勾上（截屏校验标题用）。
3. 检查环境：

```bash
cd wecom-group-rpa
./bin/wcbot check
# 期望输出：设备控制和数据访问（辅助功能）权限：已授权 ✓ / 企业微信：运行中，窗口 xxx 位置(x,y) 尺寸 1060x752
```

4. 复制配置：`cp config.example.json config.json`，复制消息：`cp message.example.json message.json`，群名单：写好 `groups.txt`（一行一个群名，800 行）。

## 二、界面锚点校准（只需做一次，约 2 分钟）

`config.json.layout` 里是相对企业微信窗口左上角的归一化坐标（0~1）：

| 字段 | 含义 | 默认值 |
|---|---|---|
| `searchBox` | 左侧聊天列表顶部搜索框中心 | `[0.25, 0.043]` |
| `firstResult` | 输入关键词后搜索结果第一行的中心 | `[0.27, 0.105]` |
| `inputBox` | 右侧会话输入框内空白处（打开普通客户群时） | `[0.66, 0.85]` |
| `headerRect` | 会话标题区域 `[x, y, w, h]`，打开前 OCR 核对群名用 | `[0.42, 0.0, 0.36, 0.09]` |
| `chatRect` | 会话消息区域 `[x, y, w, h]`（不含标题、输入框、右侧群成员栏），发送后 OCR 确认文字 / 比对画面变化用 | `[0.42, 0.08, 0.38, 0.66]` |

校准方法：
- 手动在企业微信里点开一个**普通客户群**，执行 `./bin/wcbot shot data/debug/calib.png`，用预览打开截图看搜索框、输入框位置是否与上表匹配（截图是 2 倍图，像素 ÷ 2 再 ÷ 窗口宽 1060、高 752 就是归一化值）。
- 用探针命令验证「搜索 → 打开第一条 → 标题校验」，**不会发任何消息**：

```bash
./bin/wcbot probe -c config.json "你的一个测试客户群全名"
# 通过：校验通过：标题命中「xxx」，并保存 data/debug/probe-opened.png
```

- 如果探针打开的不是目标群：看 `data/debug/probe-open.png`，把 `firstResult` 的 y 往下/往上调（每次 ±0.02 左右），再 probe，直到通过为止。
- `searchWaitMs / openWaitMs` 机器慢、网络慢时调到 1500~2000；`betweenGroupsMs` 是每个群之间的随机停顿区间（默认 3000~6000ms），按需调。

## 三、消息内容

`message.json`：

```json
{
  "text": "要发的文案",
  "images": ["assets/banner.png"],
  "files": []
}
```

- 发送顺序：文本 → 每张图片一条 → 每个文件一条。图片、文件路径相对 `message.json` 所在目录或写绝对路径。
- 图片走剪贴板贴图（等同截图后 ⌘V 发出的图片消息）；文件走剪贴板文件 URL 粘贴（等同 Finder 里 ⌘C 一个文件再 ⌘V）。
- **小程序卡片**在桌面端只能「转发原消息」：把小程序卡片先放到一个素材源会话里，把 `config.json` 的 `forward.enabled` 设为 `true`、填 `sourceChat`，并用截图按本机界面校准 `messagePoint / menuForwardPoint / dialogSearchBox / dialogFirstResult / dialogConfirm` 五个锚点。这一段默认关闭，没校准过不要开。

## 四、预演 → 试跑 → 全量

```bash
# 1) 预演：只打印计划，不动界面
./bin/wcbot run --dry -c config.json -g groups.txt -m message.json

# 2) 试跑 3 个群（强烈建议：先拿 2~3 个自己的测试群）
./bin/wcbot run -c config.json -g groups.txt -m message.json --limit 3

# 3) 确认测试群收到内容无误后，全量 800 群
./bin/wcbot run -c config.json -g groups.txt -m message.json
# 可选：--start 300 从第 301 个群开始；--limit 50 只跑 50 个；--no-verify 关闭 OCR 校验（不建议）
```

运行中：
- 菜单里的开始确认统一为**回复 `1`**（其他任意键取消）。
- 去重按「日期 + 消息指纹 + 群名」：**同一天、同一内容、同一个群不会重复发**，会记为「跳过」写进结果表；名单全部已发时会提示，回复 `1` 可强制重发（命令行加 `--force`）。改了文案或图片即视为新内容，当天可以再发一轮。
- **真实送达校验（不靠“回车就当成功”）**：
  - 文字发出后截屏 OCR 会话消息区（`layout.chatRect`），必须找到刚发的文案（全文或近似命中 ≥ `verify.lcsRatio`，默认 55%）才算成功；找不到记「未发送」并附截图路径，绝不写 sent.json，重跑会重试。
  - 图片/文件每发一条，比对发送前后的会话区画面变化（`verify.minDiffRatio`，默认 0.2%），画面没变即记「未发送」。
  - **人工打断防护**：每步前检测是否有非脚本产生的键鼠动作；有人操作时先等停手（最多 `pace.maxIdleWaitMs`，默认 15s），必要时重新 OCR 核对当前会话仍是目标群；发送时企微不在前台会自动拉回前台。等不到空闲就跳过该群并记「未发送」，不会硬发。
- 每个群的每一步都会打印日志与确认结果；截图在 `data/debug/`：`g<序号>-open.png`（打开后）、`-before.png`、`-after-text.png`、`-after-imgN.png`。结果表不再自动弹窗，菜单选 `9` 查看。
- **按住 Esc**：当前群处理完后安全停止。
- 中断后直接重跑同一条命令：`data/sent.json` 以「消息指纹 + 群名」记录已发，自动从没发的接着跑；换了文案则指纹变化，会视为新一轮。
- 明细在 `data/run-<时间戳>.csv`：序号、群名、结果、说明、耗时、时间。

## 五、已知边界

- 依赖 WeCom 桌面端 5.x 界面布局；版本大升级后先重跑 `shot` + `probe` 校准。
- 依赖「输入框回车即发送」的默认设置（企业微信默认 Enter 发送）。
- 群名必须能通过搜索框第一条命中；重名或前缀相近的群请写完整名称，或靠 OCR 校验兜底（不匹配就不发）。
- 运行期间不要动鼠标键盘；有弹窗（版本更新、审批提醒）会打断流程，OCR 校验会拦住发错群，但需要人看一眼日志里的失败项。
- 预计耗时：约每群 7~11 秒，800 群约 1.5~2.5 小时。
