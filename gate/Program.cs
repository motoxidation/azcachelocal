// azcache-gate: the TLS front door. Azure checks Entra tokens before Redis ever sees them,
// and Redis can't, so this does it. Every other byte goes straight through untouched.
//
// What it checks, same as Azure: signature against Microsoft's keys, audience, tenant, expiry,
// and that the token's oid is the username you sent with AUTH. When the token runs out and the
// client hasn't re-AUTHed, the connection gets dropped. Also same as Azure.
using System.Buffers.Text;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;

var opt = Options.Parse(args);
var UpstreamSource = IPAddress.Parse("127.0.0.2");
Log.Write($"azcache-gate {typeof(Options).Assembly.GetName().Version} upstream 127.0.0.1:{opt.Upstream}");
var cert = opt.Cert is null ? null : LoadCert(opt.Cert, opt.Key!);
var keys = new SigningKeys(opt.JwksCache, opt.ExtraJwks);
var entra = new EntraUsers(opt.EntraFile);
var checker = new TokenChecker(keys, opt.Tenant);

var listeners = new List<Task>();
foreach (var (port, tls) in opt.Ports)
    foreach (var ip in new[] { IPAddress.Loopback, IPAddress.IPv6Loopback })
    {
        var l = new TcpListener(ip, port);
        try { l.Start(512); } catch (SocketException e) when (ip.Equals(IPAddress.IPv6Loopback)) { Log.Write($"no IPv6 on {port}: {e.Message}"); continue; }
        Log.Write($"listening on {ip}:{port}{(tls ? " (TLS)" : "")}");
        listeners.Add(Accept(l, tls));
    }
await Task.WhenAll(listeners);

async Task Accept(TcpListener l, bool tls)
{
    while (true)
    {
        var c = await l.AcceptTcpClientAsync();
        _ = Task.Run(() => Serve(c, tls));
    }
}

async Task Serve(TcpClient c, bool tls)
{
    using var _c = c;
    // Windows hands out ephemeral ports per source address. coming from 127.0.0.2 means our side
    // of each connection doesn't eat into the ~16k ports your app's side needs on 127.0.0.1
    using var up = new TcpClient(new IPEndPoint(UpstreamSource, 0));
    c.NoDelay = true;
    up.NoDelay = true;
    Stream client = c.GetStream();
    try
    {
        if (tls)
        {
            var ssl = new SslStream(client, false);
            await ssl.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
            {
                ServerCertificate = cert,
                EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
                ClientCertificateRequired = false,
            }).WaitAsync(TimeSpan.FromSeconds(10));
            client = ssl;
        }
        // redis is down (failover --down, or it crashed). the client finds out the same way it would on Azure
        await up.ConnectAsync(IPAddress.Loopback, opt.Upstream);
    }
    catch (Exception e)
    {
        Log.Write($"dropped a connection before it started: {e.GetType().Name}: {e.Message}{(e.InnerException is null ? "" : " / " + e.InnerException.Message)}");
        return;
    }

    var conn = new Conn();
    using var done = new CancellationTokenSource();
    var upstream = up.GetStream();
    var toClient = Pump(upstream, client, done.Token);
    var toServer = FromClient(client, upstream, conn, done.Token);
    var watch = WatchExpiry(conn, done.Token);
    await Task.WhenAny(toClient, toServer, watch);
    done.Cancel();
    try { client.Dispose(); } catch { }
}

static async Task Pump(Stream from, Stream to, CancellationToken ct)
{
    var buf = new byte[64 * 1024];
    try
    {
        int n;
        while ((n = await from.ReadAsync(buf, ct)) > 0)
        {
            await to.WriteAsync(buf.AsMemory(0, n), ct);
            await to.FlushAsync(ct);
        }
    }
    catch { }
}

async Task WatchExpiry(Conn conn, CancellationToken ct)
{
    try
    {
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(500, ct);
            var exp = conn.Expires;
            if (exp is not null && DateTimeOffset.UtcNow >= exp)
            {
                Log.Write($"token for {conn.User} expired at {exp:u} and nobody re-sent AUTH. dropping the connection");
                return;
            }
        }
    }
    catch { }
}

async Task FromClient(Stream from, Stream to, Conn conn, CancellationToken ct)
{
    var buf = new byte[64 * 1024];
    var pending = new MemoryStream();
    try
    {
        int n;
        while ((n = await from.ReadAsync(buf, ct)) > 0)
        {
            pending.Write(buf, 0, n);
            var data = pending.GetBuffer().AsMemory(0, (int)pending.Length);
            var pos = 0;
            while (true)
            {
                var cmd = Resp.TryParse(data.Span[pos..], out var used);
                if (cmd is null) break;
                var outBytes = Rewrite(cmd, conn) ?? data.Slice(pos, used).ToArray();
                await to.WriteAsync(outBytes, ct);
                pos += used;
            }
            await to.FlushAsync(ct);
            var left = data[pos..].ToArray();
            pending.SetLength(0);
            pending.Write(left);
        }
    }
    catch (Exception e) when (e is not OperationCanceledException) { Log.Write($"client stream: {e.Message}"); }
    catch { }
}

// AUTH <user> <token> and HELLO <ver> AUTH <user> <token> are the only things we touch
byte[]? Rewrite(List<byte[]> cmd, Conn conn)
{
    var name = Encoding.ASCII.GetString(cmd[0]).ToUpperInvariant();
    int userAt;
    if (name == "AUTH" && cmd.Count == 3) userAt = 1;
    else if (name == "HELLO")
    {
        userAt = -1;
        for (var i = 2; i + 2 < cmd.Count; i++)
            if (Encoding.ASCII.GetString(cmd[i]).Equals("AUTH", StringComparison.OrdinalIgnoreCase)) { userAt = i + 1; break; }
        if (userAt < 0) return null;
    }
    else return null;

    var user = Encoding.UTF8.GetString(cmd[userAt]);
    var secret = entra.SecretFor(user);
    if (secret is null) return null; // keys, the ops user, or someone Redis will turn away on its own

    var token = Encoding.UTF8.GetString(cmd[userAt + 1]);
    var (ok, why, exp) = checker.Check(token, user);
    if (ok)
    {
        conn.User = user;
        conn.Expires = exp;
        Log.Write($"token ok for {user}, good until {exp:u}");
        cmd[userAt + 1] = Encoding.UTF8.GetBytes(secret);
    }
    else
    {
        // Azure just says WRONGPASS. so does Redis, once it gets a password that can't work
        Log.Write($"token REJECTED for {user}: {why}");
        cmd[userAt + 1] = RandomNumberGenerator.GetBytes(24);
    }
    return Resp.Encode(cmd);
}

static X509Certificate2 LoadCert(string certFile, string keyFile)
{
    // SChannel won't use an in-memory PEM key, it wants a PKCS#12 round trip. Windows, everybody
    using var pem = X509Certificate2.CreateFromPemFile(certFile, keyFile);
    return X509CertificateLoader.LoadPkcs12(pem.Export(X509ContentType.Pkcs12), null);
}

sealed class Conn
{
    public volatile string? User;
    private long _exp = long.MinValue;
    public DateTimeOffset? Expires
    {
        get { var v = Interlocked.Read(ref _exp); return v == long.MinValue ? null : DateTimeOffset.FromUnixTimeSeconds(v); }
        set => Interlocked.Exchange(ref _exp, value?.ToUnixTimeSeconds() ?? long.MinValue);
    }
}

static class Resp
{
    // returns null if the command isn't all here yet
    public static List<byte[]>? TryParse(ReadOnlySpan<byte> b, out int used)
    {
        used = 0;
        if (b.IsEmpty) return null;
        if (b[0] != (byte)'*')
        {
            // inline command, the telnet kind
            var nl = b.IndexOf((byte)'\n');
            if (nl < 0) return null;
            used = nl + 1;
            var line = Encoding.UTF8.GetString(b[..nl]).TrimEnd('\r');
            var parts = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            return parts.Length == 0 ? [Array.Empty<byte>()] : parts.Select(Encoding.UTF8.GetBytes).ToList();
        }
        var pos = 0;
        if (!ReadInt(b, ref pos, out var count)) return null;
        var list = new List<byte[]>(Math.Max(0, (int)Math.Min(count, 16)));
        for (var i = 0; i < count; i++)
        {
            if (pos >= b.Length) return null;
            if (b[pos] != (byte)'$') throw new InvalidDataException("expected a bulk string");
            if (!ReadInt(b, ref pos, out var len)) return null;
            if (b.Length - pos < len + 2) return null;
            // only the first few words matter and nobody puts a 100 MB value in AUTH
            list.Add(i < 8 ? b.Slice(pos, (int)len).ToArray() : []);
            pos += (int)len + 2;
        }
        used = pos;
        return list.Count == 0 ? [Array.Empty<byte>()] : list;
    }

    static bool ReadInt(ReadOnlySpan<byte> b, ref int pos, out long value)
    {
        value = 0;
        var nl = b[pos..].IndexOf((byte)'\n');
        if (nl < 0) return false;
        var s = b.Slice(pos + 1, nl - 1).TrimEnd((byte)'\r');
        if (!Utf8Parser.TryParse(s, out value, out _)) throw new InvalidDataException("bad length");
        pos += nl + 1;
        return true;
    }

    public static byte[] Encode(List<byte[]> words)
    {
        var ms = new MemoryStream();
        ms.Write(Encoding.ASCII.GetBytes($"*{words.Count}\r\n"));
        foreach (var w in words)
        {
            ms.Write(Encoding.ASCII.GetBytes($"${w.Length}\r\n"));
            ms.Write(w);
            ms.Write("\r\n"u8);
        }
        return ms.ToArray();
    }
}

sealed class TokenChecker(SigningKeys keys, string? tenant)
{
    // what Azure Redis accepts: the resource URI (v1 tokens) or the app id (v2 tokens)
    static readonly string[] Audiences = ["https://redis.azure.com", "https://redis.azure.com/", "acca5fbb-b7e4-4009-81f1-37e38fd66d78"];

    public (bool ok, string why, DateTimeOffset exp) Check(string token, string user)
    {
        var parts = token.Split('.');
        if (parts.Length != 3) return (false, "that's not a JWT. did you send the access key as the password with an Entra username?", default);
        JsonElement head, body;
        try
        {
            head = JsonDocument.Parse(B64(parts[0])).RootElement;
            body = JsonDocument.Parse(B64(parts[1])).RootElement;
        }
        catch { return (false, "token isn't valid base64url JSON", default); }

        if (Str(head, "alg") != "RS256") return (false, $"alg {Str(head, "alg")}, expected RS256", default);
        var kid = Str(head, "kid");
        var rsa = kid is null ? null : keys.Find(kid);
        if (rsa is null) return (false, $"signing key '{kid}' isn't one of Microsoft's", default);
        var signed = Encoding.ASCII.GetBytes(parts[0] + "." + parts[1]);
        if (!rsa.VerifyData(signed, B64(parts[2]), HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1))
            return (false, "signature doesn't check out", default);

        var aud = Str(body, "aud");
        if (aud is null || !Audiences.Contains(aud, StringComparer.OrdinalIgnoreCase))
            return (false, $"audience is '{aud}'. ask for a token with scope https://redis.azure.com/.default", default);

        var tid = Str(body, "tid");
        if (!string.IsNullOrEmpty(tenant) && !string.Equals(tid, tenant, StringComparison.OrdinalIgnoreCase))
            return (false, $"token is from tenant {tid}, this cache lives in {tenant}", default);
        var iss = Str(body, "iss");
        if (iss != $"https://sts.windows.net/{tid}/" && iss != $"https://login.microsoftonline.com/{tid}/v2.0")
            return (false, $"issuer '{iss}' isn't Entra", default);

        var oid = Str(body, "oid");
        if (!string.Equals(oid, user, StringComparison.OrdinalIgnoreCase))
            return (false, $"AUTH username is {user} but the token belongs to {oid}. the username has to be the object id", default);

        var now = DateTimeOffset.UtcNow;
        if (!body.TryGetProperty("exp", out var e) || !e.TryGetInt64(out var expSec)) return (false, "no exp claim", default);
        var exp = DateTimeOffset.FromUnixTimeSeconds(expSec);
        if (exp <= now) return (false, $"token expired at {exp:u}", default);
        if (body.TryGetProperty("nbf", out var nb) && nb.TryGetInt64(out var nbf) && DateTimeOffset.FromUnixTimeSeconds(nbf) > now.AddMinutes(5))
            return (false, "token isn't valid yet. check your clock", default);
        return (true, "", exp);
    }

    static string? Str(JsonElement e, string name) => e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    public static byte[] B64(string s) => Base64Url.DecodeFromChars(s);
}

sealed class SigningKeys(string cacheFile, string? extraFile)
{
    const string Url = "https://login.microsoftonline.com/common/discovery/v2.0/keys";
    readonly ConcurrentDictionary<string, RSA> _keys = new();
    DateTimeOffset _lastFetch = DateTimeOffset.MinValue;
    bool _loaded;
    readonly object _lock = new();

    public RSA? Find(string kid)
    {
        lock (_lock)
        {
            if (!_loaded)
            {
                _loaded = true;
                if (File.Exists(cacheFile)) Load(File.ReadAllText(cacheFile));
                if (extraFile is not null && File.Exists(extraFile))
                {
                    Log.Write($"WARNING: also trusting test keys from {extraFile}. delete it unless you're running the tests");
                    Load(File.ReadAllText(extraFile));
                }
            }
            if (_keys.TryGetValue(kid, out var k)) return k;
            // Microsoft rotates keys. go get the new set, but don't hammer them over one bad token
            if (DateTimeOffset.UtcNow - _lastFetch < TimeSpan.FromMinutes(1)) return null;
            _lastFetch = DateTimeOffset.UtcNow;
            try
            {
                using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
                var json = http.GetStringAsync(Url).GetAwaiter().GetResult();
                Load(json);
                File.WriteAllText(cacheFile, json);
                Log.Write($"fetched Microsoft's signing keys ({_keys.Count} known)");
            }
            catch (Exception e) { Log.Write($"couldn't fetch {Url}: {e.Message}. offline? cached keys still work"); }
            return _keys.TryGetValue(kid, out k) ? k : null;
        }
    }

    void Load(string json)
    {
        foreach (var k in JsonDocument.Parse(json).RootElement.GetProperty("keys").EnumerateArray())
        {
            if (!k.TryGetProperty("kid", out var kid) || !k.TryGetProperty("n", out var n) || !k.TryGetProperty("e", out var e)) continue;
            var rsa = RSA.Create();
            rsa.ImportParameters(new RSAParameters { Modulus = TokenChecker.B64(n.GetString()!), Exponent = TokenChecker.B64(e.GetString()!) });
            _keys[kid.GetString()!] = rsa;
        }
    }
}

// entra.json is written by "cache entra add". re-read when it changes so adds and removes take effect live
sealed class EntraUsers(string file)
{
    Dictionary<string, string> _secrets = new(StringComparer.OrdinalIgnoreCase);
    DateTime _stamp;

    public string? SecretFor(string user)
    {
        lock (this)
        {
            var t = File.Exists(file) ? File.GetLastWriteTimeUtc(file) : DateTime.MinValue;
            if (t != _stamp)
            {
                _stamp = t;
                var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                if (File.Exists(file))
                    foreach (var p in JsonDocument.Parse(File.ReadAllText(file)).RootElement.EnumerateObject())
                        if (p.Value.TryGetProperty("secret", out var s)) d[p.Name] = s.GetString()!;
                _secrets = d;
            }
            return _secrets.TryGetValue(user, out var v) ? v : null;
        }
    }
}

static class Log
{
    public static void Write(string s) { lock (typeof(Log)) Console.Out.WriteLine($"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {s}"); Console.Out.Flush(); }
}

sealed class Options
{
    public int Upstream;
    public List<(int port, bool tls)> Ports = [];
    public string? Cert, Key, Tenant, ExtraJwks;
    public string EntraFile = "entra.json", JwksCache = "jwks.json";

    public static Options Parse(string[] a)
    {
        var o = new Options();
        for (var i = 0; i < a.Length; i++)
        {
            string Next() => i + 1 < a.Length ? a[++i] : throw new ArgumentException($"{a[i]} needs a value");
            switch (a[i])
            {
                case "--upstream": o.Upstream = int.Parse(Next()); break;
                case "--tls-port": o.Ports.Add((int.Parse(Next()), true)); break;
                case "--plain-port": o.Ports.Add((int.Parse(Next()), false)); break;
                case "--cert": o.Cert = Next(); break;
                case "--key": o.Key = Next(); break;
                case "--entra": o.EntraFile = Next(); break;
                case "--tenant": o.Tenant = Next(); break;
                case "--jwks-cache": o.JwksCache = Next(); break;
                case "--extra-jwks": o.ExtraJwks = Next(); break;
                default: throw new ArgumentException($"don't know {a[i]}");
            }
        }
        if (o.Upstream == 0 || o.Ports.Count == 0) throw new ArgumentException("need --upstream and at least one --tls-port or --plain-port");
        if (o.Ports.Any(p => p.tls) && (o.Cert is null || o.Key is null)) throw new ArgumentException("TLS needs --cert and --key");
        return o;
    }
}
