#!/usr/bin/env bash
# Tests for scripts/release-update.sh against a local origin, with a stand-in
# for the GitHub CLI.
set -euo pipefail
here=$(realpath "$(dirname "$0")")
script=$here/../release-update.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export APP_ID=eu.nosini.Artemis GH_REPO=owner/example-flatpak
export GIT_CONFIG_GLOBAL=$tmp/gitconfig
git config --global init.defaultBranch main
git config --global user.name Person
git config --global user.email person@example.com

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The stable-tag pattern must be the one the Flatpak workflow publishes.
pattern=$(sed -n "s/^stable='\(.*\)'$/\1/p" "$script")
[[ -n "$pattern" ]] || fail 'no stable-tag pattern in the script'
grep -qF "\"\$TAG\" =~ $pattern ]]" "$here/../../.github/workflows/flatpak.yml" \
  || fail 'the stable-tag pattern differs from flatpak.yml'

# gh: record every call; the API answers come from pr.json and pulls.json.
mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TEST_DIR/gh.log"
case "$1 $2" in
  'api repos/owner/example-flatpak/pulls/'*) cat "$TEST_DIR/pr.json" ;;
  'api repos/owner/example-flatpak/commits/'*/pulls) cat "$TEST_DIR/pulls.json" ;;
  'workflow run') ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" TEST_DIR=$tmp

git init -q --bare "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/work"
cd "$tmp/work"

# Commit a merge to main with the given metainfo version; print its hash.
merge() {
  printf '<component>\n<releases>\n<release version="%s"/>\n</releases>\n</component>\n' "$1" \
    > "$APP_ID.metainfo.xml"
  echo "$RANDOM" > "$APP_ID.yml"
  git add .
  git commit -qm "Update to $1"
  git push -q origin main
  git rev-parse HEAD
}
# Print a pull request: merge commit, head branch, head repository, base and
# whether it was merged.
pr() {
  local merged=null
  [[ "${5:-true}" == true ]] && merged='"2026-12-01T00:00:00Z"'
  printf '{"number": 7, "merged_at": %s, "merge_commit_sha": "%s", "head": {"ref": "%s", "repo": {"full_name": "%s"}}, "base": {"ref": "%s"}}' \
    "$merged" "$1" "${2:-update/upstream}" "${3:-$GH_REPO}" "${4:-main}"
}
run() {
  rm -f "$tmp/output" "$tmp/gh.log"
  GITHUB_OUTPUT=$tmp/output bash "$script" > "$tmp/run.log" 2>&1
}
tag_of() {
  git -C "$tmp/origin.git" rev-parse --verify --quiet "refs/tags/$1^{commit}"
}
dispatched() {
  grep -qxF "workflow run flatpak.yml --ref $1 -f publish=true" "$tmp/gh.log"
}

# A merged update is tagged with its version and published.
first=$(merge 2.0.0.0)
pr "$first" > "$tmp/pr.json"
PR=7 run || fail "first release: $(cat "$tmp/run.log")"
[[ "$(tag_of v2.0.0.0)" == "$first" ]] || fail 'v2.0.0.0 not on the merge'
dispatched v2.0.0.0 || fail 'no publishing build of v2.0.0.0'
grep -qx 'tag=v2.0.0.0' "$tmp/output" || fail 'expected tag=v2.0.0.0'

# A rerun reuses the tag and starts the build again.
PR=7 run || fail "rerun: $(cat "$tmp/run.log")"
grep -q 'already tagged v2.0.0.0' "$tmp/run.log" || fail 'expected the tag to be reused'
dispatched v2.0.0.0 || fail 'no build on the rerun'

# A later update of the same version is the next packaging revision after
# the highest one, which Git lists before v2.0.0.0-2, ignoring prerelease tags.
git tag -a -m 'Revision 1' v2.0.0.0-1 "$first"
git tag v2.0.0.0-10 "$first"
git tag v2.0.0.0-2 "$first"
git tag v2.0.0.0-rc1 "$first"
git push -q origin v2.0.0.0-1 v2.0.0.0-10 v2.0.0.0-2 v2.0.0.0-rc1
second=$(merge 2.0.0.0)
printf '[%s, %s]' "$(pr "$second" feature)" "$(pr "$second")" > "$tmp/pulls.json"
COMMIT=$second run || fail "revision: $(cat "$tmp/run.log")"
[[ "$(tag_of v2.0.0.0-11)" == "$second" ]] || fail 'v2.0.0.0-11 not on the second merge'
dispatched v2.0.0.0-11 || fail 'no publishing build of v2.0.0.0-11'

# An annotated tag of the version already on the merge is reused.
third=$(merge 3.0.0.0)
git tag -a -m 'By hand' v3.0.0.0 "$third"
git push -q origin v3.0.0.0
pr "$third" > "$tmp/pr.json"
PR=7 run || fail "annotated tag: $(cat "$tmp/run.log")"
dispatched v3.0.0.0 || fail 'no build of the annotated v3.0.0.0'
tag_of v3.0.0.0-1 > /dev/null && fail 'tagged a merge that already had a tag'

# Pushes that aren't the merge of an update are skipped.
fourth=$(merge 4.0.0.0)
for pulls in '[]' "[$(pr "$fourth" feature)]" "[$(pr "$fourth" update/upstream fork/example-flatpak)]" \
    "[$(pr "$first")]" "[$(pr "$fourth" update/upstream "$GH_REPO" other)]"; do
  echo "$pulls" > "$tmp/pulls.json"
  COMMIT=$fourth run || fail "skipped push failed: $pulls"
  grep -q 'nothing to release' "$tmp/run.log" || fail "not skipped: $pulls"
  [[ ! -s "$tmp/gh.log" ]] || ! grep -q 'workflow run' "$tmp/gh.log" || fail "dispatched: $pulls"
done
tag_of v4.0.0.0 > /dev/null && fail 'tagged a push that is not an update'

# A requested pull request that isn't a merged update is an error.
pr "$fourth" update/upstream "$GH_REPO" main false > "$tmp/pr.json"
PR=7 run && fail 'released an unmerged pull request'
tag_of v4.0.0.0 > /dev/null && fail 'tagged an unmerged pull request'

# A version without a stable tag is refused before tagging.
fifth=$(merge 5.1)
pr "$fifth" > "$tmp/pr.json"
PR=7 run && fail 'released a version without a stable tag'
grep -q 'not a stable version tag' "$tmp/run.log" || fail 'expected the stable-tag error'
tag_of v5.1 > /dev/null && fail 'pushed a tag that would not publish'

echo 'release-update.sh: all tests passed'
