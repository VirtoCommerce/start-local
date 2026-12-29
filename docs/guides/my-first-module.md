# My first module

You create a Virto Commerce module from a template, run it in your start-local stack, and change it. About 20 minutes, most of it downloads and builds.

**Before you start:** the stack is installed and runs ([README](../../README.md)). You need the .NET SDK 10 and [Node.js](https://nodejs.org/) 20 or later. The commands assume that your sources are next to the `VirtoLocal` folder.

## 1. Create the module

```pwsh
dotnet new install VirtoCommerce.Module.Template
dotnet new vc-module-dba --ModuleName FirstModule --CompanyName Acme --Author "Your Name"
cd vc-module-first-module
```

The folder that matters most is `src/Acme.Firstmodule.Web`: it holds `module.manifest` with the module's id (`Acme.Firstmodule`), the API controllers, and the scripts of the admin UI. start-local works with this `*.Web` folder.

## 2. Build it

```pwsh
dotnet build src/Acme.Firstmodule.Web -p:NuGetAudit=false
cd src/Acme.Firstmodule.Web
npm ci
npm run webpack:build
```

`dotnet build` compiles the backend part into `bin`, and `npm run webpack:build` packs the admin UI scripts into `dist`. The template treats warnings as errors, and NuGet warns about known vulnerabilities in packages the platform brings along; `-p:NuGetAudit=false` leaves those warnings out of this build.

## 3. Connect it to the stack

Open `VirtoLocal/.env` and set the full path of the `*.Web` folder:

```
MODULE_SOURCE_PATHS=C:\Projects\vc-module-first-module\src\Acme.Firstmodule.Web
```

On Linux and macOS the path looks like `/home/me/projects/vc-module-first-module/src/Acme.Firstmodule.Web`. For more modules, separate the paths with `;`.

> [!NOTE]
> With Docker Desktop the folder must be shared with Docker (Settings, Resources, File sharing). Your home folder usually is. `start.ps1` says so when it is not.

Then start the stack from the `VirtoLocal` folder:

```pwsh
./start.ps1
```

The line `Modules installed` counts one module more than before.

## 4. See it work

1. Open https://localhost:8090 and sign in.
2. In the menu on the left, under **More**, there is a new item, **FirstModule**. It opens a blade that says "Hello world!", a text that comes from the module's API.
3. The module is in **Modules**, **Installed**, as "Acme FirstModule".

## 5. Change it

1. In `src/Acme.Firstmodule.Web/Controllers/Api/FirstmoduleController.cs`, change `Hello world!` to `Hello from my module!`.
2. Build, and restart the platform:
   ```pwsh
   dotnet build src/Acme.Firstmodule.Web -p:NuGetAudit=false   # in the vc-module-first-module folder
   ```
   ```pwsh
   docker compose restart vc-platform-web   # in the VirtoLocal folder
   ```
3. Wait until the platform answers again (`docker compose up -d --wait vc-platform-web` returns then, after about half a minute), and reload the page.

A change in the scripts (`Scripts/`) needs no restart: run `npm run webpack:build` and reload the page.

[Changed the code, check it](change-and-check.md) has the shortest steps for every kind of change.

## When something goes wrong

| What you see | What to do |
|--------------|------------|
| `start.ps1`: "Module Acme.Firstmodule has errors" | Read the lines below it. A missing `bin` folder means step 2 was skipped. |
| The module is installed, but the menu has no item | Run `npm run webpack:build` in the `*.Web` folder, restart the platform, and reload the page without the cache (Ctrl+F5). |
| No module loads at all on a Mac with Apple Silicon | vc-build leaves all modules out there. Run `$env:TARGET_ARCHITECTURE = 'X64'` in the same shell before `./build.ps1`. |
| You want to be rid of the module | Empty `MODULE_SOURCE_PATHS` in `.env` and run `./start.ps1`. |

## Next

- [Virto Commerce developer guide](https://docs.virtocommerce.org/platform/developer-guide/): entities, permissions, events, the admin UI.
- `dotnet new vc-crud` adds an entity with its database table, service and API to the module; `dotnet new list virto` shows every template.
- [Run from source](run-from-source.md): the platform itself from your checkout, for example to debug it.
