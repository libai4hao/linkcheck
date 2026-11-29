# LinkCheck

批量检测链接 / 站点可用性的命令行工具。从任意文本里抽出链接，并发抓取，再按页面内容特征给出**能解释原因**的判定（可用、慢、跳转他站、域名停放、域名出售、已关站、被墙、反爬拦截……），支持彩色表格、CSV、Markdown、JSON 四种输出。

面向的场景：资源站清单、订阅源、友链、文档里的外链批量体检——重点是"这条链接到底是死了还是只是我这边网络不行"，而不是只给一个 HTTP 状态码。

## 目录结构

```
linkcheck/
├─ linkcheck.ps1            入口脚本（唯一命令行入口）
├─ lib/
│  ├─ common.ps1            链接抽取、主域判定、编码识别、显示宽度
│  ├─ probe.ps1             探测引擎（curl 并行，配置文件规避引号转义）
│  ├─ classify.ps1          判定规则（把观测映射成可解释结论）
│  └─ report.ps1            控制台表格 / Markdown 渲染
├─ config/
│  ├─ settings.psd1         超时、并发、UA、慢阈值等默认参数
│  └─ keywords.psd1         关站 / 出售 / 停放 / 反爬 关键词表
├─ tests/
│  └─ self-test.ps1         自检（不依赖 Pester，离线可跑）
├─ samples/
│  └─ sample-list.txt       示例输入
├─ docs/
│  └─ 判定规则.md           判定码与依据
└─ out/                    本地输出目录（已 gitignore）
```

## 快速开始

```powershell
# 检测一个清单文件（自动抽链接、去重、保留原文上下文）
.\linkcheck.ps1 -Path .\samples\sample-list.txt

# 直接给链接（多个用逗号分隔）
.\linkcheck.ps1 -Url "https://example.com/,https://www.wikipedia.org/"

# 导出报告
.\linkcheck.ps1 -Path .\清单.txt -OutMd .\out\报告.md -OutCsv .\out\结果.csv -OutJson .\out\结果.json

# 只想要结果对象，自己在管道里处理
$rows = .\linkcheck.ps1 -Path .\清单.txt -Quiet -PassThru
$rows | Where-Object Severity -eq 'fail' | Select-Object Url, VerdictLabel

# 检查"站点是不是换皮了"：要求页面必须出现某个词
.\linkcheck.ps1 -Url "https://www.wikipedia.org/" -ExpectKeyword "Wikipedia"
```

要求 PowerShell 5.1 或 7.x；探测依赖 `curl`（Windows 10 1803+ 自带 `C:\Windows\System32\curl.exe`，Linux/macOS 自带）。

## 参数

| 参数 | 说明 |
|---|---|
| `-Path` | 待检测的文本文件，自动从中抽取 `http/https` 链接 |
| `-Url` | 直接给链接，逗号分隔 |
| `-TimeoutSec` | 单条总超时，默认 20 |
| `-ConnectTimeoutSec` | 连接阶段超时，默认 8 |
| `-Throttle` | 并发数，默认 10 |
| `-SlowSec` | 超过该耗时判为"可用（慢）"，默认 8 |
| `-UserAgent` | 自定义 UA，默认模拟 Chrome 131 |
| `-ExpectKeyword` | 期望页面出现的关键词（可多个），缺失则判"内容与预期不符" |
| `-NoAltScheme` | 关闭 http/https 之间的自动回退（默认开启） |
| `-OutCsv` / `-OutMd` / `-OutJson` | 导出报告，目录不存在会自动创建 |
| `-IncludeContext` | 表格里额外显示链接所在的那行原文 |
| `-Quiet` | 不打印逐行结果，只输出统计 |
| `-PassThru` | 把结果对象输出到管道 |

## 退出码

| 码 | 含义 |
|---|---|
| 0 | 没有 `fail` 级结果 |
| 1 | 至少一条 `fail`（失效 / 不可达 / 停放…）——适合放进 CI 或定时任务 |
| 2 | 用法错误、文件不存在、没解析到链接 |

## 判定一览

完整规则见 `docs/判定规则.md`，摘要：

| 判定 | 典型依据 |
|---|---|
| 可用 | 2xx/3xx + 正文正常 |
| 可用（慢） | 2xx 但耗时超过 `-SlowSec`，或超时前已收到响应头与正文 |
| 可用（提前结束） | curl 18：服务器提前断流，但正文完整 |
| 可用（超大） | 响应体超过单条上限（默认 512KB）未完整下载，备注保留 HTTP 状态与类型 |
| 可用（需换协议） | 原协议连不上，http/https 另一侧正常 |
| 已跳转他站 | 跟随跳转后落到另一个注册域（如 site-a.example → site-b.example） |
| 内容与预期不符 | 指定了 `-ExpectKeyword` 但页面没有 |
| 反爬拦截 | 403/401 且命中 Cloudflare 等防护页特征 |
| 需浏览器验证 | 首页只是裸 JS 挑战壳，没有可读内容 |
| 域名停放 | 命中 parklogic / sedo / 停放模板特征 |
| 域名出售 | 页面写着 "This domain is for sale" / 域名出售 |
| 已关站 | 命中"网站已永久关闭"等公告 |
| 页面不存在 | 404/410（站点本身可能还活着） |
| 域名解析失败 | curl 6 |
| 连接失败 | curl 7（被墙 / 下线 / 端口不通） |
| 连接被重置 | curl 55/56 |
| 超时 | curl 28 且没拿到正文 |
| TLS 异常 | curl 35/60 |

## 设计取舍

- **清单编码自动识别**：BOM → 严格 UTF-8 解码 → GB18030/GBK 回退。Windows 上另存为 ANSI 的清单不会再整篇乱码，非 Windows 平台缺代码页时按 UTF-8 降级并在 `Encoding` 字段标明。
- **关键词只看可见文本**：先去掉 `<script>` / `<style>` / 注释再匹配，正文里引用的代码或注释不会把站点误判成"已关站 / 域名出售"。
- **"需浏览器验证"要求脚本占比**：除了可见文字少，还要求脚本片段超过正文一半，正常小页面挂一行统计脚本不会被当成 JS 壳。
- **单条落盘上限 512KB**：关键词判定只用开头一段，512KB 足够，长清单不会把临时目录撑到几百 MB。超限时备注里仍保留 HTTP 状态、内容类型与已下载字节。
- **用 curl 而不是 Invoke-WebRequest**：curl 的退出码能区分 DNS、TCP、TLS、重置、超时，HTTP 客户端往往只会抛一句笼统的异常。
- **每条 URL 生成一个 curl 配置文件**（`curl -K`）：Windows 下 `Start-Process` 传含空格/引号的参数极易出错，配置文件把 UA、Header、超时、写出口径都固化下来。
- **并发靠多进程**：`Start-Process` 起一批 curl 再 `WaitForExit`，在 5.1 和 7.x 上行为一致，不依赖 `ForEach-Object -Parallel`。
- **判定不等于状态码**：200 也可能是停放页、出售页、JS 壳；这些只有看正文才认得出来。
- **被墙 ≠ 失效**：`连接失败` / `超时` 只说明本机不可达，报告会保留原始证据（退出码、远端 IP、耗时），由使用者判断是否要挂代理。

## 已知限制

1. 不执行 JS，纯前端渲染（SPA）的站点只能判到"需浏览器验证"。
2. Cloudflare 类的浏览器挑战对脚本必然返回 403，这类站点建议人工在浏览器确认。
3. 停放页识别依赖关键词表，冷门模板可能漏判；遇到可往 `config/keywords.psd1` 里补。
4. 只做浅层可达性判断，不验证页面内的功能是否可用。

## 自检

```powershell
pwsh   -File .\tests\self-test.ps1            # 离线断言（42 项）
pwsh   -File .\tests\self-test.ps1 -Live      # 追加两条联网用例
powershell -File .\tests\self-test.ps1         # 5.1 兼容性
```

## 编码约定

- 所有 `.ps1` / `.psd1` 统一 UTF-8 **带 BOM**、CRLF 行尾：5.1 读无 BOM 的中文脚本会乱码。
- 报告导出：CSV/Markdown 带 BOM（Excel/记事本直接打开），JSON 不带 BOM。

## 版本

- 0.1.0 (2026-11-16)：首个版本。链接抽取、并发探测、14 类判定、协议回退、CSV/MD/JSON 导出、35 项自检。
- 0.1.1 (2026-11-29)：清单编码自动识别（BOM/UTF-8/GB18030），代码页不可用时降级；关键词只看可见文本、JS 壳要求脚本占比；单条落盘上限降到 512KB 并保留超限证据；`-Url` 去重；curl 配置值转义、进程句柄释放。自检 42 项。

## 许可证

MIT，见 [LICENSE](LICENSE)。
