// Connects the way a real app on Azure would, runs "cache failover", and checks that
// StackExchange.Redis actually heard the maintenance events and came back on its own.
// Usage: dotnet run --project tests/failover -- <repo folder> [port]
using System.Diagnostics;
using System.Text.Json;
using StackExchange.Redis;
using StackExchange.Redis.Configuration;
using StackExchange.Redis.Maintenance;

var root = Path.GetFullPath(args.Length > 0 ? args[0] : ".");
var port = args.Length > 1 ? int.Parse(args[1]) : 6380;
var keys = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "data", "keys.json"))).RootElement;

var opts = ConfigurationOptions.Parse($"localhost:{port},ssl=True,abortConnect=False");
opts.Password = keys.GetProperty("primary").GetString();
opts.TrustIssuer(Path.Combine(root, "data", "tls", "ca.pem"));
// the client only listens for Azure events when the host ends in .redis.cache.windows.net.
// localhost doesn't, so tell it. your app's tests need this same line
opts.Defaults = new AzureOptionsProvider();

using var mux = await ConnectionMultiplexer.ConnectAsync(opts);
var seen = new List<string>();
mux.ServerMaintenanceEvent += (_, e) =>
{
    if (e is AzureMaintenanceEvent a) { lock (seen) seen.Add(a.NotificationTypeString); Console.WriteLine($"event: {a.NotificationTypeString} start={a.StartTimeUtc:s}"); }
};
var drops = 0;
mux.ConnectionFailed += (_, e) => { Interlocked.Increment(ref drops); Console.WriteLine($"dropped: {e.ConnectionType} {e.FailureType}"); };
mux.ConnectionRestored += (_, e) => Console.WriteLine($"restored: {e.ConnectionType}");

var db = mux.GetDatabase();
await db.StringSetAsync("failover-test", "still here");
// give the subscription a moment to land before we start yelling into the channel
await Task.Delay(1000);

var down = args.Length > 2 ? args[2] : "0";
var p = Process.Start(new ProcessStartInfo("cmd.exe", $"/c \"\"{Path.Combine(root, "cache.cmd")}\" failover --notice 1 --down {down}\"") { UseShellExecute = false })!;
await p.WaitForExitAsync();
if (p.ExitCode != 0) { Console.WriteLine("cache failover itself failed"); return 1; }

var deadline = DateTime.UtcNow.AddSeconds(30);
string? value = null;
while (DateTime.UtcNow < deadline)
{
    try { value = await db.StringGetAsync("failover-test"); if (mux.IsConnected) break; } catch { }
    await Task.Delay(500);
}
await Task.Delay(1500);

var fail = new List<string>();
string[] want = ["NodeMaintenanceScheduled", "NodeMaintenanceStarting", "NodeMaintenanceStart", "NodeMaintenanceEnded"];
foreach (var w in want) if (!seen.Contains(w)) fail.Add($"never saw {w}");
if (drops == 0) fail.Add("connection was never dropped");
if (value != "still here") fail.Add($"value after failover was '{value}'");
foreach (var f in fail) Console.WriteLine("FAIL: " + f);
Console.WriteLine(fail.Count == 0 ? "failover test passed" : "failover test FAILED");
return fail.Count == 0 ? 0 : 1;
