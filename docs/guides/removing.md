# Removing a stack

Run `./remove.ps1` from the solution folder (it asks to confirm; `-nonInteractive` does not ask):
- stops the containers, and the platform when it runs from source
- deletes the persistent volumes (`<VOLUME_PREFIX>_*`) with all their data
- removes the `vc-platform` and `vc-frontend` images of this folder
- removes the folder

`./remove.ps1 -keepData` removes the containers, network, images and every file in the folder except `.env`, `vc-package.json` and your own compose files that `COMPOSE_FILE` lists, and keeps the volumes. Run the installer over the folder again to restore the stack with its data and its module set (see [Updating keeps the module set](configuration.md#updating-keeps-the-module-set)). What you installed, updated or uninstalled in the admin UI is among the kept data when [the admin UI decides about the modules](configuration.md#who-decides-about-the-modules).

To remove one module and keep the stack, see [Remove a module](configuration.md#remove-a-module).

`remove.ps1` refuses a folder that contains `.git` (a repository checkout); run it from an installed solution folder. When a volume or image cannot be removed, Docker is not reachable, or something other than Elasticsearch answers on the services stack's `ES_PORT` (so a platform stack's indexes cannot be listed; the message names the request that got no Elasticsearch answer), it says why, exits `1` and keeps the files and `.env`, so you can run it again.

> [!WARNING]
> A full remove permanently destroys all data.

> [!WARNING]
> Database (PostgreSQL, MySQL, or SQL Server), Redis, Elasticsearch, Kibana, and Mailpit base images remain installed.

A services stack and its platform stacks have an order and guards of their own: see [Removing services and platform stacks](shared-services.md#removing-services-and-platform-stacks).
