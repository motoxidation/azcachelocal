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
$GarnetVersion = $Versions.garnet.version
$GarnetHome = "$Root\runtime\garnet\$GarnetVersion"
$GarnetExe = "$GarnetHome\GarnetServer.exe"
$DataDir = "$Root\data"
$TlsDir = "$DataDir\tls"
$KeysFile = "$DataDir\keys.json"
$AclFile = "$DataDir\users.acl"
$LogFile = "$DataDir\garnet.log"
$CheckpointDir = "$DataDir\checkpoints"

$ProfileName = Get-Cfg 'CACHE_PROFILE' 'azure-cache'
$Prof = $Profiles.$ProfileName
if (-not $Prof) { throw "Unknown CACHE_PROFILE '$ProfileName'. Pick one of: $($Profiles.PSObject.Properties.Name -join ', ')" }
$SizeName = Get-Cfg 'CACHE_SIZE' $Prof.defaultSize
$Size = $Prof.sizes.$SizeName
if (-not $Size) { throw "Profile $ProfileName has no size '$SizeName'. Try: $($Prof.sizes.PSObject.Properties.Name -join ', ')" }
$UseTls = (Get-Cfg 'CACHE_TLS' '1') -ne '0' -and $Prof.tls -ne $false
$Port = [int](Get-Cfg 'CACHE_PORT' $(if ($UseTls) { $Prof.tlsPort } else { $Prof.plainPort }))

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

function Install-Garnet {
    if (Test-Path $GarnetExe) { return }
    $zip = Get-Artifact $Versions.garnet
    Write-Host "Unpacking Garnet $GarnetVersion"
    $tmp = "$Root\runtime\garnet\new"
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
    # the zip has everything under net10.0\
    $inner = Get-ChildItem $tmp -Directory | Where-Object { Test-Path "$($_.FullName)\GarnetServer.exe" } | Select-Object -First 1
    if (-not $inner) { throw 'GarnetServer.exe is not where it used to be in the zip. Microsoft moved things again.' }
    Move-Item $inner.FullName $GarnetHome
    Remove-Item $tmp -Recurse -Force
}

function Assert-Installed { if (-not (Test-Path $GarnetExe)) { throw 'Garnet is not installed. Run: cache setup' } }

# ---------- keys, certs, acl ----------

# same shape as Azure's keys: 32 random bytes, base64. not "password123"
function New-Key {
    $b = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    [Convert]::ToBase64String($b)
}

function Get-Keys {
    if (-not (Test-Path $KeysFile)) {
        New-Dir $DataDir
        $k = [ordered]@{ primary = New-Key; secondary = New-Key; ops = New-Key; pfx = New-Key }
        $k | ConvertTo-Json | Set-Content $KeysFile -Encoding ASCII
    }
    Get-Content $KeysFile -Raw | ConvertFrom-Json
}

function Save-Keys($k) { $k | ConvertTo-Json | Set-Content $KeysFile -Encoding ASCII }

# A throwaway CA plus a server cert for localhost. The CA's private key is never written to disk,
# so even if you trust it, nothing else can ever be signed with it.
function New-Certs {
    New-Dir $TlsDir
    $k = Get-Keys
    $sha = [Security.Cryptography.HashAlgorithmName]::SHA256
    $pad = [Security.Cryptography.RSASignaturePadding]::Pkcs1
    $X = 'System.Security.Cryptography.X509Certificates'

    $caKey = [Security.Cryptography.RSA]::Create(2048)
    $caReq = New-Object "$X.CertificateRequest"("CN=azcachelocal dev CA ($env:COMPUTERNAME)", $caKey, $sha, $pad)
    $caReq.CertificateExtensions.Add((New-Object "$X.X509BasicConstraintsExtension"($true, $true, 0, $true)))
    $caReq.CertificateExtensions.Add((New-Object "$X.X509KeyUsageExtension"([Security.Cryptography.X509Certificates.X509KeyUsageFlags]'KeyCertSign, CrlSign', $true)))
    $ski = New-Object "$X.X509SubjectKeyIdentifierExtension"($caReq.PublicKey, $false)
    $caReq.CertificateExtensions.Add($ski)
    $ca =$caReq.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddYears(10))

    $srvKey = [Security.Cryptography.RSA]::Create(2048)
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
    $srv = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($srv, $srvKey)

    [IO.File]::WriteAllBytes("$TlsDir\server.pfx", $srv.Export('Pfx', $k.pfx))
    [IO.File]::WriteAllBytes("$TlsDir\ca.cer", $ca.Export('Cert'))
    $pem = "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($ca.RawData, 'InsertLineBreaks') + "`n-----END CERTIFICATE-----`n"
    [IO.File]::WriteAllText("$TlsDir\ca.pem", $pem.Replace("`r`n", "`n"))
    $srv.Thumbprint | Set-Content "$TlsDir\server.thumbprint" -Encoding ASCII
    $caKey.Dispose()
    Write-Host 'Made a local CA and a server cert for localhost (data\tls)'
}

function Assert-Certs {
    if (-not (Test-Path "$TlsDir\server.pfx")) { New-Certs; return }
    $k = Get-Keys
    $c = New-Object Security.Cryptography.X509Certificates.X509Certificate2("$TlsDir\server.pfx", $k.pfx)
    if ($c.NotAfter -lt (Get-Date).AddDays(7)) {
        Write-Host 'Server cert is about to expire, making new ones. Run "cache trust" again after this.' -ForegroundColor Yellow
        New-Certs
    }
}

function Get-Thumbprint { (Get-Content "$TlsDir\server.thumbprint" -Raw).Trim() }

function Write-Acl {
    $k = Get-Keys
    $deny = ($Prof.blocked | ForEach-Object { "-$_" }) -join ' '
    @(
        "user default on >$($k.primary) >$($k.secondary) +@all $deny".Trim(),
        # the scripts log in as this one for SAVE, CLIENT KILL and friends. your app shouldn't
        "user ops on >$($k.ops) +@all"
    ) | Set-Content $AclFile -Encoding ASCII
}

# ---------- server ----------

# matched by path, so two copies of this repo don't stop each other's servers
function Get-GarnetProcess {
    Get-Process -Name GarnetServer -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $GarnetExe } | Select-Object -First 1
}

function Test-Running { [bool](Get-GarnetProcess) }
function Assert-Running { if (-not (Test-Running)) { throw 'Cache is not running. Run: cache start' } }

function Test-PortFree([int]$P) {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $P)
    try { $l.Start(); $true } catch { $false } finally { try { $l.Stop() } catch {} }
}

function Connect-Cache([switch]$AsApp, [int]$TimeoutMs = 5000) {
    $k = Get-Keys
    $user = if ($AsApp) { $null } else { 'ops' }
    $pw = if (-not $Prof.auth) { $null } elseif ($AsApp) { $k.primary } else { $k.ops }
    $thumb = if ($UseTls) { Get-Thumbprint } else { $null }
    Connect-Resp -Port $Port -Tls $UseTls -Thumbprint $thumb -User $user -Password $pw -TimeoutMs $TimeoutMs
}

function Invoke-Cache([string[]]$Words, [switch]$AllowError) {
    $c = Connect-Cache
    try { Invoke-Resp $c $Words -AllowError:$AllowError } finally { Close-Resp $c }
}

function Quote-Arg([string]$a) { if ($a -match '[\s"]') { '"' + $a.Replace('"', '\"') + '"' } else { $a } }

function Start-Cache([switch]$Recover, [switch]$Quiet) {
    Assert-Installed
    if (Test-Running) { if (-not $Quiet) { Write-Host "Already running on port $Port" }; return }
    if (-not (Test-PortFree $Port)) { throw "Port $Port is taken by something else. Set CACHE_PORT in .env or go find out what's squatting on it." }
    New-Dir $DataDir
    New-Dir $CheckpointDir
    if ($UseTls) { Assert-Certs }
    Write-Acl
    $k = Get-Keys
    $a = @('--bind', '127.0.0.1', '--port', $Port,
        '--memory', $Size.memory,
        '--max-databases', $Prof.databases,
        '--lua',
        '--checkpointdir', $CheckpointDir,
        '--logger-level', 'Warning')
    if ($Size.clients) { $a += @('--network-connection-limit', $Size.clients) }
    if ($Prof.auth) { $a += @('--auth', 'ACL', '--acl-file', $AclFile) } else { $a += @('--auth', 'NoAuth') }
    if ($UseTls) {
        $a += @('--tls', '--cert-file-name', "$TlsDir\server.pfx", '--cert-password', $k.pfx,
            '--client-certificate-required', 'false')
    }
    if ($Recover) { $a += '--recover' }
    $argLine = ($a | ForEach-Object { Quote-Arg "$_" }) -join ' '

    # Start-Process with -Redirect* hands Garnet our stdout pipe, and then anything reading our output
    # (CI, a pipe, a test) waits forever for it to close. so cmd does the redirect and Garnet
    # gets launched through the shell with nothing inherited
    Remove-Item $LogFile -Force -ErrorAction SilentlyContinue
    $cmdLine = "/c `"`"$GarnetExe`" $argLine > `"$LogFile`" 2>&1`""
    $p = Start-Process cmd.exe -ArgumentList $cmdLine -WorkingDirectory $DataDir -WindowStyle Hidden -PassThru

    $deadline = (Get-Date).AddSeconds(30)
    while ($true) {
        if ($p.HasExited) {
            $tail = @(Get-Content $LogFile -ErrorAction SilentlyContinue | Select-Object -Last 15) -join "`n"
            throw "Garnet quit on startup. Last of the log:`n$tail"
        }
        try { $null = Invoke-Cache @('PING'); break } catch {}
        if ((Get-Date) -gt $deadline) { throw "Garnet started but won't answer on port $Port. Look at data\garnet.log" }
        Start-Sleep -Milliseconds 300
    }
    if (-not $Quiet) {
        Write-Host "Running: $ProfileName $SizeName on localhost:$Port$(if ($UseTls) { ' (TLS)' })"
        Write-Host "Connection strings: cache connstr"
    }
}

function Stop-Cache([switch]$KeepCheckpoints, [switch]$Quiet) {
    $p = Get-GarnetProcess
    if ($p) {
        # Garnet doesn't do SHUTDOWN, so it gets the hard way. it's a cache, it'll live
        Stop-Process -Id $p.Id -Force
        $p.WaitForExit(10000) | Out-Null
        if (-not $Quiet) { Write-Host 'Stopped' }
    }
    elseif (-not $Quiet) { Write-Host 'Not running' }
    # Azure Basic/Standard don't keep your data across a restart and neither do we.
    # if your app falls over when the cache comes back empty, good, now you know
    if (-not $KeepCheckpoints -and (Test-Path $CheckpointDir)) { Remove-Item "$CheckpointDir\*" -Recurse -Force -ErrorAction SilentlyContinue }
}

function Get-InfoMap([string]$Section) {
    $h = @{}
    $text = Invoke-Cache @('INFO', $Section)
    foreach ($line in ($text -split "`r?`n")) { if ($line -match '^([^#:][^:]*):(.*)$') { $h[$Matches[1]] = $Matches[2] } }
    $h
}

function Show-Status {
    $run = Test-Running
    Write-Host "Profile:  $ProfileName ($($Prof.about))"
    Write-Host "Size:     $SizeName ($($Size.memory) memory$(if ($Size.clients) { ", $($Size.clients) clients max" }))"
    Write-Host "Endpoint: localhost:$Port $(if ($UseTls) { 'TLS' } else { 'no TLS' })"
    Write-Host "Garnet:   $GarnetVersion $(if (Test-Path $GarnetExe) { '' } else { '(not installed, run: cache setup)' })"
    if (-not $run) { Write-Host 'Status:   stopped'; return }
    Write-Host "Status:   running (pid $((Get-GarnetProcess).Id))"
    try {
        $info = Get-InfoMap 'clients'
        if ($info['connected_clients']) { Write-Host "Clients:  $($info['connected_clients'])" }
        $info = Get-InfoMap 'keyspace'
        foreach ($db in ($info.Keys | Sort-Object)) { Write-Host "$($db.PadRight(9)) $($info[$db])" }
    }
    catch { Write-Host "Couldn't ask it anything: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# ---------- things you actually came here for ----------

function Show-ConnStr {
    $k = Get-Keys
    $pw = if ($Prof.auth) { $k.primary } else { '' }
    $ssl = if ($UseTls) { 'True' } else { 'False' }
    $scheme = if ($UseTls) { 'rediss' } else { 'redis' }
    Write-Host 'StackExchange.Redis (.NET):'
    $se = "localhost:$Port,ssl=$ssl,abortConnect=False"
    if ($pw) { $se = "localhost:$Port,password=$pw,ssl=$ssl,abortConnect=False" }
    Write-Host "  $se"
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
    if (-not $Prof.auth) { Write-Host "Profile $ProfileName has no password. Anyone on this machine can connect." }
    Write-Host "Primary:   $($k.primary)"
    Write-Host "Secondary: $($k.secondary)"
}

# same as hitting "Regenerate" in the portal: the old key stops working for new connections right away
function Update-Key([string]$Which) {
    if ($Which -notin 'primary', 'secondary') { throw 'Usage: cache keys regen primary|secondary' }
    $k = Get-Keys
    $old = $k.$Which
    $k.$Which = New-Key
    Save-Keys $k
    Write-Acl
    if ((Test-Running) -and $Prof.auth) {
        $null = Invoke-Cache @('ACL', 'SETUSER', 'default', "<$old", ">$($k.$Which)")
    }
    Write-Host "New $Which key: $($k.$Which)"
}

function Send-AzureEvent([string]$Type, [datetime]$StartUtc) {
    $plain = if ($Prof.plainPort) { $Prof.plainPort } else { 6379 }
    # format lifted from what Azure actually sends. yes, the key really is StartTimeInUTC
    $msg = "NotificationType|$Type|StartTimeInUTC|$($StartUtc.ToString('s'))|IsReplica|False|IPAddress|127.0.0.1|SSLPort|$Port|NonSSLPort|$plain"
    $n = Invoke-Cache @('PUBLISH', 'AzureRedisEvents', $msg)
    Write-Host "  $Type -> $n subscriber(s)"
}

function Invoke-Failover {
    Assert-Running
    $notice = [int](Get-Opt '--notice' '5')
    $down = [int](Get-Opt '--down' '0')
    $events = $Prof.maintenanceEvents
    $start = (Get-Date).ToUniversalTime().AddSeconds($notice)
    $listeners = 0
    if ($events) {
        $r = Invoke-Cache @('PUBSUB', 'NUMSUB', 'AzureRedisEvents') -AllowError
        if ($r -is [array]) { $listeners = $r[1] }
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
        # the replica takes over in Azure, so the data survives. checkpoint, kill, come back with it
        Write-Host "Going down for $down second(s)"
        $null = Invoke-Cache @('SAVE')
        Stop-Cache -KeepCheckpoints -Quiet
        Start-Sleep -Seconds $down
        Start-Cache -Recover -Quiet
    }
    else {
        $n = Invoke-Cache @('CLIENT', 'KILL', 'USER', 'default') -AllowError
        if ($n -is [pscustomobject]) { $n = 0 }
        Write-Host "Dropped $n client connection(s)"
    }
    if ($events) {
        # wait for the listeners to reconnect and resubscribe, otherwise nobody hears the all-clear
        $until = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $until) {
            $r = Invoke-Cache @('PUBSUB', 'NUMSUB', 'AzureRedisEvents') -AllowError
            if ($r -is [array] -and $r[1] -ge $listeners) { break }
            Start-Sleep -Milliseconds 250
        }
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
    $c = Connect-Cache -AsApp:(-not $admin)
    try {
        if ($words.Count) { Write-Host (Format-Resp (Invoke-Resp $c $words -AllowError)); return }
        Write-Host "Connected to localhost:$Port as $(if ($admin) { 'ops' } else { 'your app would (primary key)' }). 'quit' to leave."
        while ($true) {
            $line = Read-Host "localhost:$Port"
            if ($null -eq $line -or $line.Trim() -in 'quit', 'exit') { break }
            $w = Split-CliLine $line
            if (-not $w.Count) { continue }
            try { Write-Host (Format-Resp (Invoke-Resp $c $w -AllowError)) }
            catch {
                Write-Host "(connection lost: $($_.Exception.Message)) reconnecting" -ForegroundColor Yellow
                Close-Resp $c
                $c = Connect-Cache -AsApp:(-not $admin)
            }
        }
    }
    finally { Close-Resp $c }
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
    $was = Test-Running
    if ($was) { Stop-Cache -Quiet }
    Set-EnvValue 'CACHE_PROFILE' $Name
    Set-EnvValue 'CACHE_SIZE' $NewSize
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
azcachelocal: a local stand-in for Azure Cache for Redis. Garnet underneath. No admin, no Docker.

  cache setup                     download Garnet, make keys and certs
  cache start | stop | restart
  cache status
  cache connstr                   connection strings for your app
  cache keys                      show the access keys
  cache keys regen primary|secondary
  cache cli [command...]          talk to it the way your app does (--admin for the ops user)
  cache failover [--notice 5] [--down 0]
                                  maintenance events, then dropped connections.
                                  --down N keeps it offline N seconds, data survives
  cache use <profile> [size]      azure-cache, azure-managed or plain
  cache size <size>               C0..C6, P1..P5, B0..B20 depending on profile
  cache profiles                  list profiles and sizes
  cache trust | untrust           add/remove the local CA from your user's trusted roots
  cache logs                      tail the Garnet log
  cache reset --yes               wipe data\ (keys and certs too)
"@ | Write-Host
}

switch ($Command) {
    'setup' {
        Install-Garnet
        $null = Get-Keys
        if ($UseTls) { Assert-Certs }
        Write-Acl
        Write-Host "Ready. Start it with: cache start"
    }
    'start' { Start-Cache }
    'stop' { Stop-Cache }
    'restart' { Stop-Cache -Quiet; Start-Cache }
    'status' { Show-Status }
    'connstr' { Show-ConnStr }
    'keys' {
        if ($Rest.Count -ge 2 -and $Rest[0] -eq 'regen') { Update-Key $Rest[1] } else { Show-Keys }
    }
    'cli' { Invoke-Cli }
    'failover' { Invoke-Failover }
    'use' { Use-Profile $(if ($Rest.Count) { $Rest[0] }) $(if ($Rest.Count -gt 1) { $Rest[1] }) }
    'size' { Set-Size $(if ($Rest.Count) { $Rest[0] }) }
    'profiles' { Show-Profiles }
    'trust' { Add-Trust }
    'untrust' { Remove-Trust }
    'logs' { if (Test-Path $LogFile) { Get-Content $LogFile -Tail 40 } else { Write-Host 'No log yet' } }
    'reset' { Reset-Data }
    default { Show-Help }
}
exit 0
