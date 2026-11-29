#Requires -Version 5.1
<#
    LinkCheck - 公共函数
    说明：本文件被 linkcheck.ps1 点源加载，不单独执行。
#>

Set-StrictMode -Version Latest

# .NET Core 默认不带代码页编码（936/GB18030），不注册 provider 时
# PowerShell 7 在 Linux/macOS 上 [Text.Encoding]::GetEncoding(936) 会抛错
try {
    $codePagesProvider = [System.Text.CodePagesEncodingProvider]::Instance
    [System.Text.Encoding]::RegisterProvider($codePagesProvider)
} catch {
    # .NET Framework（PowerShell 5.1）自带代码页，无需注册
}

function Get-LegacyEncoding {
    <#
        .SYNOPSIS
        取 GBK / GB18030 编码；当前平台没有代码页支持时返回 $null。
        .DESCRIPTION
        优先 936（GBK），不可用时退 54936（GB18030）；都不可用返回 $null 由调用方降级处理。
    #>
    param([int]$CodePage = 936)

    foreach ($cp in @($CodePage, 54936)) {
        try {
            $enc = [System.Text.Encoding]::GetEncoding($cp)
            if ($null -ne $enc) { return $enc }
        } catch { }
    }
    return $null
}

function Resolve-CurlExe {
    <#
        .SYNOPSIS
        定位 curl 可执行文件路径（兼容 Windows / Linux / macOS）。
    #>
    [CmdletBinding()]
    param()

    $candidates = @()
    $c1 = Get-Command -Name 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c1) { $candidates += $c1.Source }
    $c2 = Get-Command -Name 'curl' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c2) { $candidates += $c2.Source }
    if ($env:SystemRoot) { $candidates += (Join-Path $env:SystemRoot 'System32\curl.exe') }

    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    throw '未找到 curl。Windows 10 1803+ 自带 System32\curl.exe；其他系统请安装 curl 并加入 PATH。'
}

function Get-UrlFromText {
    <#
        .SYNOPSIS
        从任意文本行中抽取 http/https 链接，去重并保留出现顺序。
        .PARAMETER Text
        文本行数组（可直接管道传入 Get-Content 结果）。
        .PARAMETER Source
        来源标记（通常是文件路径），会写进结果便于追溯。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [AllowEmptyString()]
        [string[]]$Text,
        [string]$Source = ''
    )

    begin {
        $script:lcSeen = New-Object 'System.Collections.Generic.HashSet[string]'
        $script:lcList = New-Object 'System.Collections.Generic.List[object]'
    }
    process {
        $pattern = 'http[s]?://[^\s<>"'')（）、；。]+'
        foreach ($line in $Text) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $m = [regex]::Matches($line, $pattern, 'IgnoreCase')
            foreach ($mm in $m) {
                $raw = $mm.Value
                $raw = $raw.TrimEnd('.', ',', ';', ':', ')', ']', '}', '>', '"', "'", '。', '，', '、')
                if ($raw -match '^http[s]?://$') { continue }
                if ($script:lcSeen.Add($raw)) {
                    $script:lcList.Add([pscustomobject]@{
                            Url     = $raw
                            Context = $line.Trim()
                            Source  = $Source
                        })
                }
            }
        }
    }
    end { return $script:lcList.ToArray() }
}

function Get-UrlHost {
    <#
        .SYNOPSIS
        取 URL 的 host（小写），失败返回空串。
    #>
    param([string]$Url)
    try {
        $h = ([uri]$Url).Host
        if ($h) { return $h.ToLowerInvariant() }
    } catch { }
    return ''
}

function Get-RegistrableDomain {
    <#
        .SYNOPSIS
        取可注册主域（近似 eTLD+1），用于判断是否跳转到了别的站点。
        .DESCRIPTION
        不是完整 Public Suffix List 实现，只覆盖常见的两级后缀，够用即可。
    #>
    param([string]$HostName)

    if ([string]::IsNullOrWhiteSpace($HostName)) { return '' }
    $h = $HostName.ToLowerInvariant().TrimEnd('.')
    if ($h -match '^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$') { return $h }

    $labels = $h -split '\.' -ne ''
    if ($labels.Count -le 2) { return $h }

    $twoLevel = @(
        'com.cn', 'net.cn', 'org.cn', 'gov.cn', 'edu.cn', 'com.hk', 'com.tw', 'com.mo',
        'co.uk', 'org.uk', 'com.au', 'net.au', 'co.jp', 'ne.jp', 'com.br', 'com.mx',
        'com.sg', 'com.my', 'co.kr', 'co.nz', 'com.tr', 'com.ar', 'com.pl'
    )
    $tail2 = ($labels[($labels.Count - 2)..($labels.Count - 1)]) -join '.'
    if ($twoLevel -contains $tail2) {
        if ($labels.Count -ge 3) { return (($labels[($labels.Count - 3)..($labels.Count - 1)]) -join '.') }
        return $tail2
    }
    return $tail2
}

function Read-InputText {
    <#
        .SYNOPSIS
        读取待检测的清单文本，自动识别编码。
        .DESCRIPTION
        有 BOM 时按 BOM 解码；无 BOM 时先做严格 UTF-8 解码，失败再回退 GB18030/GBK。
        Windows 上另存为 ANSI 的清单很常见，直接按 UTF-8 读会把中文全变成乱码。
    #>
    param([Parameter(Mandatory)][string]$Path)

    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -eq 0) { return '' }

    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return [Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        return [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        return [Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
    }

    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    try { return $strict.GetString($bytes) } catch { }

    $legacy = Get-LegacyEncoding
    if ($legacy) { return $legacy.GetString($bytes) }
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function Read-BodyText {
    <#
        .SYNOPSIS
        读取响应体前 N 字节并识别编码，返回正文文本、标题与真实字节数。
    #>
    param(
        [string]$Path,
        [int]$MaxBytes = 262144
    )

    $result = [pscustomobject]@{
        Text       = ''
        Title      = ''
        TotalBytes = 0
        Encoding   = 'unknown'
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $result }

    $item = Get-Item -LiteralPath $Path
    $result.TotalBytes = $item.Length
    if ($item.Length -eq 0) { return $result }

    $fs = $null
    try {
        $fs = [IO.File]::OpenRead($Path)
        $take = [int][Math]::Min($item.Length, [long]$MaxBytes)
        $buf = New-Object 'byte[]' $take
        $read = $fs.Read($buf, 0, $take)
        $utf8 = [Text.Encoding]::UTF8.GetString($buf, 0, $read)

        $text = $utf8
        $encoding = 'utf-8'
        $charsetMatch = [regex]::Match($utf8, '(?i)charset\s*=\s*["'']?(gb2312|gbk|gb18030)')
        if ($charsetMatch.Success) {
            $legacy = Get-LegacyEncoding
            if ($legacy) {
                $text = $legacy.GetString($buf, 0, $read)
                $encoding = 'gbk'
            } else {
                # 平台没有代码页支持（如未注册 provider 的 Linux 版 PowerShell）
                $encoding = 'utf-8(codepage-unavailable)'
            }
        } elseif ($utf8.IndexOf([char]0xFFFD) -ge 0 -and $utf8.Length -gt 0) {
            # 无声明但出现替换字符，按 GBK 再试一次
            $legacy = Get-LegacyEncoding
            if ($legacy) {
                $text = $legacy.GetString($buf, 0, $read)
                $encoding = 'gbk(fallback)'
            } else {
                $encoding = 'utf-8(replacement-chars)'
            }
        }

        $m = [regex]::Match($text, '<title[^>]*>(.*?)</title>', 'IgnoreCase, Singleline')
        if ($m.Success) {
            $result.Title = ($m.Groups[1].Value -replace '&nbsp;', ' ' -replace '\s+', ' ').Trim()
        }

        $result.Text = $text
        $result.Encoding = $encoding
    } catch {
        $result.Text = ''
    } finally {
        if ($fs) { $fs.Dispose() }
    }
    return $result
}

function New-TempWorkDir {
    <#
        .SYNOPSIS
        建一个本次运行专用的临时目录。
    #>
    param([string]$Prefix = 'linkcheck')
    $base = [IO.Path]::GetTempPath()
    $dir = Join-Path $base ('{0}_{1}' -f $Prefix, ([guid]::NewGuid().ToString('N').Substring(0, 10)))
    [void](New-Item -ItemType Directory -Path $dir -Force)
    return $dir
}

function Get-DisplayWidth {
    <#
        .SYNOPSIS
        估算字符串在终端里的显示宽度（中日韩字符按 2 计）。
    #>
    param([string]$Text)
    if (-not $Text) { return 0 }
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if (($code -ge 0x1100 -and $code -le 0x115F) -or
            ($code -ge 0x2E80 -and $code -le 0xA4CF) -or
            ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
            ($code -ge 0xF900 -and $code -le 0xFAFF) -or
            ($code -ge 0xFE30 -and $code -le 0xFE6F) -or
            ($code -ge 0xFF00 -and $code -le 0xFF60) -or
            ($code -ge 0xFFE0 -and $code -le 0xFFE6)) {
            $w += 2
        } else {
            $w += 1
        }
    }
    return $w
}

function Format-Cell {
    <#
        .SYNOPSIS
        按显示宽度补齐/截断单元格。
    #>
    param([string]$Text, [int]$Width)

    if ($null -eq $Text) { $Text = '' }
    $w = Get-DisplayWidth $Text
    if ($w -gt $Width) {
        $chars = New-Object 'System.Text.StringBuilder'
        $acc = 0
        foreach ($ch in $Text.ToCharArray()) {
            $cw = Get-DisplayWidth ([string]$ch)
            if ($acc + $cw -gt $Width - 1) { break }
            [void]$chars.Append($ch)
            $acc += $cw
        }
        [void]$chars.Append('…')
        $Text = $chars.ToString()
        $w = Get-DisplayWidth $Text
    }
    $pad = [Math]::Max(0, $Width - $w)
    return ($Text + (' ' * $pad))
}
