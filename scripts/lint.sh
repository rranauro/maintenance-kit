#!/usr/bin/env bash
set -euo pipefail

# Everything here is a check that a drive-by PR can fail without anyone noticing
# by reading the diff: a shell script that no longer parses, a manifest that is
# no longer JSON, a skill or subagent whose frontmatter stops matching its file
# — all of which fail at load time in the harness rather than at review time — a
# plugin version that would stop installs from updating at all, a piece that
# would leave the plugin without saying who wrote it, a kit script named by a
# path only this checkout has, and a piece of this plugin named in the kit's
# namespace, which resolves to the kit's copy or to nothing.
#
# Shape only, and it stays under a second so it is worth running before every
# push. Behaviour is asserted in tests/, which CI runs as its own step.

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

# A skill and a subagent fail the same way, at load and with nothing said: a
# file with no name or description is dropped. A name that differs from where
# the file lives answers to something other than what its path advertises.
check_frontmatter() {
  local md="$1" expected="$2" name desc
  check_fences "$md" || return 1

  name="$(frontmatter_value "$md" name)"
  desc="$(frontmatter_value "$md" description)"

  [ -n "$name" ] || fail "$md has no name in its frontmatter"
  [ -n "$desc" ] || fail "$md has no description in its frontmatter"
  if [ -n "$name" ] && [ "$name" != "$expected" ]; then
    fail "$md declares name '$name' but lives at '$expected'"
  fi
}

# A piece copied into another project travels without the repo-root LICENSE, so
# it names its terms, holder and source itself.
LICENSE_LINE='MIT — Copyright (c) 2026 Ron Ranauro, https://github.com/rranauro/maintenance-kit'

check_license() {
  [ "$(frontmatter_value "$1" license)" = "$LICENSE_LINE" ] ||
    fail "$1 does not carry this repo's license: line — '$LICENSE_LINE'"
}

echo "==> shell syntax"
while IFS= read -r f; do
  if bash -n "$f" 2>/dev/null; then
    echo "  ok   $f"
  else
    fail "$f does not parse"
    bash -n "$f" || true
  fi
done < <(find . -path ./.git -prune -o -path ./.claude -prune -o -name '*.sh' -print | sort)

echo "==> json manifests"
while IFS= read -r f; do
  # python3 over jq: it ships on macOS and every GitHub runner, jq does not.
  if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null; then
    echo "  ok   $f"
  else
    fail "$f is not valid JSON"
  fi
done < <(find . -path ./.git -prune -o -path ./.claude -prune -o -name '*.json' -print | sort)

echo "==> plugin versioning"
# A version anywhere pins installs to it until someone raises it; with none, an
# install tracks the commit.
rc=0
PLUGIN="$PLUGIN" python3 - <<'PY' || rc=$?
import json, os, sys
try:
    plugin = json.load(open(os.environ["PLUGIN"] + "/.claude-plugin/plugin.json"))
    market = json.load(open(".claude-plugin/marketplace.json"))
except (OSError, ValueError):
    sys.exit(2)  # the json manifests check already names the cause
entries = [p for p in market.get("plugins", []) if p.get("name") == plugin.get("name")]
if not entries:
    sys.exit(3)
sys.exit(1 if "version" in plugin or any("version" in p for p in entries) else 0)
PY
case "$rc" in
  0) echo "  ok   plugin declares no version" ;;
  2) fail "a manifest is missing or unreadable: $PLUGIN/.claude-plugin/plugin.json, .claude-plugin/marketplace.json" ;;
  3) fail ".claude-plugin/marketplace.json lists no plugin named as $PLUGIN/.claude-plugin/plugin.json is" ;;
  *) fail "the plugin declares a version in plugin.json or marketplace.json; the commit is its version" ;;
esac

echo "==> skill frontmatter"
for skill in "$PLUGIN"/skills/*/; do
  [ -d "$skill" ] || continue
  skill="${skill%/}"
  md="$skill/SKILL.md"
  this_failed=0

  [ -f "$md" ] || { fail "$skill has no SKILL.md"; continue; }

  check_frontmatter "$md" "$(basename "$skill")" || continue
  check_license "$md"

  [ "$this_failed" -eq 1 ] || echo "  ok   $md"
done

echo "==> agent frontmatter"
for md in "$PLUGIN"/agents/*.md; do
  [ -f "$md" ] || continue
  this_failed=0
  check_frontmatter "$md" "$(basename "$md" .md)" || continue
  check_license "$md"
  [ "$this_failed" -eq 1 ] || echo "  ok   $md"
done

echo "==> command frontmatter"
for md in "$PLUGIN"/commands/*.md; do
  [ -f "$md" ] || continue
  this_failed=0
  check_fences "$md" || continue
  check_license "$md"
  [ "$this_failed" -eq 1 ] || echo "  ok   $md"
done

echo "==> plugin script paths"
# A prompt file runs in whatever project installed the plugin, where a
# repo-relative path to a plugin script names nothing — and it still works from
# this checkout, so nothing here would ever notice.
this_failed=0
while IFS= read -r hit; do
  path="${hit#*:*:}"
  name="${path##*/}"
  [ -f "$PLUGIN/scripts/$name" ] || continue
  case "$path" in
    '${CLAUDE_PLUGIN_ROOT}/scripts/'*) ;;
    *) fail "${hit%:"$path"} runs $path by a repo-relative path — name it \${CLAUDE_PLUGIN_ROOT}/scripts/$name" ;;
  esac
done < <(grep -rnoE --include='*.md' '[^[:space:]`(]*scripts/[A-Za-z0-9_-]+\.sh' \
  "$PLUGIN"/commands "$PLUGIN"/agents "$PLUGIN"/skills)
[ "$this_failed" -eq 1 ] || echo "  ok   prompt files name plugin scripts from \${CLAUDE_PLUGIN_ROOT}"

echo "==> own pieces in the maintenance namespace"
# This plugin may name the kit's pieces, but a piece of its own spelled kit:
# resolves to the kit's copy while both exist, and to nothing once the kit drops
# it — and reads correctly either way, so only a check notices.
this_failed=0
own=()
for p in "$PLUGIN"/skills/*/ "$PLUGIN"/agents/*.md "$PLUGIN"/commands/*.md "$PLUGIN"/workflows/*.js; do
  [ -e "$p" ] || continue
  p="${p%/}"; p="${p##*/}"; own+=("${p%.*}")
done
if [ "${#own[@]}" -gt 0 ]; then
  pattern="kit:($(IFS='|'; echo "${own[*]}"))([^A-Za-z0-9_-]|$)"
  while IFS= read -r hit; do
    fail "$hit names a piece of this plugin as kit: — spell it maintenance:"
  done < <(grep -rnoE "$pattern" "$PLUGIN" tests docs CONTEXT.md README.md 2>/dev/null | sed -E 's/[^A-Za-z0-9_-]$//')
fi
[ "$this_failed" -eq 1 ] || echo "  ok   no piece of this plugin is named kit:"

echo
if [ "$failed" -eq 0 ]; then
  echo "all checks passed"
else
  echo "checks failed" >&2
fi
exit "$failed"
