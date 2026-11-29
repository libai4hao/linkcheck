#Requires -Version 5.1
<#
    LinkCheck - 探测引擎（基于 curl 并行抓取）
    说明：本文件被 linkcheck.ps1 点源加载，不单独执行。
#>

Set-StrictMode -Version Latest

function ConvertTo-CurlConfigValue {
    <#
        .SYNOPSIS
        转义 curl 配置文件里双引号内的值（反斜杠与双引号）。
        UA、URL 来自用户输入，不转义会把配置文件撑破。
    #>
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return '' }
    $v = $Value -replace '\\', '\\'
    $v = $v -replace '"', '\"'
    return $v
}

function New-CurlConfigFile {
    <#
        .SYNOPSIS
        为单个 URL 生成 curl 配置文件，规避 Windows 下参数引号转义问题。
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$BodyPath,
        [int]$TimeoutSec = 20,
        [int]$ConnectTimeoutSec = 8,
        [int]$MaxBodyBytes = 2097152,
        [string]$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    )

    # curl 配置里路径用正斜杠，避免反斜杠被当作转义
    $bodyFw = $BodyPath.Replace('\', '/')

    $writeOut = 'write-out = "' + '%{http_code}|%{url_effective}|%{num_redirects}|%{remote_ip}|%{time_total}|%{size_download}|%{content_type}' + '"'

    $lines = @(
        'silent',
        'show-error',
        'location',
        ('max-time = {0}' -f $TimeoutSec),
        ('connect-timeout = {0}' -f $ConnectTimeoutSec),
        ('max-filesize = {0}' -f $MaxBodyBytes),
        ('user-agent = "{0}"' -f (ConvertTo-CurlConfigValue $UserAgent)),
        'header = "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"',
        'header = "Accept-Language: zh-CN,zh;q=0.9,en;q=0.8"',
        ('url = "{0}"' -f (ConvertTo-CurlConfigValue $Url)),
        ('output = "{0}"' -f (ConvertTo-CurlConfigValue $bodyFw)),
        $writeOut
    )
    [IO.File]::WriteAllText($ConfigPath, ($lines -join "`n"), (New-Object 'System.Text.UTF8Encoding' $false))
}

function Invoke-CurlProbe {
    <#
        .SYNOPSIS
        批量探测 URL，按批次并行启动 curl 进程。
        .PARAMETER Url
        待探测的 URL 数组。
        .PARAMETER WorkDir
        本次运行的工作目录（中间文件都落在这里）。
        .OUTPUTS
        PSCustomObject 数组，每个元素对应一个 URL 的原始观测结果。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Url,
        [Parameter(Mandatory)][string]$WorkDir,
        [int]$TimeoutSec = 20,
        [int]$ConnectTimeoutSec = 8,
        [int]$Throttle = 10,
        [int]$MaxBodyBytes = 2097152,
        [string]$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    )

    $curl = Resolve-CurlExe
    if (-not (Test-Path -LiteralPath $WorkDir)) { [void](New-Item -ItemType Directory -Path $WorkDir -Force) }
    if ($Throttle -lt 1) { $Throttle = 1 }

    $records = New-Object 'System.Collections.Generic.List[object]'
    $counter = 0

    for ($start = 0; $start -lt $Url.Count; $start += $Throttle) {
        $end = [Math]::Min($start + $Throttle - 1, $Url.Count - 1)
        $batch = @()

        for ($i = $start; $i -le $end; $i++) {
            $counter++
            $u = $Url[$i]
            $cfg = Join-Path $WorkDir ('c{0}.cfg' -f $counter)
            $body = Join-Path $WorkDir ('b{0}.html' -f $counter)
            $met = Join-Path $WorkDir ('m{0}.txt' -f $counter)
            $errf = Join-Path $WorkDir ('e{0}.txt' -f $counter)

            New-CurlConfigFile -Url $u -ConfigPath $cfg -BodyPath $body `
                -TimeoutSec $TimeoutSec -ConnectTimeoutSec $ConnectTimeoutSec `
                -MaxBodyBytes $MaxBodyBytes -UserAgent $UserAgent

            $proc = Start-Process -FilePath $curl `
                -ArgumentList @('-K', ('"{0}"' -f $cfg)) `
                -RedirectStandardOutput $met -RedirectStandardError $errf `
                -NoNewWindow -PassThru

            $batch += [pscustomobject]@{
                Url     = $u
                Process = $proc
                Body    = $body
                Metrics = $met
                Errors  = $errf
            }
        }

        foreach ($item in $batch) {
            $limitMs = [int](($TimeoutSec + 10) * 1000)
            try {
                if (-not $item.Process.HasExited) { [void]$item.Process.WaitForExit($limitMs) }
            } catch { }
            if (-not $item.Process.HasExited) {
                try { $item.Process.Kill() } catch { }
            }

            $exit = -1
            try {
                $item.Process.WaitForExit()
                $exit = $item.Process.ExitCode
            } catch { $exit = -1 }

            $metricsRaw = ''
            if (Test-Path -LiteralPath $item.Metrics) {
                try { $metricsRaw = [IO.File]::ReadAllText($item.Metrics).Trim() } catch { $metricsRaw = '' }
            }
            $errText = ''
            if (Test-Path -LiteralPath $item.Errors) {
                try { $errText = [IO.File]::ReadAllText($item.Errors).Trim() } catch { $errText = '' }
            }
            if ($errText) { $errText = ($errText -replace '\s+', ' ') }

            $parts = @()
            if ($metricsRaw) { $parts = @($metricsRaw -split '\|') }

            $http = ''
            $final = ''
            $redirects = ''
            $ip = ''
            $timeTotal = 0.0
            $sizeDl = 0L
            $ctype = ''
            if ($parts.Count -ge 1) { $http = ([string]$parts[0]).Trim() }
            if ($parts.Count -ge 2) { $final = ([string]$parts[1]).Trim() }
            if ($parts.Count -ge 3) { $redirects = ([string]$parts[2]).Trim() }
            if ($parts.Count -ge 4) { $ip = ([string]$parts[3]).Trim() }
            if ($parts.Count -ge 5) { [void][double]::TryParse(([string]$parts[4]).Trim(), [ref]$timeTotal) }
            if ($parts.Count -ge 6) { [void][long]::TryParse(([string]$parts[5]).Trim(), [ref]$sizeDl) }
            if ($parts.Count -ge 7) { $ctype = ([string]$parts[6]).Trim() }

            $bodyBytes = 0L
            if (Test-Path -LiteralPath $item.Body) {
                $bodyBytes = (Get-Item -LiteralPath $item.Body).Length
            }

            $records.Add([pscustomobject]@{
                    Url          = $item.Url
                    ExitCode     = $exit
                    HttpCode     = $http
                    FinalUrl     = $final
                    Redirects    = $redirects
                    RemoteIp     = $ip
                    TimeTotal    = $timeTotal
                    SizeDownload = $sizeDl
                    ContentType  = $ctype
                    ErrorText    = $errText
                    BodyPath     = $item.Body
                    BodyBytes    = $bodyBytes
                })
            # 显式释放进程句柄，避免长清单跑完后堆积未回收的进程对象
            try { $item.Process.Dispose() } catch { }
        }
    }

    return $records.ToArray()
}
