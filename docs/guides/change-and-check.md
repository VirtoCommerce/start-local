# Changed the code, check it

The shortest way from a saved file to a running stack. `start.ps1` never compiles your code: you build it, in the IDE or on the command line. New to modules? Start with [My first module](my-first-module.md).

Run the `docker compose` and `start.ps1` commands in the `VirtoLocal` folder.

| You changed | Platform in Docker (default) | Platform from source (`PLATFORM_SOURCE_PATH`) |
|-------------|------------------------------|-----------------------------------------------|
| C# of a module | `dotnet build` in the `*.Web` folder, then `docker compose restart vc-platform-web` | `dotnet build` in the `*.Web` folder, then `./start.ps1` |
| Admin UI scripts of a module | `npm run webpack:build` in the `*.Web` folder, then reload the page | the same |
| `module.manifest` | build, then `./start.ps1` and `docker compose restart vc-platform-web` | build, then `./start.ps1` |
| The platform itself | needs a platform from source | `dotnet build` in the checkout, then `./start.ps1` |
| `.env` | `./start.ps1` | `./start.ps1` |

Why a restart: the platform loads the module's DLLs when it starts; the scripts it reads from the folder on every request. With the platform in Docker, `./start.ps1` alone does not restart it, because its container has not changed. With a platform from source, `./start.ps1` always stops the running platform and starts it again.

## Is it up again?

The platform takes from half a minute to a minute to start. This waits until it is healthy:

```pwsh
docker compose up -d --wait vc-platform-web
```

Then `./start.ps1` tells whether every module loaded, and names the error of one that did not. To follow the log: `docker compose logs -f vc-platform-web`, or `logs/platform.log` for a platform from source.

## Debug in the IDE

- **A module or the platform, with breakpoints:** set `PLATFORM_SOURCE_PATH` to your platform and run `./start.ps1 -skipPlatform`. start-local starts the database, Elasticsearch and the rest, writes the platform's settings, links your modules, and prints the command to launch. Start the platform from the IDE with that working directory and `ASPNETCORE_ENVIRONMENT=Development`. `./start.ps1 -skipPlatform:$false` gives the platform back to start-local.
- **The storefront:** run `./start.ps1 -skipFrontend`, and start your vc-frontend checkout with yarn against `https://localhost:8090`.

[Run from source](run-from-source.md) has the details of both.

## When the change does not show

| Check | How |
|-------|-----|
| The folder is connected | `MODULE_SOURCE_PATHS` in `.env` has the full path of the `*.Web` folder, and `./start.ps1` ran after you set it |
| The build went where the platform looks | the `*.Web` folder has a fresh `bin` (C#) or `dist` (scripts) |
| The platform restarted after the build | `docker compose ps` shows how long `vc-platform-web` has been up |
| The browser shows the old script | reload without the cache (Ctrl+F5) |

On Windows, a platform from source with modules needs symbolic links: turn on Developer Mode, or run `start.ps1` in an elevated shell.
