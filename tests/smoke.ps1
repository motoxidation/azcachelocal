# Pokes the running cache the way an app would and yells if anything's off.
# Run it after "cache start". CI does.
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

Check 'primary key works' { Try-Auth (Get-Keys).primary }
Check 'secondary key works' { Try-Auth (Get-Keys).secondary }
Check 'wrong key is refused' { -not (Try-Auth 'letmein') }
Check 'no password is refused' { $c = Connect-Resp -Port 6380 -Tls $true -Thumbprint $thumb; try { (Invoke-Resp $c @('GET', 'x') -AllowError).RespError } finally { Close-Resp $c } }
Check 'set and get' { $null = As-App @('SET', 'smoke', 'yes'); (As-App @('GET', 'smoke')) -eq 'yes' }
Check 'lua works' { (As-App @('EVAL', 'return 40 + 2', '0')) -eq 42 }
Check 'database 15 exists' { (As-App @('SELECT', '15')) -eq 'OK' }
foreach ($cmd in @(@('CONFIG', 'GET', 'maxmemory'), @('SAVE'), @('BGSAVE'), @('DEBUG', 'SLEEP', '0'), @('ACL', 'WHOAMI'), @('REPLICAOF', 'NO', 'ONE'))) {
    Check "$($cmd[0]) is blocked" { $r = As-App $cmd; [bool]$r.RespError }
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

$old = (Get-Keys).primary
& "$Root\cache.cmd" keys regen primary | Out-Null
Check 'regen: old primary stops working' { -not (Try-Auth $old) }
Check 'regen: new primary works' { Try-Auth (Get-Keys).primary }
Check 'regen: secondary untouched' { Try-Auth (Get-Keys).secondary }

if ($fails) { Write-Host "$fails check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'all good'
exit 0
