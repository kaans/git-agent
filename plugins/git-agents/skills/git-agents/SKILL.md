---
name: git-agents
description: Coordinate with other AI agents working in the same git repository. Use before starting a task that changes files, when an edit is blocked because another agent claims a file, or when asked who is working on what.
---

# Working alongside other agents

Other agents may work in this repository at the same time. Each one publishes
its status as `refs/agents/<agent-id>`: a state (`working`, `idle`,
`blocked`), the files or directories it claims, a plan id and a short message.
Your agent id is given at session start (it is also in `$GIT_AGENTS_ID`).

The plugin's hooks already:

- block an edit of a path that another active agent claims, and
- claim every file you edit for you, and set you idle when the session ends.

What is left to you:

1. **Before a larger task**, check and claim its paths up front, so that
   others do not start on them while you are still reading:
   - MCP: `check_files` with the paths, then `set_status` with
     `state: "working"`, the paths, a `plan` id and a `msg`.
   - CLI: `git agents check --fetch --files src/parser,docs/parser.md`, then
     `git agents status --state working --files src/parser,docs/parser.md --plan <id> --msg "<what>" --push`.
   A directory claims everything below it.
2. **When an edit is blocked**, do not work around it (no Bash `sed`, no
   copy). Pick other work, or tell the user which agent holds the file and
   what it is doing. Edit it anyway only if the user says so.
3. **When you wait** for someone else, set `state: "blocked"` with a message.
4. **When you finish** a task, set `state: "idle"` (or claim the next task's
   paths) so the files are free again.

`list_agents` (or `git agents list --fetch`) shows everyone. Claims older than
30 minutes count as stale and block nobody.
