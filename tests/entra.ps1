# Entra login, checked the way Azure checks it. Needs the cache running on an Azure profile.
# Signs its own tokens with a throwaway key and tells the gate to trust it (data\test-jwks.json),
# then cleans up after itself. Don't leave that file lying around.
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. "$Root\scripts\resp.ps1"
$cache = "$Root\cache.cmd"

$envFile = Get-Content "$Root\.env" -Raw
$prof = if ($envFile -match '(?m)^CACHE_PROFILE=(.+)$') { $Matches[1].Trim() } else { 'azure-cache' }
$port = if ($envFile -match '(?m)^CACHE_PORT=(\d+)') { [int]$Matches[1] } elseif ($prof -eq 'azure-managed') { 10000 } else { 6380 }
$thumb = (Get-Content "$Root\data\tls\server.thumbprint" -Raw).Trim()

function B64U([byte[]]$b) { [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
function Json($o) { [Text.Encoding]::UTF8.GetBytes(($o | ConvertTo-Json -Compress)) }

$key = New-Object Security.Cryptography.RSACryptoServiceProvider(2048)
$other = New-Object Security.Cryptography.RSACryptoServiceProvider(2048)
$p = $key.ExportParameters($false)
@{ keys = @(@{ kty = 'RSA'; kid = 'azcachelocal-test'; n = (B64U $p.Modulus); e = (B64U $p.Exponent) }) } |
    ConvertTo-Json -Depth 4 | Set-Content "$Root\data\test-jwks.json" -Encoding ASCII

$tenant = [guid]::NewGuid().ToString()
$owner = [guid]::NewGuid().ToString()
$reader = [guid]::NewGuid().ToString()

function New-Token([string]$Oid, [int]$ExpiresIn = 3600, [string]$Aud = 'https://redis.azure.com', [string]$Tid = $tenant, $Signer = $key) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $h = B64U (Json @{ alg = 'RS256'; typ = 'JWT'; kid = 'azcachelocal-test' })
    $b = B64U (Json @{ aud = $Aud; iss = "https://sts.windows.net/$Tid/"; tid = $Tid; oid = $Oid; iat = $now; nbf = $now; exp = $now + $ExpiresIn })
    $sig = $Signer.SignData([Text.Encoding]::ASCII.GetBytes("$h.$b"), 'SHA256')
    "$h.$b.$(B64U $sig)"
}

$fails = 0
function Check([string]$What, [scriptblock]$Test) {
    try {
        if (& $Test) { Write-Host "ok   $What" } else { Write-Host "FAIL $What" -ForegroundColor Red; $script:fails++ }
    }
    catch { Write-Host "FAIL $What ($($_.Exception.Message))" -ForegroundColor Red; $script:fails++ }
}
function Login([string]$User, [string]$Token) { Connect-Resp -Port $port -Tls $true -Thumbprint $thumb -User $User -Password $Token }
function Refused([string]$User, [string]$Token) {
    $c = $null
    try { $c = Login $User $Token; $false } catch { $_.Exception.Message -match 'WRONGPASS' } finally { Close-Resp $c }
}

try {
    & $cache entra tenant $tenant | Out-Null
    & $cache entra add $owner owner | Out-Null
    & $cache entra add $reader $(if ($prof -eq 'azure-cache') { 'reader' } else { '"+@read +@connection ~* &*"' }) | Out-Null
    & $cache restart | Out-Null
    if ($LASTEXITCODE) { throw 'restart failed' }

    Check 'good token gets in' { $c = Login $owner (New-Token $owner); try { (Invoke-Resp $c @('SET', 'entra', 'yes')) -eq 'OK' } finally { Close-Resp $c } }
    Check 'HELLO 3 AUTH works too' {
        $c = Connect-Resp -Port $port -Tls $true -Thumbprint $thumb
        try { $r = Invoke-Resp $c @('HELLO', '3', 'AUTH', $owner, (New-Token $owner)) -AllowError; -not ($r -is [pscustomobject] -and $r.RespError) } finally { Close-Resp $c }
    }
    Check 'wrong audience is refused' { Refused $owner (New-Token $owner -Aud 'https://management.azure.com') }
    Check 'someone else''s token is refused' { Refused $owner (New-Token $reader) }
    Check 'expired token is refused' { Refused $owner (New-Token $owner -ExpiresIn -60) }
    Check 'other tenant is refused' { Refused $owner (New-Token $owner -Tid ([guid]::NewGuid().ToString())) }
    Check 'forged signature is refused' { Refused $owner (New-Token $owner -Signer $other) }
    Check 'access key as an Entra password is refused' { Refused $owner 'not-a-jwt' }
    Check 'unregistered object id is refused' { $x = [guid]::NewGuid().ToString(); Refused $x (New-Token $x) }
    Check 'reader can read' { $c = Login $reader (New-Token $reader); try { (Invoke-Resp $c @('GET', 'entra')) -eq 'yes' } finally { Close-Resp $c } }
    Check 'reader can''t write' { $c = Login $reader (New-Token $reader); try { (Invoke-Resp $c @('SET', 'entra', 'no') -AllowError).RespError -match 'NOPERM' } finally { Close-Resp $c } }

    Check 'connection drops when the token runs out' {
        $c = Login $owner (New-Token $owner -ExpiresIn 3)
        try {
            Start-Sleep -Seconds 5
            try { $null = Invoke-Resp $c @('PING'); $false } catch { $true }
        }
        finally { Close-Resp $c }
    }
    Check 're-sending AUTH before expiry keeps it alive' {
        $c = Login $owner (New-Token $owner -ExpiresIn 3)
        try {
            Start-Sleep -Seconds 1
            $null = Invoke-Resp $c @('AUTH', $owner, (New-Token $owner))
            Start-Sleep -Seconds 4
            (Invoke-Resp $c @('PING')) -eq 'PONG'
        }
        finally { Close-Resp $c }
    }
    Check 'removing a user kicks it' {
        $c = Login $reader (New-Token $reader)
        try {
            & $cache entra remove $reader | Out-Null
            Start-Sleep -Milliseconds 500
            try { $null = Invoke-Resp $c @('PING'); $false } catch { $true }
        }
        finally { Close-Resp $c }
    }
}
finally {
    Remove-Item "$Root\data\test-jwks.json" -Force -ErrorAction SilentlyContinue
    & $cache entra remove $owner | Out-Null
    & $cache entra remove $reader | Out-Null
    $lines = @(Get-Content "$Root\.env" | Where-Object { $_ -notmatch '^CACHE_ENTRA_TENANT=' })
    Set-Content "$Root\.env" $lines -Encoding ASCII
    & $cache restart | Out-Null
}

if ($fails) { Write-Host "$fails check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'all good'
exit 0
