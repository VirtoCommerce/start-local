# Handoff: shared services between two start-local stacks (SDD lane, brainstorm first)

## Goal (user's words, 2026-11-24)
Shared dependencies (DB server, Elasticsearch, Redis, ...) for 2+ start-local stacks, each with its own platform, modules and frontend.
Personal goal: test RND-167 locally: a **management** stack (platform + VirtoOZ Management module, "platform as SaaS") and at least
one **tenant** stack (platform + AI module). VirtoOZ itself (/mnt/Programming/Marketplace/virto-oz, standalone Python app) is out of scope.

## Lane decisions already made
- Lane: **SDD**, starting with brainstorming (`superpowers:brainstorming`). Follow the lane of
  /mnt/Programming/Management/modules/vc-module-virtooz-management/.claude/skills/sdd/SKILL.md (and its sdd-* / idd-review / idd-complete skills),
  **except: no Jira issue is created** (skip /idd-start and all Jira transitions/comments).
- Branch: **commit on `feat/non-interactive`** (PR #9, not merged into dev yet).
- Lane gaps in start-local (no /prime, /verify-*, /sync-trackers, own review-workflow.mjs): **adapt**. Verify = `pwsh -NoProfile -File tests/Invoke-Tests.ps1 -Tier Unit` and `-Tier Compose`;
  review = the reference repo's `idd-review/review-workflow.mjs` copied to the scratchpad with its yarn/srt tooling line removed (start-local `.claude/skills` is write-protected in the sandbox).
  Project reviewer: `.claude/agents/project-reviewer.md` (read its conventions: spec Amendments, decision log IDs, catalog, library contract, README drift).
- Tier: thinking seat = Opus high + Fable advisor (user confirmed the advisor is Fable).

## Verified facts
- Today two stacks = two folders, fully isolated: project name = folder; volumes `${VOLUME_PREFIX:-${COMPOSE_PROJECT_NAME}}_*`; images `vc-platform:<project>-latest`; network `<project>_virto`; ES CA DN carries `UID=<project>`. Ports are changed by hand in `.env`; preflight refuses busy ports.
- Link files hardcode hosts `vc-db`, `es`, `redis` and `Database=VirtoCommerce3` (docker-compose/platform-*.yml, scripts/settings-file.ps1:55-63). No `-skipDatabase`; `-skipElasticsearch` drops the search wiring entirely.
- Platform config keys (vc-platform / vc-module-search source):
  - index prefix: `Search:Scope` (`Search__Scope`), aliases are `<scope>-<doctype>-active|backup`;
  - Redis cache backplane: `Caching:Redis:ChannelName` (default `VirtoCommerceChannel`);
  - SignalR backplane: `PushNotifications:RedisBackplane:ChannelName` (same default).
- The .NET dev certificate covers `DNS:localhost` only, so HTTPS calls between two Docker platforms by container name fail hostname validation. RND-167 needs tenant platform (AI module) -> management API calls; HTTP mode or source-run platforms work.
- Docker DNS scopes names per network: a container resolves only names on networks it is attached to; every service name is aliased on every network it joins.

## Candidate design (unapproved sketch, input for the brainstorm only)
- Provider stack: unchanged except vc-db/es/redis (and the platform) also join a second network `<project>_shared`.
- Consumer stack: `.env` key pointing at the provider folder (e.g. `SHARED_SERVICES_FOLDER`); COMPOSE_FILE drops db/es/kibana/redis files; start.ps1 generates a compose file
  (like platform-modules.yml) from the provider's `.env`: external network, connection strings, ES scheme/CA (provider's `certs` volume mounted read-only), Redis.
- Per-stack `DB_NAME` / `SEARCH_SCOPE` / `REDIS_CHANNEL` (consumer defaults derived from its project name); start refuses equal values to the provider's.
- Platform-to-platform calls: container name `<project>-vc-platform-web-1` on the shared network (HTTP), or an alias.
- Lifecycle: provider stop/remove refuses or warns while consumers are attached; consumer full remove drops its DB and indexes (`<scope>-*`, listed then deleted by name) in the provider.
- Source-run consumer platform (Host topology): provider's published ports + provider's CA fingerprint.

## Advisor constraints to carry into the design
1. Two platforms must never share one DB, scope or channel: refuse at start, unit-test it (only silent-corruption path).
2. Name collisions on a shared network: storefronts stay off it; a consumer must not keep its own `vc-db`/`es`/`redis` while borrowing others; assert in a compose-config test.
3. Provider names come from two sources: network = project name, volumes = VOLUME_PREFIX (`virto` on migrated folders); reuse `Get-SolutionProjectName` / `Get-VolumePrefix` (compose-files.ps1:406-437) on the provider's `.env`.
4. Plain `docker compose up` must keep working in the consumer folder: provider values live in files there, refreshed each start; keep `Get-PlatformSettings` the single source so the drift test holds.
5. No cross-project `depends_on`: provider health is a preflight check.
6. Host topology is required (the management module is a source checkout).

## Probes still open (need the real Docker daemon; ask permission, use throwaway project names)
- A later compose file overriding a network with `external: true` + `name:` (`docker compose config`).
- Provider `docker compose down` while a foreign container is attached to its network: exit code and message.
- Wildcard index DELETE on ES 9.5 (`action.destructive_requires_name`).
- A missing database being created on first platform start, for postgres, mysql and sqlserver.

## State
- Branch `feat/non-interactive` at a859043, clean apart from untracked sandbox device nodes in the root (`.bashrc`, `.gitconfig`, `.mcp.json`, ...): stage explicit paths only.
- A Unit-tier baseline run was interrupted mid-run; no green baseline recorded yet.
- No code written.
