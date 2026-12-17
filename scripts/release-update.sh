#!/usr/bin/env bash
# Tag the merge of a pull request from the update branch and start the
# publishing build of the tag.
# Usage: PR=NUMBER release-update.sh
#        COMMIT=SHA release-update.sh
# With COMMIT, a pushed commit that isn't the merge of an update pull request
# is skipped; with PR, a pull request that isn't a merged update is an error.
#
# The tag is v<version> for the newest release in the metainfo file, or the
# next packaging revision v<version>-N when that tag exists already, as after
# an update that only changed dependencies. A tag of that version already on
# the merge is reused, so a rerun starts the build again instead of tagging
# twice. Tags pushed with GITHUB_TOKEN start no workflows, so the build is
# dispatched on the tag.
set -euo pipefail

: "${APP_ID:?}"
: "${GH_REPO:?}"
: "${BRANCH:=update/upstream}"
: "${BASE_BRANCH:=main}"
output=${GITHUB_OUTPUT:-/dev/null}
# Stable version tags; keep this in step with "Classify the release tag" in
# flatpak.yml, which publishes only those.
stable='^v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$'

# Print the merge commit of the first merged update pull request in the JSON
# on stdin (one pull request or a list), optionally only if it is COMMIT.
merged_update() {
  python3 -I -c '
import json, sys
branch, repo, base, commit = sys.argv[1:]
data = json.load(sys.stdin)
for pr in data if isinstance(data, list) else [data]:
    head = pr.get("head") or {}
    if (pr.get("merged_at") and head.get("ref") == branch
            and (head.get("repo") or {}).get("full_name") == repo
            and (pr.get("base") or {}).get("ref") == base
            and pr.get("merge_commit_sha") and commit in ("", pr["merge_commit_sha"])):
        print(pr["merge_commit_sha"])
        break
' "$BRANCH" "$GH_REPO" "$BASE_BRANCH" "${1:-}"
}

if [[ -n "${PR:-}" ]]; then
  commit=$(gh api "repos/$GH_REPO/pulls/$PR" | merged_update)
  if [[ -z "$commit" ]]; then
    echo "Pull request #$PR is not a merged update from $BRANCH into $BASE_BRANCH." >&2
    exit 1
  fi
else
  : "${COMMIT:?Set PR or COMMIT.}"
  commit=$(gh api "repos/$GH_REPO/commits/$COMMIT/pulls" | merged_update "$COMMIT")
  if [[ -z "$commit" ]]; then
    echo "$COMMIT is not the merge of an update pull request; nothing to release."
    exit 0
  fi
fi

version=$(git show "$commit:$APP_ID.metainfo.xml" | python3 -I -c '
import sys
import xml.etree.ElementTree as ET
print(ET.parse(sys.stdin).getroot().find("releases/release").get("version"))
')

# Find the tags of this version: whether v<version> exists, the highest
# packaging revision, and a tag already on the merge. Annotated tags are
# listed twice, the second time peeled (^{}) to their commit.
revision=-1
existing=
while read -r oid ref; do
  name=${ref#refs/tags/}
  name=${name%'^{}'}
  if [[ "$name" == "v$version" ]]; then
    if (( revision < 0 )); then
      revision=0
    fi
  elif [[ "$name" == "v$version-"* && "${name#"v$version-"}" =~ ^[0-9]+$ ]]; then
    number=$((10#${name#"v$version-"}))
    if (( number > revision )); then
      revision=$number
    fi
  else
    continue
  fi
  if [[ "$oid" == "$commit" ]]; then
    existing=$name
  fi
done < <(git ls-remote --tags origin)

if [[ -n "$existing" ]]; then
  tag=$existing
elif (( revision < 0 )); then
  tag=v$version
else
  tag=v$version-$((revision + 1))
fi
if [[ ! "$tag" =~ $stable ]]; then
  echo "$tag is not a stable version tag, so it would not be published." >&2
  echo 'Tag the release by hand, or adapt the stable-tag pattern here and in flatpak.yml.' >&2
  exit 1
fi

if [[ -n "$existing" ]]; then
  echo "$commit is already tagged $tag."
else
  git push --quiet origin "$commit:refs/tags/$tag"
  echo "Tagged $commit as $tag."
fi
gh workflow run flatpak.yml --ref "$tag" -f publish=true
echo "Started the publishing build of $tag."
echo "tag=$tag" >> "$output"
