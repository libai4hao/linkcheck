#Requires -Version 5.1
<#
    LinkCheck - 输出渲染（控制台 / Markdown）
    说明：本文件被 linkcheck.ps1 点源加载，不单独执行。
#>

Set-StrictMode -Version Latest

function Get-SeverityColor {
    param([string]$Severity)
    switch ($Severity) {
        'ok' { return 'Green' }
        'warn' { return 'Yellow' }
        default { return 'Red' }
    }
}

function Write-LinkResultTable {
    <#
        .SYNOPSIS
        在控制台打印带颜色的结果表。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Result,
        [switch]$ShowContext
    )

    if (-not $Result -or $Result.Count -eq 0) { return }

    $wVerdict = 16
    $wHttp = 5
    $wTime = 7
    $wTitle = 30

    $header = (Format-Cell '判定' $wVerdict) + ' ' + (Format-Cell 'HTTP' $wHttp) + ' ' +
    (Format-Cell '用时' $wTime) + ' ' + (Format-Cell '页面标题' $wTitle) + '  链接'
    Write-Host $header -ForegroundColor DarkGray
    Write-Host ('-' * [Math]::Min(120, $header.Length)) -ForegroundColor DarkGray

    foreach ($r in $Result) {
        $http = if ($r.HttpCode) { [string]$r.HttpCode } else { '-' }
        $time = if ($r.ElapsedSec) { ('{0:N1}s' -f $r.ElapsedSec) } else { '-' }
        $title = if ($r.Title) { $r.Title } else { '' }

        $color = Get-SeverityColor -Severity $r.Severity
        $line = (Format-Cell $r.VerdictLabel $wVerdict) + ' ' +
        (Format-Cell $http $wHttp) + ' ' +
        (Format-Cell $time $wTime) + ' ' +
        (Format-Cell $title $wTitle) + '  '
        Write-Host $line -ForegroundColor $color -NoNewline
        Write-Host $r.Url -ForegroundColor DarkCyan

        if ($r.Note) {
            Write-Host ((' ' * ($wVerdict + $wHttp + $wTime + $wTitle + 6)) + ('└ ' + $r.Note)) -ForegroundColor DarkGray
        }
        if ($ShowContext -and $r.Context) {
            $ctx = $r.Context
            if ($ctx.Length -gt 100) { $ctx = $ctx.Substring(0, 99) + '…' }
            Write-Host ((' ' * ($wVerdict + $wHttp + $wTime + $wTitle + 6)) + ('原文：' + $ctx)) -ForegroundColor DarkGray
        }
    }
}

function Write-LinkSummary {
    <#
        .SYNOPSIS
        打印统计摘要。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Result,
        [int]$ElapsedSecTotal = 0
    )

    $total = $Result.Count
    $ok = @($Result | Where-Object { $_.Severity -eq 'ok' }).Count
    $warn = @($Result | Where-Object { $_.Severity -eq 'warn' }).Count
    $fail = @($Result | Where-Object { $_.Severity -eq 'fail' }).Count

    Write-Host ''
    Write-Host ("合计 {0} 条：可用 {1}，需注意 {2}，失效 {3}" -f $total, $ok, $warn, $fail) -NoNewline
    if ($ElapsedSecTotal -gt 0) { Write-Host ("（耗时 {0:N1} 秒）" -f $ElapsedSecTotal) -ForegroundColor DarkGray } else { Write-Host '' }

    if ($fail -gt 0) {
        Write-Host '失效清单：' -ForegroundColor Red
        foreach ($r in ($Result | Where-Object { $_.Severity -eq 'fail' })) {
            Write-Host ('  - {0}  {1}  {2}' -f $r.VerdictLabel, $r.Url, $r.Note) -ForegroundColor Red
        }
    }
}

function ConvertTo-LinkMarkdown {
    <#
        .SYNOPSIS
        把结果集转成 Markdown 报告文本。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Result,
        [string]$SourceLabel = '',
        [string]$Generator = 'LinkCheck'
    )

    $sb = New-Object 'System.Text.StringBuilder'
    $total = $Result.Count
    $ok = @($Result | Where-Object { $_.Severity -eq 'ok' }).Count
    $warn = @($Result | Where-Object { $_.Severity -eq 'warn' }).Count
    $fail = @($Result | Where-Object { $_.Severity -eq 'fail' }).Count

    [void]$sb.AppendLine('# 链接可用性报告')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('- 生成时间：{0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
    [void]$sb.AppendLine(('- 生成工具：{0}' -f $Generator))
    if ($SourceLabel) { [void]$sb.AppendLine(('- 检查来源：{0}' -f $SourceLabel)) }
    [void]$sb.AppendLine(('- 结果统计：共 {0} 条 / 可用 {1} / 需注意 {2} / 失效 {3}' -f $total, $ok, $warn, $fail))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| # | 判定 | HTTP | 用时 | 页面标题 | 链接 | 备注 |')
    [void]$sb.AppendLine('|---|------|------|------|----------|------|------|')

    $i = 0
    foreach ($r in $Result) {
        $i++
        $title = ($r.Title -replace '\|', '\|')
        if (-not $title) { $title = '-' }
        $note = ($r.Note -replace '\|', '\|')
        if (-not $note) { $note = '-' }
        $http = if ($r.HttpCode) { $r.HttpCode } else { '-' }
        $time = if ($r.ElapsedSec) { ('{0:N1}s' -f $r.ElapsedSec) } else { '-' }
        [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} |' -f $i, $r.VerdictLabel, $http, $time, $title, $r.Url, $note))
    }

    if ($fail -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## 失效清单')
        [void]$sb.AppendLine('')
        foreach ($r in ($Result | Where-Object { $_.Severity -eq 'fail' })) {
            [void]$sb.AppendLine(('- `{0}` — {1}：{2}' -f $r.Url, $r.VerdictLabel, $r.Note))
        }
    }

    return $sb.ToString()
}
