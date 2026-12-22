# Bare-bones RESP client for the scripts' own housekeeping. redis-cli is for humans,
# spawning it fifty times a failover to send one command each is not.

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

function Read-Resp-Bulk($c, [int]$n) {
    $buf = New-Object byte[] ($n + 2)
    $got = 0
    while ($got -lt $buf.Length) {
        $r = $c.Reader.Read($buf, $got, $buf.Length - $got)
        if ($r -le 0) { throw 'connection closed by server' }
        $got += $r
    }
    [Text.Encoding]::UTF8.GetString($buf, 0, $n)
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
        # RESP3, for when someone sends HELLO 3
        '_' { return $null }
        '#' { return $rest -eq 't' }
        ',' { return [double]$rest }
        '(' { return $rest }
        '=' { $c2 = Read-Resp-Bulk $c ([int]$rest); return $c2.Substring([Math]::Min(4, $c2.Length)) }
        '!' { return [pscustomobject]@{ RespError = (Read-Resp-Bulk $c ([int]$rest)) } }
        { $_ -in '%', '|' } {
            $n = [int]$rest
            $items = New-Object Collections.ArrayList
            for ($i = 0; $i -lt 2 * $n; $i++) { $null = $items.Add((Read-Resp $c)) }
            if ($line[0] -eq '|') { return Read-Resp $c }
            return , $items.ToArray()
        }
        { $_ -in '*', '~', '>' } {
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
