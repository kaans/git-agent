# git-agents

A small CLI, written in Zig, that lets AI agents working in parallel on the same
repository tell each other what they are working on. Agents may run on different
machines and for different developers. Status updates are stored as commits under
`refs/agents/<agent-id>` and synced via git, so agents can avoid duplicate work
and merge conflicts. The working tree is never touched.

The binary is named `git-agents`, so once it is on `PATH`, git runs it as `git agents`.

> Status: scaffolding only. Commands are stubs.

## Commands (MVP)

```
git agents status --agent <id> --state <working|idle|blocked> [--plan <plan-id>] [--files <p1,p2>] [--msg "<text>"] [--push]
git agents list   [--active-only]
git agents check  --files <p1,p2>          # exit != 0 on overlap with other active agents
git agents watch  [--interval <seconds>]   # live monitor, fetch with backoff
```

## Development

Open the folder in the dev container (`.devcontainer/`). It provides Zig 0.17.1,
git and the Zig VS Code extension.

```
zig build                          # -> zig-out/bin/git-agents (static on Linux)
zig build -Doptimize=ReleaseSmall
zig build run -- list
zig build test                     # unit tests
zig build test-integration         # local bare repo as remote, two simulated agents
```

## Layout

```
build.zig                 build script (exe, run, test, test-integration)
src/main.zig              process entry point
src/root.zig              library root (used by the exe and the tests)
src/cli/                  argument parser and subcommand dispatch
src/cli/commands/         status, list, check, watch
src/git/plumbing.zig      wrapper for git plumbing (hash-object, commit-tree, update-ref, fetch, push)
src/git/refs.zig          refs/agents/* naming and refspecs
src/protocol/status.zig   wire-format independent data model
src/protocol/codec.zig    serialization boundary (swappable wire format)
src/sync/backoff.zig      polling interval with backoff for watch
tests/integration/        tests against a local bare repository
```
