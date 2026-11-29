#Requires -Version 5.1
<#
.SYNOPSIS
    批量检测 URL / 站点可用性，给出可解释的判定与导出报告。

.DESCRIPTION
    从文件或参数收取链接，用 curl 并行探测，再按内容特征判定：
    可用 / 慢 / 已跳转他站 / 需换协议 / 反爬拦截 / 域名停放 / 域名出售 / 已关站 / 不可达 等。
    支持控制台彩色表格、CSV、Markdown、JSON 四种输出。

.PARAMETER Path
    待检测的文本文件路径（从任意文本中抽取链接，自动去重）。

.PARAMETER Url
    直接给一个或多个链接，与 -Path 二选一。

.PARAMETER TimeoutSec
    单条探测的总超时秒数（默认取 config/settings.psd1）。

.PARAMETER ConnectTimeoutSec
    连接阶段超时秒数。

.PARAMETER Throttle
    并发数，默认 10。

.PARAMETER SlowSec
    超过该耗时即判为"可用但慢"，默认 8。

.PARAMETER UserAgent
    自定义 UA，默认模拟 Chrome。

.PARAMETER ExpectKeyword
    选填，期望页面出现的关键词；缺失则提示"内容与预期不符"（用于发现站点换皮）。

.PARAMETER NoAltScheme
    默认会在 http/https 之间自动回退；加此开关则关闭。

.PARAMETER OutCsv / OutMd / OutJson
    导出对应格式的报告文件。

.PARAMETER IncludeContext
    控制台输出额外显示链接所在的原文行。

.PARAMETER Quiet
    不打印逐行结果，只输出统计。

.PARAMETER PassThru
    把结果对象输出到管道。

.EXAMPLE
    .\linkcheck.ps1 -Path .\资源站.txt

.EXAMPLE
    .\linkcheck.ps1 -Url https://a.com,https://b.com -OutMd .\report.md

.EXAMPLE
    Get-Content .\清单.txt | .\linkcheck.ps1 -None   # 不推荐；请直接用 -Path
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Path,

    [string[]]$Url,

    [int]$TimeoutSec,
    [int]$ConnectTimeoutSec,
    [int]$Throttle,
    [int]$SlowSec,
    [string]$UserAgent,
    [string[]]$ExpectKeyword,

    [switch]$NoAltScheme,

    [string]$OutCsv,
    [string]$OutMd,
    [string]$OutJson,

    [switch]$IncludeContext,
    [switch]$Quiet,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
. (Join-Path (Join-Path $root 'lib') 'common.ps1')
. (Join-Path (Join-Path $root 'lib') 'probe.ps1')
. (Join-Path (Join-Path $root 'lib') 'classify.ps1')
. (Join-Path (Join-Path $root 'lib') 'report.ps1')

$settings = Import-PowerShellDataFile -Path (Join-Path (Join-Path $root 'config') 'settings.psd1')
$keywords = Import-PowerShellDataFile -Path (Join-Path (Join-Path $root 'config') 'keywords.psd1')

if (-not $PSBoundParameters.ContainsKey('TimeoutSec')) { $TimeoutSec = $settings.TimeoutSec }
if (-not $PSBoundParameters.ContainsKey('ConnectTimeoutSec')) { $ConnectTimeoutSec = $settings.ConnectTimeoutSec }
if (-not $PSBoundParameters.ContainsKey('Throttle')) { $Throttle = $settings.Throttle }
if (-not $PSBoundParameters.ContainsKey('SlowSec')) { $SlowSec = $settings.SlowSec }
if (-not $PSBoundParameters.ContainsKey('UserAgent')) { $UserAgent = $settings.UserAgent }
$useAltScheme = $settings.AltScheme -and (-not $NoAltScheme)

# ---------- 收取链接 ----------
$entries = @()
$sourceLabel = ''

if ($Url) {
    # 命令行传入的重复链接在这里合并，避免同一条 URL 被探测两遍
    $seenUrl = New-Object 'System.Collections.Generic.HashSet[string]'
    $entries = @($Url | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } |
            Where-Object { $seenUrl.Add($_) } |
            ForEach-Object {
                [pscustomobject]@{ Url = $_; Context = ''; Source = '(命令行)' }
            })
    $sourceLabel = '命令行参数'
} elseif ($Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Host ("找不到文件：{0}" -f $Path) -ForegroundColor Red
        exit 2
    }
    $text = Read-InputText -Path $Path
    $entries = Get-UrlFromText -Text ($text -split "`r?`n") -Source $Path
    $sourceLabel = $Path
}

if (-not $entries -or $entries.Count -eq 0) {
    Write-Host '没有解析到任何 http/https 链接。' -ForegroundColor Yellow
    Write-Host '用法示例： .\linkcheck.ps1 -Path .\清单.txt   或   .\linkcheck.ps1 -Url https://example.com' -ForegroundColor DarkGray
    exit 2
}

$entries = @($entries)
Write-Host ("开始检测 {0} 条链接（并发 {1}，超时 {2}s）…" -f $entries.Count, $Throttle, $TimeoutSec) -ForegroundColor DarkGray

$workDir = New-TempWorkDir
$altWorkDir = $null
$stopwatch = [Diagnostics.Stopwatch]::StartNew()
$results = New-Object 'System.Collections.Generic.List[object]'
$rawRecords = @()

try {
    # ---------- 第一轮：按批次探测 ----------
    $rawRecords = @(Invoke-CurlProbe -Url @($entries | ForEach-Object { $_.Url }) `
            -WorkDir $workDir -TimeoutSec $TimeoutSec -ConnectTimeoutSec $ConnectTimeoutSec `
            -Throttle $Throttle -MaxBodyBytes $settings.MaxBodyBytes -UserAgent $UserAgent)

    $contextFor = @{}
    foreach ($e in $entries) { $contextFor[$e.Url] = $e }

    # ---------- 判定 ----------
    $pendingAlt = New-Object 'System.Collections.Generic.List[object]'

    foreach ($rec in $rawRecords) {
        $body = Read-BodyText -Path $rec.BodyPath -MaxBytes $settings.MaxBodyReadBytes
        $verdict = Get-LinkVerdict -Probe $rec -Keywords $keywords -SlowSec $SlowSec `
            -Title $body.Title -BodyText $body.Text -ExpectKeyword $ExpectKeyword -OriginalUrl $rec.Url

        $entry = $contextFor[$rec.Url]
        $item = [pscustomobject]@{
            Url          = $rec.Url
            Verdict      = $verdict.Code
            VerdictLabel = $verdict.Label
            Severity     = $verdict.Severity
            HttpCode     = $rec.HttpCode
            FinalUrl     = $rec.FinalUrl
            Redirects    = $rec.Redirects
            RemoteIp     = $rec.RemoteIp
            Title        = $body.Title
            SizeKB       = [Math]::Round(($rec.SizeDownload / 1KB), 1)
            ElapsedSec   = [Math]::Round($rec.TimeTotal, 2)
            Note         = $verdict.Note
            Context      = if ($entry) { $entry.Context } else { '' }
            Source       = if ($entry) { $entry.Source } else { '' }
        }
        $results.Add($item)

        if ($useAltScheme -and $verdict.TryAlt) {
            $alt = ''
            if ($rec.Url -match '^http://') { $alt = ($rec.Url -replace '^http://', 'https://') }
            elseif ($rec.Url -match '^https://') { $alt = ($rec.Url -replace '^https://', 'http://') }
            if ($alt) {
                $pendingAlt.Add([pscustomobject]@{ Item = $item; Alt = $alt })
            }
        }
    }

    # ---------- 第二轮：协议回退（仅对连不上的链接） ----------
    if ($pendingAlt.Count -gt 0) {
        $altWorkDir = New-TempWorkDir -Prefix 'linkcheck_alt'
        $altRecords = @(Invoke-CurlProbe -Url @($pendingAlt | ForEach-Object { $_.Alt }) `
                -WorkDir $altWorkDir `
                -TimeoutSec $TimeoutSec -ConnectTimeoutSec $ConnectTimeoutSec `
                -Throttle ([Math]::Min($Throttle, $pendingAlt.Count)) -MaxBodyBytes $settings.MaxBodyBytes -UserAgent $UserAgent)

        $altByUrl = @{}
        foreach ($r in $altRecords) { $altByUrl[$r.Url] = $r }

        foreach ($p in $pendingAlt) {
            $altRec = $altByUrl[$p.Alt]
            if (-not $altRec) { continue }
            $altBody = Read-BodyText -Path $altRec.BodyPath -MaxBytes $settings.MaxBodyReadBytes
            $altVerdict = Get-LinkVerdict -Probe $altRec -Keywords $keywords -SlowSec $SlowSec `
                -Title $altBody.Title -BodyText $altBody.Text -ExpectKeyword $ExpectKeyword -OriginalUrl $altRec.Url

            if ($altVerdict.Severity -eq 'ok') {
                $p.Item.Verdict = 'OK_NEEDS_SCHEME'
                $p.Item.VerdictLabel = '可用（需换协议）'
                $p.Item.Severity = 'warn'
                $p.Item.Note = ('原链接协议不通，改用 {0} 正常' -f $p.Alt)
                $p.Item.HttpCode = $altRec.HttpCode
                $p.Item.Title = $altBody.Title
                $p.Item.ElapsedSec = [Math]::Round($altRec.TimeTotal, 2)
            }
        }
    }
} finally {
    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    if ($altWorkDir -and (Test-Path -LiteralPath $altWorkDir)) { Remove-Item -LiteralPath $altWorkDir -Recurse -Force -ErrorAction SilentlyContinue }
}

$stopwatch.Stop()
$outObj = $results.ToArray()

# ---------- 输出 ----------
if (-not $Quiet) {
    Write-LinkResultTable -Result $outObj -ShowContext:$IncludeContext
}
Write-LinkSummary -Result $outObj -ElapsedSecTotal $stopwatch.Elapsed.TotalSeconds

# 导出前确保目录存在
foreach ($target in @($OutCsv, $OutMd, $OutJson)) {
    if (-not $target) { continue }
    $dir = Split-Path -Parent $target
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
}

if ($OutCsv) {
    $csvRows = $outObj | Select-Object Url, VerdictLabel, Verdict, Severity, HttpCode, FinalUrl, Redirects, RemoteIp, Title, SizeKB, ElapsedSec, Note, Source
    $enc = if ($PSVersionTable.PSVersion.Major -ge 6) { 'utf8BOM' } else { 'UTF8' }
    $csvRows | Export-Csv -LiteralPath $OutCsv -NoTypeInformation -Encoding $enc
    Write-Host ("CSV 已写入：{0}" -f $OutCsv) -ForegroundColor DarkGray
}

if ($OutMd) {
    $mdText = ConvertTo-LinkMarkdown -Result $outObj -SourceLabel $sourceLabel -Generator 'LinkCheck'
    [IO.File]::WriteAllText($OutMd, $mdText, (New-Object 'System.Text.UTF8Encoding' $true))
    Write-Host ("Markdown 已写入：{0}" -f $OutMd) -ForegroundColor DarkGray
}

if ($OutJson) {
    $json = $outObj | Select-Object Url, Verdict, VerdictLabel, Severity, HttpCode, FinalUrl, Redirects, RemoteIp, Title, SizeKB, ElapsedSec, Note, Source |
    ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($OutJson, $json, (New-Object 'System.Text.UTF8Encoding' $false))
    Write-Host ("JSON 已写入：{0}" -f $OutJson) -ForegroundColor DarkGray
}

if ($PassThru) { $outObj | ForEach-Object { $_ } }

$failCount = @($outObj | Where-Object { $_.Severity -eq 'fail' }).Count
if ($failCount -gt 0) { exit 1 }
exit 0
