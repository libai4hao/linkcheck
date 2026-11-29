#Requires -Version 5.1
<#
    LinkCheck - 判定规则
    说明：本文件被 linkcheck.ps1 点源加载，不单独执行。
#>

Set-StrictMode -Version Latest

function Get-ContentFlag {
    <#
        .SYNOPSIS
        在正文/标题里查关键词，命中返回第一个匹配的词，否则空串。
    #>
    param(
        [string]$HaystackLower,
        [string]$TitleLower,
        [string[]]$Words
    )
    if (-not $Words) { return '' }
    foreach ($w in $Words) {
        if ([string]::IsNullOrWhiteSpace($w)) { continue }
        $needle = $w.ToLowerInvariant()
        if ($HaystackLower.Contains($needle) -or $TitleLower.Contains($needle)) { return $w }
    }
    return ''
}

function ConvertTo-VisibleText {
    <#
        .SYNOPSIS
        去掉脚本/样式/注释与标签，得到用于关键词判定的可见文本。
        关键词只看可见文本，避免正文里引用的代码、注释造成误判。
    #>
    param(
        [string]$BodyText,
        [int]$MaxChars = 12000
    )
    if (-not $BodyText) { return '' }
    $t = $BodyText -replace '(?is)<script.*?</script>', ' '
    $t = $t -replace '(?is)<style.*?</style>', ' '
    $t = $t -replace '(?is)<!--.*?-->', ' '
    $t = $t -replace '<[^>]+>', ' '
    $t = $t -replace '&nbsp;', ' '
    $t = $t -replace '\s+', ' '
    $t = $t.Trim()
    if ($t.Length -gt $MaxChars) { $t = $t.Substring(0, $MaxChars) }
    return $t
}

function Get-LinkVerdict {
    <#
        .SYNOPSIS
        根据一次探测的原始观测结果给出判定。
        .PARAMETER Probe
        Invoke-CurlProbe 返回的单条记录。
        .PARAMETER Keywords
        关键词表（来自 config/keywords.psd1）。
        .PARAMETER SlowSec
        超过该耗时视为"慢"。
        .PARAMETER ExpectKeyword
        可选：期望页面上出现的关键词，缺失则提示内容可能已变。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Probe,
        [hashtable]$Keywords = @{},
        [int]$SlowSec = 8,
        [string]$Title = '',
        [string]$BodyText = '',
        [string[]]$ExpectKeyword = @(),
        [string]$OriginalUrl = ''
    )

    $lowTitle = ''
    if ($Title) { $lowTitle = $Title.ToLowerInvariant() }
    # 关键词判定只看可见文本（去脚本/样式/注释），正文里引用的代码不会误伤
    $visible = ''
    if ($BodyText) { $visible = ConvertTo-VisibleText -BodyText $BodyText }
    $lowVisible = $visible.ToLowerInvariant()
    # 脚本片段总长度：用于区分“正常小页面带个统计脚本”和“整页都是 JS 的验证壳”
    $scriptChars = 0
    if ($BodyText) {
        foreach ($m in [regex]::Matches($BodyText, '(?is)<script.*?</script>')) {
            $scriptChars += $m.Value.Length
        }
    }

    $out = [pscustomobject]@{
        Code     = 'UNKNOWN'
        Label    = '未知'
        Severity = 'fail'
        Note     = ''
        TryAlt   = $false
    }

    $exit = $Probe.ExitCode
    $truncated = $false

    if ($exit -ne 0) {
        # curl 18 = 传输被提前结束，但内容通常已拿到，继续走 HTTP 判定
        if ($exit -eq 18) {
            $truncated = $true
        } elseif ($exit -eq 63) {
            $out.Code = 'OK_OVERSIZE'
            $out.Label = '可用（超大）'
            $out.Severity = 'ok'
            # curl 因体积上限中止时仍会输出 write-out，把 HTTP 状态/类型留在结论里当证据
            $evidence = @()
            if ($Probe.HttpCode) { $evidence += ('HTTP ' + [string]$Probe.HttpCode) }
            if ($Probe.ContentType) { $evidence += ([string]$Probe.ContentType) }
            if ($Probe.SizeDownload -gt 0) { $evidence += ('已下载 {0:N0} 字节' -f $Probe.SizeDownload) }
            $detail = if ($evidence.Count -gt 0) { ($evidence -join '，') + '；' } else { '' }
            $out.Note = ($detail + '响应体超过体积上限，未完整下载（可调大 MaxBodyBytes）')
            return $out
        } else {
            switch ($exit) {
                6 {
                    $out.Code = 'DNS_FAIL'
                    $out.Label = '域名解析失败'
                    $out.Note = '域名已不存在或解析不到'
                }
                7 {
                    $out.Code = 'UNREACHABLE'
                    $out.Label = '连接失败'
                    $out.Note = 'TCP 无法建立（被墙 / 下线 / 端口不通）'
                    $out.TryAlt = $true
                }
                28 {
                    $code28 = 0
                    $has28 = $false
                    if ($Probe.HttpCode) { $has28 = [int]::TryParse([string]$Probe.HttpCode, [ref]$code28) }
                    if ($has28 -and $code28 -ge 200 -and $code28 -lt 400 -and $Probe.BodyBytes -gt 0) {
                        # 响应头已到、正文没读完：站点是活的，只是慢
                        $out.Code = 'SLOW'
                        $out.Label = '可用（慢）'
                        $out.Note = ('{0:N1} 秒内未下载完（已收到 HTTP {1}）' -f $Probe.TimeTotal, $code28)
                        $out.Severity = 'warn'
                    } else {
                        $out.Code = 'TIMEOUT'
                        $out.Label = '超时'
                        $out.Note = '超过设定时限仍无完整响应'
                        $out.TryAlt = $true
                    }
                }
                35 {
                    $out.Code = 'TLS_ERROR'
                    $out.Label = 'TLS 握手失败'
                    $out.Note = '证书或协议版本问题'
                    $out.TryAlt = $true
                }
                55 {
                    $out.Code = 'RESET'
                    $out.Label = '连接被重置'
                    $out.Note = '发送数据时连接被中断（常见于被阻断）'
                    $out.TryAlt = $true
                }
                56 {
                    $out.Code = 'RESET'
                    $out.Label = '连接被重置'
                    $out.Note = '接收数据失败（常见于被阻断）'
                    $out.TryAlt = $true
                }
                60 {
                    $out.Code = 'TLS_ERROR'
                    $out.Label = '证书校验失败'
                    $out.Note = '证书不受信任'
                    $out.TryAlt = $true
                }
                default {
                    $out.Code = 'REQUEST_ERROR'
                    $out.Label = '请求失败'
                    $out.Note = if ($Probe.ErrorText) { $Probe.ErrorText } else { "curl 退出码 $exit" }
                }
            }
            return $out
        }
    }

    $code = 0
    $hasCode = $false
    if ($Probe.HttpCode) {
        $tmp = 0
        if ([int]::TryParse([string]$Probe.HttpCode, [ref]$tmp)) {
            $code = $tmp
            $hasCode = $true
        }
    }

    if (-not $hasCode) {
        $out.Code = 'NO_RESPONSE'
        $out.Label = '无有效响应'
        $out.Note = if ($Probe.ErrorText) { $Probe.ErrorText } else { '未取到 HTTP 状态码' }
        return $out
    }

    # 跳转判定要在 4xx 之前算出来，防护页常出现在跳转后的目标站
    $domainChanged = $false
    $finalDomain = ''
    $origHost = Get-UrlHost -Url $OriginalUrl
    $finalHost = Get-UrlHost -Url $Probe.FinalUrl
    if ($origHost -and $finalHost -and $origHost -ne $finalHost) {
        $d1 = Get-RegistrableDomain -HostName $origHost
        $d2 = Get-RegistrableDomain -HostName $finalHost
        if ($d1 -and $d2 -and $d1 -ne $d2) {
            $domainChanged = $true
            $finalDomain = $d2
        }
    }

    if ($code -ge 400) {
        $blk = Get-ContentFlag -HaystackLower $lowVisible -TitleLower $lowTitle -Words $Keywords.Challenge
        if ($code -eq 429) {
            $out.Code = 'RATE_LIMIT'
            $out.Label = '被限流（429）'
            $out.Note = '请求过于频繁，稍后重试'
            return $out
        }
        if ($code -eq 403 -or $code -eq 401) {
            if ($blk) {
                $out.Code = 'BLOCKED'
                $out.Label = '反爬拦截'
                $out.Note = "命中防护页关键词：$blk"
                if ($domainChanged) { $out.Note = "已跳转到 $finalDomain，目标站有防护（需浏览器）" }
            } else {
                $out.Code = 'FORBIDDEN'
                $out.Label = '访问被拒绝'
                $out.Note = "HTTP $code"
                if ($domainChanged) { $out.Note = "已跳转到 $finalDomain，HTTP $code" }
            }
            $out.Severity = 'warn'
            return $out
        }
        if ($code -eq 404 -or $code -eq 410) {
            $out.Code = 'NOT_FOUND'
            $out.Label = '页面不存在'
            $out.Note = "HTTP $code，站点本身可能在"
            $out.Severity = 'warn'
            return $out
        }
        if ($code -ge 500) {
            $out.Code = 'SERVER_ERROR'
            $out.Label = '服务端错误'
            $out.Note = "HTTP $code"
            return $out
        }
        $out.Code = 'HTTP_ERROR'
        $out.Label = 'HTTP 错误'
        $out.Note = "HTTP $code"
        return $out
    }

    # 2xx / 3xx：看内容
    $closed = Get-ContentFlag -HaystackLower $lowVisible -TitleLower $lowTitle -Words $Keywords.Closed
    if ($closed) {
        $out.Code = 'CLOSED'
        $out.Label = '已关站'
        $out.Note = "命中关站关键词：$closed"
        return $out
    }

    $sale = Get-ContentFlag -HaystackLower $lowVisible -TitleLower $lowTitle -Words $Keywords.ForSale
    if ($sale) {
        $out.Code = 'FOR_SALE'
        $out.Label = '域名出售'
        $out.Note = "命中出售页关键词：$sale"
        return $out
    }

    $parked = Get-ContentFlag -HaystackLower $lowVisible -TitleLower $lowTitle -Words $Keywords.Parking
    if ($parked) {
        $out.Code = 'PARKED'
        $out.Label = '域名停放'
        $out.Note = "命中停放页特征：$parked"
        return $out
    }

    $blk2 = Get-ContentFlag -HaystackLower $lowVisible -TitleLower $lowTitle -Words $Keywords.Challenge
    if ($blk2 -and $Probe.BodyBytes -lt 16384) {
        $out.Code = 'BLOCKED'
        $out.Label = '反爬拦截'
        $out.Note = "命中防护页关键词：$blk2"
        return $out
    }

    # 整页几乎都是脚本、可见文字极少 -> 跳转壳/挑战页
    # 不能只看“含 <script>”：正常小页面里挂一行统计脚本也会命中
    $scriptDominant = ($scriptChars -gt 400) -and ($scriptChars * 2 -gt $Probe.BodyBytes)
    if (($Probe.BodyBytes -lt 65536) -and $scriptDominant -and ($visible.Length -lt 200)) {
        $out.Code = 'JS_SHELL'
        $out.Label = '需浏览器验证'
        $out.Note = ('仅返回 {0} 字节脚本页，无可读内容' -f $Probe.BodyBytes)
        $out.Severity = 'warn'
        return $out
    }

    if ($Keywords.JsShell -and $Title -and ($lowTitle -match $Keywords.JsShell) -and $Probe.BodyBytes -lt 2048) {
        $out.Code = 'JS_SHELL'
        $out.Label = '需浏览器验证'
        $out.Note = "仅返回 $($Probe.BodyBytes) 字节壳页，标题「$Title」"
        return $out
    }

    if ($Probe.BodyBytes -eq 0) {
        $out.Code = 'EMPTY'
        $out.Label = '响应为空'
        $out.Note = "HTTP $code 但没有任何内容"
        return $out
    }

    # 跳转检查
    if ($domainChanged) {
        $out.Code = 'MOVED'
        $out.Label = '已跳转他站'
        $out.Note = "跳转到 $finalDomain"
        $out.Severity = 'warn'
        return $out
    }

    # 期望关键词（选填）
    if ($ExpectKeyword -and $ExpectKeyword.Count -gt 0) {
        $found = $false
        foreach ($k in $ExpectKeyword) {
            if ([string]::IsNullOrWhiteSpace($k)) { continue }
            if ($lowVisible.Contains($k.ToLowerInvariant())) { $found = $true; break }
        }
        if (-not $found) {
            $out.Code = 'CONTENT_CHANGED'
            $out.Label = '内容与预期不符'
            $out.Note = "页面未出现期望关键词：$($ExpectKeyword -join ', ')"
            $out.Severity = 'warn'
            return $out
        }
    }

    if ($Probe.TimeTotal -ge $SlowSec) {
        $out.Code = 'SLOW'
        $out.Label = '可用（慢）'
        $out.Note = ('首页耗时 {0:N1} 秒' -f $Probe.TimeTotal)
        $out.Severity = 'warn'
        return $out
    }

    if ($truncated) {
        $out.Code = 'OK_TRUNCATED'
        $out.Label = '可用（提前结束）'
        $out.Note = '服务器提前断开，正文已完整'
        $out.Severity = 'ok'
        return $out
    }

    $out.Code = 'OK'
    $out.Label = '可用'
    $out.Note = ''
    $out.Severity = 'ok'
    return $out
}
