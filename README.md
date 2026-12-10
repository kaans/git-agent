# git-agents

A small CLI, written in Zig, that lets AI agents working in parallel on the same
repository tell each other what they are working on. Agents may run on different
machines and for different developers. Status updates are stored as commits under
`refs/agents/<agent-id>` and synced via git, so agents can avoid duplicate work
and merge conflicts. The working tree and the index are never touched.

The binary is named `git-agents`, so once it is on `PATH`, git runs it as `git agents`.

## What it is for, and what not

It helps when several agents (sessions, machines, developers) change files in
the same repository at the same time: each one claims the paths it works on,
and `git agents check` tells another agent about an overlap before it edits.

- **Not for exchanging content.** A status is one line: state, plan id, paths,
  a short message. Results, reports or questions between agents need another
  channel.
- **One repository at a time.** The status lives in the repository it is
  about. An agent working in several repositories sets a status in each.
- **A shared remote for several machines.** Agents on one machine share the
  clone's refs; across machines they `--push` and `--fetch` through a remote
  that accepts custom refs. Tested with GitHub; other forges (GitLab, Gitea)
  are not verified yet. The refs are visible to everyone who can read the
  repository.
- **Agents take part through Claude Code hooks, an MCP server or the CLI.**
  The [Claude Code plugin](#claude-code) claims edited files and tells Claude
  when another agent works on the same file (optionally it asks or blocks);
  other agents call the CLI by a rule in their instructions, see below.
  Edits made through shell commands (`sed`, scripts) pass the hooks
  unchecked.
- **Agents that are gone** stay listed as stale until their ref is deleted
  (see [How it is stored](#how-it-is-stored)).

### Telling agents to use it

With Claude Code, install the [plugin](#claude-code). For other agents, a rule like this in `CLAUDE.md`, `AGENTS.md` or your agents' instructions,
with each agent's id in `$GIT_AGENTS_ID`:

```markdown
## Coordination with other agents

Other agents work in this repository at the same time. `git agents` shows who
works on what.

- Before you edit files, run `git agents check --fetch --files <paths>`. Exit
  code 1 means another agent works on them: don't edit them; tell the user.
- When you start a task, publish what you will change:
  `git agents status --state working --files <paths> --plan <plan-id> --msg "<what>" --push`.
  Publish again when the paths change, and at least every 30 minutes.
- When you are done, run `git agents status --state idle --push`; when you
  wait for someone, `git agents status --state blocked --msg "<for what>" --push`.
```

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/kaans/git-agent/master/install.sh | sh
```

`install.sh` downloads the latest [release](https://github.com/kaans/git-agent/releases)
for your machine (Linux and macOS, x86_64 and aarch64; Windows: [below](#windows)), checks it against the
release's `SHA256SUMS` and unpacks it into `~/.local`. With `~/.local/bin` on
`PATH`, `git agents` then works in every repository.

- Options go after `sh -s --`: `--version 0.2.2`, `--prefix /usr/local`. For a
  prefix you can't write to, pipe it into `sudo sh -s -- --prefix /usr/local`.
- It doesn't touch your shell configuration: if `<prefix>/bin` isn't on
  `PATH`, it says so.
- To read it first, download it and run `sh install.sh`.
- `update-git-agents`, installed next to `git-agents`, updates with the same
  prefix; extra arguments (`--version`, `--no-verify`) go to `install.sh`.
- `--no-verify` skips the checksum check, for that run only.
- `update-git-agents --uninstall` (or `install.sh --uninstall --prefix <dir>`)
  removes everything it installed, and nothing else. The agent refs in your
  repositories stay.
- If a plain download fails (GitHub's rate limit, or a private fork), the
  [GitHub CLI](https://cli.github.com/), if installed and signed in, is used
  instead.

To install an archive by hand, unpack it into a prefix with `bin/` on your `PATH`:

```sh
gh release download v0.2.2 --repo kaans/git-agent --pattern '*-x86_64-linux.tar.gz'
tar -xzf git-agents-0.2.2-x86_64-linux.tar.gz --strip-components=1 -C ~/.local
```

### Windows

In PowerShell (Windows PowerShell 5.1 or PowerShell 7):

```powershell
irm https://raw.githubusercontent.com/kaans/git-agent/master/install.ps1 | iex
```

`install.ps1` downloads the latest release's zip for your machine (x86_64 or
ARM64), checks it against `SHA256SUMS`, unpacks it into
`%LOCALAPPDATA%\Programs\git-agents` and adds its `bin` to your user `Path`.
In a new terminal, `git agents` then works in every repository. It needs
nothing but Windows and [Git for Windows](https://git-scm.com/download/win).

- Options: `& ([scriptblock]::Create((irm https://raw.githubusercontent.com/kaans/git-agent/master/install.ps1))) -Version 0.2.2 -Prefix C:\Tools\git-agents`.
  `-NoPath` leaves `Path` alone, `-NoVerify` skips the checksum check, for
  that run only.
- `update-git-agents`, installed next to `git-agents.exe`, updates with the
  same prefix; it takes `-Version` and `-NoVerify`.
- `update-git-agents -Uninstall` (or `install.ps1 -Uninstall`) removes
  everything it installed, and nothing else, and takes `bin` out of `Path`.
  The agent refs in your repositories stay.
- If a plain download fails, the GitHub CLI, if installed and signed in, is
  used instead.
- From a checkout: `powershell -ExecutionPolicy Bypass -File install.ps1`
  (Windows' default policy doesn't run script files), or with archives built
  here, `-From zig-out\release -Version 0.2.2`.

By hand: unpack `git-agents-<version>-<arch>-windows.zip` anywhere and add its
`bin` to `Path`.

`--files` takes `src\lib` as well as `src/lib`. The TUI runs in Windows
Terminal and the console; `watch` redraws there too.

### From source

Needs Zig 0.17.1:

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local     # -> ~/.local/bin/git-agents
```

or build the release archives and install from them:

```sh
zig build release                                       # -> zig-out/release/
sh install.sh --from zig-out/release --version 0.2.2
```

### Releasing

Set the version in `build.zig.zon`, commit, and push a tag `v<version>`.
`.github/workflows/release.yml` then checks the version, runs the tests on
Linux, macOS and Windows, cross-compiles the archives with `zig build release`
and publishes the GitHub release with them and `SHA256SUMS`. The aarch64
Linux and Windows builds are cross-compiled only, not tested natively.

## Commands

```
git agents status --agent <id> --state <working|idle|blocked> [--plan <plan-id>] [--files <p1,p2>] [--msg "<text>"] [--push]
git agents list   [--active-only] [--fetch]
git agents check  --files <p1,p2> [--agent <id>] [--fetch]
git agents watch  [--interval <seconds>] [--all] [--count <n>]
git agents tui    [--interval <seconds>] [--all]
git agents hook   <session-start|user-prompt-submit|pre-tool-use|post-tool-use|session-end> [--on-conflict <allow|ask|deny>] [--fetch-interval <seconds>] [--refresh-after <seconds>] [--no-push]
git agents mcp    [--repo <dir>]
```

Options shared by the commands:

| Option | Meaning |
|--------|---------|
| `--agent <id>` | Own agent id, 1-64 chars of `A-Z a-z 0-9 . _ -`. Defaults to `$GIT_AGENTS_ID`. |
| `--remote <name>` | Remote to sync with. Default `origin`. |
| `--stale-after <seconds>` | Claims older than this are stale and ignored. Default 1800 (30 min). |
| `--fetch` | Fetch `refs/agents/*` first (`list`, `check`). |

Exit codes: `0` ok, `1` conflict found by `check`, `2` usage error, `3` git failure.

### status

Writes the agent's status to the local ref `refs/agents/<id>`; `--push` also
publishes it to the ref of the same name on the remote. A status replaces the
previous one. Paths in `--files` are relative to the repository root; a
directory claims everything below it.

```
$ git agents status --agent alice --state working --plan PLAN-1 \
      --files src/parser.zig,src/lib/ --msg "refactor parser" --push
alice: working (pushed to origin)
```

Agents should repeat `status` while they work (at least every `--stale-after`
seconds) and set `--state idle` when done.

### list

```
$ git agents list --fetch
AGENT  STATE            AGE  PLAN    FILES                   MESSAGE
alice  working          2m   PLAN-1  src/parser.zig,src/lib  refactor parser
bob    blocked (stale)  3h   -       docs/guide.md           waiting for review
```

`--active-only` hides idle and stale agents.

### check

Exits with `1` and prints one line per overlap if another active agent
(`working` or `blocked`, not stale) claims one of the paths, a directory
containing it, or a file below it. Pass `--agent` (or set `$GIT_AGENTS_ID`) so
that your own claim is not reported.

```
$ git agents check --fetch --agent bob --files src/lib/util.zig
conflict: src/lib/util.zig overlaps src/lib of agent alice (working, 2m ago, plan PLAN-1, "refactor parser")
```

### watch

Live monitor. Fetches `refs/agents/*` in a loop and shows the active agents
(`--all`: every agent). On a terminal the screen is redrawn after each fetch;
when stdout is a pipe, the table is printed only when something changed, so an
orchestrator agent can read it as a stream. `--count <n>` stops after n fetches.

To stay clear of rate limits and abuse protection on forges such as GitHub or
Codeberg, the delay between fetches adapts:

- new updates arrived: back to `--interval` (default 10 s)
- nothing changed: x1.5 per fetch, up to 6x the interval
- fetch failed: x2 per failure, up to 5 minutes
- every delay gets +/-10% jitter so that agents do not poll in lockstep

### tui

Interactive terminal UI, built with [libvaxis](https://github.com/rockorager/libvaxis).
It shows the same data as `list` and `check`, live:

```
 git agents   1 Agents   2 Files                               2 in conflict  2 active  3 total
   AGENT      STATE            AGE   PLAN  FILES              MESSAGE
 ! alice      working          2m    P1    src/lib,README.md  refactor parser
 ! bob (you)  blocked          50s   -     src/lib/util.zig   waiting for review
── alice ──────────────────────────────────────────────────────────────────────────────────────
 State     working
 Updated   2m ago  (2026-12-10 09:30 UTC)
 Plan      P1
 Message   refactor parser
 Files     src/lib  ! also claimed by bob (src/lib/util.zig)
           README.md
 origin  fetched 10s ago  next in 15s    ↑↓ move  a all  s sort: name  r fetch  ? help  q quit
```

- **1 Agents**: one row per agent with the details of the selected one. `!`
  marks agents whose claims overlap with another active agent.
- **2 Files**: one row per claimed path with the agents on it, conflicts first.
- Keys: `↑` `↓` / `j` `k`, `PgUp` `PgDn`, `g` `G`, `1` `2` `Tab` for the views,
  `a` active only or all, `s` sort, `r` fetch now, `?` help, `q` quit. Rows,
  tabs and the keys in the bottom line can be clicked.
- A background thread fetches with the same backoff as `watch` and also picks
  up statuses written in this clone, so the UI never blocks on the network.
- Colors are the terminal's own 16, so it follows a light or dark theme.

`--all` starts with idle and stale agents shown. With `--agent` (or
`$GIT_AGENTS_ID`) the own agent is marked `(you)`.

The TUI is optional: `zig build -Dtui=false` builds without it and without
fetching libvaxis.

## Claude Code

The repository is also a Claude Code plugin marketplace. The plugin wires
`git agents hook` into a session and registers `git agents mcp` as an MCP
server. It calls the `git-agents` binary, so [install](#install) that first.

```sh
claude plugin marketplace add kaans/git-agent
claude plugin install git-agents@git-agents
```

What a session then does by itself:

| When | What happens |
|------|--------------|
| Session start | Fetches `refs/agents/*` and tells Claude its agent id and what the other active agents work on. The id is `$GIT_AGENTS_ID` if set, else `claude-` plus the first 8 characters of the session id; it is exported to the session's shell commands. |
| Each prompt | A heartbeat (below), then a short note for Claude: its own status, the other active agents, and a reminder to publish a new task (plan, message, files) with `set_status` before it begins. Plan and message change only when Claude publishes them; the hooks only add files. |
| Before `Edit`, `Write`, `MultiEdit`, `NotebookEdit` | Fetches (at most every 30 s). Adds the file to the agent's claims and pushes them. If another active agent claims the file too, the edit still goes ahead, and Claude is told who holds it and why. With `--on-conflict ask` (or `GIT_AGENTS_ON_CONFLICT=ask`) the user is asked first, with `--on-conflict deny` the edit is refused; in both cases the file is not claimed. |
| After every tool call | A heartbeat, at most once a minute: fetches (at most every 30 s), and while the agent is working or blocked, pushes its status again once it is 10 minutes old. So agents on other machines see it as active while it reads or runs tests, and see new claims within seconds. |
| Session end | Sets the agent idle and pushes, so its files are free again. |

The MCP server gives Claude three tools: `list_agents`, `check_files` and
`set_status` (to claim a whole task's paths up front, with plan and message).
The plugin's skill tells Claude when to use them.

Without the plugin, the same hooks go into `.claude/settings.json`:

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "command": "git-agents hook session-start" }] }],
    "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "git-agents hook user-prompt-submit" }] }],
    "PreToolUse": [{ "matcher": "Edit|Write|MultiEdit|NotebookEdit",
                     "hooks": [{ "type": "command", "command": "git-agents hook pre-tool-use" }] }],
    "PostToolUse": [{ "hooks": [{ "type": "command", "command": "git-agents hook post-tool-use" }] }],
    "SessionEnd": [{ "hooks": [{ "type": "command", "command": "git-agents hook session-end", "timeout": 15 }] }]
  }
}
```

and the MCP server is added with `claude mcp add git-agents -- git-agents mcp`.

Hook options: `--on-conflict <allow|ask|deny>` decides what happens to an
edit of a file another agent claims: go ahead and tell Claude (`allow`, the
default), ask the user (`ask`), or refuse it (`deny`). With the plugin, set
`GIT_AGENTS_ON_CONFLICT` instead, e.g. in `.claude/settings.json`:
`{ "env": { "GIT_AGENTS_ON_CONFLICT": "ask" } }`. Further:
`--fetch-interval <seconds>` changes the 30 s fetch throttle;
`--refresh-after <seconds>` the 10 minutes after which a working status is
pushed again; `--no-push`
keeps claims local (agents on one machine); `--agent`, `--remote` and
`--stale-after` as for the other commands. A hook never fails a session: if
git or the remote fails, it warns on stderr and lets the tool run.

The MCP server works in `--repo`, else `$CLAUDE_PROJECT_DIR`, else its
working directory. `set_status` needs the agent id as the `agent` argument
(or `--agent`/`$GIT_AGENTS_ID` for the server); paths may be relative to the
repository or absolute inside it.

## How it is stored

- Every agent writes only to its own ref, `refs/agents/<agent-id>`, so pushes
  from different agents never conflict.
- The ref points to a parentless commit whose tree contains one blob, `s`, with
  the encoded status. A new status replaces the old commit instead of building
  a history, which keeps `.git/objects` and the transfers small; superseded
  objects are removed by `git gc`.
- Sync touches nothing but agent refs: fetch uses `+refs/agents/*:refs/agents/*`
  with `--no-tags`, push sends only `+refs/agents/<id>:refs/agents/<id>`.
  Branches, tags and `FETCH_HEAD` stay as they are.
- A fetch mirrors the remote. A status written without `--push` is local only
  and would be replaced by the next fetch, unless the fetching command knows
  the own agent id (`--agent` / `$GIT_AGENTS_ID`), in which case that ref is
  left out of the fetch.
- The payload format lives behind `src/protocol/codec.zig`. The MVP uses a
  compact line-based key-value format with a leading version byte (about 60
  bytes for a typical status). It can be replaced by Protobuf or a custom
  binary format without changes elsewhere.

Not in the MVP: removing refs of agents that are gone (they show up as stale).
Delete them with `git push origin :refs/agents/<id>` and `git update-ref -d refs/agents/<id>`.

## Development

Open the folder in the dev container (`.devcontainer/`). It provides Zig 0.17.1,
git, git-native-issue and the Zig VS Code extension.

```
zig build                          # -> zig-out/bin/git-agents (static on Linux)
zig build -Doptimize=ReleaseSmall
zig build -Dtui=false              # without the terminal UI (no libvaxis)
zig build run -- list
zig build test                     # unit tests (library and TUI)
zig build test-integration         # local bare repo as remote, two simulated agents
zig build release                  # archives for every target + SHA256SUMS in zig-out/release/
```

### Trying it locally

Two agents and a remote, all in a temporary directory:

```sh
zig build && export PATH="$PWD/zig-out/bin:$PATH"
cd "$(mktemp -d)" && git init -q --bare remote.git
git clone -q remote.git a && git clone -q remote.git b
(cd a && git agents status --agent alice --state working --files src/lib/ --msg "refactor" --push)
cd b
git agents check --fetch --agent bob --files src/lib/util.zig   # conflict: exit 1
git agents tui --agent bob                                       # q quits
```

A release as users get it: `zig build release`, then
`sh install.sh --from zig-out/release --version 0.2.2 --prefix /tmp/ga` and
`/tmp/ga/bin/git-agents version`. The Windows zips are in `zig-out/release/`
too; run them on a Windows machine. Cross-compiled test binaries for Windows
build with `zig build test -Dtarget=x86_64-windows`, but only run there.

### Issues

Issues are tracked in the repository itself with
[git-native-issue](https://github.com/remenoscodes/git-native-issue)
(`refs/issues/*`), not on a forge:

```
git issue ls                       # open issues (--all for closed ones too)
git issue show <id>
git issue create "<title>" -m "<description>" -l <label>
git issue comment <id> -m "<text>"
git issue state <id> --close -m "<why>"
git issue init                     # once per clone: fetch issues from origin
git push origin 'refs/issues/*'    # publish issues
```

## Layout

```
build.zig                 build script (exe, run, test, test-integration, release)
install.sh                installer for Linux and macOS (also update and uninstall)
install.ps1               installer for Windows (also update and uninstall)
.github/                  CI and release workflows
src/main.zig              process entry point
src/root.zig              library root (used by the exe and the tests)
src/cli/args.zig          argument parser
src/cli/cli.zig           subcommand dispatch, usage text, exit codes
src/cli/common.zig        execution context, status loading, table rendering
src/cli/commands/         status, list, check, watch, hook (Claude Code hooks), mcp (MCP server)
src/git/plumbing.zig      wrapper for git plumbing (hash-object, mktree, commit-tree, update-ref, for-each-ref, cat-file, fetch, push)
src/git/refs.zig          refs/agents/* naming, agent id validation, refspecs
src/protocol/status.zig   wire-format independent data model, staleness, path overlap
src/protocol/codec.zig    serialization boundary (swappable wire format)
src/store.zig             reads all agent statuses (plumbing + codec)
src/sync/backoff.zig      polling interval with backoff for watch
src/tui/main.zig          `tui`: terminal setup, event loop, fetch worker
src/tui/State.zig         what the TUI shows and what input does to it (no terminal needed)
src/tui/view.zig          draws the state with libvaxis, records what is clickable
tests/integration/        tests against a local bare repository
.claude-plugin/           Claude Code plugin marketplace
plugins/git-agents/       the Claude Code plugin: hooks, MCP server, skill
```

## License

MIT, see [LICENSE](LICENSE). The terminal UI is built with libvaxis and
uucode, both MIT as well: [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES).
