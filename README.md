# azcachelocal

Azure Cache for Redis and Azure Managed Redis, on your Windows box. No admin rights, no Docker, no WSL, and no paying Azure every month for a dev cache just to check whether a key expires.

It's real Redis, the same version Azure runs: 6.0 for Azure Cache for Redis, 7.4 for Azure Managed Redis. It's set up the way Azure sets it up, and it answers the way Azure answers. If something works here and breaks in Azure, that's a bug. File it.

## Quick start

```
cache setup
cache start
cache connstr
```

`cache setup` downloads Redis and the gate (see "How it's put together"), checks them against pinned SHA256s, and makes your keys and a local TLS cert.

## What matches Azure

All of this is from Microsoft's own docs, and the tests check every line.

**Azure Cache for Redis** (`azure-cache`, the default)

| | |
|---|---|
| Engine | Redis 6.0.20. A command added in 6.2 or later fails here, just like it does in Azure |
| Endpoint | TLS on 6380. Plaintext 6379 is off unless you set `CACHE_NON_TLS=1` |
| Keys | Primary and secondary, both work. Regenerating one kills it on the spot |
| Blocked commands | ACL, BGREWRITEAOF, BGSAVE, CONFIG, DEBUG, MIGRATE, PSYNC, REPLICAOF, REPLCONF, SAVE, SHUTDOWN, SLAVEOF, SYNC. You get `ERR unknown command`, word for word what Azure says |
| Bad password | `WRONGPASS invalid username-password pair`, from Redis itself |
| Eviction | `volatile-lru`, `maxmemory-samples 3`. Keys without a TTL never get evicted, so a full cache starts throwing OOM at you, same as Azure |
| Reserved memory | `maxmemory-reserved` and `maxfragmentationmemory-reserved`, 10% each. A C1 holds 819 MB of data, not 1 GB |
| Connections | C0 256, C1 1,000, C2 2,000, C3 5,000, C4 10,000, C5 15,000, C6 20,000, P1 7,500, P2 15,000, P3 30,000, P4 and P5 40,000. One more gets `max number of clients reached` |
| Databases | 16 up to C3/P1, 32 on C4/P2, 48 on C5/P3, 64 on C6/P4/P5 |
| Other settings | `lua-time-limit 5000`, output buffer limits `normal 0 0 0` and `pubsub 32mb 8mb 60` |
| Maintenance | `cache failover` sends the `AzureRedisEvents` messages, then drops every connection |
| Restart | Data's gone, like Basic and Standard |

**Azure Managed Redis** (`cache use azure-managed`)

| | |
|---|---|
| Engine | Redis 7.4.12. Azure's default is 7.4 |
| Endpoint | TLS on 10000 |
| Access keys | Off by default, same as a new Azure Managed Redis. `cache keys enable` turns them on |
| Blocked commands | BGREWRITEAOF, BGSAVE, CLUSTER, MODULE, MOVE, PSYNC, REPLICAOF, REPLCONF, SAVE, SHUTDOWN, SELECT, SYNC. `ERR unknown command` |
| Databases | One. SELECT doesn't exist |
| Connections | B0 to B5 15,000, B10 30,000, B20 75,000 |
| Reserved memory | 20% |
| Maintenance | No `AzureRedisEvents`. Azure Managed Redis doesn't send them either |

## Entra ID

This works the way it does in Azure: `AUTH <object id> <token>`, token scope `https://redis.azure.com/.default`.

```
cache entra add me                    # your az login identity, Data Owner. pins your tenant too
cache entra add <object id> reader    # someone else, Data Reader
cache entra add <object id> "+@read +@connection allkeys"   # custom access policy
cache entra list
cache entra remove <object id>        # gone, and its connections get kicked
```

Every token gets the same checks Azure does:

- **Signature:** checked against Microsoft's published signing keys.
- **Audience:** must be `https://redis.azure.com` or its app ID.
- **Tenant:** must match the one you pinned.
- **Expiry:** an expired token is refused.
- **Username:** the token's `oid` has to match the username you sent with AUTH.

When a token expires and the client hasn't re-sent AUTH, the connection gets dropped. That's how Azure works too, and it's the bug people find in prod six weeks after go-live.

Azure only answers a bad token with `WRONGPASS`. Here you can find out why: `cache logs gate`.

Your app code doesn't change. `DefaultAzureCredential` picks up your `az login` locally:

```csharp
var opts = ConfigurationOptions.Parse("localhost:6380,ssl=True,abortConnect=False");
await opts.ConfigureForAzureWithTokenCredentialAsync(new DefaultAzureCredential());   // Microsoft.Azure.StackExchangeRedis
```

The built-in policies:

| Policy | Rules |
|---|---|
| Data Owner | `+@all allkeys` |
| Data Contributor | `+@all -@dangerous +cluster\|info +cluster\|nodes +cluster\|slots allkeys` |
| Data Reader | `+@read +@connection +cluster\|info +cluster\|nodes +cluster\|slots allkeys` |

Microsoft documents the Owner and Contributor rules. Reader isn't published anywhere I could find, so that one's my best reading of it. If you know the real string, tell me.

## Testing failover

Azure patches your cache whenever it likes. When it does, connections drop, and plenty of apps handle that by throwing exceptions at users until somebody restarts them. Find out now:

```
cache failover                 # warn, wait 5s, drop everyone
cache failover --notice 1      # less warning
cache failover --down 10       # stay unreachable 10 seconds, then come back with the data
```

StackExchange.Redis only listens for Azure's maintenance events when the host ends in `.redis.cache.windows.net`. `localhost` doesn't, so tell it in your dev config:

```csharp
opts.Defaults = new AzureOptionsProvider();   // StackExchange.Redis.Configuration
```

`tests/failover` is a working example.

## TLS

The cert is signed by a CA made on your machine the first time you run setup. The CA's private key is thrown away the moment it has signed, so trusting it can't be used against you later.

- **.NET, and anything else that uses the Windows store:** `cache trust`. Windows pops up a warning; read it, then click Yes. It only goes into your user's store. `cache untrust` takes it back out.
- **Python (redis-py):** `ssl_ca_certs="data/tls/ca.pem"`
- **Node (node-redis, ioredis):** `tls: { ca: fs.readFileSync("data/tls/ca.pem") }`, or `NODE_EXTRA_CA_CERTS`.
- **Java:** import `data\tls\ca.cer` into your truststore.

Do not "fix" this with `ssl_cert_reqs=None` or `rejectUnauthorized: false`. That line ends up in prod. It always does.

## Commands

| Command | What it does |
|---|---|
| `cache setup` | Download Redis and the gate, make keys and certs |
| `cache start` / `stop` / `restart` | |
| `cache status` | Profile, size, version, connections, memory, keys |
| `cache connstr` | Connection strings for your app |
| `cache keys` | Show the access keys |
| `cache keys regen primary\|secondary` | New key, old one dead |
| `cache keys enable\|disable` | Azure's access keys switch. Drops every connection, like Azure does |
| `cache entra ...` | See above |
| `cache cli [command]` | redis-cli, logged in the way your app is. `--admin` for the ops user, who can use the blocked commands under their renamed names |
| `cache failover [--notice N] [--down N]` | See above |
| `cache use <profile> [size]` / `cache size <size>` | Switch. Restarts if it was running |
| `cache profiles` | List profiles and sizes |
| `cache trust` / `untrust` | Add or remove the local CA in your user's trusted roots |
| `cache logs [gate]` | Last 40 lines of the Redis log, or the gate's |
| `cache reset --yes` | Delete `data\`, keys and certs included |

## Settings (.env)

| Key | Default | Azure name |
|---|---|---|
| `CACHE_PROFILE` | `azure-cache` | |
| `CACHE_SIZE` | C1 / B1 | Pricing tier |
| `CACHE_PORT` | 6380 / 10000 | |
| `CACHE_NON_TLS` | `0` | Non-TLS port |
| `CACHE_ACCESS_KEYS` | on / off | Access keys authentication |
| `CACHE_ENTRA_TENANT` | any | Your tenant |
| `CACHE_EVICTION_POLICY` | `volatile-lru` | maxmemory-policy. Only the eight Azure offers |
| `CACHE_MAXMEMORY_RESERVED` | 10 / 20 | maxmemory-reserved, percent |
| `CACHE_MAXFRAGMENTATION_RESERVED` | 10 / 0 | maxfragmentationmemory-reserved, percent |
| `CACHE_KEYSPACE_EVENTS` | empty | notify-keyspace-events |

## What it doesn't do yet

Better you read it here than find out in prod.

- **Clustering.** Premium clustering and the Azure Managed Redis OSS cluster policy aren't here. `azure-managed` acts like the Enterprise policy, one endpoint.
- **Azure Managed Redis modules** (RediSearch, RedisJSON, Bloom, TimeSeries) and the Redis 8.2 preview.
- **Persistence and geo-replication.**
- **The host is `localhost`**, not `yourcache.redis.cache.windows.net`. Same port, same TLS, different name.

## How it's put together

- **Redis.** Redis doesn't ship Windows builds, and I'm not running some stranger's exe, so this repo builds its own. `.github/workflows/build-redis.yml` downloads the official tarball, checks it against the hash Redis publishes, and compiles it with MSYS2.
- **The MSYS2 runtime.** Stock MSYS2 caps a process at 3,200 open files, which can't hold a P5's 40,000 connections. `build-msys-runtime.yml` builds the runtime from MSYS2's own recipe with that one number raised. Redis is also built with a bigger `FD_SETSIZE`, because the stock one quietly corrupts memory past 1,024 connections.
- **The gate.** It sits in front of Redis, terminates TLS, checks Entra tokens, and passes every other byte straight through. It's in `gate/` and is built as one native exe by `build-gate.yml`.
- **Redis's own port.** Redis listens on a random localhost port that only the scripts use.

Every binary comes from a workflow run in this repo, and you can read every one of them.

```
cache.cmd             entry point
scripts\cache.ps1     everything
scripts\resp.ps1      small Redis client the scripts use
gate\                 the TLS and Entra front door
config\profiles.json  profiles, sizes, blocked commands, access policies
config\versions.json  pinned downloads
config\redis-sources.json   official Redis tarball hashes
tests\                smoke, entra, failover, connection limit
data\                 keys, certs, ACL, logs. Made on first run, never committed
runtime\              Redis and the gate
```

## Tests

```
cache start
powershell -File tests\smoke.ps1
powershell -File tests\entra.ps1
dotnet run --project tests\failover -- .
dotnet run --project tests\connlimit -- . 6380 1000
```

CI runs all of them on every push, on both Azure profiles. The connection test goes to 5,000 (C3) in CI. Past roughly 15,000 from one machine, Windows runs out of ephemeral ports (16,384 by default) before Redis runs out of patience. That's your client box, and it would hit the same wall talking to Azure.

## License

MIT, see [LICENSE](LICENSE). Redis, the MSYS2 runtime and OpenSSL have their own licenses, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This project is not affiliated with Microsoft or Redis Ltd. Azure is a trademark of Microsoft, Redis is a trademark of Redis Ltd.
