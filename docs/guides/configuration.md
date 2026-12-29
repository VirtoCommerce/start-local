# Configuration

Everything that can be set is in one file, `VirtoLocal/.env`. The parameters of the scripts are a shortcut to it.

## Installer parameters

Parameters that persist are saved to `.env` (or to `COMPOSE_FILE`), so later runs keep them. Every parameter is optional.

| Parameter | Installer | build | start | remove | Persists to |
|-----------|:-:|:-:|:-:|:-:|-------------|
| `-targetFolder` / `-solutionFolder` (default `VirtoLocal` / the script's folder) | ✓ | ✓ | ✓ | ✓ | (the folder) |
| `-ref <branch or tag>` (aliases `-branch`, `-tag`) | ✓ | | | | `START_LOCAL_REF` |
| `-dbProvider postgres\|mysql\|sqlserver` | ✓ | | ✓ | | `COMPOSE_FILE` |
| `-releaseChannel`, `-customPackagesJson`, `-customFrontendUrl` | ✓ | ✓ | | | `RELEASE_CHANNEL`, `CUSTOM_PACKAGES_JSON`, `CUSTOM_FRONTEND_URL` |
| `-allowInsecureHttp` | ✓ | | ✓ | | `COMPOSE_FILE` (no `.https` overlays) |
| `-skipPlatform`, `-skipFrontend`, `-skipElasticsearch`, `-skipKibana`, `-skipRedis`, `-skipMailpit` | ✓ | | ✓ | | `COMPOSE_FILE`; `-skipPlatform` sets `SKIP_PLATFORM` |
| `-modulesManagedBy admin\|package` (see [Who decides about the modules](#who-decides-about-the-modules)) | ✓ | ✓ | ✓ | | `COMPOSE_FILE` |
| `-installSampleData` | ✓ | ✓ | ✓ | | per run |
| `-nonInteractive` (also automatic when stdin is redirected or `CI=true`) | ✓ | ✓ | ✓ | ✓ | per run |
| `-start` (start after the build without asking) | | ✓ | | | per run |
| `-keepData` | | | | ✓ | per run |
| `-elasticsearchVersion` (obsolete) | ✓ | | | | set `STACK_VERSION` in `.env` |
| `-vcSolutionVersion` (obsolete) | ✓ | ✓ | | | use `-releaseChannel` |

Undo a persisted switch with `-<switch>:$false`. A new folder has every part but Kibana: `-skipKibana:$false`, on the installer or on `start.ps1`, adds it (about 0.6 GB to download and 0.9 GB of memory). A folder that has Kibana keeps it.

`stop.ps1` and `remove.ps1` also take `-ignoreStacks`, for a services stack that platform stacks still use (see [Shared services](shared-services.md)).

## Database Provider Selection

The installer asks for a database provider unless you pass `-dbProvider`:

| Provider   | Default Version | Default Port |
|------------|-----------------|--------------|
| PostgreSQL | 18.3            | 5432         |
| MySQL      | 9.3             | 3306         |
| SQL Server | 2022-latest     | 1433         |

### Switching Database Providers

To switch providers after the initial setup, run `./stop.ps1` (if the stack is running), then `./start.ps1 -dbProvider mysql` (or `postgres`, `sqlserver`). The provider is read from the database file listed in `COMPOSE_FILE`; there is no `DB_PROVIDER` key.

Each provider stores its data in a separate Docker volume. Switching providers does **not** remove the previous provider's data, and it is still there when you switch back. Only a full `./remove.ps1` removes all volumes.

## Release channels

`RELEASE_CHANNEL` (or `-releaseChannel`) picks what `build.ps1` installs. Learn more about the release strategy by [following this link](https://docs.virtocommerce.org/platform/developer-guide/Updating-Virto-Commerce-Based-Project/release-strategy-overview/).
- `stable`: the latest stable backend bundle with its compatible storefront
- `stable:<N>`: stable bundle number `<N>`
- `edge`: the newest backend and storefront releases
- `custom`: your own backend package manifest. `CUSTOM_PACKAGES_JSON` is a local `package.json` path or an `http(s)://` URL (a relative path is saved as an absolute one). `CUSTOM_FRONTEND_URL` is an optional direct URL of a storefront ZIP; when it is empty, the latest `vc-frontend` GitHub release is used.

### Updating keeps the module set

The first build installs the channel's modules: the recommended ones for `stable` and `edge`, yours for `custom`. `vc-package.json` in the folder records what each build installed. A later `stable` or `edge` build moves the platform and those same modules to the channel's versions and adds no others, as `vc-build update` does; a `custom` build installs your manifest as given.

Why the set is kept: the installed modules created the database's tables and migrated them, and migrations only go forward. A module dropped from the set leaves its data behind with no code that uses it, and an older version of a module may not run on tables a newer one migrated. So a build that would install an older platform or module version than the last one stops before it changes anything. For the same reason, `./remove.ps1 -keepData` keeps `vc-package.json` together with the volumes: the kept database belongs to that module set.

To start from the recommended modules, start from a clean folder: a full `./remove.ps1` (which deletes the volumes), then install again.

> [!WARNING]
> **Keeping the data but switching the module set is an advanced scenario, at your own risk.** start-local does not check it. Back up the database first. Then run `./remove.ps1 -keepData`, delete `vc-package.json`, and install again (or point `-customPackagesJson` at the set you want). Without `vc-package.json` the build has nothing to compare with, so it cannot refuse versions older than the ones your database was migrated to.

```pwsh
./install.ps1 -releaseChannel custom -customPackagesJson ./my-packages.json
./build.ps1 -releaseChannel custom -customPackagesJson https://example.com/my-bundle/package.json -customFrontendUrl https://example.com/my-frontend.zip
```

## Who decides about the modules

The platform in Docker gets its modules from two places: the **package** that `build.ps1` installs, and the **admin UI** (**Modules**). `-modulesManagedBy` says which one wins:

| | `admin` | `package` |
|---|---|---|
| Default for | `stable`, `stable:<N>`, `edge` | `custom`, where you wrote the module list |
| Installed or updated in the admin UI | stays, over `stop.ps1` and a rebuild, until a `./build.ps1` has the same or a newer version; an older version that you chose there is replaced by the next build | lost with the container (`stop.ps1`, a rebuild) |
| Uninstalled in the admin UI | stays out, over a rebuild too | comes back with the next container: `./stop.ps1`, then `./start.ps1` |
| Added to or removed from the package | applied by `./build.ps1`, except to a module that you updated or uninstalled in the admin UI | applied by `./build.ps1` |
| Where the modules are | the volume `<prefix>_platform-modules` | the platform's image, no volume |

**The package** is the file you edit to add or remove a module:
- On `custom` it is your own manifest, the one `CUSTOM_PACKAGES_JSON` names. It also sets the versions. Do not edit `vc-package.json` there: every build overwrites it with your manifest.
- On `stable`, `stable:<N>` and `edge` it is `vc-package.json` in the folder. It only says which modules are installed: every `./build.ps1` moves the platform and all of them to the versions of the channel, so a version that you write there does not last. To keep a module at a version of your own, use `custom`.

`build.ps1` does not update a module that only the admin UI installed. Update it there.

After a build, `start.ps1` prints the modules that it kept or left out because of the admin UI, and the ones that it removed because the package no longer has them. It names the ones left out at every start.

The modes are about the platform in Docker. With a platform from source, or with a whole `modules` folder in `MODULE_SOURCE_PATHS`, that folder holds the modules, and the mode changes nothing.

**The default** is set once, when the folder gets its first release channel. A choice of yours is kept while the platform is skipped or runs from source. Changing the channel later keeps the mode, and `build.ps1` prints one line that names the other one. A folder installed with 2.0 before the modes existed keeps `admin`.

**Switching** works in both directions: `./start.ps1 -modulesManagedBy package`, or `admin`.
- To `package`: every module gets the version of the package. `start.ps1` warns about each module that goes back to an older version, because the database was migrated to the newer one, and names the modules that are not used any more. When it cannot read the modules or the package, it says so and tries again at the next start. The volume stays.
- To `admin`: what the admin UI had installed, updated and uninstalled before is back as it was, and the package applies to everything else.

## Remove a module

Find your case. With `admin`, `start.ps1` reports a module that you uninstalled in the admin UI and goes on. With `package`, it stops and tells you to run `./stop.ps1`, then `./start.ps1`, which brings the module back. In both modes it stops at a module that is missing for another reason or fails to load.

| The module | With `admin` | With `package` |
|---|---|---|
| came with the build | uninstall it in the admin UI, or remove it from the package and run `./build.ps1` | remove it from the package and run `./build.ps1` |
| came with the build, and you updated it in the admin UI | uninstall it in the admin UI; removing it from the package is not enough | remove it from the package and run `./build.ps1` |
| was installed in the admin UI | uninstall it in the admin UI | `./stop.ps1`, then `./start.ps1` |
| runs from source | take its folder out of `MODULE_SOURCE_PATHS` and run `./start.ps1` | the same |

- **Database tables stay.** No way of removing a module deletes its tables or its data.
- **Other modules may need it.** The admin UI refuses to uninstall a module that another one depends on. After a removal from the package, `start.ps1` names the modules that no longer load.
- **To get one back** that you uninstalled in the admin UI, install it there again. The same helps after an update in the admin UI that failed halfway: the platform deletes the old version first, so the module then counts as uninstalled.
- **The admin UI needs a job engine.** It installs, updates and uninstalls modules only when `VirtoCommerce.BackgroundJobs` is installed; otherwise its message says so. The bundle of `stable` has it. Add it to a manifest of your own.

**The platform no longer starts after an uninstall.** With `package`, `./stop.ps1` and `./start.ps1` bring the module back. With `admin`, the admin UI that would install it again is down too. Start from the modules of the package: run `./stop.ps1`, `docker volume rm <prefix>_platform-modules` and `./start.ps1`. The database stays; what you installed, updated or uninstalled in the admin UI has to be done again.

> [!WARNING]
> **Do not use the admin UI to uninstall a module from a whole `modules` folder of `MODULE_SOURCE_PATHS`.** The platform deletes the module's folder there for good, a source checkout with uncommitted work included. A single `*.Web` folder is safe: its files stay, and the module is back at the next start.

## Sample data

Sample data is a demo store with a catalog, products and prices. The interactive installer asks about it in a new folder (one without a `.env`), yes by default. Everywhere else, and in every non-interactive run, it is imported only when you ask: pass `-installSampleData` to `install.ps1`, `build.ps1` or `start.ps1`. The reason: the platform imports it into any database that never had it, an existing one with your data included. In a non-interactive run, `ADMIN_PASSWORD` is applied again after the import, whose users reset admin to the seeded password. `start.ps1` waits until the import ends, also for one that an earlier run started. When it has to stop waiting, it leaves `ADMIN_PASSWORD` unapplied: run it again once the import has ended.

## The admin password

A new platform has the user `admin` with the password `store`, and asks for a new password at the first sign-in.

- **Interactive runs** never change the password. `start.ps1` signs in with `ADMIN_PASSWORD` from `.env`, or else with `store`, to check the modules. After you changed the password in the platform, put the new one in `ADMIN_PASSWORD`. Until you do, `start.ps1` starts the stack, warns that it could not sign in, skips the modules check (and the sample data, if you asked for it), and exits `0`.
- **Non-interactive runs** (`-nonInteractive`, redirected stdin, or `CI=true`) sign in the same way on every start and set the password to `ADMIN_PASSWORD`, generating and saving one when the key is empty, without a change-password prompt. When the platform refuses both passwords, they stop with exit `1`.

Changing `ADMIN_PASSWORD` after the first start does not change the password of the platform. Change it in the platform first, then put the same value in `.env`. Each start with a wrong password counts as a failed sign-in, and after 5 in a row the platform keeps admin locked for 15 minutes, the right password included.

## The `.env` file

`.env` is the only configuration. Edit it, then run `./start.ps1` again. Every script also keeps `COMPOSE_FILE` in its canonical order. A plain `docker compose up` inside the folder sees the same `.env`.

The groups go from what you choose most often to what the scripts maintain. In every group the parts have one order, the one of `COMPOSE_FILE`: database, platform, Elasticsearch, Kibana, Redis, Mailpit, storefront. The installer brings every `.env` into this arrangement, also a file from 1.x or one you wrote: values stay as they are, your own comments stay with their keys, and your own keys go to a last group. It leaves the order alone when a value refers to a key above it (`$name`) and would change.

**Version to install**

| Key | Meaning |
|-----|---------|
| `RELEASE_CHANNEL`, `CUSTOM_PACKAGES_JSON`, `CUSTOM_FRONTEND_URL` | what `build.ps1` installs (see [Release channels](#release-channels)) |

**Admin sign-in**

| Key | Meaning |
|-----|---------|
| `ADMIN_PASSWORD` | applied by non-interactive runs (see [The admin password](#the-admin-password)) |

**Run from source**

| Key | Meaning |
|-----|---------|
| `PLATFORM_SOURCE_PATH`, `MODULE_SOURCE_PATHS` | run from source (see [Run from source](run-from-source.md)); empty means Docker |
| `SKIP_PLATFORM` | `true`: no platform runs at all, in Docker or from source; you run it yourself |

**Address and ports**

| Key | Meaning |
|-----|---------|
| `BIND_ADDRESS` | interface the ports bind to; `127.0.0.1` by default, `0.0.0.0` allows other machines |
| `PGSQL_PORT`, `MYSQL_PORT`, `MSSQL_PORT`, `PLATFORM_PORT`, `ES_PORT`, `KIBANA_PORT`, `REDIS_PORT`, `MAILPIT_PORT` (web UI), `MAILPIT_SMTP_PORT`, `FRONTEND_PORT` | published ports; the port of every part in use must be set, because `start.ps1` refuses an empty one (Docker would publish it on a random port) |

**Image versions and limits**

| Key | Meaning |
|-----|---------|
| `PGSQL_VERSION`, `MYSQL_VERSION`, `MSSQL_VERSION`, `STACK_VERSION`, `MAILPIT_VERSION` | image versions; `STACK_VERSION` is the Elasticsearch and Kibana version; keep Mailpit at `v1.31.1` or later, since an older one ignores the host name check that protects its messages |
| `ES_MEM_LIMIT` | Elasticsearch memory limit; it sizes the heap itself |

**Platform settings**

| Key | Meaning |
|-----|---------|
| `DB_NAME` | the platform's database; empty means `VirtoCommerce3`, or `VirtoCommerce_<project name>` in a `platform` stack |
| `EXTRA_CA_CERTS` | `;`-separated certificate files the Docker platform trusts besides the container's own, for example your local CA (see [HTTPS and trust](https.md)); a relative path is relative to this folder |
| `SEARCH_PROVIDER` | the platform's search provider module; `ElasticSearch8` by default |
| `SEARCH_SCOPE` | the search index prefix (`Search:Scope`); empty means the platform's default, or the project name in a `platform` stack |
| `REDIS_CHANNEL` | the Redis channel of the cache and of push notifications; empty means `VirtoCommerceChannel`, or `VirtoCommerceChannel-<project name>` in a `platform` stack |
| `REDIS_DATABASE` | the Redis database index; empty means `0`, or the lowest free index (0 to 15) in a `platform` stack that uses Redis |

**Shared services**

| Key | Meaning |
|-----|---------|
| `STACK_ROLE` | empty: a standalone stack (own servers, the default); `services`: the servers only; `platform`: a platform that uses a services stack (see [Shared services](shared-services.md)) |
| `SERVICES_FOLDER` | `platform` only, required: the services stack's folder, absolute or relative to this folder |
| `SERVICES_NETWORK_NAME`, `SERVICES_CERTS_VOLUME` | `services` only; written by its first `start.ps1`: the shared network (`<project name>-shared`) and the certificates volume. Never set them by hand |
| `PLATFORM_HOSTNAME` | `platform` only: the platform's one name, a single lower case label of at most 63 characters before `.dev.internal`; empty means `<project name>.dev.internal` |
| `PEER_PLATFORMS_FROM_SOURCE` | `platform` stack with a Docker platform: `;`-separated `PLATFORM_HOSTNAME`s of the platforms it calls that run from source (see [Run from source](run-from-source.md)) |

**Service passwords**

| Key | Meaning |
|-----|---------|
| `DB_PASSWORD`, `ELASTIC_PASSWORD`, `KIBANA_PASSWORD`, `REDIS_PASSWORD` | generated at install when empty (16 letters and digits, always with a lowercase letter, an uppercase letter and a digit) and **never rotated**; an existing database volume keeps the password it was created with |

**Stack: maintained by the scripts**

| Key | Meaning |
|-----|---------|
| `START_LOCAL_LAYOUT` | `2`; maintained by the scripts. A `.env` without it is treated as an old 1.x file and migrated, unless it sets `COMPOSE_FILE` and no `DB_PROVIDER` (see [Writing `.env` before the first install](#writing-env-before-the-first-install)) |
| `START_LOCAL_REF` | the release tag or branch of the installed files |
| `COMPOSE_PATH_SEPARATOR` | `;`; the same `.env` works on Windows and Linux |
| `COMPOSE_FILE` | the compose files that make up the stack (see below) |
| `VOLUME_PREFIX` | prefix of the Docker volume names; empty means the folder name (`virto` for migrated folders) |
| `COMPOSE_PROJECT_NAME` | the Compose project name; empty means the folder name. The scripts write it in a `services` or `platform` stack |

`.env` rules: one `KEY=value` per line, with comments on their own lines, saved as UTF-8. A quote must close on the same line. A value that `.env` cannot store unchanged (for example a password with `$`, `#`, quotes or a newline) is refused with a message naming the key, never written corrupted. The scripts read every value as Docker Compose does: the same quotes, escapes and comments, and `$name` / `${name:-default}` expanded (`$$` is a literal `$`). `start.ps1` refuses a `$name` in one of the passwords, because the password would then be the text with the variable replaced, usually by nothing; write `$$` for a literal `$`. The four service passwords (`DB_PASSWORD`, `REDIS_PASSWORD`, `ELASTIC_PASSWORD`, `KIBANA_PASSWORD`) also cannot contain `;` `,` `'` `"` `\` or a control character, nor start with `=` or start or end with a space: the platform's connection strings, the Redis options and the Elasticsearch setup break on them, and Compose cannot quote a value. Generated passwords are letters and digits. It refuses one in `ADMIN_PASSWORD` too, because Compose reads all of `.env` and would warn about that variable on every run.

`FRONTEND_PORT` follows the mode: switching to HTTPS rewrites `80` to `443`, and switching to HTTP rewrites `443` to `80`. Any other value is yours and is never touched.

## `COMPOSE_FILE`

`COMPOSE_FILE` lists the stack: the database, the platform, Elasticsearch, Kibana, Redis, Mailpit, the storefront, plus small link files that wire two parts together and `.https` overlays. Pick parts with the `-skip*` switches and `-dbProvider`; do not hand-edit the link files and overlays, because every script run adds the missing ones and removes the ones that no longer apply. Your own override files stay listed after the built-in files, so you can add them by hand.

`docker-compose/modules-admin.yml`, `modules-package.yml` and `modules-undecided.yml` save [who decides about the modules](#who-decides-about-the-modules): change that with `-modulesManagedBy`, not by hand.

`docker-compose/es-limited.yml` is the one built-in file that no switch adds: add it by hand to `COMPOSE_FILE` to run Elasticsearch single-node, without memory locking (for hosts that cap kernel resource limits, such as cloud VMs and CI). It is safe over existing data.

## 📧 Test e-mails (Mailpit)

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

## Writing `.env` before the first install

A wrapper (for example a cloud environment) can write `VirtoLocal/.env` before the first install. The installer keeps that file: it adds the keys it lacks, fills empty passwords, and asks for (or, with `-nonInteractive`, fails on) empty required keys; values that are set stay, unless you pass a parameter for them. It does not ask about sample data in such a folder: pass `-installSampleData`. For the file to count as a current one, it must set a non-empty `COMPOSE_FILE` or a `STACK_ROLE`, and no `DB_PROVIDER` (or `START_LOCAL_LAYOUT=2`); otherwise it is treated as a 1.x file and migrated.

## Created Files and Folders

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
- `remove.ps1` removes the stack (see [Removing](removing.md)).

## What `start.ps1` checks

After `docker compose up`, the services keep running whatever fails. What happens then depends on the failure:

| Failure | Interactive run | Non-interactive run |
|---------|-----------------|---------------------|
| the installed modules check | stops, exit `1` | stops, exit `1` |
| the platform gives no answer to the sign-in | stops, exit `1` | stops, exit `1` |
| the platform refuses the admin password | warns, exit `0` | stops, exit `1` |
| the platform does not become ready (after 15 minutes, or sooner when its container keeps crashing; the storefront is not started then) | warns, exit `0` | warns, exit `1` |
| the sample data, applying `ADMIN_PASSWORD`, or es-setup giving up on Kibana's password | warns, exit `0` | warns, exit `1` |

Once the platform is ready, `start.ps1` waits for a slow answer as long as the platform is alive. It gives up only when the platform crashed, when it is stuck (`/health` has been silent for 5 minutes), or after 30 minutes without an answer or any progress of the sample data import.

## Network access

The installer and the build download from these hosts. Add them to a proxy or firewall allowlist if you use one:

| Host | Used for |
|------|----------|
| `api.github.com` | the installer asks for the latest release |
| `github.com` | the release installer and the payload archive |
| `codeload.github.com` | the payload archive |
| `release-assets.githubusercontent.com` | the release installer asset |
| `raw.githubusercontent.com` | `build.ps1`: the module bundles (`bundles/stable.json`, `bundles/<name>/package.json`), and the platform image's `Dockerfile` and `wait-for-it.sh` from `VirtoCommerce/vc-docker` |

`build.ps1` also reaches the hosts that `vc-build` downloads from.
