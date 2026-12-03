# Hooks

`plugins/maintenance/hooks/rails-quality-gates.sh` — a `PreToolUse` hook that
holds `git commit` to RuboCop and Brakeman on the staged Ruby files, blocking
the commit with the tool output so Claude fixes it and retries. Each file is
gated by the nearest `Gemfile` above it that carries both tools, with the tools
run from that app's directory. A Rails app nested below the repository root is
therefore gated like one at the root. Kill switch: `export SKIP_RAILS_GATES=1`.

A commit is recognised past Git's global options — `git -C <dir> commit`,
`git -c <key>=<value> commit` — and gated in the repository it runs in: the Bash
call's directory, moved by any `cd` earlier in the same command and by each
`-C`. A command that hides `git` behind another program (`bash -c`, `env`, an
alias) is not recognised. `git commit -a` is gated on the edits it takes as
well as what was staged.

The tools read files from disk, so where what they would read has unstaged
edits, the hook blocks rather than judge content the commit does not contain,
and says which files: RuboCop's staged files, or any tracked file in the app
when Brakeman runs. Stage the edits or `git stash push --keep-index`, then
retry; the hook never touches the index or the working tree.

A skipped gate looks exactly like a passing one, so where a commit stages Ruby in
a Rails app and nothing gated it, the hook prints one line saying which app was
skipped and why. That covers a `Gemfile` without both tools and the kill switch
being set. A commit with no Ruby staged, or none inside a Rails app, prints
nothing.

## Registering it

Add to the project's `.claude/settings.json`, not the global one, so it fires
only in the repos you want it in:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "bash /ABSOLUTE/PATH/TO/maintenance-kit/plugins/maintenance/hooks/rails-quality-gates.sh",
            "timeout": 120
          }
        ]
      }
    ]
  }
}
```

Use an absolute path. `${CLAUDE_PLUGIN_ROOT}` only resolves for hooks a plugin
registers itself, not for ones you wire up in your own settings. A marketplace
install puts the script under
`~/.claude/plugins/marketplaces/maintenance-kit/plugins/maintenance/hooks/`;
a checkout of this repo has it at `plugins/maintenance/hooks/` under its root.

The `timeout` is worth keeping: Brakeman scans the whole app and the default
timeout is not generous enough for a large one. The script acts only on
`git commit`, so the broad `Bash` matcher costs a fast no-op on every other
command.

## Why it isn't auto-registered

A plugin can ship a `hooks/hooks.json` that turns its hooks on for every repo the
plugin is enabled in. This one blocks your commits, so opting in per project is
the point.

## Why the Rails opinion is a hook and not a command

A gate is binary — did it pass? — and a hook can't be talked out of it the way a
command can when the code looks fine. Remediation is the opposite: triaging a
Brakeman finding into a real XSS or a false positive is judgment, and a shell
script has none. So the hook enforces and the kit's `/kit:commit` fixes, which
keeps that command stack-neutral and lets non-Rails users simply not register
the hook. Tests stay out of the hook for the same reason — choosing which tests
cover a change is judgment, and a full suite would blow the hook timeout.
