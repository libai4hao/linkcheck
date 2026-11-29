@{
    # 探测默认参数，CLI 同名参数会覆盖这里
    TimeoutSec        = 20
    ConnectTimeoutSec = 8
    Throttle          = 10
    SlowSec           = 8
    # 单条响应体落盘上限：关键词判定只需要开头一段，512KB 足够且不易把临时目录撑爆
    MaxBodyBytes      = 524288
    MaxBodyReadBytes  = 262144
    UserAgent         = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    AltScheme         = $true
}
