---
name: git-agents
description: Coordinate with other AI agents working in the same git repository. Use before starting a task that changes files, when a hook reports that another agent claims a file you edit, or when asked who is working on what.
---

# Working alongside other agents

Other agents may work in this repository at the same time. Each one publishes
its status as `refs/agents/<agent-id>`: a state (`working`, `idle`,
`blocked`), the files or directories it claims, a plan id and a short message.
Your agent id is given at session start (it is also in `$GIT_AGENTS_ID`).

The plugin's hooks already:

- claim every file you edit for you, and set you idle when the session ends;
- keep your status fresh while you work (also when you only read or run
  tests), and show you your status and the other agents with each prompt;
- tell you when another active agent claims a file you edit. By default your
  edit still goes ahead; if the user set `GIT_AGENTS_ON_CONFLICT` to `ask` or
  `deny`, the user is asked first or the edit is refused.

What is left to you, because the hooks only add files and never change your
plan or message:

1. **Before each new task**, check and claim its paths up front, with a plan
   id and a message saying what you do, so that others see what you are
   about to change:
   - MCP: `check_files` with the paths, then `set_status` with
     `state: "working"`, the paths, a `plan` id and a `msg`.
   - CLI: `git agents check --fetch --files src/parser,docs/parser.md`, then
     `git agents status --state working --files src/parser,docs/parser.md --plan <id> --msg "<what>" --push`.
   A directory claims everything below it.
2. **When another agent works on the same file**, go on, but keep your change
   focused so that both edits merge easily, and tell the user who else works
   on it (agent, plan, message). If the user prefers, pick other work first.
3. **When an edit is refused** (`deny`), do not work around it (no Bash
   `sed`, no copy): pick other work, or tell the user which agent holds the
   file.
4. **When you wait** for someone else, set `state: "blocked"` with a message.
5. **When you finish** a task, set `state: "idle"` (or claim the next task's
   paths) so that others know the files are free again.

`list_agents` (or `git agents list --fetch`) shows everyone. Claims older than
30 minutes count as stale and are not reported.
