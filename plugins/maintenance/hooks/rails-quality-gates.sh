#!/usr/bin/env bash
# PreToolUse hook: before a `git commit` runs in a Claude Code Bash call, hold it
# to the Rails quality gates — RuboCop and Brakeman — on the staged Ruby files.
# Blocks the commit (exit 2) with the tool output on stderr, which Claude reads
# and fixes before retrying.
#
# The hook ENFORCES; the /kit:commit command REMEDIATES. Nothing here tries to
# autofix: deciding whether a Brakeman finding is a real XSS or a false positive
# is judgment, and a shell hook has none. It only answers pass/fail.
#
# Tests are deliberately NOT run here. Choosing which specs cover a change is the
# same judgment call, and a full suite would blow the hook timeout.
#
# Register it in a project's .claude/settings.json rather than the global one, so
# it fires only for Rails repos. Non-Rails projects simply never enable it, and
# it no-ops anyway on Ruby files with no Gemfile above them carrying both tools.
# Kill switch: export SKIP_RAILS_GATES=1.
#
# A gate that cannot run exits 0 exactly as a gate that passed does, so where a
# Rails app was staged and nothing gated it, the person is told in one line.
# Everywhere else the hook stays silent: a line on every docs commit is a line
# nobody reads.

set -u

INPUT=$(cat)

# A systemMessage is what reaches the person; plain stdout on exit 0 only
# reaches the transcript view.
say_notice() {
  NOTICE="$NOTICE" python3 -c 'import json, os; print(json.dumps({"systemMessage": os.environ["NOTICE"]}))'
}

# Extract the Bash command, but only for `git commit` calls. Also filters out the
# hook's own remediation commits: without this, the "Fix rubocop offenses" commit
# Claude makes in response to a block would re-enter the gate and loop.
#
# A commit is found by reading the command as a shell would, not by pattern:
# Git's global options sit between `git` and `commit` (`git -C web commit`,
# `git -c k=v commit`), and a pattern either misses those or matches
# `git commit-tree` and `echo git commit`. Prints one line per commit in the
# command: the directory it runs in — the Bash call's, moved by any `cd` that
# runs before it in the same shell, and by each -C — then, split by
# \x1f (a tab would collapse empty fields in `read`), `all`
# where `-a` puts the tree's tracked edits into the commit, and any
# --git-dir and --work-tree it names.
TARGETS=$(INPUT="$INPUT" python3 - <<'PY'
import json, os, re, shlex, sys
d = json.loads(os.environ.get("INPUT") or "{}")
if d.get("tool_name") != "Bash":
    sys.exit(0)
cmd = (d.get("tool_input") or {}).get("command", "") or ""
base = d.get("cwd") or "."
# Most Bash calls are not commits; leave them before any parsing.
if not (re.search(r'\bgit\b', cmd) and re.search(r'\bcommit\b', cmd)):
    sys.exit(0)
# Remediation commits this hook provoked — let them through.
if re.search(r'Fix (rubocop offenses|brakeman security warnings)', cmd):
    sys.exit(0)

# Options that take their value as the next word: git's global ones, and
# commit's own. In a cluster, -m -F -C -c -t take the rest as their value, or
# the next word when they end it; -u and -S take an optional attached value.
GLOBAL_ARG = {"-C", "-c", "--git-dir", "--work-tree", "--namespace"}
COMMIT_ARG = {"-m", "-F", "-C", "-c", "-t", "--message", "--file",
              "--reuse-message", "--reedit-message", "--template", "--author",
              "--date", "--fixup", "--squash", "--trailer", "--cleanup"}
ASSIGNMENT = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*=')

def path(here, p):
    """A path word as the shell would hand it over, taken relative to here."""
    return os.path.join(here, os.path.expandvars(os.path.expanduser(p)))

def commits_all(args):
    """Whether commit's arguments include -a, alone or in a cluster like -am."""
    i = 0
    while i < len(args) and args[i] != "--":
        a = args[i]
        if a == "--all":
            return True
        if a in COMMIT_ARG:
            i += 2
            continue
        if a.startswith("-") and not a.startswith("--"):
            for k, ch in enumerate(a[1:], 2):
                if ch == "a":
                    return True
                if ch in "uS":
                    break
                if ch in "mFCct":
                    i += k == len(a)  # ends the cluster: the value is next
                    break
        i += 1
    return False

def commit_target(words, here):
    """The fields of a `git … commit`, or None if it is not one."""
    while words and ASSIGNMENT.match(words[0]):
        words = words[1:]
    if not words or os.path.basename(words[0]) != "git":
        return None
    git_dir = work_tree = ""
    i = 1
    while i < len(words) and words[i].startswith("-"):
        w, nxt = words[i], words[i + 1] if i + 1 < len(words) else ""
        if w == "-C":
            here = path(here, nxt)
        elif w.startswith("-C"):
            here = path(here, w[2:])
        elif w in ("--git-dir", "--work-tree"):
            git_dir, work_tree = (nxt, work_tree) if w == "--git-dir" else (git_dir, nxt)
        elif w.startswith(("--git-dir=", "--work-tree=")):
            k, v = w.split("=", 1)
            git_dir, work_tree = (v, work_tree) if k == "--git-dir" else (git_dir, v)
        i += 2 if w in GLOBAL_ARG else 1
    if i >= len(words) or words[i] != "commit":
        return None
    return [here, "all" if commits_all(words[i + 1:]) else "",
            # Absolute: the gate moves to the repository root before using them.
            os.path.abspath(path(here, git_dir)) if git_dir else "",
            os.path.abspath(path(here, work_tree)) if work_tree else ""]

try:
    lex = shlex.shlex(cmd, posix=True, punctuation_chars="();<>|&\n")
    lex.whitespace = " \t\r"  # an unquoted newline separates commands
    lex.whitespace_split = True
    tokens = list(lex)
except ValueError:
    # Unbalanced quotes: gate on the old pattern rather than not at all.
    if re.search(r'\bgit\s+commit\b', cmd):
        print(base + "\x1f\x1f\x1f")
    sys.exit(0)

words, skip, scopes = [], False, []
for t in tokens + [";"]:
    if skip:
        skip = False
    elif t and set(t) <= set("<>"):
        skip = True  # a redirection and its target are not arguments
    elif t and set(t) <= set("();|&\n"):
        found = commit_target(words, base)
        if found:
            print("\x1f".join(found))
        elif words[:1] == ["cd"]:
            args = words[1:2] == ["--"] and words[2:] or words[1:]
            # Only a cd the next command is sure to follow moves it: not one
            # that may have failed (||), nor one run in a pipe or background.
            if len(args) == 1 and set(t.strip("()")) <= set(";\n&") and "&" not in t.replace("&&", ""):
                base = path(base, args[0])
        for ch in t:  # a subshell's cd does not outlive it
            if ch == "(":
                scopes.append(base)
            elif ch == ")" and scopes:
                base = scopes.pop()
        words = []
    else:
        words.append(t)
PY
)

[ -n "$TARGETS" ] || exit 0

# Everything below gates one commit target, in a subshell so its exits end
# only that target's run. Its stdout is a notice, its stderr a block.
gate() {
IFS=$'\x1f' read -r DIR ALL GIT_DIR_OPT WORK_TREE_OPT <<EOF
$1
EOF
[ -z "$GIT_DIR_OPT" ] || export GIT_DIR="$GIT_DIR_OPT"
[ -z "$WORK_TREE_OPT" ] || export GIT_WORK_TREE="$WORK_TREE_OPT"
if ! cd "$DIR" 2>/dev/null; then
  NOTICE="Rails quality gates skipped: could not enter $DIR, where the commit would run." say_notice
  exit 0
fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
cd "$ROOT" || exit 0

# Staged Ruby files — the commit is about to capture exactly these.
RB_LIST=$(git diff --cached --name-only --diff-filter=ACM -- '*.rb' 2>/dev/null)
# `-a` commits the tree's tracked edits as well, so those are in it too.
if [ -n "$ALL" ]; then
  RB_LIST=$(printf '%s\n%s\n' "$RB_LIST" \
    "$(git diff --name-only --diff-filter=M -- '*.rb' 2>/dev/null)" | sed '/^$/d' | sort -u)
fi
[ -n "$RB_LIST" ] || exit 0

# --- Which app gates each file -------------------------------------------------
# The nearest directory above a file whose Gemfile carries both tools, the same
# way Bundler finds an app by walking up to its Gemfile. Nearest *gateable*, not
# nearest: an engine's own `gemspec` Gemfile inside a root app would otherwise
# take the engine's files out of the gate the root has always held them to.
carries_gates() {
  [ -f "$1/Gemfile" ] && grep -q 'rubocop' "$1/Gemfile" && grep -q 'brakeman' "$1/Gemfile"
}
names_rails() {
  [ -f "$1/Gemfile" ] && grep -Eq "^[[:space:]]*gem[[:space:]]*\\(?[[:space:]]*['\"](rails|railties)['\"]" "$1/Gemfile"
}

parent() { # dir -> its parent, without a dirname fork per level
  case "$1" in */*) printf '%s' "${1%/*}" ;; *) printf '.' ;; esac
}

# GATED: one "app-dir <TAB> file" row per file under a gateable Gemfile.
# UNGATED: the Rails apps a staged file sits in that nothing could gate. Ruby in
# neither is not this hook's business.
# Strings, not `mapfile` or an associative array: macOS ships bash 3.2.
GATED=""
UNGATED=""
while IFS= read -r f; do
  [ -n "$f" ] || continue
  dir=$(parent "$f")
  rails=""
  while :; do
    if carries_gates "$dir"; then
      GATED+="$dir	$f
"
      rails=""
      break
    fi
    [ -z "$rails" ] && names_rails "$dir" && rails="$dir"
    [ "$dir" = "." ] && break
    dir=$(parent "$dir")
  done
  [ -n "$rails" ] && UNGATED+="$rails
"
done <<EOF
$RB_LIST
EOF

[ -n "$GATED$UNGATED" ] || exit 0


if [ -n "${SKIP_RAILS_GATES:-}" ]; then
  NOTICE="Rails quality gates skipped: SKIP_RAILS_GATES is set, so RuboCop and Brakeman did not run on this commit."
  say_notice
  exit 0
fi

NOTICE=""
if [ -n "$UNGATED" ]; then
  NAMES=$(printf '%s' "$UNGATED" | sort -u \
    | sed 's|^\.$|the app at the repository root|' | paste -sd, - | sed 's/,/, /g')
  NOTICE="Rails quality gates skipped for $NAMES: no Gemfile at or above it carries both rubocop and brakeman."
fi

FAILURES=""

# Tool output goes straight into Claude's context on a block. RuboCop in
# particular prepends a long "new cops are available" banner on any repo whose
# .rubocop.yml is behind the gem. Keep the tail — the offenses are at the end.
trim() {
  local text="$1" limit=60 total
  total=$(printf '%s\n' "$text" | wc -l | tr -d ' ')
  if [ "$total" -gt "$limit" ]; then
    printf '[…%s earlier lines trimmed by the hook…]\n%s' \
      "$((total - limit))" "$(printf '%s\n' "$text" | tail -n "$limit")"
  else
    printf '%s' "$text"
  fi
}

# --- Each app, from its own directory -----------------------------------------
# A nested app's bundle, .rubocop.yml and Brakeman config all live in its own
# directory, so the tools run there on paths relative to it. At the root that is
# the command this hook has always run, and its block message reads as it did.
while IFS= read -r app; do
  [ -n "$app" ] || continue
  where=""
  [ "$app" = "." ] || where=" in $app"

  # Never empty: every app listed here owns at least one row, which is what
  # keeps "${RB_FILES[@]}" clear of bash 3.2's `set -u` trap below.
  RB_FILES=()
  while IFS='	' read -r dir f; do
    [ "$dir" = "$app" ] && RB_FILES+=("${f#"$app"/}")
  done <<EOF
$GATED
EOF

  # The list above is the commit's, but both tools read files from disk. Where
  # what they would read has unstaged edits, they would judge content the
  # commit does not contain — so refuse, and touch neither index nor tree.
  # Brakeman reads the whole app — templates and config as well as Ruby — so
  # when it runs any tracked edit in the app counts; untracked files are in no
  # commit, and counting them would block every commit made beside a scratch
  # file. A `-a` commit takes the tracked edits with it, so there is nothing
  # to refuse.
  BRAKEMAN=""
  printf '%s\n' "${RB_FILES[@]}" | grep -q '^app/' && BRAKEMAN=1
  if [ -z "$ALL" ]; then
    if [ -n "$BRAKEMAN" ]; then scope=(.); else scope=("${RB_FILES[@]}"); fi
    UNSTAGED=$(cd "$app" && git diff --name-only -- "${scope[@]}" 2>/dev/null)
    if [ -n "$UNSTAGED" ]; then
      FAILURES+="Unstaged edits to files the gates would read${where}:

$(printf '%s\n' "$UNSTAGED" | sed 's/^/  /')

RuboCop and Brakeman read the working tree, so they would judge content this
commit does not contain. Stage those edits with \`git add\`, or set them aside
with \`git stash push --keep-index\`, then retry the commit.

"
      continue
    fi
  fi

  # --- RuboCop, scoped to what's being committed ------------------------------
  if ! RUBOCOP_OUT=$(cd "$app" && bundle exec rubocop --force-exclusion "${RB_FILES[@]}" 2>&1); then
    FAILURES+="RuboCop failed on the staged Ruby files${where}:

$(trim "$RUBOCOP_OUT")

Run \`bundle exec rubocop -A\` on those files${where:+ from $app} for the autocorrectable offenses,
then decide the rest by hand — do not blanket-disable cops to get past this gate.

"
  fi

  # --- Brakeman, whole app (it has no meaningful per-file mode) ---------------
  # Only worth running when the staged set touches this app's code.
  if [ -n "$BRAKEMAN" ]; then
    if ! BRAKEMAN_OUT=$(cd "$app" && bundle exec brakeman -q --no-pager --exit-on-warn 2>&1); then
      FAILURES+="Brakeman reported security warnings${where}:

$(trim "$BRAKEMAN_OUT")

Triage each one — fix the real findings; for a false positive, say why in the
commit body rather than silently ignoring it.

"
    fi
  fi
done <<EOF
$(printf '%s' "$GATED" | cut -f1 | sort -u)
EOF

if [ -z "$FAILURES" ]; then
  [ -z "$NOTICE" ] || say_notice
  exit 0
fi

# Exit 2 blocks the tool call and feeds stderr back to Claude; a systemMessage
# printed alongside would be dropped, so a skip line rides on stderr instead.
printf '%s' "Commit blocked by the rails-quality-gates hook.

${FAILURES}${NOTICE:+$NOTICE

}Fix the above and retry the commit. If this gate is wrong for this
change, the user can re-run with SKIP_RAILS_GATES=1 — ask before doing that
rather than deciding it yourself.
" >&2
exit 2
}

# Every commit in the command is gated; one block blocks the call. Notices from
# the others are carried along, each once.
BLOCKS="" NOTICES="" TMP=$(mktemp -d) || exit 0
while IFS= read -r target; do
  [ -n "$target" ] || continue
  ( gate "$target" ) >"$TMP/out" 2>"$TMP/err"
  [ $? -eq 2 ] && BLOCKS+="$(cat "$TMP/err")
"
  NOTICES+="$(python3 -c 'import json,sys
for l in sys.stdin:
    l = l.strip()
    if l: print(json.loads(l).get("systemMessage", ""))' <"$TMP/out")
"
done <<EOF
$TARGETS
EOF
rm -rf "$TMP"
NOTICE=$(printf '%s' "$NOTICES" | sed '/^$/d' | awk '!seen[$0]++')
if [ -n "$BLOCKS" ]; then
  printf '%s' "$BLOCKS" >&2
  exit 2
fi
[ -z "$NOTICE" ] || say_notice
exit 0
