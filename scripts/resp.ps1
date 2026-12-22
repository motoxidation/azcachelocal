# Bare-bones RESP client so we don't have to ship redis-cli.
# There's no official redis-cli for Windows anyway, and I'm not adding a Node dependency to send PING.

function Connect-Resp {
    param([string]$HostName = '127.0.0.1', [int]$Port, [bool]$Tls, [string]$Thumbprint, [string]$User, [string]$Password, [int]$TimeoutMs = 5000)
    $tcp = New-Object Net.Sockets.TcpClient
    $tcp.ReceiveTimeout = $TimeoutMs
    $tcp.SendTimeout = $TimeoutMs
    $tcp.Connect($HostName, $Port)
    $stream = $tcp.GetStream()
    if ($Tls) {
        # we only talk to our own server, so pin its cert instead of caring what Windows trusts
        $want = $Thumbprint
        $check = { param($s, $cert, $chain, $errors) $cert.GetCertHashString() -eq $want }.GetNewClosure()
        $ssl = New-Object Net.Security.SslStream($stream, $false, [Net.Security.RemoteCertificateValidationCallback]$check)
        $ssl.AuthenticateAsClient('localhost', $null, [Security.Authentication.SslProtocols]::Tls12, $false)
        $stream = $ssl
    }
    $c = @{ Tcp = $tcp; Stream = $stream; Reader = New-Object IO.BufferedStream($stream, 65536) }
    if ($Password) {
        if ($User) { $null = Invoke-Resp $c @('AUTH', $User, $Password) } else { $null = Invoke-Resp $c @('AUTH', $Password) }
    }
    $c
}

function Close-Resp($c) {
    if ($c) { try { $c.Stream.Dispose() } catch {}; try { $c.Tcp.Close() } catch {} }
}

function Send-Resp($c, [string[]]$Words) {
    $ms = New-Object IO.MemoryStream
    $enc = [Text.Encoding]::UTF8
    $head = $enc.GetBytes("*$($Words.Count)`r`n")
    $ms.Write($head, 0, $head.Length)
    foreach ($w in $Words) {
        $b = $enc.GetBytes($w)
        $h = $enc.GetBytes("`$$($b.Length)`r`n")
        $ms.Write($h, 0, $h.Length)
        $ms.Write($b, 0, $b.Length)
        $ms.Write([byte[]](13, 10), 0, 2)
    }
    $bytes = $ms.ToArray()
    $c.Stream.Write($bytes, 0, $bytes.Length)
    $c.Stream.Flush()
}

function Read-RespLine($c) {
    $sb = New-Object Text.StringBuilder
    while ($true) {
        $b = $c.Reader.ReadByte()
        if ($b -lt 0) { throw 'connection closed by server' }
        if ($b -eq 13) { $null = $c.Reader.ReadByte(); break }
        $null = $sb.Append([char]$b)
    }
    $sb.ToString()
}

function Read-Resp($c) {
    $line = Read-RespLine $c
    $rest = $line.Substring(1)
    switch ($line[0]) {
        '+' { return $rest }
        '-' { return [pscustomobject]@{ RespError = $rest } }
        ':' { return [long]$rest }
        '$' {
            $n = [int]$rest
            if ($n -lt 0) { return $null }
            $buf = New-Object byte[] ($n + 2)
            $got = 0
            while ($got -lt $buf.Length) {
                $r = $c.Reader.Read($buf, $got, $buf.Length - $got)
                if ($r -le 0) { throw 'connection closed by server' }
                $got += $r
            }
            return [Text.Encoding]::UTF8.GetString($buf, 0, $n)
        }
        '*' {
            $n = [int]$rest
            if ($n -lt 0) { return $null }
            $items = New-Object Collections.ArrayList
            for ($i = 0; $i -lt $n; $i++) { $null = $items.Add((Read-Resp $c)) }
            return , $items.ToArray()
        }
        default { throw "don't know what to do with reply: $line" }
    }
}

function Invoke-Resp($c, [string[]]$Words, [switch]$AllowError) {
    Send-Resp $c $Words
    $r = Read-Resp $c
    if (-not $AllowError -and $r -is [pscustomobject] -and $r.RespError) { throw "$($Words[0]): $($r.RespError)" }
    , $r
}

# prints a reply roughly the way redis-cli does
function Format-Resp($r, [string]$Indent = '') {
    if ($null -eq $r) { return '(nil)' }
    if ($r -is [pscustomobject] -and $r.RespError) { return "(error) $($r.RespError)" }
    if ($r -is [long]) { return "(integer) $r" }
    if ($r -is [array]) {
        if ($r.Count -eq 0) { return '(empty array)' }
        $out = @()
        for ($i = 0; $i -lt $r.Count; $i++) {
            $p = "$Indent$($i + 1)) "
            $out += $p + (Format-Resp $r[$i] (' ' * $p.Length)).TrimStart()
        }
        return $out -join "`n"
    }
    if ($r.Contains("`n")) { return $r }
    "`"$r`""
}

# splits a typed line into words, honoring "double" and 'single' quotes
function Split-CliLine([string]$Line) {
    $words = @()
    $cur = New-Object Text.StringBuilder
    $quote = $null
    $have = $false
    foreach ($ch in $Line.ToCharArray()) {
        if ($quote) {
            if ($ch -eq $quote) { $quote = $null } else { $null = $cur.Append($ch) }
        }
        elseif ($ch -eq '"' -or $ch -eq "'") { $quote = $ch; $have = $true }
        elseif ([char]::IsWhiteSpace($ch)) {
            if ($have -or $cur.Length) { $words += $cur.ToString(); $null = $cur.Clear(); $have = $false }
        }
        else { $null = $cur.Append($ch) }
    }
    if ($have -or $cur.Length) { $words += $cur.ToString() }
    , $words
}
