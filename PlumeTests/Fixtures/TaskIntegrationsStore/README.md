`Plume.store` is a SwiftData store written with the schema from before tabs held Linear and pull request links (`TaskTab.integrationsData`). `TaskIntegrationsMigrationTests` opens it to prove the new schema loads it without moving it aside, then migrates it.

`OldStoreFixtureGenerator.swift` wrote it, run with `TEST_RUNNER_PLUME_WRITE_OLD_STORE_FIXTURE=1` and its journal folded into the store. The commit that added this file has the generator; a later one removed it, since it would write the new schema.

- Task A: links (manual PLUME-1, promoted PLUME-2, agent-started PLUME-3, unlinked PLUME-4) and pins for #10 and #11. Tabs in strip order: a child agent tab (`…0001`, parent `…0003`), a terminal, the top-level agent `…0003`, a second top-level agent `…0004`.
- Task B: archived, links PLUME-5 and the same pins, one agent tab.
- Task C: the same pins, one terminal tab.
- Task D: no links, one agent tab.
