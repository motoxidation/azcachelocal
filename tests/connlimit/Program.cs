// Opens exactly as many connections as the size allows, then one more, and checks the last one
// gets Azure's "max number of clients reached". This is what catches connection leaks.
// Usage: dotnet run --project tests/connlimit -- <repo folder> <port> <limit>
using System.Net.Security;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

var root = Path.GetFullPath(args[0]);
var port = int.Parse(args[1]);
var limit = int.Parse(args[2]);
var key = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "data", "keys.json"))).RootElement.GetProperty("primary").GetString()!;
var thumb = File.ReadAllText(Path.Combine(root, "data", "tls", "server.thumbprint")).Trim();
var plain = args.Length > 3 && args[3] == "plain";
var parallel = args.Length > 4 ? int.Parse(args[4]) : 64;

async Task<(Stream s, TcpClient t)> Open()
{
    var t = new TcpClient();
    await t.ConnectAsync("127.0.0.1", port);
    if (plain) return (t.GetStream(), t);
    var ssl = new SslStream(t.GetStream(), false, (_, c, _, _) => c!.GetCertHashString() == thumb);
    await ssl.AuthenticateAsClientAsync("localhost");
    return (ssl, t);
}

async Task<string> Say(Stream s, params string[] words)
{
    var sb = new StringBuilder($"*{words.Length}\r\n");
    foreach (var w in words) sb.Append($"${Encoding.UTF8.GetByteCount(w)}\r\n{w}\r\n");
    await s.WriteAsync(Encoding.UTF8.GetBytes(sb.ToString()));
    var buf = new byte[512];
    var n = await s.ReadAsync(buf).AsTask().WaitAsync(TimeSpan.FromSeconds(30));
    return n == 0 ? "(closed)" : Encoding.UTF8.GetString(buf, 0, n).Trim();
}

var open = new List<(Stream s, TcpClient t)>();
var sem = new SemaphoreSlim(parallel);
var failed = 0;
var tasks = Enumerable.Range(0, limit).Select(async _ =>
{
    await sem.WaitAsync();
    try
    {
        var c = await Open();
        var r = await Say(c.s, "AUTH", key);
        if (r != "+OK") { Interlocked.Increment(ref failed); Console.WriteLine($"connection refused early: {r}"); }
        lock (open) open.Add(c);
    }
    catch (Exception e) { Interlocked.Increment(ref failed); Console.WriteLine($"connect failed: {e.Message}"); }
    finally { sem.Release(); }
});
await Task.WhenAll(tasks);
Console.WriteLine($"opened {open.Count} of {limit}, {failed} failed");

var extra = await Open();
var reply = await Say(extra.s, "PING");
Console.WriteLine($"connection {limit + 1}: {reply}");
foreach (var c in open) c.t.Dispose();

var ok = failed == 0 && open.Count == limit && reply.Contains("max number of clients reached");
Console.WriteLine(ok ? "connection limit test passed" : "connection limit test FAILED");
return ok ? 0 : 1;
