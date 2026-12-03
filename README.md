# maintenance-kit

Periodic repo-maintenance passes for Claude Code, as the `maintenance` plugin.
They run alongside [claude-kit](https://github.com/rranauro/claude-kit)'s `kit`
plugin and build on it: spec pruning judges with `kit:rails-load-bearing-specs`
and files through the kit's ticket workflow, so install both.

- `/maintenance:triage-memory-run` — audit a project's auto-memory, bin every
  memory, and clear it down with your approval per bin.
- `/maintenance:prune-specs` — find the RSpec examples a suite can lose, skip by
  default, or rewrite, and prove each by mutation before filing it.
- `maintenance:argument-pages` — a self-contained page arguing one technical
  position from verified evidence.
- `plugins/maintenance/hooks/rails-quality-gates.sh` — an opt-in `PreToolUse`
  hook holding Rails commits to RuboCop and Brakeman. [docs/hooks.md](docs/hooks.md)
  says how to register it.

## Install

```
/plugin marketplace add rranauro/maintenance-kit
/plugin install maintenance@maintenance-kit
```

Turn on auto-update for the `maintenance-kit` marketplace in `/plugin`. The
plugin declares no version, so an install tracks the commit and every merge to
`main` reaches it.

## Working on it

`scripts/lint.sh` checks the shape of every piece, and `tests/` holds the
behaviour tests for the plugin's shell scripts. CI runs the lint and every
script in `tests/` on each pull request.

## License

MIT — see [LICENSE](LICENSE).
