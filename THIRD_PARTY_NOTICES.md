# Third-party notices

`cache setup` downloads these, all built by this repo's own workflows. The release zip includes them.

## Redis

https://github.com/redis/redis

- Redis 6.0.20 is under the 3-clause BSD license. Its `COPYING` file is inside the zip.
- Redis 7.4.12 is dual-licensed under RSALv2 and SSPLv1, and we distribute it under RSALv2. Its `LICENSE.txt` is inside the zip.
  - It's unmodified, built from the official tarball at https://download.redis.io/releases/.
  - RSALv2 lets you use it, including in your company. What it forbids is selling Redis itself as a hosted service.

## MSYS2 runtime (msys-2.0.dll)

https://github.com/msys2/msys2-runtime, GPL-3.0-or-later.

- It's built from https://github.com/msys2/MSYS2-packages (msys2-runtime) with one change: `__OPEN_MAX` in `winsup/cygwin/include/cygwin/limits.h` goes from 3200 to 81920.
- The full source is the MSYS2-packages recipe plus that one line, which you can see in `.github/workflows/build-msys-runtime.yml`.

## OpenSSL and the GCC runtime

`msys-ssl`, `msys-crypto` and `msys-gcc_s-seh-1.dll` come straight from MSYS2's packages.
- OpenSSL is under Apache-2.0.
- The GCC runtime is under GPL-3.0 with the GCC Runtime Library Exception.

## Tests only

StackExchange.Redis (MIT) is pulled from NuGet when you build `tests/failover`. Nothing from it ships.
