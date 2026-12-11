# Findings plan — 2026-11-24-shared-services, review cycle 1

Source: /idd-review final mode over `git diff 1f485d7` (96 findings, 7 reviewers). User delegated all non-critical decisions; critical = C1, C2.

| Group | Findings | Action | Decision |
|---|---|---|---|
| C1 | 40, 71 | fix | CRITICAL (data loss): platform full remove refuses, before anything is removed, when DB_NAME or SEARCH_SCOPE is held by another live registration (case-insensitive). Tests. |
| C2 | 19, 21, 22, 72, 1, 26, 41, 74, 57 | fix | CRITICAL (fail-open): registration gets State Live/Stale(folder gone)/Unreadable; parse catches InvalidOperationException; value types checked; start preflight refuses on Unreadable (names file); services stop/remove refuse on Unreadable unless -ignoreStacks; start reports stale entries (S10). Tests. |
| F3 | 20 | fix | platform full remove with empty SERVICES_FOLDER refuses: nothing removed, names DB/scope, suggests -keepData. |
| F4 | 28 | fix | "went with it" only when the services folder is missing; existing non-services folder refuses. |
| F5 | 29 | fix | DB_NAME validated before the prompt. |
| F6 | 36, 96 | fix | health/list query failures say nothing was removed + next step. |
| F7 | 24 | fix | Compose missing reported as missing, not too old; keep Compose reason. |
| F8 | 25 | fix | S18 advice in a platform folder names a working remedy. |
| F9 | 8, 46, 51 | fix | Get-FreeRedisDatabase skips stacks without Redis. Test. |
| F10 | 18 | fix | no storefront: frontendPort not required/compared. |
| F11 | 23 | fix | services .env read errors name the file. |
| F12 | 30 | fix | platform-shared-* :? messages point at the services .env for services-owned keys. |
| F13 | 31 | fix | ES alias response shape checked. |
| F14 | 33, 44 | fix | distinct messages: folder missing / not services / not started; start test. |
| F15 | 35, 75 | fix | hostname label max 63; ArgumentException caught; derived PLATFORM_HOSTNAME default always a valid label (trim -, cap 63). Descriptor refactor deferred. |
| F16 | 34 | fix | certificate read errors not reported as "does not cover". |
| F17 | 11 | fix | Test-PathInsideFolder handles a root folder. |
| F18 | 9 | fix | Redis pick computed from the normalised list. |
| F19 | 16 | fix | hosts line keyed on the hostname check. |
| F20 | 17, 27, 94 | fix | lock error keeps the inner cause; non-sharing IOException not mislabelled. |
| F21 | 4, 32 | fix-or-document | registration written after the S11 certificate check if contained; else spec amendment. |
| F22 | 7 | fix | services full remove keeps registered platform folders nested inside it. |
| F23 | 64, 92, 93, 48 | fix | confirm prompts: exact index names, kept nested folders; prompt tests. |
| F24 | 38, 95 | fix | smoke redis-cli check fails on error; smoke uses helpers/constants. |
| CM | 52, 53, 54, 55, 56, 58, 59, 60, 61, 63, 65, 66, 67, 68, 69, 70, 88, 89, 90, 91 | fix | comment corrections as described (where accurate). |
| DOC | 2, 3, 6, 37, 50, 62, 76, 78, 79, 80, 81, 85, 86, 87, 77, 82, 83, 15 | fix | spec Amendments for deviations 1-9 (7 marked awaiting user confirmation), Compose 2.24.6 in spec/decision log, plan Amendments, index statuses, README fixes. |
| D1 | 5 | defer+doc | guard sees containers only (matches S12 text); README notes source-run platforms are not detected. Pid-file detection = follow-up. |
| D2 | 10 | push back | EXTRA_CA_CERTS role "all" per DESIGN §6a (deviation 3); check stays. |
| D3 | 14, 73 | defer | deviation 8: user ruled no check. |
| D4 | 12 | defer | remove.ps1:206 pre-existing, different semantics (accepts equality). |
| D5 | 13 | defer | Document vs table twins differ on trimming by design; merging changes behaviour. |
| D6 | 39 | defer | guarded upstream (Update-EnvForRole + preflight); defence-in-depth only. |
| D7 | 42, 43 | defer | need live servers; covered by user step F2 (CI smoke). |
| D8 | 45, 47, 49 | defer | test gaps of low value / Windows-only fakes. |
| D9 | 84 | defer | test-builder dedup across files: churn > value now. |

## Index

1. [code-reviewer] `scripts/stack-registry.ps1:211` A type-invalid registration file still crashes start (Get-FreeRedisDatabase casts redisDatabase without checking it) → **C2**
2. [code-reviewer] `docs/specs/2026-11-24-shared-services-design.md:75` Spec not amended for deviations 1, 2 and 7 (registry lock, where S11 checks the certificate, services remove -keepData guard) → **DOC**
3. [code-reviewer] `docs/specs/2026-11-24-shared-services-design.md:126` Spec §8 and §15 still give Compose 2.18.0 as the minimum → **DOC**
4. [code-reviewer] `start.ps1:164` S11 certificate failure exits after .env, the generated compose files and the registration are already written (side effect of deviation 2) → **F21**
5. [code-reviewer] `scripts/shared-services.ps1:556` The S12 stop/remove guard sees only containers, so a platform stack running from source with no storefront is invisible → **D1**
6. [code-reviewer] `remove.ps1:59` Deviation 7: services remove -keepData does not refuse on registrations, and the user has not confirmed this → **DOC**
7. [code-reviewer] `scripts/compose-files.ps1:857` A services full remove with -ignoreStacks deletes platform stack folders nested inside the services folder (deferred Task 9, still present) → **F22**
8. [code-reviewer] `scripts/stack-registry.ps1:199` Get-FreeRedisDatabase counts the index of a stack without Redis as used (deferred Task 6, still present) → **F9**
9. [code-reviewer] `start.ps1:72` Whether the stack uses Redis is decided from the list before Sync-PlatformComposeFiles, and again in the preflight (deferred Task 8) → **F18**
10. [code-reviewer] `scripts/shared-services.ps1:517` EXTRA_CA_CERTS file check runs for a services stack, which never mounts the files → **D2**
11. [code-reviewer] `scripts/compose-files.ps1:708` Test-PathInsideFolder is always false when the folder is a filesystem root → **F17**
12. [code-reviewer] `remove.ps1:206` remove.ps1 still has its own copy of the path-inside-folder check that the cleanup just extracted → **D4**
13. [code-reviewer] `scripts/compose-files.ps1:683` Get-VolumePrefix and Get-SolutionProjectName repeat their *Value twins, and differ from them on trimming → **D5**
14. [code-reviewer] `scripts/stack-registry.ps1:267` Deviation 8: a second folder with the same COMPOSE_PROJECT_NAME silently takes over the first stack's registration → **D3**
15. [code-reviewer] `README.md:428` README says the Compose < 2.24.6 refusal applies only 'in a platform folder' (deferred Task 12, still present) → **DOC**
16. [code-reviewer] `start.ps1:397` The hosts line is printed when any stack warning exists, not when the hostname check failed (deferred Task 8) → **F19**
17. [code-reviewer] `scripts/stack-registry.ps1:244` The registry lock treats every IOException as 'another start is registering' (deferred Task 8) → **F20**
18. [code-reviewer] `scripts/stack-registry.ps1:96` An empty FRONTEND_PORT stops a platform stack that has no storefront → **F10**
19. [silent-failure-hunter] `scripts/shared-services.ps1:394` start and its S9/P15 check silently ignore unreadable registrations: the Redis index and the isolation keys of a live stack can be reused → **C2**
20. [silent-failure-hunter] `remove.ps1:81` [deferred Task 9] A platform stack's full remove with an empty SERVICES_FOLDER skips the database drop, the index drop and the unregister without a word → **F3**
21. [silent-failure-hunter] `scripts/stack-registry.ps1:160` Read-StackRegistration misses ConvertFrom-Json's InvalidOperationException: one bad stacks/*.json breaks stop, remove and every platform start, and the error names no file → **C2**
22. [silent-failure-hunter] `remove.ps1:69` The services stack's full-remove guard and stop guard fail open on an unreadable registration → **C2**
23. [silent-failure-hunter] `scripts/shared-services.ps1:246` [partly deferred Task 10] Errors reading the services .env don't name it, so the user edits their own .env → **F11**
24. [silent-failure-hunter] `scripts/shared-services.ps1:637` stop and remove guard: 'Docker Compose not found is too old' when Compose is missing or fails, and Compose's own reason is dropped → **F7**
25. [silent-failure-hunter] `scripts/shared-services.ps1:354` The S18 fix 'Run ./remove.ps1 first' does not work in a folder already set to STACK_ROLE=platform → **F8**
26. [silent-failure-hunter] `scripts/stack-registry.ps1:211` Registration values are checked for presence, not type: a non-integer redisDatabase crashes start with a raw cast error → **C2**
27. [silent-failure-hunter] `scripts/stack-registry.ps1:244` [deferred Task 8] The registry lock reports any IOException as 'another start is registering', drops the cause, and allows only about 5 s while a holder runs the whole preflight → **F20**
28. [silent-failure-hunter] `remove.ps1:104` The remove warning says the database 'went with' the services folder even when that folder still exists → **F4**
29. [silent-failure-hunter] `scripts/shared-services.ps1:803` [deferred Task 9] An invalid DB_NAME throws ArgumentException after down -v and the index drop, so the leftover report and volume cleanup are skipped → **F5**
30. [silent-failure-hunter] `docker-compose/platform-shared-postgres.yml:7` Compose's ':?' messages for the shared secrets point to the platform .env, but preflight forbids those keys there → **F12**
31. [silent-failure-hunter] `scripts/shared-services.ps1:770` Remove-StackSearchIndexes treats a 200 response that is not from Elasticsearch as 'nothing to delete' → **F13**
32. [silent-failure-hunter] `start.ps1:164` Deviation 2 (spec S11 not amended): the certificate refusal comes after .env, the registration and the shared certificate volume are written → **F21**
33. [silent-failure-hunter] `scripts/shared-services.ps1:434` One message covers a services folder that is missing, has no .env, has the wrong role, or was never started → **F14**
34. [silent-failure-hunter] `scripts/shared-services.ps1:179` Test-DevCertificateCoversHostname reports read errors as 'certificate does not cover the name, needs SDK 10' → **F16**
35. [silent-failure-hunter] `scripts/shared-services.ps1:212` [deferred Task 7] Test-HostnameLoopback crashes on a PLATFORM_HOSTNAME that the preflight pattern accepts → **F15**
36. [silent-failure-hunter] `remove.ps1:95` If the services health query fails, remove exits with Docker's error but doesn't say nothing was removed or suggest -keepData → **F6**
37. [silent-failure-hunter] `docs/specs/2026-11-24-shared-services-design.md:76` Spec not amended for deviations 1 (registry lock) and 7 (the running-stacks guard of services remove -keepData) → **DOC**
38. [silent-failure-hunter] `tests/smoke/Invoke-SharedSmoke.ps1:246` [deferred Task 12] The 'no key ring in the unused Redis database 15' check passes even if redis-cli fails → **F24**
39. [silent-failure-hunter] `scripts/settings-file.ps1:45` [deferred Task 4] Get-PlatformSettings falls back to standalone defaults in a platform stack, where Compose would refuse an empty key → **D6**
40. [pr-test-analyzer] `remove.ps1:81` NEW: a platform full remove drops whatever DB_NAME/SEARCH_SCOPE its .env holds, with no registry cross-check and no test (anti-goals 1/3) → **C1**
41. [pr-test-analyzer] `scripts/stack-registry.ps1:211` NEW (left over from the cleanup's unreadable-file fix): a registration that is valid JSON with a non-numeric redisDatabase crashes start; the new test only uses '{ not json' → **C2**
42. [pr-test-analyzer] `tests/smoke/Invoke-SharedSmoke.ps1:256` NEW: the shared smoke never checks search-index removal, so the delete-by-exact-name path (§15.6, S12/P8) has no live regression test → **D7**
43. [pr-test-analyzer] `scripts/shared-services.ps1:806` NEW: the MySQL and SQL Server drops in Remove-StackDatabase are pinned only as strings; nothing runs them against a server → **D7**
44. [pr-test-analyzer] `start.ps1:65` DEFERRED (Task 8, still open): no start test for a platform stack whose SERVICES_FOLDER is missing or not a services stack → **F14**
45. [pr-test-analyzer] `tests/unit/SharedServices.Tests.ps1:893` NEW (cleanup pass): the single-call Get-RunningStackProjects has tests only on Linux and macOS; the guard fails open → **D8**
46. [pr-test-analyzer] `scripts/stack-registry.ps1:199` DEFERRED (Task 6/7, made more visible by the cleanup): Get-FreeRedisDatabase still reserves the index of a stack that uses no Redis; no test pins the intended rule → **F9**
47. [pr-test-analyzer] `tests/compose/SharedStacks.Tests.ps1:243` DEFERRED (Task 5/7): Compose-tier merge tests cover only HTTPS with peers and extra-CA together → **D8**
48. [pr-test-analyzer] `remove.ps1:116` NEW (cleanup pass) and DEFERRED (Task 9 prompt minors): the interactive confirm text is untested for every role → **F23**
49. [pr-test-analyzer] `scripts/stack-registry.ps1:174` DEFERRED (Task 6, Task 7, Task 4, Task 10, Task 12): small test gaps still open in the working tree → **D8**
50. [pr-test-analyzer] `start.ps1:71` DEVIATION 1/2/4/7: behaviour is tested, but the DESIGN text was not amended (docs/ untouched); deviation 7 still needs the user's confirmation → **DOC**
51. [comment-analyzer] `scripts/stack-registry.ps1:200` [new] The comments say a stack without Redis 'holds no index', but Get-FreeRedisDatabase still counts its index as taken → **F9**
52. [comment-analyzer] `scripts/shared-services.ps1:5` [new] The file header says every $EnvValues is the stack's own .env table, but two functions in this file take other tables → **CM**
53. [comment-analyzer] `scripts/preflight.ps1:370` [deviation 2] The Invoke-Preflight comment still says a platform stack finds 'its certificate' from -SolutionFolder → **CM**
54. [comment-analyzer] `scripts/shared-services.ps1:479` [deviation 4] The own-peer check is labelled S11, which has no such rule; it belongs to S8 → **CM**
55. [comment-analyzer] `scripts/stack-registry.ps1:72` [deferred Task 6, kept in the cleanup] New-StackRegistration says empty values are read 'as Compose reads them', but the platform-shared files reject empty values → **CM**
56. [comment-analyzer] `scripts/stack-registry.ps1:4` [new] The file header says the hosts-line hint reads the registry; nothing does → **CM**
57. [comment-analyzer] `scripts/stack-registry.ps1:184` [new] Several comments still define Stale as 'its folder is gone', but an unreadable file is Stale too → **C2**
58. [comment-analyzer] `scripts/shared-compose.ps1:1` [deferred Task 5, deviation 3] The comments still describe the extra-CA file as platform-only and the Elasticsearch CA as the services stack's → **CM**
59. [comment-analyzer] `scripts/options.ps1:154` [new] P-numbers now refer to two different plans, sometimes within one comment → **CM**
60. [comment-analyzer] `scripts/options.ps1:156` [deviation 6] Get-MissingRequiredKeys says a platform stack 'never lacks COMPOSE_FILE here', which is not true → **CM**
61. [comment-analyzer] `scripts/shared-services.ps1:288` [new] Production comments cite plan-session labels ('Task 3:', 'Review Focus N') that will lose their meaning → **CM**
62. [comment-analyzer] `start.ps1:31` [deviations 1, 2, 3, 5, 7] Comments attribute deviating behaviour to rules whose DESIGN/plan text was never amended → **DOC**
63. [comment-analyzer] `remove.ps1:187` [new] '$servicesInfo is set only for a platform stack's full remove' gives a necessary condition as if it were the whole condition → **CM**
64. [comment-analyzer] `remove.ps1:115` [deferred Task 9] The confirmation prompt names the indexes as '<scope>-*', which is wider than what P8 deletes → **F23**
65. [comment-analyzer] `scripts/preflight.ps1:190` [new] 'The generated hosts file (S8)' can be mistaken for the OS hosts file → **CM**
66. [comment-analyzer] `scripts/compose-files.ps1:709` [new] Test-PathInsideFolder says 'the folder itself excluded', but the folder with a trailing separator counts as inside → **CM**
67. [comment-analyzer] `docker-compose/platform-shared.yml:2` [new] 'The service name vc-platform-web is no alias there' is stated without condition, but it holds only on Compose 5.7.0+ → **CM**
68. [comment-analyzer] `start.ps1:82` [new] 'The preflight reads the values as the user left them' is broader than what it means → **CM**
69. [comment-analyzer] `scripts/compose-files.ps1:117` [new] The catalog comment says the platform-stack links need platform.yml, but shared-certs.yml does not → **CM**
70. [comment-analyzer] `scripts/compose-files.ps1:760` [new] One line of the Get-KeepDataDeletePaths comment runs past the wrap width → **CM**
71. [type-design-analyzer] `scripts/compose-files.ps1:845` [new] A platform's full remove drops the DB_NAME and SEARCH_SCOPE in its current .env without checking the registry, so it can drop another registered stack's database and indexes → **C1**
72. [type-design-analyzer] `scripts/stack-registry.ps1:143` [new] Stale merges 'folder is gone' (safe to ignore) with 'file unreadable or newer schema' (unknown), so every guard fails open on a live stack → **C2**
73. [type-design-analyzer] `scripts/stack-registry.ps1:253` [new, next to deviation 8 and progress.md:146/:148] Registrations are keyed by project only, so one folder under a new COMPOSE_PROJECT_NAME clashes with itself and leaves an orphan registration → **D3**
74. [type-design-analyzer] `scripts/stack-registry.ps1:169` [new; the file-name part is deferred Task 6, progress.md:146] Read-StackRegistration checks that properties exist but not their types or ranges, so a bad value crashes start with a message that names no file → **C2**
75. [type-design-analyzer] `scripts/stack-role.ps1:121` [new; overlaps deferred Task 9, progress.md:217] The derived isolation defaults are not checked against the validation rules, and a folder name ending in '_' or '-' yields an invalid PLATFORM_HOSTNAME → **F15**
76. [type-design-analyzer] `docs/specs/2026-11-24-shared-services-design.md:74` [deviations 1, 2, 7] Three deviations that change a lifecycle or registry invariant are not recorded in the spec's Amendments → **DOC**
77. [project-reviewer] `scripts/docker-compose-helper.ps1:1` The living decision log's D4 still requires Compose 2.18.0; the code requires 2.24.6 and still cites D4 → **DOC**
78. [project-reviewer] `start.ps1:163` S11's certificate check moved from preflight into start, but the DESIGN has no amendment (known deviation #2) → **DOC**
79. [project-reviewer] `start.ps1:69` The registry file lock (stacks/.lock) is in neither the DESIGN nor the plan; comments cite P15 for it (known deviation #1) → **DOC**
80. [project-reviewer] `remove.ps1:58` Services remove -keepData takes stop's running-stacks guard and keeps nested platform folders; the user has not confirmed it and the DESIGN is not amended (known deviation #7) → **DOC**
81. [project-reviewer] `start.ps1:93` The plan's Amendments section is empty: implemented tasks deviate with no 'Task N amendments' blocks → **DOC**
82. [project-reviewer] `README.md:221` README's 'current .env' rule leaves out STACK_ROLE, which migrate.ps1 now counts as layout 2 → **DOC**
83. [project-reviewer] `README.md:428` README says stop/remove refuse an old Compose only in a platform folder; the code also refuses in a services folder → **DOC**
84. [project-reviewer] `tests/unit/RemoveScript.Tests.ps1:162` Near-identical services/platform stack builders and registration helpers are copied across test files instead of living in TestHelpers.ps1 → **D9**
85. [project-reviewer] `docs/plans/00-index.md:11` The plan and spec index statuses still read 'not built' / 'Planned' after all 12 tasks were committed → **DOC**
86. [project-reviewer] `remove.ps1:15` The env-first spec has no amendment pointing at the shared-services changes to its §8 parameters and §11 Compose minimum → **DOC**
87. [project-reviewer] `scripts/compose-files.ps1:754` F6 (living) doesn't mention the role exceptions to what -keepData keeps → **DOC**
88. [project-reviewer] `scripts/shared-compose.ps1:1` The shared-compose.ps1 comments still describe the extra-CA file as platform-stack-only and tied to platform-shared-elasticsearch.https.yml → **CM**
89. [project-reviewer] `start.ps1:213` An edited comment keeps 'only containers and the host reach it' for the docker0 listener and extends it to platform stacks → **CM**
90. [project-reviewer] `scripts/shared-services.ps1:288` A comment cites a plan task ('Task 3') for a ruling that departs from P16, instead of a decision or amendment → **CM**
91. [project-reviewer] `scripts/stack-registry.ps1:73` The New-StackRegistration comment says an empty REDIS_DATABASE is 0 'as Compose reads them'; the platform's Compose file rejects it → **CM**
92. [project-reviewer] `remove.ps1:115` The confirm prompt says the search indexes '<scope>-*' are removed, though only the stack's own exact names are deleted → **F23**
93. [project-reviewer] `remove.ps1:111` The services -keepData confirm prompt doesn't mention the registered platform folders it keeps → **F23**
94. [project-reviewer] `scripts/stack-registry.ps1:244` The lock catch treats any IOException as 'another start is registering' and drops the real cause → **F20**
95. [project-reviewer] `tests/smoke/Invoke-SharedSmoke.ps1:237` The shared smoke hard-codes the registry path and the certificate file name where helpers and constants exist → **F24**
96. [project-reviewer] `scripts/shared-services.ps1:558` When Docker can't list containers, stop and remove on a services stack fail with Docker's raw text and no next step → **F6**

## /security-review (cycle 1)

No vulnerability at confidence >= 7. Hardening note (confidence 4, deferred): Remove-StackSearchIndexes sends the elastic Basic credential to localhost:ES_PORT with -SkipCertificateCheck; a services .env with a non-loopback BIND_ADDRESS leaves 127.0.0.1:ES_PORT free for another local listener. Option: pin the services CA fingerprint (Get-ElasticsearchCaFingerprint) or use the BIND_ADDRESS host.

## Cycle 2 (review of `git diff HEAD`, 49 findings, 0 critical)

| Group | Findings | Decision |
|---|---|---|
| R1 | 1, 13, 35 | writer/reader invariant: New-StackRegistration validates with the reader ranges; preflight requires PLATFORM_PORT 1..65535 in every platform mode; round-trip test (SKIP_PLATFORM). |
| R2 | 3, 17, 25, 34, 40, 4 | services remove with -ignoreStacks keeps nested folders that hold a platform .env pointing at this services folder even when the registration is unreadable; docs aligned. |
| R3 | 14, 5, 29 | ES index entries checked for a non-empty index name; message names the failing call. |
| R4 | 2, 16 | auto-picked REDIS_DATABASE not left unreserved by a refused start. |
| R5 | 24 | ownership check also covers VOLUME_PREFIX. |
| R6 | 8 | a Live registration of the same folder under an earlier project counts as own. |
| R7 | 15 | a services folder with no .env and no stacks/ (removed) is treated as Missing: warn and continue. |
| R8 | 6 | Compose caches renamed to names no entry script uses. |
| R9 | 7 | lock retry budget covers a preflight + export; waiting message. |
| R10 | 10, 19 | S18 platform message: only the volumes stay after ./remove.ps1. |
| R11 | 11, 12 | certificate progress message placement; no stale warning for the stack own registration. |
| R12 | 36, 37 | plan.Registrations $null outside services; blockers switch default arm. |
| R13 | 43, 47, 48 | no top-level loop variable leak; :? messages name a working step; IsPathFullyQualified. |
| R14 | 9, 18, 20, 45, 21, 22, 39, 46, 23 | tests: -keepData with unreadable other registration; 63-char label; non-busy lock IOException; Problem-state refusal (+ -keepData next step); non-failing assertions fixed. |
| R15 | 26, 44, 27, 28, 29, 30, 42, 31, 32, 33, 49 | comment fixes; remaining bare P-ids qualified; smoke uses Get-DevCertificateFolder. |
| R16 | 41 | plan Task 7/9 amendment blocks cover later interface changes. |
| D10 | 38 | DEFER: frontendPort 0 sentinel is the documented contract (spec amendment); a boolean adds a schema change. |

### Index (cycle 2)

1. `scripts/stack-registry.ps1:128` A SKIP_PLATFORM platform stack can write a registration that its own registry reader rejects as Unreadable, which then blocks every other stack → **R1**
2. `start.ps1:155` A start refused by the S11 certificate check (or a failed export) leaves the picked REDIS_DATABASE in .env without reserving it → **R4**
3. `scripts/compose-files.ps1:867` A services remove with -ignoreStacks deletes a nested platform folder whose registration is Unreadable → **R2**
4. `docs/specs/2026-11-24-shared-services-design.md:241` The spec and plan say every non-stale registered folder is kept on a services remove; the code keeps only Live ones → **R2**
5. `scripts/shared-services.ps1:972` The Elasticsearch shape check still treats a non-ES JSON server as Elasticsearch with no indexes → **R3**
6. `scripts/docker-compose-helper.ps1:72` The new Compose version cache $script:ComposeVersion is the same variable as start.ps1's top-level $composeVersion → **R8**
7. `start.ps1:166` The registry lock is now held through the dotnet certificate export, but the retry budget is still about 5 seconds → **R9**
8. `scripts/stack-registry.ps1:588` A platform full remove refuses as 'another stack's data' when the other registration is the same folder under an earlier project name → **R6**
9. `tests/unit/RemoveScript.Tests.ps1:478` No test that a platform -keepData remove goes ahead while another stack's registration can't be read → **R14**
10. `scripts/shared-services.ps1:379` The platform S18 message says ./remove.ps1 does not remove the leftover server containers, but its `down --remove-orphans` likely does → **R10**
11. `start.ps1:165` 'Copying the development certificate into the certificates volume...' is printed before the export and the S11 check, and the copy now runs much later → **R11**
12. `start.ps1:79` Start warns that its own registration is stale and ignored when the folder was moved, and then rewrites it → **R11**
13. `scripts/stack-registry.ps1:211` New-StackRegistration can write a platformPort that Read-StackRegistration now rejects, so one stack's accepted .env blocks every other stack → **R1**
14. `scripts/shared-services.ps1:979` F13 shape check is bypassed by a non-ES service that answers JSON objects: remove crashes after `down` with a raw parameter-binding error → **R3**
15. `scripts/shared-services.ps1:852` After a services full remove with -ignoreStacks keeps a nested platform folder (F22), that platform's full remove is refused with a fix that does not apply → **R7**
16. `start.ps1:154` An auto-picked REDIS_DATABASE is saved to .env before the S11 check, so a refused start leaves an index the registry does not reserve → **R4**
17. `scripts/compose-files.ps1:867` With -ignoreStacks, a services remove deletes a nested platform folder whose registration is unreadable, and the refusal offering -ignoreStacks does not warn of it → **R2**
18. `scripts/shared-services.ps1:16` No test pins the new 63-character label limit in the preflight's PLATFORM_HOSTNAME check → **R14**
19. `scripts/shared-services.ps1:223` The S18 platform message says ./remove.ps1 does not remove leftover server containers, but its `down --remove-orphans` does → **R10**
20. `scripts/shared-services.ps1:16` No test fails if the 63-character PLATFORM_HOSTNAME limit (F15) is removed → **R14**
21. `scripts/stack-registry.ps1:374` No test covers the lock failure F20 fixed (an IOException that is not a busy lock) → **R14**
22. `scripts/shared-services.ps1:847` Remove refusal for an unusable services .env is untested and omits the -keepData next step → **R14**
23. `tests/unit/RemoveScript.Tests.ps1:356` Two negative assertions in the new remove refusal tests can never fail → **R14**
24. `scripts/stack-registry.ps1:427` The C1 ownership check covers DB_NAME and SEARCH_SCOPE but not VOLUME_PREFIX, whose volumes the same remove deletes → **R5**
25. `scripts/compose-files.ps1:864` Docs promise every non-stale nested platform folder is kept; code keeps only Live ones, so an unreadable nested registration's folder is deleted under -ignoreStacks → **R2**
26. `scripts/shared-services.ps1:523` Own-peer check is commented as "not in DESIGN", but the spec Amendments now record it → **R15**
27. `scripts/https-certs.ps1:8` Get-DevCertificateFolder says the private key never leaves backend/certs, but start copies it into the certificates volume → **R15**
28. `scripts/shared-services.ps1:727` "each caller refuses it" about unreadable registrations is false under -ignoreStacks → **R15**
29. `scripts/shared-services.ps1:971` ES shape-check comment and message overstate what is checked and always blame GET /_alias → **R3,R15**
30. `start.ps1:119` Cycle-1 P-id disambiguation (finding 59) only partly applied: bare P-ids that exist in both plans remain beside prefixed ones → **R15**
31. `remove.ps1:9` Header contradicts itself ("refuses only while ..." then "Both refuse ...") and omits the -ignoreStacks and platform cases → **R15**
32. `scripts/shared-services.ps1:246` "State, in the order the callers check it" does not match Get-PlatformRemovalBlockers → **R15**
33. `tests/unit/StartScript.Tests.ps1:699` New test comment cites "#44", an id from an untracked review file → **R15**
34. `scripts/compose-files.ps1:867` F22 fix not achieved for an unreadable registration: its nested platform folder is deleted by the -ignoreStacks remove that the refusal itself suggests → **R2**
35. `scripts/stack-registry.ps1:128` Writer and reader disagree on the registration invariants: start can write a file that every other stack then reads as Unreadable → **R1**
36. `scripts/compose-files.ps1:897` RemovalPlan.Registrations is filled only for a services plan; for a platform plan an empty array reads as 'no registrations' → **R12**
37. `scripts/shared-services.ps1:846` Get-PlatformRemovalBlockers: switch over State has no Ready/default arm, and the result is three mutually exclusive nullable fields → **R12**
38. `scripts/stack-registry.ps1:211` 'No storefront' is encoded as the sentinel frontendPort 0, while Redis and Elasticsearch use explicit booleans → **D10**
39. `tests/unit/SharedServices.Tests.ps1:1179` No Get-PlatformRemovalBlockers case for the Problem state (services .env unusable) → **R14**
40. `scripts/compose-files.ps1:867` Docs say every registered nested platform folder is kept, but the code keeps only Live ones (an unreadable registration's folder is deleted) → **R2**
41. `docs/plans/2026-11-24-shared-services.md:482` Task 7 and Task 9 amendment blocks leave out interface and rule changes made after those tasks were implemented → **R16**
42. `remove.ps1:80` Fix for finding 59 is partial: bare P-numbers that exist in both plans still sit beside qualified ones → **R15**
43. `scripts/stack-registry.ps1:36` Top-level foreach leaks $isolation into every scope that dot-sources _init.ps1 → **R13**
44. `scripts/shared-services.ps1:523` Comment says the own-peer check is 'not in DESIGN', but the new spec amendment records it → **R15**
45. `tests/unit/SharedServices.Tests.ps1:419` No test pins the new 63-character limit on PLATFORM_HOSTNAME → **R14**
46. `scripts/shared-services.ps1:847` Untested 'Problem' branch of Get-PlatformRemovalBlockers, and the only refusal without the -keepData next step → **R14**
47. `docker-compose/platform-shared-postgres.yml:8` The ':?' message says 'start the services stack first', but start does not fill empty secrets → **R13**
48. `scripts/stack-registry.ps1:207` 'A full path' is checked with IsPathRooted, which on Windows also accepts drive- or root-relative paths → **R13**
49. `tests/smoke/Invoke-SharedSmoke.ps1:173` Smoke still hard-codes backend/certs although Get-DevCertificateFolder now exists → **R15**
