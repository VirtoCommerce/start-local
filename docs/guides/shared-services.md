# 🧱 Shared services

By default a folder is a **standalone** stack: its own database server, Elasticsearch, Redis, Mailpit and, when you add it, Kibana, next to its platform and storefront. To run several platforms on one set of servers, split them into roles with `STACK_ROLE` in `.env`, set before the first install:

| Role | Runs | Needs |
|------|------|-------|
| empty (standalone) | everything, as in the rest of the guides | |
| `services` | the database server, Elasticsearch, Redis, Mailpit, Kibana when you add it (`-skipKibana:$false`), and the certificates volume; no platform, no storefront, no release channel, no image to build | |
| `platform` | a platform and a storefront (with their own modules and images) on the servers of a services stack | `SERVICES_FOLDER`, a running services stack |

A `platform` stack uses the services stack's database server always, and Elasticsearch, Redis and Mailpit unless you pass `-skipElasticsearch`, `-skipRedis` or `-skipMailpit` (it never uses Kibana). Start refuses a stack that uses a server its services stack does not run, and tells apart a services folder that does not exist, one that is not a services stack (no `.env` with `STACK_ROLE=services`) and one never started, with the fix for each.

**It saves memory.** Most of an idle stack's memory goes to its servers, Elasticsearch above all. For three platforms, without Kibana:

| | Idle memory |
|---|---|
| three standalone stacks | about 4.2 GiB |
| three platform stacks on one services stack | about 2.1 GiB |

These totals are calculated from the idle memory of the single containers, not measured with three platforms running. Kibana adds about 0.9 GB to each stack that has it, so sharing one saves that too.

## Setting up a services stack and two platform stacks

1. The services folder: create `services/.env` holding `STACK_ROLE=services`, then `./install.ps1 -targetFolder services -dbProvider postgres`. The installer builds nothing for this role and offers to start the servers.
2. One folder for each platform, each with its own ports: create its `.env` holding `STACK_ROLE=platform`, `SERVICES_FOLDER=../services`, `PLATFORM_PORT` and `FRONTEND_PORT`, then install it. A platform that needs no search index passes `-skipElasticsearch`. Its modules can come from your checkouts (`MODULE_SOURCE_PATHS`) as in any stack.
   ```pwsh
   ./install.ps1 -targetFolder mgmt -releaseChannel stable -skipElasticsearch
   ./install.ps1 -targetFolder tenant -releaseChannel stable
   ```
   Pass `-nonInteractive` to any of these to run unattended. The installer fills the rest of `.env`: the project name, the isolation keys (below) and the first `COMPOSE_FILE`, which follows the services stack (its database provider and HTTPS mode). `start.ps1` runs again at any time, and re-running it on a registered stack is safe.
3. Add one hosts line (below), once.
4. Use `https://<name>.dev.internal:<PLATFORM_PORT>` for every platform, from the browser, from other platforms in Docker and from platforms run from source.

Both folders of a pair live side by side by convention, but `SERVICES_FOLDER` can be any path.

## One URL per platform: the hosts line

Each platform has one name, `PLATFORM_HOSTNAME` (default `<project name>.dev.internal`), which is also its alias on the shared network. Docker platforms reach each other by that name; the browser and platforms run from source reach it through your hosts file, which the scripts never edit. `start.ps1` prints the line when a name does not resolve to this machine, for example:

```
127.0.0.1 mgmt.dev.internal tenant.dev.internal
```

Put it in `/etc/hosts` (Linux, macOS) or `C:\Windows\System32\drivers\etc\hosts` (Windows). Readiness checks use `127.0.0.1` (`localhost` with an IPv6 `BIND_ADDRESS`), so a missing line never blocks `start.ps1`, but a platform stack's catalog and page image URLs use the name, so images load in the browser only once the line exists. Calls between platforms need certificate validation to pass: the name must be covered by the development certificate, which the .NET SDK 10 or later issues (`*.dev.internal`). With an older certificate, `start.ps1` stops and names the fix: `dotnet dev-certs https --clean`, then `--trust`. A development certificate issued by a local CA is trusted inside the containers by listing the CA file in `EXTRA_CA_CERTS` (see [HTTPS and trust](https.md)).

## Isolation between platforms

Platforms on one server must not share data, so each `platform` stack has its own value of these keys, which the installer and `start.ps1` fill from the project name when they are empty:

| Key | Derived default | Isolates |
|-----|-----------------|----------|
| `DB_NAME` | `VirtoCommerce_<project name>`, with each `-` written as `_` | the database |
| `SEARCH_SCOPE` | `<project name>` | the index and alias prefix |
| `REDIS_CHANNEL` | `VirtoCommerceChannel-<project name>` | the cache and push notification channels |
| `REDIS_DATABASE` | the lowest index (0 to 15) that no other stack using Redis holds; a stack without Redis holds none | the key ring and the distributed locks |
| `PLATFORM_HOSTNAME` | `<project name>.dev.internal`, with each `_` written as `-`, a leading or trailing `-` dropped and the label cut to 63 characters (a folder `shop_` gets `shop.dev.internal`) | the platform's URL |

`PLATFORM_PORT`, `FRONTEND_PORT` and `VOLUME_PREFIX` are yours to keep apart: give each platform stack its own ports (the `.env.example` defaults would clash; a stack without a storefront needs no `FRONTEND_PORT`), and a `VOLUME_PREFIX` that differs from every other stack's and from the services stack's (empty means the folder name). `PLATFORM_PORT` must be a port number (1 to 65535) even with `SKIP_PLATFORM=true`, since the registration records it. An empty `REDIS_DATABASE` gets its index written to `.env` only once the stack is registered, so a start that stops before that leaves it empty.

`start.ps1` registers each platform stack in the services folder (`stacks/<project>.json`) and refuses one whose values equal another registered stack's. A registration whose folder was deleted is reported as stale and ignored. A registration file that cannot be read (not valid JSON, written by another version, a missing or wrong value, or a name that differs from its project) is never ignored, since it may belong to a running stack: `start.ps1` refuses and names the file, so fix or delete it. Concurrent starts serialise on `stacks/.lock`; a start that finds it held says that it waits for the other start, and after about 30 seconds stops, and you run it again. Any other failure to open it (for example `stacks/` not writable) stops start at once with the cause. A services folder on a network share may not lock reliably. The repository root can be a services folder: `/stacks/` is ignored by git.

The platform listens on `PLATFORM_PORT` inside its container too, in every role, so the same URL works from every caller.

## What a platform stack's `.env` holds

The services stack's `.env` is read in place, never copied, so the keys it owns (the four passwords, the database server's version and port, `STACK_VERSION`, the Elasticsearch, Kibana, Redis and Mailpit ports, `MAILPIT_VERSION`, `ES_MEM_LIMIT`, `SERVICES_NETWORK_NAME`, `SERVICES_CERTS_VOLUME`) are removed from a platform stack's `.env`, and every other key stays. If you delete a key that is not the services stack's, such as `VOLUME_PREFIX`, `start.ps1` puts it back from `.env.example`. A plain `docker compose` command in the platform folder sees the same values. Start refuses `STACK_ROLE=services` or `platform` in a folder that still holds the containers or volumes of its own standalone servers, and names them: start from a fresh folder, or remove them (in a services folder `./remove.ps1` does it; in a platform folder it never removes server data, so the message gives the `docker volume rm` or `docker rm -f` command). A role is set before the first install, never switched in place.

## Keep both stacks on the same release

A platform stack reads the services folder's compose file and `.env` in place, and each folder carries its own copy of the scripts and compose files. start-local does not check that they match. Install both from the same release (the same `-ref`), and when you update, run the installer in the services folder and in every platform folder. Docker Compose **2.24.6 or later** is required for every stack, and `stop.ps1` and `remove.ps1` refuse a `services` or `platform` folder on an older one, because such a Compose would take the platform folder for the services project.

## Stopping and removing

`./stop.ps1` and `./remove.ps1` in a platform folder act on that stack only: its containers, its own volumes and images; a full remove also drops its database and its own indexes from the services stack's servers, and unregisters it. The details of each, and the order to take a set down, are under [Removing services and platform stacks](#removing-services-and-platform-stacks).

## Removing services and platform stacks

Take a set down **platform stacks first, the services stack last**. A platform stack's `./remove.ps1` removes its containers, its own volumes and images and its folder, drops its database and its own search indexes from the services stack's servers (never another stack's, even one whose scope starts with this scope and a `-`), and removes its registration. It needs the services stack's servers running, to drop that data: it refuses, and removes nothing, while the services folder exists and its servers are not running, and there is no switch to override that. It also refuses, and removes nothing, when `DB_NAME` or `SEARCH_SCOPE` is not the one the stack is registered with (an emptied key means the default name), when `SERVICES_FOLDER` is empty, when the services folder exists but is not a services stack, when its `DB_NAME` or `SEARCH_SCOPE` (ignoring case) or its `VOLUME_PREFIX` is another registered stack's, or when another stack's registration file cannot be read; `-keepData` still works then. An earlier registration of the same folder under another project name counts as its own. When the services folder is gone, or holds neither `.env` nor `stacks/` (what a services stack's full remove leaves around a platform folder it kept), it removes the stack and warns that the database and indexes went with the services. `./remove.ps1 -keepData` in a platform stack keeps the database, the indexes and the registration, and needs no servers.

`./stop.ps1` and `./remove.ps1` in a platform folder refuse when its `.env` has no `COMPOSE_PROJECT_NAME`, because Compose would then act on the services project. In a services or platform folder they refuse when Docker Compose is older than 2.24.6, or not available at all, for the same reason. A standalone folder can still stop on an older Compose.

On the services stack, the guards name the registered stacks, and `-ignoreStacks` overrides them:

| Command in the services folder | Refuses while | `-ignoreStacks` |
|---|---|---|
| `./stop.ps1` | a registered stack's containers are running | stops the servers anyway: those stacks keep running without their database, search index, cache and test mailbox until `./start.ps1` runs here again (their data stays) |
| `./remove.ps1 -keepData` | a registered stack's containers are running (like `stop`); registered stacks alone do not stop it | removes the servers' containers anyway. `.env`, `stacks/` and any platform folder inside the services folder are kept |
| `./remove.ps1` (full) | the registry lists any stack, running or not: a stopped stack's database still lives on these servers | removes the services stack, with every database on it. Any platform folder inside the services folder is kept; its own `./remove.ps1` then warns that its data went with the services stack, and removes it |

A platform folder inside the services folder is one that a readable registration names, or one whose own `.env` holds `STACK_ROLE=platform` and a `SERVICES_FOLDER` that leads to this services folder (only folders directly inside it are looked at), so it is kept even when its registration is missing or cannot be read. The prompt names every folder that stays.

A registration whose folder is gone is reported as stale and ignored by these checks. A registration file that cannot be read makes `./stop.ps1` and `./remove.ps1` refuse, naming the file, unless you pass `-ignoreStacks`.

The guards see Docker containers only. A platform stack whose platform runs from source and that has no storefront runs no container, so it does not count as running: stop it (`./stop.ps1` in its folder) before you stop or remove the services stack.
