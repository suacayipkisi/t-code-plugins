#!/bin/bash
# Publishes t-code's own plugins (plugins/builtin/<id> of the t-code repository) to this registry at a
# pushed t-code commit: new entries and updates through tools/new_entry.py, then build_index.py,
# check.py and the index's signature; it shows what changed and asks before committing and pushing.
# Entries from any other repository (third-party plugins) are never touched.
#
#   tools/publish.sh                     every built-in plugin changed since its entry's newest commit
#   tools/publish.sh agy opencode        only these (a new one needs --category)
#   options: --commit <sha>              the t-code commit (default: the t-code checkout's origin/main)
#            --category <word>           categories for new entries (repeatable; existing ones keep theirs)
#            --tcode <path>              the t-code checkout (default: this repository's parent folder)
#            --key <file>                the signing key (default: ~/.config/t-code-registry/signing-key)
#            --dry-run                   write and check the entries, commit nothing
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
tcode=$(cd "$here/.." && pwd)
repository=https://github.com/suacayipkisi/t-code
key="$HOME/.config/t-code-registry/signing-key"
commit=""
dry=0
categories=()
ids=()

while [ $# -gt 0 ]; do
  case "$1" in
    --commit) commit=$2; shift 2 ;;
    --category) categories+=(--category "$2"); shift 2 ;;
    --tcode) tcode=$(cd "$2" && pwd); shift 2 ;;
    --key) key=$2; shift 2 ;;
    --dry-run) dry=1; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) ids+=("$1"); shift ;;
  esac
done

say() { printf '\033[1m%s\033[0m\n' "$*"; }
die() { printf 'publish: %s\n' "$*" >&2; exit 1; }

[ -d "$tcode/plugins/builtin" ] || die "no t-code checkout at $tcode (use --tcode)"
[ -f "$key" ] || die "no signing key at $key (use --key)"
cd "$here"
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "this registry checkout has uncommitted changes: commit or stash them first"

# the commit: pushed to GitHub, or new_entry.py cannot download it
git -C "$tcode" fetch --quiet origin
if [ -z "$commit" ]; then
  commit=$(git -C "$tcode" rev-parse origin/main)
else
  commit=$(git -C "$tcode" rev-parse "$commit^{commit}")
fi
git -C "$tcode" merge-base --is-ancestor "$commit" origin/main ||
  die "commit $commit is not on origin/main: push it first"
say "t-code commit $commit ($(git -C "$tcode" log -1 --format=%s "$commit"))"

# the newest commit an entry knows (its last "versions" row, else its pin), when it is one of ours
entry_commit() {
  python3 - "$1" "$repository" <<'EOF'
import json, sys
entry = json.load(open(sys.argv[1]))
ours = entry.get("repository", "").rstrip("/") == sys.argv[2] and entry.get("path", "").startswith("plugins/builtin/")
if not ours:
    print("THIRD-PARTY")
else:
    rows = entry.get("versions") or []
    print(rows[-1]["commit"] if rows else entry.get("commit", ""))
EOF
}

# what to publish: the ids given, or every built-in plugin with an entry that changed since it
if [ ${#ids[@]} -eq 0 ]; then
  for f in plugins/*.json; do
    id=$(basename "$f" .json)
    known=$(entry_commit "$f")
    [ "$known" = THIRD-PARTY ] && continue
    [ -d "$tcode/plugins/builtin/$id" ] || continue
    if ! git -C "$tcode" diff --quiet "$known" "$commit" -- "plugins/builtin/$id" 2>/dev/null; then
      ids+=("$id")
    fi
  done
  # built-in plugins with no entry yet are listed, not added: a new one is published by naming it
  for d in "$tcode"/plugins/builtin/*/; do
    id=$(basename "$d")
    [ -f "plugins/$id.json" ] || [ ! -f "$d/plugin.json" ] || echo "no entry yet (name it to add it): $id"
  done
fi
[ ${#ids[@]} -gt 0 ] || { say "nothing changed since the entries' commits"; exit 0; }

for id in "${ids[@]}"; do
  [ -f "$tcode/plugins/builtin/$id/plugin.json" ] || die "$id is not a built-in plugin (plugins/builtin/$id)"
  git -C "$tcode" cat-file -e "$commit:plugins/builtin/$id/plugin.json" 2>/dev/null ||
    die "$id is not in commit $commit (committed and pushed?)"
  if [ -f "plugins/$id.json" ]; then
    known=$(entry_commit "plugins/$id.json")
    [ "$known" != THIRD-PARTY ] || die "plugins/$id.json is a third-party entry: not touched"
    git -C "$tcode" merge-base --is-ancestor "$known" "$commit" ||
      die "$id's entry already has ${known:0:7}, newer than $commit: not moved back"
    say "updating $id"
    python3 tools/new_entry.py "$repository" "$commit" "plugins/builtin/$id"
  else
    [ ${#categories[@]} -gt 0 ] || die "$id is new: give it --category <word> (e.g. --category ai)"
    say "adding $id"
    python3 tools/new_entry.py "$repository" "$commit" "plugins/builtin/$id" "${categories[@]}"
  fi
done

say "building and checking the index"
python3 tools/build_index.py
files=()
for id in "${ids[@]}"; do files+=("plugins/$id.json"); done
python3 tools/check.py "${files[@]}"
python3 tools/sign_index.py "$key"
python3 tools/sign_index.py --check

echo
git status -s
git --no-pager diff --stat
if [ "$dry" = 1 ]; then
  say "dry run: nothing committed (undo: git checkout -- index.json index.json.sig plugins && git clean -f plugins)"
  exit 0
fi

names=()
for id in "${ids[@]}"; do
  names+=("$id $(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['version'])" "plugins/$id.json")")
done
joined=$(printf '%s, ' "${names[@]}")
message="Publish ${joined%, } at ${commit:0:7}"
echo
read -r -p "Commit \"$message\" and push? [y/N] " answer
case "$answer" in
  y|Y|yes)
    git add "${files[@]}" index.json index.json.sig
    git commit -m "$message"
    git push
    say "pushed: Browse shows it within about 5 minutes (raw GitHub's cache)"
    ;;
  *) say "not committed: the changes are left in the working tree" ;;
esac
