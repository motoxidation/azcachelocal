param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
trap { Write-Host "error: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$Root = Split-Path -Parent $PSScriptRoot
. "$PSScriptRoot\resp.ps1"
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Read-EnvFile([string]$Path) {
    $h = @{}
    if (Test-Path $Path) {
        foreach ($line in Get-Content $Path) {
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') { $h[$Matches[1]] = $Matches[2].Trim('"') }
        }
    }
    $h
}

if (-not (Test-Path "$Root\.env")) { Copy-Item "$Root\.env.example" "$Root\.env" }
$Cfg = Read-EnvFile "$Root\.env"
function Get-Cfg([string]$Key, [string]$Default) { if ($Cfg[$Key]) { $Cfg[$Key] } else { $Default } }

$Versions = Get-Content "$Root\config\versions.json" -Raw | ConvertFrom-Json
$Profiles = Get-Content "$Root\config\profiles.json" -Raw | ConvertFrom-Json
$DataDir = "$Root\data"
$TlsDir = "$DataDir\tls"
$KeysFile = "$DataDir\keys.json"
$EntraFile = "$DataDir\entra.json"
$AclFile = "$DataDir\users.acl"
$ConfFile = "$DataDir\redis.conf"
$LogFile = "$DataDir\redis.log"
$RdbFile = "$DataDir\failover.rdb"
$InternalPortFile = "$DataDir\redis.port"
$OpsUser = 'azcachelocal-ops'

$ProfileName = Get-Cfg 'CACHE_PROFILE' 'azure-cache'
$Prof = $Profiles.$ProfileName
if (-not $Prof) { throw "Unknown CACHE_PROFILE '$ProfileName'. Pick one of: $($Profiles.PSObject.Properties.Name -join ', ')" }
$SizeName = Get-Cfg 'CACHE_SIZE' $Prof.defaultSize
$Size = $Prof.sizes.$SizeName
if (-not $Size) { throw "Profile $ProfileName has no size '$SizeName'. Try: $($Prof.sizes.PSObject.Properties.Name -join ', ')" }
$RedisVersion = $Prof.redis
$RedisHome = "$Root\runtime\redis\$RedisVersion"
$RedisServer = "$RedisHome\redis-server.exe"
$RedisCli = "$RedisHome\redis-cli.exe"
$Is6 = $RedisVersion.StartsWith('6.')
$UseTls = $Prof.tls -ne $false
# Azure checks Entra tokens in front of Redis, so we put the gate in front of Redis too
$UseGate = [bool]$Prof.auth
$GateVersion = $Versions.gate.version
$GateExe = "$Root\runtime\gate\$GateVersion\azcache-gate.exe"
$Port = [int](Get-Cfg 'CACHE_PORT' $(if ($UseTls) { $Prof.tlsPort } else { $Prof.plainPort }))
# Azure's "Allow access only via SSL" switch. off by default there, off by default here
$NonTlsPort = if ($UseTls -and $Prof.plainPort -and (Get-Cfg 'CACHE_NON_TLS' '0') -eq '1') { [int]$Prof.plainPort } else { 0 }
$AccessKeys = (Get-Cfg 'CACHE_ACCESS_KEYS' $(if ($Prof.accessKeys) { '1' } else { '0' })) -eq '1'
$Eviction = Get-Cfg 'CACHE_EVICTION_POLICY' 'volatile-lru'
# the eight Azure lets you pick from the portal
$AzureEvictions = 'volatile-lru', 'allkeys-lru', 'volatile-random', 'allkeys-random', 'volatile-ttl', 'noeviction', 'volatile-lfu', 'allkeys-lfu'
if ($Eviction -notin $AzureEvictions) { throw "CACHE_EVICTION_POLICY=$Eviction isn't one Azure offers. Pick one of: $($AzureEvictions -join ', ')" }
$KeyspaceEvents = Get-Cfg 'CACHE_KEYSPACE_EVENTS' ''
$ReservedPct = [int](Get-Cfg 'CACHE_MAXMEMORY_RESERVED' $Prof.reservedPct)
$FragPct = [int](Get-Cfg 'CACHE_MAXFRAGMENTATION_RESERVED' $Prof.fragmentationReservedPct)

function New-Dir([string]$Path) { if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Force $Path | Out-Null } }
function Test-Flag([string]$Name) { $Rest -contains $Name }
function Get-Opt([string]$Name, [string]$Default) {
    $i = [array]::IndexOf($Rest, $Name)
    if ($i -ge 0 -and $i + 1 -lt $Rest.Count) { $Rest[$i + 1] } else { $Default }
}

function Set-EnvValue([string]$Key, [string]$Value) {
    $path = "$Root\.env"
    $lines = @(Get-Content $path)
    $found = $false
    $lines = @($lines | ForEach-Object {
            if ($_ -match "^\s*$Key\s*=") { $found = $true; "$Key=$Value" } else { $_ }
        })
    if (-not $found) { $lines += "$Key=$Value" }
    Set-Content $path $lines -Encoding ASCII
}

# ---------- install ----------

function Get-Artifact($Info) {
    New-Dir "$Root\downloads"
    $dest = "$Root\downloads\$($Info.file)"
    if (-not (Test-Path $dest)) {
        Write-Host "Downloading $($Info.file)"
        $part = "$dest.part"
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            # corporate proxies love blocking revocation checks. the sha256 below is what actually matters
            & curl.exe -fsSL --retry 3 --ssl-revoke-best-effort -o $part $Info.url
            if ($LASTEXITCODE) { throw "Download failed: $($Info.url)" }
        }
        else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $Info.url -OutFile $part -UseBasicParsing
        }
        Move-Item $part $dest -Force
    }
    $hash = (Get-FileHash $dest -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne $Info.sha256) {
        Remove-Item $dest -Force
        throw "Checksum mismatch for $($Info.file). Deleted it. Run setup again, and if it happens twice, stop and find out why."
    }
    $dest
}

function Install-Redis([string]$Ver) {
    $home_ = "$Root\runtime\redis\$Ver"
    if (Test-Path "$home_\redis-server.exe") { return }
    $info = $Versions.redis.$Ver
    if (-not $info) { throw "Redis $Ver isn't listed in config\versions.json" }
    $zip = Get-Artifact $info
    Write-Host "Unpacking Redis $Ver"
    $tmp = "$Root\runtime\redis\new"
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
    $inner = Get-ChildItem $tmp -Recurse -Filter redis-server.exe | Select-Object -First 1
    if (-not $inner) { throw 'No redis-server.exe in that zip. Something is very wrong.' }
    Move-Item $inner.DirectoryName $home_
    Remove-Item $tmp -Recurse -Force
}

function Install-Gate {
    if (Test-Path $GateExe) { return }
    $zip = Get-Artifact $Versions.gate
    Write-Host "Unpacking azcache-gate $GateVersion"
    New-Dir (Split-Path $GateExe)
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, (Split-Path $GateExe))
}

function Assert-Installed { if (-not (Test-Path $RedisServer)) { throw "Redis $RedisVersion is not installed. Run: cache setup" } }

# ---------- keys, certs, acl ----------

# same shape as Azure's keys: 32 random bytes, base64. not "password123"
function New-Key {
    $b = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    [Convert]::ToBase64String($b)
}

function New-Hex([int]$Bytes) {
    $b = New-Object byte[] $Bytes
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    ($b | ForEach-Object { $_.ToString('x2') }) -join ''
}

function Get-Keys {
    if (-not (Test-Path $KeysFile)) {
        New-Dir $DataDir
        # "rename" is the suffix the blocked commands get renamed to, so the scripts can still use them
        $k = [ordered]@{ primary = New-Key; secondary = New-Key; ops = New-Key; rename = New-Hex 12 }
        $k | ConvertTo-Json | Set-Content $KeysFile -Encoding ASCII
    }
    Get-Content $KeysFile -Raw | ConvertFrom-Json
}

function Save-Keys($k) { $k | ConvertTo-Json | Set-Content $KeysFile -Encoding ASCII }

# blocked commands don't exist for your app, but the scripts still need a few of them
function Get-OpsName([string]$Cmd) {
    if ($Prof.blocked -contains $Cmd) { "$Cmd-$((Get-Keys).rename)" } else { $Cmd }
}

function ConvertTo-DerLength([int]$n) {
    if ($n -lt 128) { return , [byte[]]@($n) }
    $b = [BitConverter]::GetBytes($n); [array]::Reverse($b)
    $b = Remove-LeadingZeros $b
    , [byte[]](@(0x80 + $b.Count) + $b)
}

function Remove-LeadingZeros([byte[]]$v) {
    $i = 0
    while ($i -lt $v.Count -and $v[$i] -eq 0) { $i++ }
    if ($i -ge $v.Count) { return , [byte[]]@() }
    , [byte[]]$v[$i..($v.Count - 1)]
}

function ConvertTo-DerInt([byte[]]$v) {
    $v = Remove-LeadingZeros $v
    if (-not $v.Count) { $v = @(0) }
    if ($v[0] -ge 0x80) { $v = @(0) + $v }
    , [byte[]](@(0x02) + (ConvertTo-DerLength $v.Count) + $v)
}

# OpenSSL wants a PEM key and .NET Framework can't write one, so: PKCS#1 by hand
function ConvertTo-PemKey($rsa) {
    $p = $rsa.ExportParameters($true)
    $body = @()
    foreach ($part in @([byte[]]@(0), $p.Modulus, $p.Exponent, $p.D, $p.P, $p.Q, $p.DP, $p.DQ, $p.InverseQ)) { $body += ConvertTo-DerInt $part }
    $der = [byte[]](@(0x30) + (ConvertTo-DerLength $body.Count) + $body)
    "-----BEGIN RSA PRIVATE KEY-----`n" + [Convert]::ToBase64String($der, 'InsertLineBreaks').Replace("`r`n", "`n") + "`n-----END RSA PRIVATE KEY-----`n"
}

function ConvertTo-PemCert($cert) {
    "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($cert.RawData, 'InsertLineBreaks').Replace("`r`n", "`n") + "`n-----END CERTIFICATE-----`n"
}

# A throwaway CA plus a server cert for localhost. The CA's private key is never written to disk,
# so even if you trust it, nothing else can ever be signed with it.
function New-Certs {
    New-Dir $TlsDir
    $sha = [Security.Cryptography.HashAlgorithmName]::SHA256
    $pad = [Security.Cryptography.RSASignaturePadding]::Pkcs1
    $X = 'System.Security.Cryptography.X509Certificates'

    $caKey = New-Object Security.Cryptography.RSACryptoServiceProvider(2048)
    $caReq = New-Object "$X.CertificateRequest"("CN=azcachelocal dev CA ($env:COMPUTERNAME)", $caKey, $sha, $pad)
    $caReq.CertificateExtensions.Add((New-Object "$X.X509BasicConstraintsExtension"($true, $true, 0, $true)))
    $caReq.CertificateExtensions.Add((New-Object "$X.X509KeyUsageExtension"([Security.Cryptography.X509Certificates.X509KeyUsageFlags]'KeyCertSign, CrlSign', $true)))
    $ski = New-Object "$X.X509SubjectKeyIdentifierExtension"($caReq.PublicKey, $false)
    $caReq.CertificateExtensions.Add($ski)
    $ca = $caReq.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddYears(10))

    $srvKey = New-Object Security.Cryptography.RSACryptoServiceProvider(2048)
    $req = New-Object "$X.CertificateRequest"('CN=localhost', $srvKey, $sha, $pad)
    $san = New-Object "$X.SubjectAlternativeNameBuilder"
    $san.AddDnsName('localhost')
    $san.AddIpAddress([Net.IPAddress]::Parse('127.0.0.1'))
    $san.AddIpAddress([Net.IPAddress]::Parse('::1'))
    $req.CertificateExtensions.Add($san.Build())
    $req.CertificateExtensions.Add((New-Object "$X.X509BasicConstraintsExtension"($false, $false, 0, $false)))
    $req.CertificateExtensions.Add((New-Object "$X.X509KeyUsageExtension"([Security.Cryptography.X509Certificates.X509KeyUsageFlags]'DigitalSignature, KeyEncipherment', $true)))
    $eku = New-Object Security.Cryptography.OidCollection
    $null = $eku.Add((New-Object Security.Cryptography.Oid('1.3.6.1.5.5.7.3.1')))
    $req.CertificateExtensions.Add((New-Object "$X.X509EnhancedKeyUsageExtension"($eku, $false)))
    # Python 3.13 refuses certs without an Authority Key Identifier, and .NET Framework has no class
    # for it, so here it is by hand: SEQUENCE { [0] <the CA's key id> }
    $id = [byte[]]($ski.SubjectKeyIdentifier -split '(..)' -ne '' | ForEach-Object { [Convert]::ToByte($_, 16) })
    $aki = [byte[]](@(0x30, ($id.Length + 2), 0x80, $id.Length) + $id)
    $req.CertificateExtensions.Add((New-Object "$X.X509Extension"('2.5.29.35', $aki, $false)))
    $req.CertificateExtensions.Add((New-Object "$X.X509SubjectKeyIdentifierExtension"($req.PublicKey, $false)))
    $serial = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($serial)
    $serial[0] = $serial[0] -band 0x7f
    $srv = $req.Create($ca, [DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddYears(5), $serial)

    [IO.File]::WriteAllText("$TlsDir\server.crt", (ConvertTo-PemCert $srv))
    [IO.File]::WriteAllText("$TlsDir\server.key", (ConvertTo-PemKey $srvKey))
    [IO.File]::WriteAllText("$TlsDir\ca.pem", (ConvertTo-PemCert $ca))
    [IO.File]::WriteAllBytes("$TlsDir\ca.cer", $ca.Export('Cert'))
    $srv.Thumbprint | Set-Content "$TlsDir\server.thumbprint" -Encoding ASCII
    $caKey.Clear()
    $srvKey.Clear()
    Write-Host 'Made a local CA and a server cert for localhost (data\tls)'
}

function Assert-Certs {
    if (-not (Test-Path "$TlsDir\server.key")) { New-Certs; return }
    $c = New-Object Security.Cryptography.X509Certificates.X509Certificate2("$TlsDir\server.crt")
    if ($c.NotAfter -lt (Get-Date).AddDays(7)) {
        Write-Host 'Server cert is about to expire, making new ones. Run "cache trust" again after this.' -ForegroundColor Yellow
        New-Certs
    }
}

function Get-Thumbprint { (Get-Content "$TlsDir\server.thumbprint" -Raw).Trim() }

# entra.json: { "<object id>": { "rules": "<acl rules>", "secret": "<what the gate swaps the token for>" } }
function Get-Entra {
    $h = [ordered]@{}
    if (Test-Path $EntraFile) {
        $j = Get-Content $EntraFile -Raw | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
    $h
}

function Save-Entra($h) { [pscustomobject]$h | ConvertTo-Json | Set-Content $EntraFile -Encoding ASCII }

# Redis 6.0 has no channel permissions, 7.x denies all channels unless you say &*
function Add-Channels([string]$Rules) { if ($Is6 -or $Rules -match '&') { $Rules } else { "$Rules &*" } }

function Get-DefaultUserRule {
    $k = Get-Keys
    if (-not $Prof.auth) { return Add-Channels 'user default on nopass ~* +@all' }
    if (-not $AccessKeys) { return 'user default off' }
    Add-Channels "user default on >$($k.primary) >$($k.secondary) ~* +@all"
}

# Redis never sees the token. the gate checks it and swaps in this user's secret
function Get-EntraRule([string]$Oid, $Entry) { Add-Channels "user $Oid on >$($Entry.secret) $($Entry.rules)" }

function Write-Acl {
    $k = Get-Keys
    $lines = @((Get-DefaultUserRule), (Add-Channels "user $OpsUser on >$($k.ops) ~* +@all"))
    $e = Get-Entra
    foreach ($oid in $e.Keys) { $lines += Get-EntraRule $oid $e[$oid] }
    $lines | Set-Content $AclFile -Encoding ASCII
}

function ConvertTo-Bytes([string]$s) {
    if ($s -notmatch '^(\d+)(kb|mb|gb)$') { throw "bad size '$s'" }
    [long]$Matches[1] * @{ kb = 1KB; mb = 1MB; gb = 1GB }[$Matches[2]]
}

function Get-InternalPort {
    if (Test-Path $InternalPortFile) { return [int](Get-Content $InternalPortFile -Raw) }
    0
}

function Write-Conf([int]$RedisPort) {
    $maxmem = [long]((ConvertTo-Bytes $Size.memory) * (100 - $ReservedPct - $FragPct) / 100)
    $c = @(
        "# written by cache.ps1 on every start. edit .env or config\profiles.json, not this",
        # with the gate in front, this port is ours. your app talks to the gate
        $(if ($UseGate) { 'bind 127.0.0.1' } else { 'bind 127.0.0.1 ::1' }),
        'protected-mode yes',
        "port $RedisPort",
        "databases $($Size.databases)",
        "maxclients $($Size.clients)",
        "maxmemory $maxmem",
        "maxmemory-policy $Eviction",
        "notify-keyspace-events `"$KeyspaceEvents`"",
        'lua-time-limit 5000',
        'client-output-buffer-limit normal 0 0 0',
        'client-output-buffer-limit pubsub 32mb 8mb 60',
        'save ""',
        'appendonly no',
        'dbfilename failover.rdb',
        # relative on purpose: the msys build of 7.x mangles C:\ paths. it runs from data\ anyway
        'aclfile users.acl'
    )
    if ($Prof.maxmemorySamples) { $c += "maxmemory-samples $($Prof.maxmemorySamples)" }
    # this is how Azure does it too: the command just isn't there, so you get "ERR unknown command"
    foreach ($cmd in $Prof.blocked) { $c += "rename-command $cmd $(Get-OpsName $cmd)" }
    $c | Set-Content $ConfFile -Encoding ASCII
}

# ---------- server ----------

# matched by path, so two copies of this repo don't stop each other's servers
function Get-RedisProcess {
    Get-Process -Name redis-server -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Root\runtime\redis\*" } | Select-Object -First 1
}

function Get-GateProcess {
    Get-Process -Name azcache-gate -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Root\runtime\gate\*" } | Select-Object -First 1
}

function Test-Running { [bool](Get-RedisProcess) }
function Assert-Running { if (-not (Test-Running)) { throw 'Cache is not running. Run: cache start' } }

function Test-PortFree([int]$P) {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $P)
    try { $l.Start(); $true } catch { $false } finally { try { $l.Stop() } catch {} }
}

function Get-FreePort {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p
}

# the scripts go straight to Redis. -AsApp goes in the front door like your app does
function Connect-Cache([switch]$AsApp, [int]$TimeoutMs = 5000) {
    $k = Get-Keys
    if ($AsApp) {
        $pw = if ($Prof.auth) { $k.primary } else { $null }
        $thumb = if ($UseTls) { Get-Thumbprint } else { $null }
        return Connect-Resp -Port $Port -Tls $UseTls -Thumbprint $thumb -Password $pw -TimeoutMs $TimeoutMs
    }
    $p = if ($UseGate) { Get-InternalPort } else { $Port }
    Connect-Resp -Port $p -Tls $false -User $OpsUser -Password $k.ops -TimeoutMs $TimeoutMs
}

function Invoke-Cache([string[]]$Words, [switch]$AllowError) {
    $c = Connect-Cache
    try { Invoke-Resp $c $Words -AllowError:$AllowError } finally { Close-Resp $c }
}

# Start-Process with -Redirect* hands the child our stdout pipe, and then anything reading our output
# (CI, a pipe, a test) waits forever for it to close. so cmd does the redirect and the child
# gets launched through the shell with nothing inherited
function Start-Detached([string]$Exe, [string]$ArgLine, [string]$Log) {
    Remove-Item "$DataDir\$Log" -Force -ErrorAction SilentlyContinue
    Start-Process cmd.exe -ArgumentList "/c `"`"$Exe`" $ArgLine > $Log 2>&1`"" -WorkingDirectory $DataDir -WindowStyle Hidden -PassThru
}

function Wait-Up($Proc, [string]$What, [string]$Log, [scriptblock]$Probe) {
    $deadline = (Get-Date).AddSeconds(30)
    while ($true) {
        if ($Proc.HasExited) {
            $tail = @(Get-Content "$DataDir\$Log" -ErrorAction SilentlyContinue | Select-Object -Last 15) -join "`n"
            throw "$What quit on startup. Last of the log:`n$tail"
        }
        try { & $Probe; return } catch {}
        if ((Get-Date) -gt $deadline) { throw "$What started but won't answer. Look at data\$Log" }
        Start-Sleep -Milliseconds 300
    }
}

function Start-Gate {
    if (Get-GateProcess) { return }
    $a = @('--upstream', (Get-InternalPort), '--entra', 'entra.json', '--jwks-cache', 'jwks.json')
    if ($UseTls) { $a += @('--tls-port', $Port, '--cert', 'tls/server.crt', '--key', 'tls/server.key') } else { $a += @('--plain-port', $Port) }
    if ($NonTlsPort) { $a += @('--plain-port', $NonTlsPort) }
    $tenant = Get-Cfg 'CACHE_ENTRA_TENANT' ''
    if ($tenant) { $a += @('--tenant', $tenant) }
    if (Test-Path "$DataDir\test-jwks.json") { $a += @('--extra-jwks', 'test-jwks.json') }
    $p = Start-Detached $GateExe ($a -join ' ') 'gate.log'
    Wait-Up $p 'The gate' 'gate.log' {
        $t = New-Object Net.Sockets.TcpClient('127.0.0.1', $Port)
        $t.Close()
    }
}

function Start-Cache([switch]$Recover, [switch]$Quiet) {
    Assert-Installed
    if ($UseGate -and -not (Test-Path $GateExe)) { throw 'The gate is not installed. Run: cache setup' }
    if (Test-Running) { if (-not $Quiet) { Write-Host "Already running on port $Port" }; return }
    # a gate left over from a crashed Redis points at a port nobody's on anymore. failover keeps
    # its gate on purpose, everything else gets a fresh one
    $g = Get-GateProcess
    if ($g -and -not $Recover) { Stop-Process -Id $g.Id -Force; $g.WaitForExit(5000) | Out-Null }
    if (-not (Get-GateProcess)) {
        foreach ($p in @($Port, $NonTlsPort) | Where-Object { $_ }) {
            if (-not (Test-PortFree $p)) { throw "Port $p is taken by something else. Set CACHE_PORT in .env or go find out what's squatting on it." }
        }
    }
    New-Dir $DataDir
    if ($UseTls) { Assert-Certs }
    # Azure Basic/Standard don't keep your data across a restart and neither do we.
    # only a failover with --down gets to come back with its data, same as a replica taking over
    if (-not $Recover) { Remove-Item $RdbFile -Force -ErrorAction SilentlyContinue }
    $redisPort = $Port
    if ($UseGate) {
        $redisPort = Get-InternalPort
        if (-not $Recover -or -not $redisPort -or -not (Test-PortFree $redisPort)) { $redisPort = Get-FreePort }
        $redisPort | Set-Content $InternalPortFile -Encoding ASCII
    }
    Write-Acl
    Write-Conf $redisPort

    $p = Start-Detached $RedisServer 'redis.conf' 'redis.log'
    Wait-Up $p 'Redis' 'redis.log' { $null = Invoke-Cache @('PING') }
    if ($Recover) { Remove-Item $RdbFile -Force -ErrorAction SilentlyContinue }
    if ($UseGate) { Start-Gate }
    if (-not $Quiet) {
        Write-Host "Running: $ProfileName $SizeName, Redis $RedisVersion on localhost:$Port$(if ($UseTls) { ' (TLS)' })$(if ($NonTlsPort) { ", plain on $NonTlsPort" })"
        if ($Prof.auth -and -not $AccessKeys) { Write-Host 'Access keys are off, same as a new Azure Managed Redis. Use Entra (cache entra add me) or: cache keys enable' -ForegroundColor Yellow }
        if (Test-Path "$DataDir\test-jwks.json") { Write-Host 'data\test-jwks.json exists, so the gate trusts test-signed tokens. Delete it unless you are running the tests.' -ForegroundColor Red }
        Write-Host 'Connection strings: cache connstr'
    }
}

# -KeepGate is for failover --down: the front door stays put and turns people away, like Azure's endpoint does
function Stop-Cache([switch]$KeepData, [switch]$KeepGate, [switch]$Quiet) {
    $p = Get-RedisProcess
    $g = Get-GateProcess
    if ($g -and -not $KeepGate) { Stop-Process -Id $g.Id -Force; $g.WaitForExit(5000) | Out-Null }
    if ($p) {
        $null = try { Invoke-Cache @((Get-OpsName 'SHUTDOWN'), $(if ($KeepData) { 'SAVE' } else { 'NOSAVE' })) -AllowError } catch {}
        if (-not $p.WaitForExit(10000)) { Stop-Process -Id $p.Id -Force; $p.WaitForExit(5000) | Out-Null }
    }
    if (-not $Quiet) { Write-Host $(if ($p -or $g) { 'Stopped' } else { 'Not running' }) }
    if (-not $KeepData) { Remove-Item $RdbFile -Force -ErrorAction SilentlyContinue }
}

function Get-InfoMap([string]$Section) {
    $h = @{}
    $text = Invoke-Cache @('INFO', $Section)
    foreach ($line in ($text -split "`r?`n")) { if ($line -match '^([^#:][^:]*):(.*)$') { $h[$Matches[1]] = $Matches[2] } }
    $h
}

function Get-ConfigValue([string]$Name) { (Invoke-Cache @((Get-OpsName 'CONFIG'), 'GET', $Name))[1] }

function Show-Status {
    $run = Test-Running
    Write-Host "Profile:  $ProfileName ($($Prof.about))"
    Write-Host "Size:     $SizeName ($($Size.memory), $($Size.clients) connections, $($Size.databases) database(s))"
    Write-Host "Endpoint: localhost:$Port $(if ($UseTls) { 'TLS' } else { 'no TLS' })$(if ($NonTlsPort) { ", plain on $NonTlsPort" })"
    if ($Prof.auth) { Write-Host "Auth:     access keys $(if ($AccessKeys) { 'on' } else { 'off' }), Entra users: $((Get-Entra).Count)" }
    Write-Host "Redis:    $RedisVersion $(if (Test-Path $RedisServer) { '' } else { '(not installed, run: cache setup)' })"
    if (-not $run) { Write-Host 'Status:   stopped'; return }
    Write-Host "Status:   running (pid $((Get-RedisProcess).Id))$(if ($UseGate) { $(if (Get-GateProcess) { ', gate up' } else { ', GATE DOWN (cache restart)' }) })"
    try {
        $clients = Get-InfoMap 'clients'
        $mem = Get-InfoMap 'memory'
        Write-Host "Clients:  $($clients['connected_clients']) of $(Get-ConfigValue 'maxclients')"
        Write-Host "Memory:   $($mem['used_memory_human']) used of $($mem['maxmemory_human']), $($mem['maxmemory_policy'])"
        $ks = Get-InfoMap 'keyspace'
        foreach ($db in ($ks.Keys | Sort-Object)) { Write-Host "$($db.PadRight(9)) $($ks[$db])" }
    }
    catch { Write-Host "Couldn't ask it anything: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# ---------- things you actually came here for ----------

function Show-ConnStr {
    $k = Get-Keys
    $ssl = if ($UseTls) { 'True' } else { 'False' }
    $scheme = if ($UseTls) { 'rediss' } else { 'redis' }
    if ($Prof.auth -and -not $AccessKeys) {
        Write-Host 'Access keys are off, so there is no password connection string. Your app should be using Entra:'
        Write-Host "  localhost:$Port,ssl=$ssl,abortConnect=False   plus Microsoft.Azure.StackExchangeRedis ConfigureForAzureWithTokenCredentialAsync"
        Write-Host 'Register who is allowed in with: cache entra add me'
        return
    }
    $pw = if ($Prof.auth) { $k.primary } else { '' }
    Write-Host 'StackExchange.Redis (.NET):'
    if ($pw) { Write-Host "  localhost:$Port,password=$pw,ssl=$ssl,abortConnect=False" } else { Write-Host "  localhost:$Port,ssl=$ssl,abortConnect=False" }
    Write-Host ''
    Write-Host 'URL (redis-py, node-redis, ioredis, go-redis, Lettuce):'
    $auth = if ($pw) { ':' + [Uri]::EscapeDataString($pw) + '@' } else { '' }
    Write-Host "  ${scheme}://${auth}localhost:$Port/0"
    if ($UseTls) {
        Write-Host ''
        Write-Host 'The cert comes from a local CA. Either run "cache trust" (.NET and anything using the'
        Write-Host 'Windows store), or point your client at the CA file:'
        Write-Host "  $TlsDir\ca.pem"
    }
}

function Show-Keys {
    $k = Get-Keys
    if (-not $Prof.auth) { Write-Host "Profile $ProfileName has no password. Anyone on this machine can connect."; return }
    if (-not $AccessKeys) { Write-Host 'Access keys are disabled (cache keys enable to turn them on)' }
    Write-Host "Primary:   $($k.primary)"
    Write-Host "Secondary: $($k.secondary)"
}

# Azure kicks every connection when you flip access keys, Entra ones included. so do we
function Close-AllClients {
    $n = 0
    foreach ($t in 'normal', 'pubsub') {
        $r = Invoke-Cache @('CLIENT', 'KILL', 'TYPE', $t) -AllowError
        if ($r -is [long]) { $n += $r }
    }
    $n
}

function Update-DefaultUser {
    if (-not (Test-Running)) { return }
    $rule = (Get-DefaultUserRule) -replace '^user default ', ''
    $null = Invoke-Cache (@((Get-OpsName 'ACL'), 'SETUSER', 'default', 'reset') + ($rule -split ' '))
}

# same as hitting "Regenerate" in the portal: the old key stops working for new connections right away
function Update-Key([string]$Which) {
    if ($Which -notin 'primary', 'secondary') { throw 'Usage: cache keys regen primary|secondary' }
    $k = Get-Keys
    $k.$Which = New-Key
    Save-Keys $k
    Write-Acl
    Update-DefaultUser
    Write-Host "New $Which key: $($k.$Which)"
}

function Set-AccessKeys([bool]$On) {
    if (-not $Prof.auth) { throw "$ProfileName has no auth to switch" }
    Set-EnvValue 'CACHE_ACCESS_KEYS' $(if ($On) { '1' } else { '0' })
    $script:AccessKeys = $On
    Write-Acl
    if (Test-Running) {
        Update-DefaultUser
        $n = Close-AllClients
        Write-Host "Dropped $n connection(s), same as Azure does when you flip this"
    }
    Write-Host "Access keys $(if ($On) { 'enabled' } else { 'disabled' })"
}

function Invoke-Entra {
    if (-not $Prof.auth) { throw "$ProfileName has no auth" }
    $sub = if ($Rest.Count -gt 1) { $Rest[1] } else { 'list' }
    $e = Get-Entra
    switch ($sub) {
        'list' {
            $t = Get-Cfg 'CACHE_ENTRA_TENANT' ''
            Write-Host "Tenant: $(if ($t) { $t } else { 'any (cache entra tenant <id> to pin it, Azure only takes its own tenant)' })"
            if (-not $e.Count) { Write-Host 'Nobody registered. Add yourself: cache entra add me'; return }
            foreach ($oid in $e.Keys) { Write-Host "$oid  $($e[$oid].rules)" }
        }
        'add' {
            $oid = if ($Rest.Count -gt 2) { $Rest[2] } else { throw 'Usage: cache entra add <object id|me> [owner|contributor|reader|"<acl rules>"]' }
            if ($oid -eq 'me') {
                if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Need the Azure CLI for "me". Or pass your object id yourself.' }
                $oid = (& az ad signed-in-user show --query id -o tsv 2>$null)
                if ($LASTEXITCODE -or -not $oid) { throw 'az ad signed-in-user show failed. Run az login first.' }
                $oid = $oid.Trim()
                $tid = (& az account show --query tenantId -o tsv 2>$null)
                if ($tid -and -not (Get-Cfg 'CACHE_ENTRA_TENANT' '')) { Set-EnvValue 'CACHE_ENTRA_TENANT' $tid.Trim(); Write-Host "Pinned tenant $($tid.Trim())" }
            }
            if ($oid -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { throw "'$oid' doesn't look like an object id" }
            $pol = if ($Rest.Count -gt 3) { $Rest[3] } else { 'owner' }
            $rules = if ($Prof.policies.$pol) { $Prof.policies.$pol } else { $pol }
            $entry = [pscustomobject]@{ rules = $rules; secret = New-Key }
            $e[$oid.ToLower()] = $entry
            Save-Entra $e
            Write-Acl
            if (Test-Running) {
                $rule = (Get-EntraRule $oid.ToLower() $entry) -replace "^user $($oid.ToLower()) ", ''
                $null = Invoke-Cache (@((Get-OpsName 'ACL'), 'SETUSER', $oid.ToLower(), 'reset') + ($rule -split ' '))
            }
            Write-Host "Added $oid with: $rules"
        }
        'remove' {
            $oid = if ($Rest.Count -gt 2) { $Rest[2].ToLower() } else { throw 'Usage: cache entra remove <object id>' }
            $e.Remove($oid)
            Save-Entra $e
            Write-Acl
            if (Test-Running) {
                $null = Invoke-Cache @((Get-OpsName 'ACL'), 'DELUSER', $oid) -AllowError
                $null = Invoke-Cache @('CLIENT', 'KILL', 'USER', $oid) -AllowError
            }
            Write-Host "Removed $oid, and kicked its connections"
        }
        'tenant' {
            $tid = if ($Rest.Count -gt 2) { $Rest[2] } else { throw 'Usage: cache entra tenant <tenant id>' }
            Set-EnvValue 'CACHE_ENTRA_TENANT' $tid
            Write-Host "Only tokens from $tid get in now. Restart to apply: cache restart"
        }
        default { throw 'Usage: cache entra [list|add|remove|tenant]' }
    }
}

function Send-AzureEvent([string]$Type, [datetime]$StartUtc) {
    $plain = if ($Prof.plainPort) { $Prof.plainPort } else { 6379 }
    # format lifted from what Azure actually sends. yes, the key really is StartTimeInUTC
    $msg = "NotificationType|$Type|StartTimeInUTC|$($StartUtc.ToString('s'))|IsReplica|False|IPAddress|127.0.0.1|SSLPort|$Port|NonSSLPort|$plain"
    $n = Invoke-Cache @('PUBLISH', 'AzureRedisEvents', $msg)
    Write-Host "  $Type -> $n subscriber(s)"
}

function Get-Listeners {
    $r = Invoke-Cache @('PUBSUB', 'NUMSUB', 'AzureRedisEvents') -AllowError
    if ($r -is [array]) { [long]$r[1] } else { 0 }
}

function Invoke-Failover {
    Assert-Running
    $notice = [int](Get-Opt '--notice' '5')
    $down = [int](Get-Opt '--down' '0')
    $events = $Prof.maintenanceEvents
    $start = (Get-Date).ToUniversalTime().AddSeconds($notice)
    $listeners = 0
    if ($events) {
        $listeners = Get-Listeners
        Write-Host 'Maintenance events on AzureRedisEvents:'
        Send-AzureEvent 'NodeMaintenanceScheduled' $start
        Start-Sleep -Seconds $notice
        Send-AzureEvent 'NodeMaintenanceStarting' $start
        Send-AzureEvent 'NodeMaintenanceStart' $start
        Start-Sleep -Seconds 1
    }
    else {
        Write-Host "$ProfileName doesn't send AzureRedisEvents, so your clients get no warning. Same as the real thing."
        Start-Sleep -Seconds $notice
    }
    if ($down -gt 0) {
        # the replica takes over in Azure, so the data survives. dump it, die, come back with it
        Write-Host "Going down for $down second(s)"
        Stop-Cache -KeepData -KeepGate -Quiet
        Start-Sleep -Seconds $down
        Start-Cache -Recover -Quiet
    }
    else {
        Write-Host "Dropped $(Close-AllClients) connection(s)"
    }
    if ($events) {
        # wait for the listeners to reconnect and resubscribe, otherwise nobody hears the all-clear
        $until = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $until -and (Get-Listeners) -lt $listeners) { Start-Sleep -Milliseconds 250 }
        $now = (Get-Date).ToUniversalTime()
        Send-AzureEvent 'NodeMaintenanceFailoverComplete' $now
        Send-AzureEvent 'NodeMaintenanceEnded' $now
    }
    Write-Host 'Failover done. If your app is still upright, nice.'
}

function Invoke-Cli {
    Assert-Running
    $admin = Test-Flag '--admin'
    $words = @($Rest | Where-Object { $_ -ne '--admin' })
    $k = Get-Keys
    $a = @('-h', '127.0.0.1', '-p', $Port, '--no-auth-warning')
    # relative, from data\. the msys redis-cli can't read C:/ paths
    if ($UseTls) { $a += @('--tls', '--cacert', 'tls/ca.pem') }
    if ($admin) { $a += @('--user', $OpsUser, '--pass', $k.ops) }
    elseif ($Prof.auth -and $AccessKeys) { $a += @('-a', $k.primary) }
    elseif ($Prof.auth) { Write-Host 'Access keys are off, so this connects without auth. Use --admin, or turn keys on.' -ForegroundColor Yellow }
    if ($admin -and $Prof.blocked.Count) { Write-Host "Blocked commands are renamed to <NAME>-$($k.rename) for the ops user" -ForegroundColor DarkGray }
    Push-Location $DataDir
    try { & $RedisCli @a @words } finally { Pop-Location }
    exit $LASTEXITCODE
}

function Add-Trust {
    Assert-Certs
    $ca = New-Object Security.Cryptography.X509Certificates.X509Certificate2("$TlsDir\ca.cer")
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
    $store.Open('ReadWrite')
    try {
        if ($store.Certificates.Find('FindByThumbprint', $ca.Thumbprint, $false).Count) { Write-Host 'Already trusted'; return }
        Write-Host 'Windows is going to pop up a scary warning. Read it, then click Yes.'
        $store.Add($ca)
        Write-Host "Trusted $($ca.Subject) for your user only. Undo with: cache untrust"
    }
    finally { $store.Close() }
}

function Remove-Trust {
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
    $store.Open('ReadWrite')
    try {
        $hits = @($store.Certificates | Where-Object { $_.Subject -like 'CN=azcachelocal dev CA*' })
        foreach ($c in $hits) { $store.Remove($c) }
        Write-Host "Removed $($hits.Count) azcachelocal CA(s) from your trusted roots"
    }
    finally { $store.Close() }
}

function Show-Profiles {
    foreach ($p in $Profiles.PSObject.Properties) {
        $mark = if ($p.Name -eq $ProfileName) { '*' } else { ' ' }
        Write-Host "$mark $($p.Name.PadRight(14)) $($p.Value.about)"
        $sizes = $p.Value.sizes.PSObject.Properties | ForEach-Object {
            $s = if ($p.Name -eq $ProfileName -and $_.Name -eq $SizeName) { "[$($_.Name)]" } else { $_.Name }
            "$s=$($_.Value.memory)"
        }
        Write-Host "    sizes: $($sizes -join '  ')"
    }
}

function Use-Profile([string]$Name, [string]$NewSize) {
    if (-not $Name) { Show-Profiles; return }
    $p = $Profiles.$Name
    if (-not $p) { throw "No profile '$Name'. Try: $($Profiles.PSObject.Properties.Name -join ', ')" }
    if ($NewSize -and -not $p.sizes.$NewSize) { throw "$Name has no size '$NewSize'. Try: $($p.sizes.PSObject.Properties.Name -join ', ')" }
    Install-Redis $p.redis
    if ($p.auth) { Install-Gate }
    $was = Test-Running
    if ($was) { Stop-Cache -Quiet }
    Set-EnvValue 'CACHE_PROFILE' $Name
    Set-EnvValue 'CACHE_SIZE' $NewSize
    if ($Name -ne $ProfileName) { Set-EnvValue 'CACHE_ACCESS_KEYS' '' }
    # the port belongs to the profile. if you overrode it, you get to keep that mess
    & "$PSCommandPath" $(if ($was) { 'start' } else { 'status' })
    exit $LASTEXITCODE
}

function Set-Size([string]$NewSize) {
    if (-not $NewSize) { Show-Profiles; return }
    Use-Profile $ProfileName $NewSize
}

function Reset-Data {
    if (-not (Test-Flag '--yes')) { throw 'This deletes data\ including your keys and certs. Run: cache reset --yes' }
    Stop-Cache -Quiet
    if (Test-Path $DataDir) { Remove-Item $DataDir -Recurse -Force }
    Write-Host 'Wiped. Next start makes new keys and certs, so run "cache trust" again if you used it.'
}

function Show-Help {
    @"
azcachelocal: a local stand-in for Azure Cache for Redis and Azure Managed Redis.
Real Redis, same version Azure runs. No admin, no Docker.

  cache setup                     download Redis, make keys and certs
  cache start | stop | restart
  cache status
  cache connstr                   connection strings for your app
  cache keys                      show the access keys
  cache keys regen primary|secondary
  cache keys enable|disable       Azure's "access keys authentication" switch
  cache entra [list]              Entra users allowed in
  cache entra add <oid|me> [owner|contributor|reader|"<acl rules>"]
  cache entra remove <oid>
  cache entra tenant <tenant id>  only accept tokens from this tenant (entra add me sets it)
  cache cli [command...]          redis-cli, logged in the way your app is (--admin for the ops user)
  cache failover [--notice 5] [--down 0]
                                  maintenance events, then dropped connections.
                                  --down N keeps it offline N seconds, data survives
  cache use <profile> [size]      azure-cache, azure-managed or plain
  cache size <size>               C0..C6, P1..P5, B0..B20 depending on profile
  cache profiles                  list profiles and sizes
  cache trust | untrust           add/remove the local CA from your user's trusted roots
  cache logs [gate]               tail the Redis log, or the gate's (why your token got turned away)
  cache reset --yes               wipe data\ (keys and certs too)
"@ | Write-Host
}

switch ($Command) {
    'setup' {
        Install-Redis $RedisVersion
        if ($UseGate) { Install-Gate }
        $null = Get-Keys
        if ($UseTls) { Assert-Certs }
        Write-Acl
        Write-Host 'Ready. Start it with: cache start'
    }
    'start' { Start-Cache }
    'stop' { Stop-Cache }
    'restart' { Stop-Cache -Quiet; Start-Cache }
    'status' { Show-Status }
    'connstr' { Show-ConnStr }
    'keys' {
        $sub = if ($Rest.Count) { $Rest[0] } else { '' }
        switch ($sub) {
            'regen' { Update-Key $(if ($Rest.Count -gt 1) { $Rest[1] }) }
            'enable' { Set-AccessKeys $true }
            'disable' { Set-AccessKeys $false }
            default { Show-Keys }
        }
    }
    'entra' { $Rest = @('entra') + $Rest; Invoke-Entra }
    'cli' { Invoke-Cli }
    'failover' { Invoke-Failover }
    'use' { Use-Profile $(if ($Rest.Count) { $Rest[0] }) $(if ($Rest.Count -gt 1) { $Rest[1] }) }
    'size' { Set-Size $(if ($Rest.Count) { $Rest[0] }) }
    'profiles' { Show-Profiles }
    'trust' { Add-Trust }
    'untrust' { Remove-Trust }
    'logs' {
        $f = if ($Rest -contains 'gate') { "$DataDir\gate.log" } else { $LogFile }
        if (Test-Path $f) { Get-Content $f -Tail 40 } else { Write-Host 'No log yet' }
    }
    'reset' { Reset-Data }
    default { Show-Help }
}
exit 0
