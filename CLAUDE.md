# CLAUDE.md project standards

## Project Context

This repository is a Claude Code plugin, `maintenance`, installed alongside
claude-kit's `kit`. Its payload is prompt files — commands, skills, an agent, a
workflow — and the shell scripts they call. `CONTEXT.md` holds its vocabulary.

## Non-negotiable project rules

- **The deliverable is prose an agent reads.** `scripts/lint.sh` is the shape
  check and `tests/` the behaviour tests for the two shell scripts; CI runs all
  of them on every PR. Run the lint before opening one.
- **Dependencies run one way.** A piece here may name a kit piece as `kit:`. A
  piece of this plugin is always named `maintenance:`, and the lint fails one
  spelled `kit:`. Nothing in claude-kit names a piece here.
- **Every skill, command and agent carries the license line** the lint checks.
- **No version in `plugin.json` or the marketplace entry.** Its commit is its
  version; the lint fails one.
- **Worktrees live under `.claude/worktrees/`**, and `plans/` is local state.
  Neither ships.
- **Never commit to `main`.** Feature branch off `origin/main`, then a PR merged
  on GitHub.

## Review sources

- copilot

## Draft checks

- full
