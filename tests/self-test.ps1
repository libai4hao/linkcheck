#Requires -Version 5.1
<#
    LinkCheck 自检脚本（不依赖 Pester）
    用法：
        pwsh -File .\tests\self-test.ps1             # 只跑离线断言
        pwsh -File .\tests\self-test.ps1 -Live       # 额外跑两条联网用例
#>
[CmdletBinding()]
param([switch]$Live)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

. (Join-Path (Join-Path $root 'lib') 'common.ps1')
. (Join-Path (Join-Path $root 'lib') 'probe.ps1')
. (Join-Path (Join-Path $root 'lib') 'classify.ps1')
. (Join-Path (Join-Path $root 'lib') 'report.ps1')

$keywords = Import-PowerShellDataFile -Path (Join-Path (Join-Path $root 'config') 'keywords.psd1')

$script:pass = 0
$script:fail = 0

function Assert-True {
    param([bool]$Condition, [string]$Name, [string]$Detail = '')
    if ($Condition) {
        $script:pass++
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    } else {
        $script:fail++
        Write-Host ("  [FAIL] {0} {1}" -f $Name, $Detail) -ForegroundColor Red
    }
}

function New-FakeProbe {
    param(
        [int]$ExitCode = 0,
        [string]$HttpCode = '200',
        [string]$FinalUrl = 'https://example.com/',
        [double]$TimeTotal = 1.5,
        [long]$BodyBytes = 5000,
        [string]$ErrorText = ''
    )
    return [pscustomobject]@{
        Url          = 'https://example.com/'
        ExitCode     = $ExitCode
        HttpCode     = $HttpCode
        FinalUrl     = $FinalUrl
        Redirects    = '0'
        RemoteIp     = '1.2.3.4'
        TimeTotal    = $TimeTotal
        SizeDownload = $BodyBytes
        ContentType  = 'text/html'
        ErrorText    = $ErrorText
        BodyPath     = ''
        BodyBytes    = $BodyBytes
    }
}

Write-Host '== 1. 链接抽取 ==' -ForegroundColor Cyan
$text = @(
    '示例站点：https://www.example.org/',
    '示例站点二：http://second.example/library/a/   ',
    '重复一条 https://www.example.org/',
    '句子里的链接（https://example.com/a?b=c）结尾。',
    '没有链接的一行'
)
$found = @(Get-UrlFromText -Text $text)
Assert-True ($found.Count -eq 3) '抽取数量=3（去重、去掉中文标点）' ("实际 $($found.Count)")
Assert-True ($found[0].Url -eq 'https://www.example.org/') '首个链接正确' $found[0].Url
Assert-True ($found[2].Url -eq 'https://example.com/a?b=c') '保留 query 且去掉右括号' $found[2].Url
Assert-True ($found[0].Context -match '示例站点') '保留原文上下文'

Write-Host '== 2. 主域判定 ==' -ForegroundColor Cyan
Assert-True ((Get-RegistrableDomain 'www.bbc.co.uk') -eq 'bbc.co.uk') 'bbc.co.uk 两级后缀'
Assert-True ((Get-RegistrableDomain 'a.b.example.com') -eq 'example.com') '普通二级域'
Assert-True ((Get-RegistrableDomain 'shop.example.com.cn') -eq 'example.com.cn') 'com.cn'
Assert-True ((Get-RegistrableDomain '192.168.1.1') -eq '192.168.1.1') 'IP 原样返回'
Assert-True ((Get-RegistrableDomain 'localhost') -eq 'localhost') '单标签'

Write-Host '== 3. 显示宽度 ==' -ForegroundColor Cyan
Assert-True ((Get-DisplayWidth 'abc') -eq 3) 'ASCII 宽度'
Assert-True ((Get-DisplayWidth '可用') -eq 4) '中文按 2 计'
$cell = Format-Cell '可用性判定' 8
Assert-True ((Get-DisplayWidth $cell) -eq 8) '补位后宽度对齐' $cell
Assert-True ((Format-Cell ('x' * 20) 10).EndsWith('…')) '超长截断带省略号'

Write-Host '== 4. 判定规则 ==' -ForegroundColor Cyan
$v = Get-LinkVerdict -Probe (New-FakeProbe -ExitCode 6) -Keywords $keywords
Assert-True ($v.Code -eq 'DNS_FAIL' -and $v.Severity -eq 'fail') 'curl 6 -> DNS 失败'

$v = Get-LinkVerdict -Probe (New-FakeProbe -ExitCode 7 -HttpCode '000') -Keywords $keywords
Assert-True ($v.Code -eq 'UNREACHABLE' -and $v.TryAlt) 'curl 7 -> 连接失败且可试换协议'

$v = Get-LinkVerdict -Probe (New-FakeProbe -ExitCode 28 -HttpCode '000') -Keywords $keywords
Assert-True ($v.Code -eq 'TIMEOUT') 'curl 28 -> 超时'

$v = Get-LinkVerdict -Probe (New-FakeProbe -ExitCode 18 -HttpCode '200') -Keywords $keywords -BodyText '<html>ok</html>'
Assert-True ($v.Code -eq 'OK_TRUNCATED' -and $v.Severity -eq 'ok') 'curl 18 -> 可用（提前结束）'

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html><body>This domain is for sale</body></html>'
Assert-True ($v.Code -eq 'FOR_SALE') '出售页 -> 域名出售'

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html>示例站点-网站已永久关闭</html>'
Assert-True ($v.Code -eq 'CLOSED') '关站公告 -> 已关闭'

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html>redirecting to router.parklogic.com</html>'
Assert-True ($v.Code -eq 'PARKED') 'parklogic -> 域名停放'

$v = Get-LinkVerdict -Probe (New-FakeProbe -HttpCode '403') -Keywords $keywords -BodyText '<title>Attention Required! | Cloudflare</title>'
Assert-True ($v.Code -eq 'BLOCKED' -and $v.Severity -eq 'warn') '403 + Cloudflare -> 反爬拦截'

$v = Get-LinkVerdict -Probe (New-FakeProbe -HttpCode '404') -Keywords $keywords -BodyText '<html>not found</html>'
Assert-True ($v.Code -eq 'NOT_FOUND' -and $v.Severity -eq 'warn') '404 -> 页面不存在（站点在）'

$v = Get-LinkVerdict -Probe (New-FakeProbe -TimeTotal 39.5) -Keywords $keywords -BodyText '<html>ok</html>'
Assert-True ($v.Code -eq 'SLOW' -and $v.Severity -eq 'warn') '耗时 39.5s -> 可用（慢）'

$v = Get-LinkVerdict -Probe (New-FakeProbe -HttpCode '403' -FinalUrl 'https://site-b.example/') -Keywords $keywords -BodyText '<title>Attention Required! | Cloudflare</title>' -OriginalUrl 'https://site-a.example/'
Assert-True ($v.Code -eq 'BLOCKED' -and $v.Note -match 'site-b') '403 且已跳转他站 -> 备注目标域' $v.Note

$v = Get-LinkVerdict -Probe (New-FakeProbe -FinalUrl 'https://site-b.example/') -Keywords $keywords -BodyText '<html>ok</html>' -OriginalUrl 'https://example.com/'
Assert-True ($v.Code -eq 'MOVED') '跳到别的注册域 -> 已跳转他站' ("实际 $($v.Code)")

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html>某导航页</html>' -ExpectKeyword @('示例关键词')
Assert-True ($v.Code -eq 'CONTENT_CHANGED') '期望关键词缺失 -> 内容与预期不符'

$v = Get-LinkVerdict -Probe (New-FakeProbe -BodyBytes 475) -Keywords $keywords -Title 'Loading...' -BodyText '<html>Loading...</html>'
Assert-True ($v.Code -eq 'JS_SHELL') '475 字节 Loading 壳页 -> 需浏览器'

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html>普通页面</html>'
Assert-True ($v.Code -eq 'OK' -and $v.Severity -eq 'ok') '正常页面 -> 可用'

Write-Host '== 5. 编码识别 ==' -ForegroundColor Cyan
$tmpDir = New-TempWorkDir -Prefix 'lc_test'
$utf8File = Join-Path $tmpDir 'u8.html'
[IO.File]::WriteAllText($utf8File, '<html><head><title>中文标题</title></head><body>内容</body></html>', (New-Object 'System.Text.UTF8Encoding' $false))
$info = Read-BodyText -Path $utf8File
Assert-True ($info.Title -eq '中文标题') 'UTF-8 标题解析' $info.Title

$gbkFile = Join-Path $tmpDir 'gbk.html'
$gbk = [Text.Encoding]::GetEncoding(936)
[IO.File]::WriteAllText($gbkFile, '<html><head><meta charset="gbk"><title>国标标题</title></head></html>', $gbk)
$info2 = Read-BodyText -Path $gbkFile
Assert-True ($info2.Title -eq '国标标题') 'GBK 标题解析' $info2.Title
Assert-True ($info2.Encoding -eq 'gbk') '编码标记为 gbk'
Remove-Item -LiteralPath $tmpDir -Recurse -Force

Write-Host '== 6. 输入清单编码 ==' -ForegroundColor Cyan
$inputDir = New-TempWorkDir -Prefix 'lc_input'
$legacyEnc = Get-LegacyEncoding
if ($legacyEnc) {
    $gbkInput = Join-Path $inputDir 'gbk-list.txt'
    [IO.File]::WriteAllText($gbkInput, "资源站清单：https://example.com/a`r`n中文说明", $legacyEnc)
    $gbkText = Read-InputText -Path $gbkInput
    Assert-True ($gbkText -match '资源站清单') 'GBK 清单按回退编码读出中文'
    Assert-True (@(Get-UrlFromText -Text ($gbkText -split "`r?`n") -Source $gbkInput).Count -eq 1) 'GBK 清单仍能抽出链接'
} else {
    Write-Host '  [SKIP] 当前平台无代码页支持，跳过 GBK 用例' -ForegroundColor DarkGray
}
$bomInput = Join-Path $inputDir 'bom-list.txt'
[IO.File]::WriteAllText($bomInput, "UTF-8 带 BOM：https://example.com/b`r`n", (New-Object System.Text.UTF8Encoding($true)))
$bomText = Read-InputText -Path $bomInput
Assert-True ($bomText[0] -ne [char]0xFEFF) 'BOM 不被当成正文'
Assert-True ($bomText -match 'UTF-8 带 BOM') 'BOM 清单中文正常'
Remove-Item -LiteralPath $inputDir -Recurse -Force

Write-Host '== 7. 关键词与体积上限 ==' -ForegroundColor Cyan
$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html><body>正常站点<!-- 本站已关站 --></body></html>'
Assert-True ($v.Code -eq 'OK') '注释里的关站字样不误判' ("实际 $($v.Code)")

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText ('<html><body>' + ('正常内容 ' * 80) + '<script>var t = "域名出售"</script></body></html>')
Assert-True ($v.Code -eq 'OK') '脚本里的关键词不误判' ("实际 $($v.Code)")

$v = Get-LinkVerdict -Probe (New-FakeProbe) -Keywords $keywords -BodyText '<html><body><h1>本站已关闭</h1></body></html>'
Assert-True ($v.Code -eq 'CLOSED') '可见文本里的关站字样仍命中' ("实际 $($v.Code)")

$v = Get-LinkVerdict -Probe (New-FakeProbe -ExitCode 63 -HttpCode '200') -Keywords $keywords
Assert-True ($v.Code -eq 'OK_OVERSIZE' -and $v.Note -match 'HTTP 200' -and $v.Note -match '未完整下载') '体积超限保留 HTTP 证据' $v.Note

$v = Get-LinkVerdict -Probe (New-FakeProbe -BodyBytes 577) -Keywords $keywords -Title 'Example Domain' -BodyText '<html><body><p>This domain is for use in documentation examples.</p><script src=/s.js></script></body></html>'
Assert-True ($v.Code -eq 'OK') '正常小页面带一行脚本不算 JS 壳页' ("实际 $($v.Code)")

$v = Get-LinkVerdict -Probe (New-FakeProbe -BodyBytes 1000) -Keywords $keywords -BodyText ('<html><body><script>' + ('var t=1;' * 120) + '</script></body></html>')
Assert-True ($v.Code -eq 'JS_SHELL') '整页脚本仍判 JS 壳页' ("实际 $($v.Code)")

$escaped = ConvertTo-CurlConfigValue 'Mozilla "x" \ y'
Assert-True ($escaped -eq 'Mozilla \"x\" \\ y') 'curl 配置值转义引号与反斜杠' $escaped

if ($Live) {
    Write-Host '== 8. 联网用例 ==' -ForegroundColor Cyan
    $liveDir = New-TempWorkDir -Prefix 'lc_live'
    $rec = @(Invoke-CurlProbe -Url @('https://example.com/', 'https://linkcheck-demo-gone.invalid/') -WorkDir $liveDir -TimeoutSec 25 -Throttle 2)
    $ok = Get-LinkVerdict -Probe $rec[0] -Keywords $keywords -BodyText (Read-BodyText -Path $rec[0].BodyPath).Text
    $bad = Get-LinkVerdict -Probe $rec[1] -Keywords $keywords -BodyText (Read-BodyText -Path $rec[1].BodyPath).Text
    Assert-True ($ok.Severity -eq 'ok') '联网：正常站点判为可用' ("实际 $($ok.Code)")
    Assert-True ($bad.Severity -eq 'fail' -or $bad.Code -eq 'JS_SHELL') '联网：失效站点判为异常' ("实际 $($bad.Code)")
    Remove-Item -LiteralPath $liveDir -Recurse -Force
}

Write-Host ''
if ($script:fail -eq 0) {
    Write-Host ("全部通过：{0} 项" -f $script:pass) -ForegroundColor Green
    exit 0
} else {
    Write-Host ("失败 {0} 项 / 通过 {1} 项" -f $script:fail, $script:pass) -ForegroundColor Red
    exit 1
}
