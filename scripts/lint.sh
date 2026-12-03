#!/usr/bin/env bash
set -euo pipefail

# Shape checks a drive-by PR can fail without anyone noticing by reading the
# diff — most fail at load time in the harness, or silently at update time,
# rather than at review. Each section says which trap it guards. Shape only, and
# it stays under a second so it is worth running before every push. Behaviour is
# asserted in tests/, which CI runs as its own step.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PLUGIN=plugins/maintenance

failed=0
this_failed=0
fail() {
  echo "  FAIL: $*" >&2
  failed=1
  this_failed=1
}
begin() {
  echo "==> $1"
  this_failed=0
}
ok() {
  [ "$this_failed" -eq 1 ] || echo "  ok   $1"
}

# Worktrees under .claude/ hold whole copies of the repo, and plans/ is local
# state; neither is this repo's content.
repo_files() {
  find . \( -path ./.git -o -path ./.claude -o -path ./plans \) -prune -o -name "$1" -print | sort
}

frontmatter_value() {
  awk -v k="$2" 'NR>1 && /^---$/{exit} $0 ~ "^"k":" {sub("^"k":[[:space:]]*",""); print; exit}' "$1"
}

# Frontmatter that does not open on line 1 is read as body text. Unclosed, the
# whole body is frontmatter, and a key written anywhere in it would satisfy
# every check that reads one.
check_fences() {
  [ "$(head -1 "$1")" = "---" ] || { fail "$1 does not open with ---"; return 1; }
  awk 'NR>1 && /^---$/{f=1; exit} END{exit !f}' "$1" ||
    { fail "$1 never closes its frontmatter with ---"; return 1; }
}

# A piece copied into another project travels without the repo-root LICENSE, so
# it names its terms, holder and source itself.
LICENSE_LINE='MIT — Copyright (c) 2026 Ron Ranauro, https://github.com/rranauro/maintenance-kit'

# A skill and a subagent fail the same way, at load and with nothing said: a
# file with no name or description is dropped. A name that differs from where
# the file lives answers to something other than what its path advertises. A
# command takes its name from its file, so it is given no expected name.
check_piece() {
  local md="$1" expected="${2:-}" name
  this_failed=0
  check_fences "$md" || return 0
  if [ -n "$expected" ]; then
    name="$(frontmatter_value "$md" name)"
    [ -n "$name" ] || fail "$md has no name in its frontmatter"
    [ -n "$(frontmatter_value "$md" description)" ] || fail "$md has no description in its frontmatter"
    [ -z "$name" ] || [ "$name" = "$expected" ] || fail "$md declares name '$name' but lives at '$expected'"
  fi
  [ "$(frontmatter_value "$md" license)" = "$LICENSE_LINE" ] ||
    fail "$md does not carry this repo's license: line — '$LICENSE_LINE'"
  ok "$md"
}

begin "shell syntax"
while IFS= read -r f; do
  if out="$(bash -n "$f" 2>&1)"; then
    echo "  ok   $f"
  else
    fail "$f does not parse"
    echo "$out" >&2
  fi
done < <(repo_files '*.sh')

begin "json manifests"
while IFS= read -r f; do
  # python3 over jq: it ships on macOS and every GitHub runner, jq does not.
  if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null; then
    echo "  ok   $f"
  else
    fail "$f is not valid JSON"
  fi
done < <(repo_files '*.json')

begin "plugin versioning"
# A version anywhere pins installs to it until someone raises it; with none, an
# install tracks the commit.
if msg="$(PLUGIN="$PLUGIN" python3 - <<'PY'
import json, os, sys
paths = (os.environ["PLUGIN"] + "/.claude-plugin/plugin.json", ".claude-plugin/marketplace.json")
try:
    plugin, market = (json.load(open(p)) for p in paths)
except (OSError, ValueError):
    sys.exit("a manifest is missing or is not JSON: " + ", ".join(paths))
entries = [p for p in market.get("plugins", []) if p.get("name") == plugin.get("name")]
if not entries:
    sys.exit(".claude-plugin/marketplace.json lists no plugin named as plugin.json is")
if "version" in plugin or any("version" in p for p in entries):
    sys.exit("the plugin declares a version in plugin.json or marketplace.json; the commit is its version")
PY
)" 2>&1; then
  ok "plugin declares no version"
else
  fail "$msg"
fi

# Every piece of the plugin, by the name it is invoked under. The namespace
# check reads this; the frontmatter checks fill it.
own=()

begin "skill frontmatter"
for skill in "$PLUGIN"/skills/*/; do
  [ -d "$skill" ] || continue
  skill="${skill%/}"
  own+=("${skill##*/}")
  if [ -f "$skill/SKILL.md" ]; then
    check_piece "$skill/SKILL.md" "${skill##*/}"
  else
    fail "$skill has no SKILL.md"
  fi
done

begin "agent frontmatter"
for md in "$PLUGIN"/agents/*.md; do
  [ -f "$md" ] || continue
  own+=("$(basename "$md" .md)")
  check_piece "$md" "$(basename "$md" .md)"
done

begin "command frontmatter"
for md in "$PLUGIN"/commands/*.md; do
  [ -f "$md" ] || continue
  own+=("$(basename "$md" .md)")
  check_piece "$md"
done

for js in "$PLUGIN"/workflows/*.js; do
  [ -f "$js" ] && own+=("$(basename "$js" .js)")
done

begin "plugin script paths"
# A prompt file runs in whatever project installed the plugin, where a
# repo-relative path to a plugin script names nothing — and it still works from
# this checkout, so nothing here would ever notice.
while IFS= read -r hit; do
  path="${hit#*:*:}"
  name="${path##*/}"
  [ -f "$PLUGIN/scripts/$name" ] || continue
  case "$path" in
    '${CLAUDE_PLUGIN_ROOT}/scripts/'*) ;;
    *) fail "${hit%:"$path"} runs $path by a repo-relative path — name it \${CLAUDE_PLUGIN_ROOT}/scripts/$name" ;;
  esac
done < <(grep -rnoE --include='*.md' --include='*.js' '[^[:space:]`(]*scripts/[A-Za-z0-9_-]+\.sh' "$PLUGIN")
ok "prompt files name plugin scripts from \${CLAUDE_PLUGIN_ROOT}"

begin "plugin pieces in their namespace"
# This plugin may name the kit's pieces, but one of its own spelled kit:
# resolves to the kit's copy while both exist and to nothing once the kit drops
# it, and a maintenance: name with no piece behind it resolves to nothing now.
# Both read correctly, so only a check notices.
while IFS=: read -r file line ref; do
  piece="${ref#*:}"
  is_own=0
  for p in ${own[@]+"${own[@]}"}; do [ "$p" = "$piece" ] && is_own=1; done
  case "$ref" in
    kit:*) [ "$is_own" -eq 0 ] || fail "$file:$line names $ref, a piece of this plugin — spell it maintenance:$piece" ;;
    *) [ "$is_own" -eq 1 ] || fail "$file:$line names $ref, which is no piece of this plugin" ;;
  esac
done < <(repo_files '*' | sed 's#^\./##' | grep -vxE 'scripts/lint\.sh' |
  while IFS= read -r f; do [ -f "$f" ] && echo "$f"; done |
  xargs grep -noE '(^|[^A-Za-z0-9_-])(kit|maintenance):[a-z][a-z0-9-]*[a-z0-9]' 2>/dev/null |
  sed -E 's/:[^:]*(kit|maintenance):/:\1:/')
ok "every plugin piece is named maintenance:, and every maintenance: name is a piece"

echo
if [ "$failed" -eq 0 ]; then
  echo "all checks passed"
else
  echo "checks failed" >&2
fi
exit "$failed"
