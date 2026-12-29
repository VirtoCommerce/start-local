# ⬆️ Upgrading from 1.x

First, while the 1.x stack is still running, copy its uploaded assets out of the platform container: 1.x kept them in the container, which the upgrade replaces (see **Uploaded assets are on a volume** below).

Then run the new installer over the existing folder (`./install.ps1` in its parent folder, or the one-liner of the [README](../../README.md)). It copies the new files and **migrates `.env`**, keeping its values and passwords; no volume is deleted. The migration:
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
- **Kibana** stays, although a new folder leaves it out. `./start.ps1 -skipKibana` removes it.
- **Redis** is now a cache without a volume, and the platform uses it. The old `virto_redisdata` volume is left alone, and a full `./remove.ps1` deletes it.
- **Mailpit** receives the platform's e-mails. A 1.x folder that had it already keeps its messages and its `MAILPIT_*` values. Pass `-skipMailpit` to keep the platform's own mail settings.
- **Modules follow the image.** Every build's modules now match its platform. On `stable` and `edge`, modules installed from the admin UI stay beside them; on `custom`, your package manifest decides alone, unless you pass `-modulesManagedBy admin` (see [Who decides about the modules](configuration.md#who-decides-about-the-modules)). The ones you had installed in 1.x are not carried over: install them again, or on `custom` add them to your manifest. The old `virto_modules-data` volume is left alone, and a full `./remove.ps1` deletes it.
- **Uploaded assets are on a volume.** Catalog and page images and order documents (`wwwroot/assets`) are now kept in `virto_assets-data`. A 1.x platform kept them inside its container, so they were lost on every `stop-VC-solution.ps1`, and the upgrade's first start replaces that container too. Before the installer: `docker cp <platform container>:/opt/virtocommerce/platform/wwwroot/assets ./assets`. After it, in the folder: `docker compose cp ./assets/. vc-platform-web:/opt/virtocommerce/platform/wwwroot/assets`.
- **The old scripts are guards.** `build-VC-solution.ps1`, `start-VC-solution.ps1`, `stop-VC-solution.ps1` and `remove-VC-solution.ps1` were renamed to `build.ps1`, `start.ps1`, `stop.ps1` and `remove.ps1`. The old names now only print that and stop.

> [!WARNING]
> An old installer run over an existing folder (the 1.x `VirtoLocal_create_local_files.ps1`) **regenerates the passwords in `.env`**, and an existing database volume no longer accepts them. Restore the passwords from a backup of the old `.env` before you start the stack, then run the new installer.

**Staying on the old layout.** The 1.x layout lives on the `release/1.0` branch (tag `v1.0.0`). To install it, download `VirtoLocal_create_local_files.ps1` from that branch and run it with `-branch release/1.0` (the old installer defaults to `dev`):

```pwsh
Invoke-WebRequest https://raw.githubusercontent.com/VirtoCommerce/start-local/release/1.0/VirtoLocal_create_local_files.ps1 -OutFile VirtoLocal_create_local_files.ps1; ./VirtoLocal_create_local_files.ps1 -branch release/1.0
```

The new `install.ps1` installs the new layout only; given a ref without `install.ps1`, such as `release/1.0`, it stops and prints this advice.
