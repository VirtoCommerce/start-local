# 🚀 Run Virto Commerce Locally with Docker

Set up a complete Virto Commerce environment on your local machine with a single PowerShell script. The solution includes:
- Virto Commerce Backend (platform)
- Virto Commerce Frontend (storefront)
- Database (PostgreSQL, MySQL, or SQL Server)
- Redis
- Elasticsearch
- Kibana
- Mailpit (a test mailbox for the e-mails the platform sends)

Everything is configured in one `.env` file. The stack is served over HTTPS by default, and the platform and its modules can run from your own source checkouts instead of Docker.

> [!IMPORTANT]
> This setup is for local development and testing only. Not for production use!
>
> - **Ports bind to `127.0.0.1`** (`BIND_ADDRESS`), so the stack is reachable from your machine only. Set `BIND_ADDRESS=0.0.0.0` in `.env` to reach it from other machines, and only on a network you trust. Mailpit has no authentication, so its ports stay on `127.0.0.1` whatever `BIND_ADDRESS` is.
> - **In HTTPS mode (the default)** Elasticsearch and Kibana run with security on and TLS from a local setup CA, and the passwords come from `.env`.
> - **In HTTP mode** (`-allowInsecureHttp`, and every folder migrated from 1.x) Elasticsearch and Kibana run with security features disabled (`xpack.security.enabled=false`, TLS off). There is no authentication on the search cluster: anyone who can reach the published ports can read or modify the indexes. **Do not expose these ports beyond your local machine.**
>
> For production deployments, enable security and consult the official documentation for [Elasticsearch](https://www.elastic.co/guide/en/elasticsearch/reference/current/secure-cluster.html) and [Kibana](https://www.elastic.co/guide/en/kibana/current/using-kibana-with-security.html).

## 💻 System Requirements
- ~5 GB available disk space
- [PowerShell 7.4 or later](https://learn.microsoft.com/powershell/scripting/install/installing-powershell) on Windows, Linux and macOS (the scripts require it)
- [Docker](https://www.docker.com/) with Docker Compose **2.24.6 or later** (On Linux/macOS, configure Docker to run without sudo)
- [.NET SDK](https://dotnet.microsoft.com/download) (required for `vc-build` and for the HTTPS development certificate)
- [vc-build tool](https://github.com/VirtoCommerce/vc-build) (the installer installs or updates it: `dotnet tool update --global VirtoCommerce.GlobalTool`)

### Network access

The installer and the build download from these hosts. Add them to a proxy or firewall allowlist if you use one:

| Host | Used for |
|------|----------|
| `api.github.com` | the installer asks for the latest release |
| `github.com` | the release installer and the payload archive |
| `codeload.github.com` | the payload archive |
| `release-assets.githubusercontent.com` | the release installer asset |
| `raw.githubusercontent.com` | `build.ps1`: the module bundles (`bundles/stable.json`, `bundles/<name>/package.json`), and the platform image's `Dockerfile` and `wait-for-it.sh` from `VirtoCommerce/vc-docker` |

`build.ps1` also reaches the hosts that `vc-build` downloads from.

## 🏃‍♀️ Getting Started

### Install

Run this command in the folder where `VirtoLocal` should be created:

```pwsh
Invoke-WebRequest https://github.com/VirtoCommerce/start-local/releases/latest/download/install.ps1 -OutFile install.ps1; ./install.ps1
```

`install.ps1` downloads the latest release, copies its files into `VirtoLocal`, creates `.env`, asks what it needs, builds the images and starts the stack. The installer that runs always matches the files it installs.

Re-run the installer at any time to update the folder (`./install.ps1` from the folder's parent, or with `-targetFolder`; never from inside the folder) to the latest release. It overwrites scripts and compose files, and never overwrites `.env`: existing values and generated passwords are kept.

Run it unattended with the parameters below and `-nonInteractive`:

```pwsh
./install.ps1 -nonInteractive -dbProvider postgres -releaseChannel stable
```

After `docker compose up`, the services keep running whatever fails. Two failures stop the run with exit `1` in any mode, because the steps after them would fail too or leave a half-done import: the sign-in (the platform refuses every admin password, or gives no answer; after 5 failed sign-ins in a row it keeps admin locked for 15 minutes, the right password included), and the installed modules check. The other failures only warn: the platform not becoming ready (after 15 minutes, or sooner when its container keeps crashing; the storefront is not started then), the sample data, applying `ADMIN_PASSWORD`, or es-setup giving up on Kibana's password. A non-interactive run then exits `1`, and an interactive one `0`.

Once the platform is ready, `start.ps1` waits for a slow answer as long as the platform is alive. It gives up only when the platform crashed, when it is stuck (`/health` has been silent for 5 minutes), or after 30 minutes without an answer or any progress of the sample data import.

The old one-liner (`VirtoLocal_create_local_files.ps1` from `dev`) still works: it forwards to the latest release.

### Installer parameters

Parameters that persist are saved to `.env` (or to `COMPOSE_FILE`), so later runs keep them. Every parameter is optional.

| Parameter | Installer | build | start | remove | Persists to |
|-----------|:-:|:-:|:-:|:-:|-------------|
| `-targetFolder` / `-solutionFolder` (default `VirtoLocal` / the script's folder) | ✓ | ✓ | ✓ | ✓ | (the folder) |
| `-ref <branch or tag>` (aliases `-branch`, `-tag`) | ✓ | | | | `START_LOCAL_REF` |
| `-dbProvider postgres\|mysql\|sqlserver` | ✓ | | ✓ | | `COMPOSE_FILE` |
| `-releaseChannel`, `-customPackagesJson`, `-customFrontendUrl` | ✓ | ✓ | | | `RELEASE_CHANNEL`, `CUSTOM_PACKAGES_JSON`, `CUSTOM_FRONTEND_URL` |
| `-allowInsecureHttp` | ✓ | | ✓ | | `COMPOSE_FILE` (no `.https` overlays) |
| `-skipPlatform`, `-skipFrontend`, `-skipElasticsearch`, `-skipKibana`, `-skipRedis`, `-skipMailpit` | ✓ | | ✓ | | `COMPOSE_FILE`; `-skipPlatform` sets `SKIP_PLATFORM` |
| `-installSampleData` | ✓ | ✓ | ✓ | | per run |
| `-nonInteractive` (also automatic when stdin is redirected or `CI=true`) | ✓ | ✓ | ✓ | ✓ | per run |
| `-keepData` | | | | ✓ | per run |
| `-elasticsearchVersion` (obsolete) | ✓ | | | | set `STACK_VERSION` in `.env` |
| `-vcSolutionVersion` (obsolete) | ✓ | ✓ | | | use `-releaseChannel` |

Undo a persisted switch with `-<switch>:$false`, for example `./start.ps1 -skipKibana:$false`.

`stop.ps1` and `remove.ps1` also take `-ignoreStacks`, for a services stack that platform stacks still use (see [Shared services](#-shared-services) and *Uninstallation*).

### Database Provider Selection

The installer asks for a database provider unless you pass `-dbProvider`:

| Provider   | Default Version | Default Port |
|------------|-----------------|--------------|
| PostgreSQL | 18.3            | 5432         |
| MySQL      | 9.3             | 3306         |
| SQL Server | 2022-latest     | 1433         |

#### Switching Database Providers

To switch providers after the initial setup, run `./stop.ps1` (if the stack is running), then `./start.ps1 -dbProvider mysql` (or `postgres`, `sqlserver`). The provider is read from the database file listed in `COMPOSE_FILE`; there is no `DB_PROVIDER` key.

Each provider stores its data in a separate Docker volume. Switching providers does **not** remove the previous provider's data, and it is still there when you switch back. Only a full `./remove.ps1` removes all volumes.

### Release channels

`RELEASE_CHANNEL` (or `-releaseChannel`) picks what `build.ps1` installs. Learn more about the release strategy by [following this link](https://docs.virtocommerce.org/platform/developer-guide/Updating-Virto-Commerce-Based-Project/release-strategy-overview/).
- `stable`: the latest stable backend bundle with its compatible storefront
- `stable:<N>`: stable bundle number `<N>`
- `edge`: the newest backend and storefront releases
- `custom`: your own backend package manifest. `CUSTOM_PACKAGES_JSON` is a local `package.json` path or an `http(s)://` URL (a relative path is saved as an absolute one). `CUSTOM_FRONTEND_URL` is an optional direct URL of a storefront ZIP; when it is empty, the latest `vc-frontend` GitHub release is used.

#### Updating keeps the module set

The first build installs the channel's modules: the recommended ones for `stable` and `edge`, yours for `custom`. `vc-package.json` in the folder records what each build installed. A later `stable` or `edge` build moves the platform and those same modules to the channel's versions and adds no others, as `vc-build update` does; a `custom` build installs your manifest as given.

Why the set is kept: the installed modules created the database's tables and migrated them, and migrations only go forward. A module dropped from the set leaves its data behind with no code that uses it, and an older version of a module may not run on tables a newer one migrated. So a build that would install an older platform or module version than the last one stops before it changes anything. For the same reason, `./remove.ps1 -keepData` keeps `vc-package.json` together with the volumes: the kept database belongs to that module set.

To start from the recommended modules, start from a clean folder: a full `./remove.ps1` (which deletes the volumes), then install again.

> [!WARNING]
> **Keeping the data but switching the module set is an advanced scenario, at your own risk.** start-local does not check it. Back up the database first. Then run `./remove.ps1 -keepData`, delete `vc-package.json`, and install again (or point `-customPackagesJson` at the set you want). Without `vc-package.json` the build has nothing to compare with, so it cannot refuse versions older than the ones your database was migrated to.

```pwsh
./install.ps1 -releaseChannel custom -customPackagesJson ./my-packages.json
./build.ps1 -releaseChannel custom -customPackagesJson https://example.com/my-bundle/package.json -customFrontendUrl https://example.com/my-frontend.zip
```

### Sample Data Installation

Sample data (catalogs, products, and so on) is imported only when you ask for it: pass `-installSampleData` to `install.ps1`, `build.ps1` or `start.ps1`, usually once, on the first install. The platform imports it into any database that never had it, an existing one with your data included, so no run imports it unasked. In a non-interactive run, `ADMIN_PASSWORD` is applied again after the import, whose users reset admin to the seeded password. `start.ps1` waits until the import ends, also for one that an earlier run started. When it has to stop waiting, it leaves `ADMIN_PASSWORD` unapplied: run it again once the import has ended.

### Created Files and Folders

```
VirtoLocal/
├── .env                  # the configuration (created from .env.example)
├── docker-compose.yml    # the base compose file, which keeps plain `docker compose` working in the folder
├── docker-compose/       # the other compose files; COMPOSE_FILE lists the files in use
├── backend/              # created by build.ps1: the exported development certificate (certs/), and the build context of the platform image
├── frontend/             # the storefront Dockerfile and nginx templates
├── scripts/              # helpers the scripts load
├── stacks/               # a services stack only: one registration file per platform stack
├── logs/                 # log and pid file of a platform run from source
├── install.ps1           # the installer; re-run it from the parent folder (or with -targetFolder) to update
└── build.ps1 start.ps1 stop.ps1 remove.ps1
```

- `build.ps1` builds the platform and storefront images, and exports the HTTPS development certificate.
- `start.ps1` starts the stack, waits for the platform, and prints the URLs.
- `stop.ps1` stops the stack and keeps the data. The services restart with Docker (`restart: unless-stopped`) until you stop them.
- `remove.ps1` removes the stack (see Uninstallation below).

### Endpoints
After running the script (HTTPS mode, the default):
* **Virto Commerce Frontend**: https://localhost (`FRONTEND_PORT=443`)
* **Virto Commerce Backend**: https://localhost:8090 (`PLATFORM_PORT`)
* **Mailpit** (the e-mails the platform sends): http://localhost:8025 (`MAILPIT_PORT`), over HTTP in both modes

In HTTP mode (`-allowInsecureHttp`) the same services run at http://localhost (`FRONTEND_PORT=80`) and http://localhost:8090. `start.ps1` prints the actual URLs at the end of every run.

### Initial Configuration
1. Open the **Virto Commerce Backend** and sign in using the default credentials:
    * Username: **admin**
    * Password: **store**
1. You will be prompted to change the password upon first login.
1. Review or install the sample data set to populate the system with example products and catalogs.
1. Navigate to the Search Index section and ensure that all indexes are built successfully.
1. Open the Virto Commerce Frontend to view and explore the sample data.

Non-interactive runs (`-nonInteractive`, redirected stdin, or `CI=true`) do not use the default password: on every start they sign in as `admin` with `ADMIN_PASSWORD` from `.env`, or else with the default `store`, and set the password to `ADMIN_PASSWORD` (generating and saving one when the key is empty), without a change-password prompt. Interactive runs never touch the admin password.

Changing `ADMIN_PASSWORD` after the first start is not applied automatically: the platform then accepts neither the new value nor `store`, so `start.ps1` stops with exit `1` and a hint about the lockout. To change the password, change it in the platform UI first, then put the same value in `.env`. Interactive runs sign in too, to check the modules: once you change the password at the first sign-in, `store` is refused, so put the new password in `ADMIN_PASSWORD` in `.env`, or every start stops.

Please take a look at [Virto Commerce Documentation](https://docs.virtocommerce.org/) for additional configuration and customisation guidance.

## ⚙️ Configuration: the `.env` file

`.env` is the only configuration. Edit it, then run `./start.ps1` again. Every script also keeps `COMPOSE_FILE` in its canonical order. A plain `docker compose up` inside the folder sees the same `.env`.

| Key | Meaning |
|-----|---------|
| `START_LOCAL_LAYOUT` | `2`; maintained by the scripts. A `.env` without it is treated as an old 1.x file and migrated, unless it sets `COMPOSE_FILE` and no `DB_PROVIDER` (see [Writing `.env` before the first install](#writing-env-before-the-first-install)) |
| `START_LOCAL_REF` | the release tag or branch of the installed files |
| `COMPOSE_PATH_SEPARATOR` | `;`; the same `.env` works on Windows and Linux |
| `COMPOSE_FILE` | the compose files that make up the stack (see below) |
| `VOLUME_PREFIX` | prefix of the Docker volume names; empty means the folder name (`virto` for migrated folders) |
| `BIND_ADDRESS` | interface the ports bind to; `127.0.0.1` by default, `0.0.0.0` allows other machines |
| `RELEASE_CHANNEL`, `CUSTOM_PACKAGES_JSON`, `CUSTOM_FRONTEND_URL` | what `build.ps1` installs (see [Release channels](#release-channels)) |
| `SEARCH_PROVIDER` | the platform's search provider module; `ElasticSearch8` by default |
| `ADMIN_PASSWORD` | applied by non-interactive runs (see [Initial Configuration](#initial-configuration)) |
| `PLATFORM_SOURCE_PATH`, `MODULE_SOURCE_PATHS` | run from source (see below); empty means Docker |
| `SKIP_PLATFORM` | `true`: no platform runs at all, in Docker or from source; you run it yourself |
| `PGSQL_VERSION`, `MYSQL_VERSION`, `MSSQL_VERSION`, `STACK_VERSION`, `MAILPIT_VERSION` | image versions; `STACK_VERSION` is the Elasticsearch and Kibana version; keep Mailpit at `v1.31.1` or later, since an older one ignores the host name check that protects its messages |
| `PGSQL_PORT`, `MYSQL_PORT`, `MSSQL_PORT`, `ES_PORT`, `KIBANA_PORT`, `REDIS_PORT`, `MAILPIT_PORT` (web UI), `MAILPIT_SMTP_PORT`, `PLATFORM_PORT`, `FRONTEND_PORT` | published ports; the port of every part in use must be set, because `start.ps1` refuses an empty one (Docker would publish it on a random port) |
| `ES_MEM_LIMIT` | Elasticsearch memory limit; it sizes the heap itself |
| `STACK_ROLE` | empty: a standalone stack (own servers, the default); `services`: the servers only; `platform`: a platform that uses a services stack (see [Shared services](#-shared-services)) |
| `SERVICES_FOLDER` | `platform` only, required: the services stack's folder, absolute or relative to this folder |
| `PLATFORM_HOSTNAME` | `platform` only: the platform's one name, a single lower case label of at most 63 characters before `.dev.internal`; empty means `<project name>.dev.internal` |
| `PEER_PLATFORMS_FROM_SOURCE` | `platform` stack with a Docker platform: `;`-separated `PLATFORM_HOSTNAME`s of the platforms it calls that run from source (see [Run from source](#-run-from-source)) |
| `DB_NAME` | the platform's database; empty means `VirtoCommerce3`, or `VirtoCommerce_<project name>` in a `platform` stack |
| `SEARCH_SCOPE` | the search index prefix (`Search:Scope`); empty means the platform's default, or the project name in a `platform` stack |
| `REDIS_CHANNEL` | the Redis channel of the cache and of push notifications; empty means `VirtoCommerceChannel`, or `VirtoCommerceChannel-<project name>` in a `platform` stack |
| `REDIS_DATABASE` | the Redis database index; empty means `0`, or the lowest free index (0 to 15) in a `platform` stack that uses Redis |
| `EXTRA_CA_CERTS` | `;`-separated certificate files the Docker platform trusts besides the container's own, for example your local CA (see [HTTPS and trust](#-https-and-trust)); a relative path is relative to this folder |
| `COMPOSE_PROJECT_NAME` | the Compose project name; empty means the folder name. The scripts write it in a `services` or `platform` stack |
| `SERVICES_NETWORK_NAME`, `SERVICES_CERTS_VOLUME` | `services` only; written by its first `start.ps1`: the shared network (`<project name>-shared`) and the certificates volume. Never set them by hand |
| `DB_PASSWORD`, `REDIS_PASSWORD`, `ELASTIC_PASSWORD`, `KIBANA_PASSWORD` | generated at install when empty (16 letters and digits, always with a lowercase letter, an uppercase letter and a digit) and **never rotated**; an existing database volume keeps the password it was created with |

`.env` rules: one `KEY=value` per line, with comments on their own lines, saved as UTF-8. A quote must close on the same line. A value that `.env` cannot store unchanged (for example a password with `$`, `#`, quotes or a newline) is refused with a message naming the key, never written corrupted. The scripts read every value as Docker Compose does: the same quotes, escapes and comments, and `$name` / `${name:-default}` expanded (`$$` is a literal `$`). `start.ps1` refuses a `$name` in one of the passwords, because the password would then be the text with the variable replaced, usually by nothing; write `$$` for a literal `$`. The four service passwords (`DB_PASSWORD`, `REDIS_PASSWORD`, `ELASTIC_PASSWORD`, `KIBANA_PASSWORD`) also cannot contain `;` `,` `'` `"` `\` or a control character, nor start with `=` or start or end with a space: the platform's connection strings, the Redis options and the Elasticsearch setup break on them, and Compose cannot quote a value. Generated passwords are letters and digits. It refuses one in `ADMIN_PASSWORD` too, because Compose reads all of `.env` and would warn about that variable on every run.

`FRONTEND_PORT` follows the mode: switching to HTTPS rewrites `80` to `443`, and switching to HTTP rewrites `443` to `80`. Any other value is yours and is never touched.

### `COMPOSE_FILE`

`COMPOSE_FILE` lists the stack: the database, the platform, Elasticsearch, Kibana, Redis, Mailpit, the storefront, plus small link files that wire two parts together and `.https` overlays. Pick parts with the `-skip*` switches and `-dbProvider`; do not hand-edit the link files and overlays, because every script run adds the missing ones and removes the ones that no longer apply. Your own override files stay listed after the built-in files, so you can add them by hand.

`docker-compose/es-limited.yml` is the one opt-in file: add it to `COMPOSE_FILE` to run Elasticsearch single-node, without memory locking (for hosts that cap kernel resource limits, such as cloud VMs and CI). It is safe over existing data.

### 📧 Test e-mails (Mailpit)

The platform sends every notification (registration and e-mail verification, password reset, invitations, order notifications, MFA codes) to [Mailpit](https://github.com/axllent/mailpit), a test mailbox that accepts all messages and never delivers them to real recipients.

- **Web UI:** http://localhost:8025 (`MAILPIT_PORT`). It has no login, so the web UI and the REST API answer only as `localhost` or an IP address. Any other host name gets a 403, `http://mailpit:8025` from another container included.
- **SMTP:** `mailpit:1025` inside Docker, `localhost:1025` (`MAILPIT_SMTP_PORT`) from your machine. `start.ps1` gives both the Docker platform and a platform run from source the right address (the `Notifications:*` settings). The login and password are placeholders: Mailpit accepts any.
- **Storage:** the latest 5000 messages are kept in the `<prefix>_mailpitdata` volume and survive `stop.ps1`. A full `remove.ps1` deletes them.
- **Turning it off or on:** `-skipMailpit` leaves it out, and the platform then uses its own mail settings. A folder installed before Mailpit was added does not get it by itself: after you update the folder with the installer, run `./start.ps1 -skipMailpit:$false`.
- **Shared services:** the services stack runs one Mailpit, so the messages of all its platform stacks are in one mailbox. To add it to existing stacks, run `./start.ps1 -skipMailpit:$false` in the services folder first, then in each platform folder.

Tests and scripts can read the messages through the [REST API](https://mailpit.axllent.org/docs/api-v1/):

```pwsh
# Find messages by recipient and subject
Invoke-RestMethod 'http://127.0.0.1:8025/api/v1/search?query=to:"user@example.com" subject:"password"'

# Read one message: HTML, text, headers, attachments
Invoke-RestMethod 'http://127.0.0.1:8025/api/v1/message/<ID>'

# Delete all messages
Invoke-RestMethod -Method Delete 'http://127.0.0.1:8025/api/v1/messages'
```

> [!NOTE]
> Storefront password reset e-mails are not sent while the store has no URL, although the request reports success. The `B2B-store` store of the sample data has none: open the store in the Virto Commerce Backend and set both its URL and its secure URL to the storefront address, for example `https://localhost`.

### Writing `.env` before the first install

A wrapper (for example a cloud environment) can write `VirtoLocal/.env` before the first install. The installer keeps that file: it adds the keys it lacks, fills empty passwords, and asks for (or, with `-nonInteractive`, fails on) empty required keys; values that are set stay, unless you pass a parameter for them. For the file to count as a current one, it must set a non-empty `COMPOSE_FILE` or a `STACK_ROLE`, and no `DB_PROVIDER` (or `START_LOCAL_LAYOUT=2`); otherwise it is treated as a 1.x file and migrated.

## 🧱 Shared services

By default a folder is a **standalone** stack: its own database server, Elasticsearch, Kibana, Redis and Mailpit next to its platform and storefront. To run several platforms on one set of servers, split them into roles with `STACK_ROLE` in `.env`, set before the first install:

| Role | Runs | Needs |
|------|------|-------|
| empty (standalone) | everything, as in the rest of this README | |
| `services` | the database server, Elasticsearch, Kibana, Redis, Mailpit and the certificates volume; no platform, no storefront, no release channel, no image to build | |
| `platform` | a platform and a storefront (with their own modules and images) on the servers of a services stack | `SERVICES_FOLDER`, a running services stack |

A `platform` stack uses the services stack's database server always, and Elasticsearch, Redis and Mailpit unless you pass `-skipElasticsearch`, `-skipRedis` or `-skipMailpit` (it never uses Kibana). Start refuses a stack that uses a server its services stack does not run, and tells apart a services folder that does not exist, one that is not a services stack (no `.env` with `STACK_ROLE=services`) and one never started, with the fix for each.

### Setting up a services stack and two platform stacks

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

### One URL per platform: the hosts line

Each platform has one name, `PLATFORM_HOSTNAME` (default `<project name>.dev.internal`), which is also its alias on the shared network. Docker platforms reach each other by that name; the browser and platforms run from source reach it through your hosts file, which the scripts never edit. `start.ps1` prints the line when a name does not resolve to this machine, for example:

```
127.0.0.1 mgmt.dev.internal tenant.dev.internal
```

Put it in `/etc/hosts` (Linux, macOS) or `C:\Windows\System32\drivers\etc\hosts` (Windows). Readiness checks use `127.0.0.1` (`localhost` with an IPv6 `BIND_ADDRESS`), so a missing line never blocks `start.ps1`, but a platform stack's catalog and page image URLs use the name, so images load in the browser only once the line exists. Calls between platforms need certificate validation to pass: the name must be covered by the development certificate, which the .NET SDK 10 or later issues (`*.dev.internal`). With an older certificate, `start.ps1` stops and names the fix: `dotnet dev-certs https --clean`, then `--trust`. A development certificate issued by a local CA is trusted inside the containers by listing the CA file in `EXTRA_CA_CERTS` (see [HTTPS and trust](#-https-and-trust)).

### Isolation between platforms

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

### What a platform stack's `.env` holds

The services stack's `.env` is read in place, never copied, so the keys it owns (the four passwords, the database server's version and port, `STACK_VERSION`, the Elasticsearch, Kibana, Redis and Mailpit ports, `MAILPIT_VERSION`, `ES_MEM_LIMIT`, `SERVICES_NETWORK_NAME`, `SERVICES_CERTS_VOLUME`) are removed from a platform stack's `.env`, and every other key stays. If you delete a key that is not the services stack's, such as `VOLUME_PREFIX`, `start.ps1` puts it back from `.env.example`. A plain `docker compose` command in the platform folder sees the same values. Start refuses `STACK_ROLE=services` or `platform` in a folder that still holds the containers or volumes of its own standalone servers, and names them: start from a fresh folder, or remove them (in a services folder `./remove.ps1` does it; in a platform folder it never removes server data, so the message gives the `docker volume rm` or `docker rm -f` command). A role is set before the first install, never switched in place.

### Keep both stacks on the same release

A platform stack reads the services folder's compose file and `.env` in place, and each folder carries its own copy of the scripts and compose files. start-local does not check that they match. Install both from the same release (the same `-ref`), and when you update, run the installer in the services folder and in every platform folder. Docker Compose **2.24.6 or later** is required for every stack, and `stop.ps1` and `remove.ps1` refuse a `services` or `platform` folder on an older one, because such a Compose would take the platform folder for the services project.

### Stopping and removing

`./stop.ps1` and `./remove.ps1` in a platform folder act on that stack only: its containers, its own volumes and images; a full remove also drops its database and its own indexes from the services stack's servers, and unregisters it. The details of each, and the order to take a set down, are under *Uninstallation* below.

## 🔒 HTTPS and trust

The stack is served over HTTPS by default:
- **Platform and storefront** use the ASP.NET Core development certificate. `build.ps1` exports it (`dotnet dev-certs`) and `start.ps1` delivers it to the containers through a Docker volume. Only the module source paths need Docker Desktop File Sharing.
- **Elasticsearch and Kibana** use their own certificates from a local setup CA. The Docker platform trusts that CA through `SSL_CERT_DIR` (the CA in the certificates volume joins the system roots); a platform run from source trusts it through the CA fingerprint in its settings file.
- Use `-allowInsecureHttp` to get plain HTTP instead. The stack is never served over both at once.

**The scripts never install certificate trust.** Until you trust the development certificate, browsers and tools warn about it. `start.ps1` prints two routes, and you choose one:
1. `dotnet dev-certs https --trust`: Windows and macOS. On Ubuntu and Fedora (.NET 9 or later), also set `SSL_CERT_DIR` to the trust folder followed by your distribution's OpenSSL certificate folder, for example on Ubuntu `export SSL_CERT_DIR="$HOME/.aspnet/dev-certs/trust:/usr/lib/ssl/certs"`; `dotnet dev-certs https --trust --verbose` prints the exact value.
2. Copy the exported certificate into the Linux system store:
   ```bash
   sudo cp backend/certs/localhost.pem /usr/local/share/ca-certificates/start-local-dev.crt
   sudo update-ca-certificates
   ```

**Extra CAs for the Docker platform (`EXTRA_CA_CERTS`).** List certificate files, `;`-separated, and `start.ps1` mounts each read-only into the platform container and adds their folder to `SSL_CERT_DIR` next to the system roots. Use it for a development certificate issued by a local CA, or for one platform that calls another by its `.dev.internal` URL. It works in every role. A file is trusted by itself only when it is self-signed or a CA: a leaf certificate issued by a local CA needs that CA's file. `start.ps1` refuses an entry that is not a file. On Docker Desktop the files must be inside its shared folders (Settings, Resources, File sharing), or Docker refuses the mount.

The Elasticsearch setup CA is trusted the same way after you copy it out of the setup container: `docker compose cp es-setup:/usr/share/elasticsearch/config/certs/ca/ca.crt ./ca.crt`.

**Renewing the development certificate.** The .NET development certificate expires after a year. To renew it:
1. `dotnet dev-certs https --clean`, then `dotnet dev-certs https --trust` (this creates a new certificate and trusts it as in route 1).
2. Delete `backend/certs` in the solution folder. `start.ps1` exports the certificate again when `backend/certs/localhost.pem` is missing (`build.ps1` in HTTPS mode exports it on every run).
3. `./stop.ps1`, then `./start.ps1`. Every HTTPS start copies `backend/certs` into the certificates volume; the platform and storefront containers read the certificate when they start, so they must be recreated, which `stop.ps1` does by removing them.

If you trust the certificate through route 2, copy the new `backend/certs/localhost.pem` into the system store again after step 3.

## 🧩 Run from source

The platform and the modules can run from your own checkouts. `start.ps1` only runs them; you build them yourself or from your IDE, and `start.ps1` fails fast when the build output is missing.

| Part | Docker (default) | From source |
|------|------------------|-------------|
| Platform | `PLATFORM_SOURCE_PATH` empty | `PLATFORM_SOURCE_PATH` is a vc-platform checkout or a prebuilt platform folder |
| Modules | installed by `build.ps1` from the release channel | `MODULE_SOURCE_PATHS`: module `*.Web` folders separated by `;`, **or** one whole `modules` folder, never both |
| Storefront | `docker-compose/frontend.yml` listed | not supported; run it with yarn and pass `-skipFrontend` |
| Database, Elasticsearch, Kibana, Redis, Mailpit | always Docker | not applicable |

- **Platform from source.** `start.ps1` writes the platform settings (the same values the Docker platform gets) to `VirtoCommerce.Platform.Web.settings.json` in the platform's content root, then runs it in the background with `ASPNETCORE_ENVIRONMENT=Development`, writing `logs/platform.log` and `logs/platform.pid` (on Windows, errors go to `logs/platform.error.log`). `stop.ps1` and `remove.ps1` stop it. It needs a .NET 10 platform and the content root as the working directory, which also applies to an IDE launch. With the storefront in Docker on native Linux Docker Engine, the platform also listens on the Docker bridge address (usually `172.17.0.1`): the storefront reaches the host through it. That address is far narrower than `0.0.0.0`, but not loopback: Linux answers for its own addresses on every interface, so a machine on your network that routes `172.17.0.0/16` to this host can reach the platform there too. Drop such traffic with a firewall rule if that matters on your network (for example, accept `PLATFORM_PORT` only from `docker0` and the Compose networks). A firewall that filters `docker0` must let the storefront through to `PLATFORM_PORT`.
- **In a shared-services platform stack.** A platform from source reaches the servers of its services stack on `localhost` and their published ports, and always also listens on the Docker bridge address on native Linux Docker Engine (the firewall note above applies), because a Docker platform may call it. Its URL is the same `https://<name>.dev.internal:<PLATFORM_PORT>` as for a Docker platform, through the hosts line. A **Docker** platform reaches a platform run from source only if you list that platform's `PLATFORM_HOSTNAME` in its own `PEER_PLATFORMS_FROM_SOURCE` (`;`-separated, for example `PEER_PLATFORMS_FROM_SOURCE=mgmt.dev.internal`); each name becomes `extra_hosts: <name>:host-gateway` on its container. Every other combination works with the key empty: a Docker peer resolves on the shared network, and a platform run from source uses the hosts line. When you switch a peer between Docker and source, update the callers' key and restart them.
- **Platform skipped (`SKIP_PLATFORM=true` or `-skipPlatform`).** No platform runs at all, neither in Docker nor from source: you run it yourself, for example from a debugger, on `PLATFORM_PORT`. `start.ps1` starts the other services and skips the modules check, the sample data and the admin password. With `PLATFORM_SOURCE_PATH` set, it also writes the settings file and the module links and prints the command to launch the platform; without it, it prints the URL the platform should listen on. `-skipPlatform:$false` brings the platform back: from source when `PLATFORM_SOURCE_PATH` is set, otherwise in Docker (`docker-compose/platform.yml` returns to `COMPOSE_FILE` by itself).
- **Modules.** With a platform from source, each `*.Web` folder is symlinked into `<platform>/modules/<module id>`, and a `modules` folder becomes the platform's modules folder. On Windows, creating symlinks needs Developer Mode or an elevated shell. With the Docker platform, `start.ps1` generates `docker-compose/platform-modules.yml` with bind mounts of the module folders over the installed modules.

## 🔄 Daily use

```pwsh
./start.ps1      # start the stack (re-run after editing .env)
./stop.ps1       # stop the stack, keep all data
./build.ps1      # rebuild the images for the current RELEASE_CHANNEL
```

After changing `.env`, run `./start.ps1` again.

## ⬆️ Upgrading from 1.x

First, while the 1.x stack is still running, copy its uploaded assets out of the platform container: 1.x kept them in the container, which the upgrade replaces (see **Uploaded assets are on a volume** below).

Then run the new installer over the existing folder (`./install.ps1` in its parent folder, or the one-liner above). It copies the new files and **migrates `.env`**, keeping its values and passwords; no volume is deleted. The migration:
- turns `DB_PROVIDER` into `COMPOSE_FILE`, and adds the keys that the new `.env` has;
- sets `VOLUME_PREFIX=virto`, so the existing `virto_*` volumes keep their names and your data stays attached;
- sets `STACK_VERSION=8.18.0`, the 1.x default, when the old `.env` has no `STACK_VERSION`, so Elasticsearch keeps the version its data was written with;
- removes the keys the layout no longer reads (`DB_PROVIDER`, `ES_CLUSTER_NAME`, `ES_LICENSE`) and writes `START_LOCAL_LAYOUT=2`.

Then the installer rebuilds the images without asking: the 1.x images do not run with the new compose files. The old `vc-platform:local-latest` and `vc-frontend:local-latest` images are left alone; delete them with `docker image rm` when you no longer need them.

> [!NOTE]
> The upgrade covers folders installed by start-local 1.0 (`v1.0.0`). Folders installed before it are not supported: the installer stops with "DB_PROVIDER in .env is missing" before it changes anything, or migrates onto volumes their data is not in.

What changes for a migrated folder:
- **HTTP mode.** It keeps running over HTTP, so its URLs stay the same. Switch to HTTPS later with `./start.ps1 -allowInsecureHttp:$false`; `FRONTEND_PORT` moves from `80` to `443` if you had not changed it. Elasticsearch stays at the version in `STACK_VERSION` and keeps its data.
- **`BIND_ADDRESS=127.0.0.1`.** The published ports now bind to your machine only. To reach the stack from other machines again, set `BIND_ADDRESS=0.0.0.0` in `.env`.
- **Redis** is now a cache without a volume, and the platform uses it. The old `virto_redisdata` volume is left alone, and a full `./remove.ps1` deletes it.
- **Mailpit** receives the platform's e-mails. A 1.x folder that had it already keeps its messages and its `MAILPIT_*` values. Pass `-skipMailpit` to keep the platform's own mail settings.
- **Modules come from the image.** Every build's modules now match its platform; modules installed from the admin UI do not survive a new container. The old `virto_modules-data` volume is left alone, and a full `./remove.ps1` deletes it.
- **Uploaded assets are on a volume.** Catalog and page images and order documents (`wwwroot/assets`) are now kept in `virto_assets-data`. A 1.x platform kept them inside its container, so they were lost on every `stop-VC-solution.ps1`, and the upgrade's first start replaces that container too. Before the installer: `docker cp <platform container>:/opt/virtocommerce/platform/wwwroot/assets ./assets`. After it, in the folder: `docker compose cp ./assets/. vc-platform-web:/opt/virtocommerce/platform/wwwroot/assets`.
- **The old scripts are guards.** `build-VC-solution.ps1`, `start-VC-solution.ps1`, `stop-VC-solution.ps1` and `remove-VC-solution.ps1` were renamed to `build.ps1`, `start.ps1`, `stop.ps1` and `remove.ps1`. The old names now only print that and stop.

> [!WARNING]
> An old installer run over an existing folder (the 1.x `VirtoLocal_create_local_files.ps1`) **regenerates the passwords in `.env`**, and an existing database volume no longer accepts them. Restore the passwords from a backup of the old `.env` before you start the stack, then run the new installer.

**Staying on the old layout.** The 1.x layout lives on the `release/1.0` branch (tag `v1.0.0`). To install it, download `VirtoLocal_create_local_files.ps1` from that branch and run it with `-branch release/1.0` (the old installer defaults to `dev`):

```pwsh
Invoke-WebRequest https://raw.githubusercontent.com/VirtoCommerce/start-local/release/1.0/VirtoLocal_create_local_files.ps1 -OutFile VirtoLocal_create_local_files.ps1; ./VirtoLocal_create_local_files.ps1 -branch release/1.0
```

The new `install.ps1` installs the new layout only; given a ref without `install.ps1`, such as `release/1.0`, it stops and prints this advice.

## 🛠️ Troubleshooting

### Clearing Docker builder cache

In some cases, a failed or interrupted build can leave stale layers in the Docker builder cache, causing subsequent `build.ps1` runs to fail or produce unexpected results (e.g., missing files, outdated dependencies, or errors that disappear after a fresh pull). If you suspect this, inspect and clear the cache, then rebuild.

Check overall Docker disk usage (images, containers, volumes, build cache):

```pwsh
docker system df
```

For a detailed breakdown of individual build cache entries and their sizes:

```pwsh
docker system df -v
```

Or list builder cache records directly:

```pwsh
docker builder du
```

Remove all build cache:

```pwsh
docker builder prune -af
```

To reclaim space from unused images, containers, networks, **and** build cache in one go:

```pwsh
docker system prune -af
```

> [!WARNING]
> These commands remove cache/data on the host globally, not just for this solution. Subsequent builds of other projects will be slower until their caches are repopulated, and `docker system prune` will also delete any stopped containers and dangling images from unrelated projects.

## 🗑️ Uninstallation

Run `./remove.ps1` from the solution folder (it asks to confirm; `-nonInteractive` does not ask):
- stops the containers, and the platform when it runs from source
- deletes the persistent volumes (`<VOLUME_PREFIX>_*`) with all their data
- removes the `vc-platform` and `vc-frontend` images of this folder
- removes the folder

`./remove.ps1 -keepData` removes the containers, network, images and every file in the folder except `.env`, `vc-package.json` and your own compose files that `COMPOSE_FILE` lists, and keeps the volumes. Run the installer over the folder again to restore the stack with its data and its module set (see [Updating keeps the module set](#updating-keeps-the-module-set)).

### Services and platform stacks

Take a set down **platform stacks first, the services stack last**. A platform stack's `./remove.ps1` removes its containers, its own volumes and images and its folder, drops its database and its own search indexes from the services stack's servers (never another stack's, even one whose scope starts with this scope and a `-`), and removes its registration. It needs the services stack's servers running, to drop that data: it refuses, and removes nothing, while the services folder exists and its servers are not running, and there is no switch to override that. It also refuses, and removes nothing, when `SERVICES_FOLDER` is empty, when the services folder exists but is not a services stack, when its `DB_NAME` or `SEARCH_SCOPE` (ignoring case) or its `VOLUME_PREFIX` is another registered stack's, or when another stack's registration file cannot be read; `-keepData` still works then. An earlier registration of the same folder under another project name counts as its own. When the services folder is gone, or holds neither `.env` nor `stacks/` (what a services stack's full remove leaves around a platform folder it kept), it removes the stack and warns that the database and indexes went with the services. `./remove.ps1 -keepData` in a platform stack keeps the database, the indexes and the registration, and needs no servers.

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

`remove.ps1` refuses a folder that contains `.git` (a repository checkout); run it from an installed solution folder. When a volume or image cannot be removed, Docker is not reachable, or something other than Elasticsearch answers on the services stack's `ES_PORT` (so a platform stack's indexes cannot be listed; the message names the request that got no Elasticsearch answer), it says why, exits `1` and keeps the files and `.env`, so you can run it again.

> [!WARNING]
> A full remove permanently destroys all data.

> [!WARNING]
> Database (PostgreSQL, MySQL, or SQL Server), Redis, Elasticsearch, Kibana, and Mailpit base images remain installed.

## 🧪 Advanced / Testing

`install.ps1` supports a `-ref` parameter that installs a branch or tag of the [start-local](https://github.com/VirtoCommerce/start-local) repository instead of the latest release. Use this when testing changes from a feature branch:

```pwsh
./install.ps1 -ref feature/my-test-branch
```

`-branch` (its name before 2.0) and `-tag` are aliases: `./install.ps1 -tag v2.0.0`.

The ref is saved as `START_LOCAL_REF`. This parameter is intended for development and testing of the `start-local` scripts themselves.

Run the tests with `pwsh -NoProfile -File tests/Invoke-Tests.ps1 -Tier Unit|Compose|All` (Pester 5).

## References
* [Home](https://virtocommerce.com)
* [Community](https://www.virtocommerce.org)
* [Documentation](https://docs.virtocommerce.org/)

## License

Copyright (c) Virto Solutions LTD.  All rights reserved.

Licensed under the Virto Commerce Open Software License (the "License"); you
may not use this file except in compliance with the License. You may
obtain a copy of the License at

http://virtocommerce.com/opensourcelicense

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
implied.
