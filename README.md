# 🚀 Run Virto Commerce Locally with Docker

One PowerShell script sets up a complete Virto Commerce environment on your machine: the backend (platform), the storefront, a database (PostgreSQL, MySQL or SQL Server), Redis, Elasticsearch, and Mailpit, a test mailbox for the e-mails the platform sends. Kibana is optional.

> [!IMPORTANT]
> For local development and testing only, not for production. The ports are open to your machine only; before you change `BIND_ADDRESS` or run over plain HTTP, read [HTTPS and trust](docs/guides/https.md).

## 💻 What you need

- [PowerShell 7.4 or later](https://learn.microsoft.com/powershell/scripting/install/installing-powershell), on Windows, Linux or macOS
- [Docker](https://www.docker.com/) with Docker Compose **2.24.6 or later** (on Linux, set up to run without sudo)
- [.NET SDK 10](https://dotnet.microsoft.com/download)
- About 10 GB of free disk space, and 4 GB of memory for Docker

## 🏃‍♀️ Install

Run this in the folder where `VirtoLocal` should be created, and press Enter at each question to take the default:

```pwsh
Invoke-WebRequest https://github.com/VirtoCommerce/start-local/releases/latest/download/install.ps1 -OutFile install.ps1; ./install.ps1
```

The installer asks for the database, the version, and whether to install sample data, a demo store with a catalog. It also offers to trust the development certificate, so that the browser opens the stack without a warning. Then it builds the images and starts everything.

To install without questions, for example in CI:

```pwsh
./install.ps1 -nonInteractive -dbProvider postgres -releaseChannel stable -installSampleData
```

## 👋 First steps

| Open | At | Sign in |
|------|----|---------|
| Storefront | https://localhost | |
| Backend (admin UI) | https://localhost:8090 | `admin` / `store` |
| Mailpit (test e-mails) | http://localhost:8025 | |

1. Sign in to the backend. It asks you to choose a new password. If it then offers sample data, choose **Empty**: the installer has imported it already.
2. Put the new password in `ADMIN_PASSWORD` in `VirtoLocal/.env`. `start.ps1` signs in to check the modules; without the password it skips the check and warns.
3. Open the storefront. Products appear once the search index is built, up to 5 minutes after the sample data import. To build it right away, open **Search Index** in the backend.

A run without questions sets the admin password itself, and saves it in `ADMIN_PASSWORD`.

## 🔄 Daily use

Run these in the `VirtoLocal` folder:

```pwsh
./start.ps1      # start the stack, or apply a change in .env
./stop.ps1       # stop it and keep all data
./build.ps1      # build again: the newest versions of stable or edge, or what your own package manifest lists
./remove.ps1     # delete the stack with all its data; add -keepData to keep the data
```

After a reboot, the stack starts again with Docker. To update the scripts themselves, run the installer again over the folder: `.env` and its passwords stay.

Turn a part on or off with a switch, which `.env` remembers: `./start.ps1 -skipKibana:$false` adds Kibana, `./start.ps1 -skipFrontend` leaves out the storefront.

## 📚 Guides

| I want to | Guide |
|-----------|-------|
| create a module and see it in the platform | [My first module](docs/guides/my-first-module.md) |
| change code and check it in the stack | [Changed the code, check it](docs/guides/change-and-check.md) |
| look up a parameter, a key of `.env`, a release channel or the test mailbox | [Configuration](docs/guides/configuration.md) |
| run the platform or modules from my own checkouts | [Run from source](docs/guides/run-from-source.md) |
| trust the certificate, renew it, or use plain HTTP | [HTTPS and trust](docs/guides/https.md) |
| run several platforms on one database and one Elasticsearch | [Shared services](docs/guides/shared-services.md) |
| move a 1.x folder to this version | [Upgrading from 1.x](docs/guides/upgrading-from-1.x.md) |
| remove a stack, or fix a failing build | [Removing](docs/guides/removing.md), [Troubleshooting](docs/guides/troubleshooting.md) |

To work on start-local itself, install a branch or a tag with `./install.ps1 -ref <branch or tag>`, and run the tests with `pwsh -NoProfile -File tests/Invoke-Tests.ps1 -Tier Unit|Compose|All` (Pester 5).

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
