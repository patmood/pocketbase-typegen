#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '::error::%s\n' "$1" >&2
  exit 1
}

validate_tag() {
  [[ "$1" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
    fail 'Enter a stable release tag such as v1.7.0.'
}

bump_version() {
  local tag="$1" version="${1#v}" current
  validate_tag "$tag"
  current=$(jq -er .version package.json)
  if [[ "$version" == "$current" || "$(printf '%s\n' "$version" "$current" | sort -V | tail -n 1)" != "$version" ]]; then
    fail "Version $version must be greater than the current version $current."
  fi

  # Only update the three version fields. This also defines the expected merge tree.
  node --input-type=module - "$version" <<'JS'
import { readFileSync, writeFileSync } from "node:fs"
const version = process.argv[2]
if (!version.split(".").every(part => Number.isSafeInteger(Number(part)))) {
  throw new Error("Release version exceeds npm's supported integer range.")
}
for (const file of ["package.json", "package-lock.json"]) {
  const manifest = JSON.parse(readFileSync(file, "utf8"))
  manifest.version = version
  if (file === "package-lock.json") manifest.packages[""].version = version
  writeFileSync(file, JSON.stringify(manifest, null, 2) + "\n")
}
JS
  git add -- package.json package-lock.json
}

verify_merge() {
  local tag="$1" merged="$2"
  # HEAD is main immediately before the push, including for multi-commit rebases.
  git merge-base --is-ancestor HEAD "$merged" || fail 'Release must advance main.'
  bump_version "$tag"
  if [[ "$(git write-tree)" != "$(git rev-parse "$merged^{tree}")" ]]; then
    fail 'The merged changes differ from the expected manifest version bump.'
  fi
  git checkout --detach "$merged"
}

open_pr() {
  local tag="$1" branch="release/$1" pulls existing_pr remote_branch
  validate_tag "$tag"
  pulls=$(gh api --method GET "repos/$GITHUB_REPOSITORY/pulls" \
    -f state=open -f base=main -f "head=${GITHUB_REPOSITORY%%/*}:$branch")
  existing_pr=$(jq -c --arg repo "$GITHUB_REPOSITORY" --arg branch "$branch" \
    '.[] | select(.head.repo.full_name == $repo and .head.ref == $branch)' <<< "$pulls")
  if [[ -n "$existing_pr" ]]; then
    if [[ "$(jq -r .user.login <<< "$existing_pr")" != 'github-actions[bot]' ]]; then
      fail "An open PR from $branch belongs to a different author."
    fi
    printf 'Release PR already open: %s\n' "$(jq -r .html_url <<< "$existing_pr")" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    return
  fi

  if git show-ref --verify --quiet "refs/tags/$tag"; then
    fail "Tag $tag already exists."
  fi
  bump_version "$tag"
  remote_branch="refs/remotes/origin/$branch"
  if git show-ref --verify --quiet "$remote_branch"; then
    if ! git diff --quiet --cached "$remote_branch" -- package.json package-lock.json ||
       ! git diff --quiet "HEAD...$remote_branch" -- . ':(exclude)package.json' ':(exclude)package-lock.json'; then
      fail 'The existing release branch differs from the prepared version bump.'
    fi
  else
    git config user.name 'github-actions[bot]'
    git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
    git commit -m "Bump version to ${tag#v}"
    git push origin "HEAD:refs/heads/$branch"
  fi

  local pr_url
  pr_url=$(gh pr create --base main --head "$branch" --title "Release $tag" \
    --body "Merging this pull request publishes $tag to npm and creates the GitHub Release.")
  printf 'Release PR: %s\n' "$pr_url" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
}

check_tag() {
  if git show-ref --verify --quiet "refs/tags/$1" &&
     [[ "$(git rev-parse "refs/tags/$1^{commit}")" != "$(git rev-parse HEAD)" ]]; then
    fail "Tag $1 points to a different commit."
  fi
}

publication_state() {
  local tag="$1" version="${1#v}" name versions found published_commit
  validate_tag "$tag"
  [[ "$(jq -er .version package.json)" == "$version" ]] || fail 'Release version mismatch.'
  check_tag "$tag"
  name=$(jq -er .name package.json)
  versions=$(npm view "$name" versions --json --prefer-online)
  found=$(jq -er --arg version "$version" '
    if type != "array" then error("Expected a version list")
    elif index($version) != null then "published" else "unpublished" end' <<< "$versions")
  if [[ "$found" == published ]]; then
    published_commit=$(npm view "$name@$version" gitHead --json --prefer-online | jq -r .)
    [[ "$published_commit" == "$(git rev-parse HEAD)" ]] || fail "npm has $name@$version from a different commit."
  fi
  publication_status="$found"
}

pack_release() {
  local directory="$1" filename
  mkdir -p "$directory"
  # npm does not add gitHead when publishing an existing tarball.
  npm pkg set "gitHead=$(git rev-parse HEAD)"
  filename=$(npm pack --ignore-scripts --pack-destination "$directory" --json | jq -er '.[0].filename')
  mv "$directory/$filename" "$directory/package.tgz"
}

publish_package() {
  local tag="$1" tarball="$2" expected actual
  publication_state "$tag"
  if [[ "$publication_status" == published ]]; then return; fi

  expected=$(jq -Sc --arg commit "$(git rev-parse HEAD)" '. + {gitHead: $commit}' package.json)
  actual=$(tar -xOzf "$tarball" package/package.json | jq -Scs 'if length == 1 then .[0] else null end')
  [[ "$expected" == "$actual" ]] || fail 'Packed manifest differs from the verified release.'
  npm publish "$tarball" --access public --ignore-scripts --registry=https://registry.npmjs.org/
}

finish_release() {
  local tag="$1" draft
  check_tag "$tag"
  if ! git show-ref --verify --quiet "refs/tags/$tag"; then
    git tag "$tag"
    git push origin "refs/tags/$tag"
  fi
  if draft=$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null); then
    if [[ "$draft" == true ]]; then
      gh release edit "$tag" --draft=false --tag "$tag" --verify-tag
    fi
  else
    gh release create "$tag" --verify-tag --title "$tag" --generate-notes
  fi
}

case "${1:-}" in
  bump) bump_version "$2" ;;
  verify) verify_merge "$2" "$3" ;;
  open-pr) open_pr "$2" ;;
  state) publication_state "$2"; echo "$publication_status" ;;
  pack) pack_release "$2" ;;
  publish) publish_package "$2" "$3" ;;
  finish) finish_release "$2" ;;
  *) fail 'Unknown release command.' ;;
esac
