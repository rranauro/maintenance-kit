#!/usr/bin/env bash
set -uo pipefail

# What the commit gate owns, asserted against throwaway repositories with a
# stub `bundle` on PATH.
#
# The hook's failure mode is silence: a gate that never finds the app exits 0
# exactly as a gate that passed does, so nothing downstream can tell the two
# apart. These cases pin which directory each tool runs in, and the one line a
# person sees when the gate could not run.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$ROOT/plugins/maintenance/hooks/rails-quality-gates.sh"

passed=0
failed=0
current=""

# --- assertions ---------------------------------------------------------

ok()  { echo "  ok   $current — $1"; passed=$((passed + 1)); }
bad() { echo "  FAIL $current — $1" >&2; failed=$((failed + 1)); }

assert_has() { # haystack needle label
  case "$1" in
    *"$2"*) ok "$3" ;;
    *)      bad "$3"; printf '       expected to find: %s\n' "$2" >&2
            printf '       in:\n%s\n' "$1" | sed 's/^/         /' >&2 ;;
  esac
}

assert_lacks() { # haystack needle label
  case "$1" in
    *"$2"*) bad "$3"; printf '       expected NOT to find: %s\n' "$2" >&2
            printf '       in:\n%s\n' "$1" | sed 's/^/         /' >&2 ;;
    *)      ok "$3" ;;
  esac
}

assert_eq() { # actual expected label
  if [ "$1" = "$2" ]; then ok "$3"
  else bad "$3"; printf '       expected: %s\n       actual:   %s\n' "$2" "$1" >&2; fi
}

# --- sandbox ------------------------------------------------------------

new_sandbox() {
  current="$1"
  echo "==> $current"
  # -P: the hook cds to git's toplevel, which is /private/var/... on macOS
  # while mktemp hands back /var/..., and the stub logs the directory it ran in.
  SANDBOX="$(cd "$(mktemp -d)" && pwd -P)"
  REPO="$SANDBOX/repo"
  LOG="$SANDBOX/bundle.log"
  : > "$LOG"

  mkdir -p "$SANDBOX/bin"
  # Records where each tool ran and on what, and fails the tool named in
  # STUB_FAIL so a case can provoke a block.
  cat > "$SANDBOX/bin/bundle" <<'SH'
#!/usr/bin/env bash
tool="$2"
echo "$tool @ $PWD : ${*:3}" >> "$STUB_LOG"
case " ${STUB_FAIL:-} " in
  *" $tool "*) echo "$tool offense in $PWD"; exit 1 ;;
esac
exit 0
SH
  chmod +x "$SANDBOX/bin/bundle"

  git init -q "$REPO"
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "Test"
  echo hello > "$REPO/README.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm initial
}

end_sandbox() {
  [ -n "${SANDBOX:-}" ] && rm -rf "$SANDBOX"
}

gated_gemfile() { # dir
  mkdir -p "$REPO/$1"
  printf "source 'https://rubygems.org'\ngem 'rails'\ngem 'rubocop'\ngem 'brakeman'\n" > "$REPO/$1/Gemfile"
}

stage() { # path...
  local f
  for f in "$@"; do
    mkdir -p "$(dirname "$REPO/$f")"
    echo "# frozen_string_literal: true" > "$REPO/$f"
    git -C "$REPO" add "$f"
  done
}

# Runs the hook as Claude Code would on a Bash call. Sets STATUS, OUT, ERR.
hook() { # command
  hook_from "$REPO" "$1"
}

# The same, from a directory other than the repository the command names.
# A third argument is the `cwd` Claude Code reports for the Bash call.
hook_from() { # dir command [cwd]
  local input
  input="$(python3 -c 'import json,sys
d = {"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}
if len(sys.argv) > 2: d["cwd"] = sys.argv[2]
print(json.dumps(d))' "$2" ${3+"$3"})"
  OUT="$(cd "$1" && printf '%s' "$input" \
    | PATH="$SANDBOX/bin:$PATH" STUB_LOG="$LOG" bash "$HOOK" 2>"$SANDBOX/err")"
  STATUS=$?
  ERR="$(cat "$SANDBOX/err")"
}

# The `systemMessage` the hook printed, or empty.
notice() {
  printf '%s' "$OUT" | python3 -c 'import json,sys
s = sys.stdin.read().strip()
print(json.loads(s).get("systemMessage", "") if s else "")'
}

# ========================================================================
# AC · A commit staging Ruby in a nested Rails app gets the same RuboCop and
#      Brakeman checks a root-level app gets.
# ========================================================================

new_sandbox "a nested app is gated from its own directory"
gated_gemfile apps/web
stage apps/web/app/models/user.rb
hook "git commit -m 'Add user'"
assert_eq "$STATUS" 0 "a clean commit passes"
assert_has "$(cat "$LOG")" "rubocop @ $REPO/apps/web : --force-exclusion app/models/user.rb" \
  "RuboCop runs inside the app, on paths relative to it"
assert_has "$(cat "$LOG")" "brakeman @ $REPO/apps/web" \
  "Brakeman runs inside the app when its app/ is touched"
end_sandbox

new_sandbox "a nested app's offenses block the commit and name the app"
gated_gemfile apps/web
stage apps/web/app/models/user.rb
STUB_FAIL="rubocop brakeman" hook "git commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$ERR" "rubocop offense in $REPO/apps/web" "the RuboCop output reaches Claude"
assert_has "$ERR" "brakeman offense in $REPO/apps/web" "the Brakeman output reaches Claude"
assert_has "$ERR" "apps/web" "the block names which app failed"
end_sandbox

new_sandbox "two nested apps are each gated in their own directory"
gated_gemfile apps/web
gated_gemfile apps/admin
stage apps/web/lib/a.rb apps/admin/app/b.rb
hook "git commit -m 'Both'"
assert_has "$(cat "$LOG")" "rubocop @ $REPO/apps/web : --force-exclusion lib/a.rb" "the web app's file is linted from web"
assert_has "$(cat "$LOG")" "rubocop @ $REPO/apps/admin : --force-exclusion app/b.rb" "the admin app's file is linted from admin"
assert_has "$(cat "$LOG")" "brakeman @ $REPO/apps/admin" "Brakeman runs for the app whose app/ is touched"
assert_lacks "$(cat "$LOG")" "brakeman @ $REPO/apps/web" "and not for the one whose app/ is not"
end_sandbox

# ========================================================================
# AC · A commit to a single-app repository is gated exactly as it is today.
# ========================================================================

new_sandbox "a root app is gated from the root, as before"
gated_gemfile .
stage app/models/user.rb lib/tasks/x.rb
hook "git commit -m 'Root'"
assert_eq "$STATUS" 0 "a clean commit passes"
assert_has "$(cat "$LOG")" "rubocop @ $REPO : --force-exclusion app/models/user.rb lib/tasks/x.rb" \
  "RuboCop runs at the root on the staged paths"
assert_has "$(cat "$LOG")" "brakeman @ $REPO" "Brakeman runs when app/ is touched"
assert_eq "$OUT" "" "and nothing new is printed"
end_sandbox

new_sandbox "a root app's block message reads as it did"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git commit -m 'Root'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$ERR" "RuboCop failed on the staged Ruby files:" "the heading is unchanged"
end_sandbox

new_sandbox "an engine's own Gemfile does not take its files out of the root gate"
gated_gemfile .
mkdir -p "$REPO/engines/billing"
printf "source 'https://rubygems.org'\ngemspec\n" > "$REPO/engines/billing/Gemfile"
stage engines/billing/lib/billing.rb
hook "git commit -m 'Engine'"
assert_has "$(cat "$LOG")" "rubocop @ $REPO : --force-exclusion engines/billing/lib/billing.rb" \
  "the root still lints the engine's file"
assert_lacks "$(cat "$LOG")" "brakeman" "and Brakeman stays keyed to the root's app/"
end_sandbox

new_sandbox "the hook's own remediation commit is let through"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git commit -m 'Fix rubocop offenses'"
assert_eq "$STATUS" 0 "it is not gated"
assert_eq "$(cat "$LOG")" "" "and runs nothing"
end_sandbox

# ========================================================================
# AC · Where there is a Rails app the hook could not gate, or the gates are
#      switched off, the person sees one line. Otherwise nothing new.
# ========================================================================

new_sandbox "a Rails app without the tools gets one line"
mkdir -p "$REPO/apps/web"
printf "source 'https://rubygems.org'\ngem \"rails\"\n" > "$REPO/apps/web/Gemfile"
stage apps/web/app/models/user.rb
hook "git commit -m 'Ungated'"
assert_eq "$STATUS" 0 "the commit goes through"
assert_has "$(notice)" "apps/web" "the line names the app"
assert_has "$(notice)" "rubocop and brakeman" "and says why it could not be gated"
assert_eq "$(notice | wc -l | tr -d ' ')" "1" "it is one line"
assert_eq "$(cat "$LOG")" "" "nothing ran"
end_sandbox

new_sandbox "a parenthesized rails declaration counts as a Rails app"
mkdir -p "$REPO/apps/web"
printf "gem('rails', '~> 7.1')\n" > "$REPO/apps/web/Gemfile"
stage apps/web/app/models/user.rb
hook "git commit -m 'Ungated'"
assert_has "$(notice)" "apps/web" "the skip line still names the app"
end_sandbox

new_sandbox "the kill switch says it is on"
gated_gemfile apps/web
stage apps/web/app/models/user.rb
SKIP_RAILS_GATES=1 hook "git commit -m 'Skip'"
assert_eq "$STATUS" 0 "the commit goes through"
assert_has "$(notice)" "SKIP_RAILS_GATES" "the line names the switch"
assert_eq "$(cat "$LOG")" "" "nothing ran"
end_sandbox

new_sandbox "the kill switch is silent where there was nothing to gate"
gated_gemfile .
echo docs > "$REPO/NOTES.md"; git -C "$REPO" add NOTES.md
SKIP_RAILS_GATES=1 hook "git commit -m 'Docs'"
assert_eq "$OUT" "" "a commit with no Ruby staged prints nothing"
end_sandbox

new_sandbox "a commit with no Ruby staged prints nothing"
gated_gemfile .
echo docs > "$REPO/NOTES.md"; git -C "$REPO" add NOTES.md
hook "git commit -m 'Docs'"
assert_eq "$STATUS" 0 "it passes"
assert_eq "$OUT$ERR" "" "and prints nothing"
end_sandbox

new_sandbox "Ruby outside any Rails app prints nothing"
mkdir -p "$REPO/tools"
printf "source 'https://rubygems.org'\ngem 'rubocop-rails'\n" > "$REPO/tools/Gemfile"
stage tools/script.rb scripts/loose.rb
hook "git commit -m 'Scripts'"
assert_eq "$STATUS" 0 "it passes"
assert_eq "$OUT$ERR" "" "and prints nothing"
end_sandbox

new_sandbox "a gated app blocked alongside an ungated one carries both"
gated_gemfile apps/web
mkdir -p "$REPO/apps/admin"
printf "gem 'rails'\n" > "$REPO/apps/admin/Gemfile"
stage apps/web/lib/a.rb apps/admin/app/b.rb
STUB_FAIL="rubocop" hook "git commit -m 'Mixed'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$ERR" "apps/admin" "the skip line rides along on the block"
end_sandbox

new_sandbox "a command that is not a commit is ignored"
gated_gemfile .
stage app/models/user.rb
SKIP_RAILS_GATES=1 hook "git status"
assert_eq "$STATUS$OUT$ERR" "0" "nothing happens"
end_sandbox

# ========================================================================
# AC · A `git commit` preceded by Git's global options is gated, against the
#      repository the command actually targets.
# ========================================================================

new_sandbox "git -C <repo> commit is gated in that repository"
gated_gemfile apps/web
stage apps/web/app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "git -C repo commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$(cat "$LOG")" "rubocop @ $REPO/apps/web : --force-exclusion app/models/user.rb" \
  "RuboCop runs in the app of the repository -C names"
end_sandbox

new_sandbox "stacked -C options resolve as git resolves them"
gated_gemfile .
stage app/models/user.rb
hook_from "$SANDBOX" "git -C . -C repo commit -m 'Add user'"
assert_has "$(cat "$LOG")" "rubocop @ $REPO : --force-exclusion app/models/user.rb" \
  "the second -C is taken relative to the first"
end_sandbox

new_sandbox "git -c key=value commit is gated"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git -c user.name=Test --no-pager commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
end_sandbox

new_sandbox "a commit after other commands is gated"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git status && git -c core.hooksPath=/dev/null commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
end_sandbox

new_sandbox "the Bash call's cwd is where the commit runs"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "git commit -m 'Add user'" "$REPO"
assert_eq "$STATUS" 2 "the repository is the one the Bash call stands in"
end_sandbox

new_sandbox "a cd before the commit moves where it runs"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "cd repo && git commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is gated in the directory cd named"
end_sandbox

new_sandbox "a directory named commit is a -C argument, not the subcommand"
mkdir -p "$SANDBOX/commit"
git init -q "$SANDBOX/commit"
gated_gemfile .
stage app/models/user.rb
hook_from "$SANDBOX" "git -C commit status"
assert_eq "$STATUS$(cat "$LOG")" "0" "git -C commit status is not a commit"
end_sandbox

new_sandbox "words that only look like a commit are not one"
gated_gemfile .
stage app/models/user.rb
for cmd in "git commit-tree HEAD^{tree}" "git log --grep commit" "echo git commit" "git -C . status"; do
  STUB_FAIL="rubocop" hook "$cmd"
  assert_eq "$STATUS" 0 "'$cmd' is not gated"
done
assert_eq "$(cat "$LOG")" "" "and nothing ran"
end_sandbox

new_sandbox "a command the hook cannot parse is still gated"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git commit -m \"unbalanced"
assert_eq "$STATUS" 2 "an unparseable commit falls back to being gated"
end_sandbox

new_sandbox "an attached -C is followed"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "git -Crepo commit -m 'Add user'"
assert_eq "$STATUS" 2 "git -Crepo commit is gated in repo"
end_sandbox

new_sandbox "--git-dir and --work-tree choose the repository"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "git --git-dir=repo/.git --work-tree repo commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is gated in the repository they name"
end_sandbox

new_sandbox "a commit on a later line is gated"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git status
git commit -m 'Add user'"
assert_eq "$STATUS" 2 "a newline separates commands"
end_sandbox

new_sandbox "a newline inside a quoted message is not a separator"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "git commit -m 'Add user

git status'"
assert_eq "$STATUS" 2 "the commit is still found"
end_sandbox

new_sandbox "~ and variables in a path are expanded"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" HOME="$SANDBOX" hook_from / "git -C ~/repo commit -m 'Add user'"
assert_eq "$STATUS" 2 "~ resolves to HOME"
STUB_FAIL="rubocop" REPO_DIR="$REPO" hook_from / 'cd "$REPO_DIR" && git commit -m x'
assert_eq "$STATUS" 2 "a variable resolves from the environment"
end_sandbox

new_sandbox "every commit in the command is gated"
gated_gemfile .
mkdir -p "$SANDBOX/docs"; git init -q "$SANDBOX/docs"
stage app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "git -C docs commit -m d && git -C repo commit -m r"
assert_eq "$STATUS" 2 "the second commit's offense blocks the call"
end_sandbox

new_sandbox "a cd that may not have run does not move the commit"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook "cd /nonexistent || git commit -m 'Add user'"
assert_eq "$STATUS" 2 "after ||, the commit runs where the call stands"
STUB_FAIL="rubocop" hook "(cd /tmp; true); git commit -m 'Add user'"
assert_eq "$STATUS" 2 "a subshell's cd does not outlive it"
end_sandbox

new_sandbox "cd -- dir is a cd"
gated_gemfile .
stage app/models/user.rb
STUB_FAIL="rubocop" hook_from "$SANDBOX" "cd -- repo && git commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is gated in repo"
end_sandbox

new_sandbox "a directory that cannot be entered is said, not silently passed"
gated_gemfile .
stage app/models/user.rb
hook "git -C /nonexistent commit -m x"
assert_eq "$STATUS" 0 "git itself will fail there, so the call is not blocked"
assert_has "$(notice)" "/nonexistent" "but the person is told the gate did not run"
end_sandbox

# ========================================================================
# AC · The gates judge what the commit contains, or refuse when staged and
#      working-tree Ruby differ — without discarding unstaged changes.
# ========================================================================

new_sandbox "a partially staged Ruby file is refused, not judged"
gated_gemfile .
stage lib/user.rb
echo "# unstaged edit" >> "$REPO/lib/user.rb"
hook "git commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$ERR" "lib/user.rb" "the block names the file"
assert_has "$ERR" "Unstaged edits" "and says why"
assert_eq "$(cat "$LOG")" "" "no tool judged the working tree"
assert_has "$(git -C "$REPO" diff)" "# unstaged edit" "the unstaged edit is kept"
end_sandbox

new_sandbox "an unstaged edit elsewhere in the app is refused when Brakeman runs"
gated_gemfile .
stage app/models/user.rb app/models/account.rb
git -C "$REPO" commit -qm "accounts" --only app/models/account.rb
echo "# unstaged edit" >> "$REPO/app/models/account.rb"
hook "git commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$ERR" "app/models/account.rb" "the block names the unstaged file"
assert_lacks "$(cat "$LOG")" "brakeman" "Brakeman did not judge the working tree"
end_sandbox

new_sandbox "an unstaged template edit is refused when Brakeman runs"
gated_gemfile .
stage app/models/user.rb
mkdir -p "$REPO/app/views"; echo "<p>hi</p>" > "$REPO/app/views/show.html.erb"
git -C "$REPO" add app/views/show.html.erb; git -C "$REPO" commit -qm view --only app/views/show.html.erb
echo "<%= raw params[:x] %>" >> "$REPO/app/views/show.html.erb"
hook "git commit -m 'Add user'"
assert_eq "$STATUS" 2 "the commit is blocked"
assert_has "$ERR" "app/views/show.html.erb" "the block names the template"
end_sandbox

new_sandbox "git commit -a takes the tracked edits, so it is gated, not refused"
gated_gemfile .
stage lib/user.rb
git -C "$REPO" commit -qm user
echo "# edited" >> "$REPO/lib/user.rb"
hook "git commit -am 'Edit user'"
assert_eq "$STATUS" 0 "it is not refused"
assert_has "$(cat "$LOG")" "rubocop @ $REPO : --force-exclusion lib/user.rb" \
  "the edited file is linted, though nothing was staged"
end_sandbox

new_sandbox "git commit -m with a message containing a is not -a"
gated_gemfile .
stage lib/user.rb lib/other.rb
git -C "$REPO" commit -qm other --only lib/other.rb
echo "# unstaged" >> "$REPO/lib/user.rb"
hook "git commit -m all"
assert_eq "$STATUS" 2 "the partially staged file is still refused"
end_sandbox

new_sandbox "values that only look like -a are not -a"
gated_gemfile .
stage lib/user.rb lib/other.rb
git -C "$REPO" commit -qm other --only lib/other.rb
echo "# unstaged" >> "$REPO/lib/user.rb"
for cmd in "git commit -uall -m x" "git commit -qm '-a'" "git commit -S -m x"; do
  hook "$cmd"
  assert_eq "$STATUS" 2 "'$cmd' still refuses the partly staged file"
done
end_sandbox

new_sandbox "an unstaged edit outside what is gated does not block"
gated_gemfile .
stage lib/user.rb lib/other.rb
git -C "$REPO" commit -qm "other" --only lib/other.rb
echo "# unstaged edit" >> "$REPO/lib/other.rb"
echo "puts 1" > "$REPO/app_scratch.rb"
hook "git commit -m 'Add user'"
assert_eq "$STATUS" 0 "RuboCop alone, on a fully staged file, passes"
assert_has "$(cat "$LOG")" "rubocop @ $REPO : --force-exclusion lib/user.rb" "and it ran"
end_sandbox

# --- summary ------------------------------------------------------------

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
