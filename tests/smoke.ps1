# Pokes the running cache the way an app would and checks it answers the way Azure answers.
# Run it on the azure-cache profile after "cache start". CI does.
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. "$Root\scripts\resp.ps1"

$fails = 0
function Check([string]$What, [scriptblock]$Test) {
    try {
        if (& $Test) { Write-Host "ok   $What" } else { Write-Host "FAIL $What" -ForegroundColor Red; $script:fails++ }
    }
    catch { Write-Host "FAIL $What ($($_.Exception.Message))" -ForegroundColor Red; $script:fails++ }
}

$thumb = (Get-Content "$Root\data\tls\server.thumbprint" -Raw).Trim()
function Get-Keys { Get-Content "$Root\data\keys.json" -Raw | ConvertFrom-Json }
function Try-Auth([string]$Pw) {
    $c = $null
    try { $c = Connect-Resp -Port 6380 -Tls $true -Thumbprint $thumb -Password $Pw; (Invoke-Resp $c @('PING')) -eq 'PONG' }
    catch { $false }
    finally { Close-Resp $c }
}
function As-App([string[]]$Words) {
    $c = Connect-Resp -Port 6380 -Tls $true -Thumbprint $thumb -Password (Get-Keys).primary
    try { Invoke-Resp $c $Words -AllowError } finally { Close-Resp $c }
}
function Err($r) { if ($r -is [pscustomobject]) { $r.RespError } else { '' } }

Check 'primary key works' { Try-Auth (Get-Keys).primary }
Check 'secondary key works' { Try-Auth (Get-Keys).secondary }
Check 'wrong key gets WRONGPASS' {
    $c = Connect-Resp -Port 6380 -Tls $true -Thumbprint $thumb
    try { (Err (Invoke-Resp $c @('AUTH', 'letmein') -AllowError)) -like 'WRONGPASS*' } finally { Close-Resp $c }
}
Check 'no password gets NOAUTH' {
    $c = Connect-Resp -Port 6380 -Tls $true -Thumbprint $thumb
    try { (Err (Invoke-Resp $c @('GET', 'x') -AllowError)) -like 'NOAUTH*' } finally { Close-Resp $c }
}
Check 'it is Redis 6.0, like Azure' { (As-App @('INFO', 'server')) -match 'redis_version:6\.0\.' }
Check 'set and get' { $null = As-App @('SET', 'smoke', 'yes'); (As-App @('GET', 'smoke')) -eq 'yes' }
Check 'lua works' { (As-App @('EVAL', 'return 40 + 2', '0')) -eq 42 }
Check 'database 15 exists on C1' { (As-App @('SELECT', '15')) -eq 'OK' }
Check 'database 16 does not' { (Err (As-App @('SELECT', '16'))) -match 'out of range' }
Check 'eviction is volatile-lru' { (As-App @('INFO', 'memory')) -match 'maxmemory_policy:volatile-lru' }
Check 'maxmemory leaves 20% reserved' { (As-App @('INFO', 'memory')) -match 'maxmemory:858993459\b' }
Check 'newer-than-6.0 commands are unknown (GETEX)' { (Err (As-App @('GETEX', 'smoke'))) -like 'ERR unknown command*' }
foreach ($cmd in @('ACL WHOAMI', 'BGREWRITEAOF', 'BGSAVE', 'CONFIG GET maxmemory', 'DEBUG SLEEP 0', 'MIGRATE', 'PSYNC', 'REPLICAOF NO ONE', 'REPLCONF', 'SAVE', 'SHUTDOWN', 'SLAVEOF NO ONE', 'SYNC')) {
    $w = $cmd -split ' '
    Check "$($w[0]) gets ERR unknown command" { (Err (As-App $w)) -like "ERR unknown command*$($w[0])*" }
}
Check 'plain TCP is refused on the TLS port' {
    $t = New-Object Net.Sockets.TcpClient('127.0.0.1', 6380)
    try {
        $s = $t.GetStream(); $s.ReadTimeout = 3000
        $b = [Text.Encoding]::ASCII.GetBytes("PING`r`n"); $s.Write($b, 0, $b.Length)
        $buf = New-Object byte[] 16
        $n = try { $s.Read($buf, 0, 16) } catch { 0 }
        $n -eq 0 -or [Text.Encoding]::ASCII.GetString($buf, 0, $n) -notmatch 'PONG'
    }
    finally { $t.Close() }
}
Check 'port 6379 is off by default' { try { (New-Object Net.Sockets.TcpClient('127.0.0.1', 6379)).Close(); $false } catch { $true } }

$old = (Get-Keys).primary
& "$Root\cache.cmd" keys regen primary | Out-Null
Check 'regen: old primary stops working' { -not (Try-Auth $old) }
Check 'regen: new primary works' { Try-Auth (Get-Keys).primary }
Check 'regen: secondary untouched' { Try-Auth (Get-Keys).secondary }

& "$Root\cache.cmd" keys disable | Out-Null
Check 'keys disabled: primary refused' { -not (Try-Auth (Get-Keys).primary) }
& "$Root\cache.cmd" keys enable | Out-Null
Check 'keys enabled again: primary works' { Try-Auth (Get-Keys).primary }

if ($fails) { Write-Host "$fails check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'all good'
exit 0
