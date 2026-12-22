# azcachelocal

A local stand-in for Azure Cache for Redis, on Windows. No admin rights, no Docker, no WSL, and no paying Azure every month for a dev cache just to check whether a key expires.

Underneath it's [Garnet](https://github.com/microsoft/garnet), Microsoft's own Redis-compatible server. This wraps it so it looks like what Azure hands you: TLS on 6380, two access keys, the admin commands blocked, connection limits that match the size you picked, and maintenance events you can fire whenever you want instead of waiting for Azure to patch your cache at 3am.

## Quick start

```
cache setup
cache start
cache connstr
```

`cache setup` downloads Garnet (about 30 MB, checked against a pinned SHA256) and makes your keys and a local TLS cert. Copy the connection string into your app and go.

## What it copies from Azure

| Azure | Here |
|---|---|
| TLS on 6380, non-TLS port off | Same. `CACHE_TLS=0` gets you plaintext on 6379 if you really must |
| Primary and secondary access keys | Same, 32 random bytes each. Both work at once |
| Regenerate a key in the portal | `cache keys regen primary`. Old key stops working right away |
| CONFIG, SAVE, BGSAVE, DEBUG, ACL, REPLICAOF and friends blocked | Blocked. Your app can't lean on them here either |
| Sizes C0 to C6, P1 to P5 | Memory cap and max connections per size. C0 gives you 256 connections, so a connection leak shows up here and not in prod |
| Maintenance events on `AzureRedisEvents` | `cache failover` sends them, then drops every connection |
| Azure Managed Redis on port 10000, database 0 only | `cache use azure-managed` |
| Data gone after a restart (Basic/Standard) | Same. `cache stop` throws it away |

## Testing failover

Azure patches your cache whenever it likes. When it does, connections drop, and plenty of apps handle that by throwing exceptions at users until somebody restarts them. Find out now:

```
cache failover                 # warn, wait 5s, drop everyone
cache failover --notice 1      # less warning
cache failover --down 10       # stay offline 10 seconds, then come back with the data
```

On the azure-cache profile it publishes the same `NodeMaintenanceScheduled`, `Starting`, `Start`, `FailoverComplete` and `Ended` messages Azure does. On azure-managed it just drops you, because Azure Managed Redis doesn't send those either.

StackExchange.Redis only listens for those events when the host ends in `.redis.cache.windows.net`. `localhost` doesn't, so in your dev config tell it:

```csharp
var opts = ConfigurationOptions.Parse(connectionString);
opts.Defaults = new AzureOptionsProvider();   // StackExchange.Redis.Configuration
```

`tests/failover` is a working example. It connects, runs a failover, and checks the client heard the events and came back without help.

## TLS

The cert is signed by a CA made on your machine the first time you run setup. The CA's private key is thrown away the moment it has signed, so trusting it can't be used against you later.

Your client has to trust it one way or another:

- **.NET, and anything else that uses the Windows store:** `cache trust`. Windows pops up a warning; read it, then click Yes. It only goes into your user's store. `cache untrust` takes it back out.
- **Python (redis-py):** `ssl_ca_certs="data/tls/ca.pem"`
- **Node (node-redis, ioredis):** `tls: { ca: fs.readFileSync("data/tls/ca.pem") }`, or set `NODE_EXTRA_CA_CERTS` to that file.
- **Java:** import `data\tls\ca.cer` into whatever truststore your app uses.

Do not "fix" this with `ssl_cert_reqs=None` or `rejectUnauthorized: false`. That line ends up in prod. It always does.

## Profiles and sizes

```
cache profiles               # list them
cache use azure-managed      # switch, restarts if it was running
cache use azure-cache P1     # switch and pick a size
cache size C0                # same profile, different size
```

| Profile | Port | Notes |
|---|---|---|
| `azure-cache` | 6380 | Azure Cache for Redis. 16 databases. Sizes C0 to C6, P1 to P5 |
| `azure-managed` | 10000 | Azure Managed Redis with the Enterprise cluster policy (one endpoint). Database 0 only. Sizes B0 to B20 |
| `plain` | 6379 | No TLS, no password, nothing blocked. For when you just want a Redis |

Microsoft is retiring Azure Cache for Redis (Basic, Standard and Premium go away after September 30, 2028) in favor of Azure Managed Redis. If you're starting something new, test against `azure-managed`.

The sizes set a memory cap, not performance. Your laptop is not a P5. Garnet only takes the memory it uses, so picking P5 won't eat 120 GB.

## Commands

| Command | What it does |
|---|---|
| `cache setup` | Download Garnet, make keys and certs |
| `cache start` / `stop` / `restart` | |
| `cache status` | Profile, size, port, connected clients, key counts |
| `cache connstr` | Connection strings for .NET and URL-style clients |
| `cache keys` | Show the access keys |
| `cache keys regen primary\|secondary` | New key, old one dead |
| `cache cli [command]` | Talk to it as your app would. `--admin` logs in as the ops user, who isn't blocked |
| `cache failover [--notice N] [--down N]` | See above |
| `cache use <profile> [size]` / `cache size <size>` | Switch |
| `cache trust` / `untrust` | Add or remove the local CA in your user's trusted roots |
| `cache logs` | Last 40 lines of the Garnet log |
| `cache reset --yes` | Delete `data\`, keys and certs included |

## Settings (.env)

| Key | Default | |
|---|---|---|
| `CACHE_PROFILE` | `azure-cache` | `azure-cache`, `azure-managed` or `plain` |
| `CACHE_SIZE` | profile default | C1 for azure-cache, B1 for azure-managed |
| `CACHE_TLS` | `1` | 0 for plaintext. Leave it at 1 |
| `CACHE_PORT` | profile default | If something else already has the port |

## What it doesn't do

Better you read it here than find out in prod.

- **Blocked commands give a different error.** You get `NOPERM`, not Azure's wording. If your code parses Redis error strings, that's the real bug.
- **Eviction isn't LRU.** When it's full, the oldest keys go first, TTL or not. Azure defaults to `volatile-lru`. Put a TTL on everything and don't count on either.
- **No Entra ID login yet.** Keys only. Coming.
- **No clustering yet.** Premium clustering and the Azure Managed Redis OSS cluster policy aren't there.
- **No persistence, geo-replication, or modules** beyond what Garnet has.
- **It's Garnet, not Redis.** It handles the commands most apps use, Lua included. If you depend on something odd, test it. `INFO` reports Redis 7.4.
- **The host is `localhost`**, not `yourcache.redis.cache.windows.net`.

## Tests

```
cache start
powershell -File tests\smoke.ps1
dotnet run --project tests\failover -- .
```

CI runs both on every push.

## Layout

```
cache.cmd             entry point
scripts\cache.ps1     everything
scripts\resp.ps1      small Redis client, so there's no redis-cli to install
config\profiles.json  profiles, sizes, blocked commands
config\versions.json  pinned Garnet download
data\                 keys, certs, ACL file, log (made on first run, never committed)
runtime\              Garnet itself
```

## License

MIT, see [LICENSE](LICENSE). Garnet is MIT too, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This project is not affiliated with Microsoft or Redis Ltd. Azure is a trademark of Microsoft, Redis is a trademark of Redis Ltd.
