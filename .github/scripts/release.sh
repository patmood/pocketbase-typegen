#!/usr/bin/env bash
set -euo pipefail

stable_tag_pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
release_branch_prefix='release/'

fail() {
  printf '::error::%s\n' "$1" >&2
  exit 1
}

check_package() {
  npm ci
  npm run build
  npm test
  npm run typecheck
}

prepare_release() {
  local tag="$1"
  if [[ ! "$tag" =~ $stable_tag_pattern ]]; then
    fail 'Enter a release tag in the form v1.7.0.'
  fi

  local branch="${release_branch_prefix}$tag"
  local existing_pr
  existing_pr=$(gh pr list --head "$branch" --base main --json url --jq '.[0].url // empty')
  if [[ -n "$existing_pr" ]]; then
    printf 'Release PR already open: %s\n' "$existing_pr" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    return
  fi

  local version="${tag#v}"
  local current
  current=$(node -p "require('./package.json').version")
  if [[ "$version" == "$current" || "$(printf '%s\n' "$version" "$current" | sort -V | tail -n 1)" != "$version" ]]; then
    fail "Version $version must be greater than the current version $current."
  fi
  if git show-ref --verify --quiet "refs/tags/$tag"; then
    fail "Tag $tag already exists."
  fi

  npm version "$version" --no-git-tag-version
  check_package

  local remote_branch="refs/remotes/origin/$branch"
  if git show-ref --verify --quiet "$remote_branch"; then
    # Reuse the branch if an earlier run pushed it but did not open a PR.
    if ! git diff --quiet "$remote_branch" -- package.json package-lock.json ||
       ! git diff --quiet "origin/main...$remote_branch" -- . ':(exclude)package.json' ':(exclude)package-lock.json'; then
      fail 'The existing release branch differs from the prepared version bump.'
    fi
  else
    git config user.name 'github-actions[bot]'
    git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
    git add -- package.json package-lock.json
    git commit -m "Bump version to $version"
    git push origin "HEAD:refs/heads/$branch"
  fi

  local pr_url
  pr_url=$(gh pr create --base main --head "$branch" --title "Release $tag" \
    --body "Merging this pull request publishes $tag to npm and creates the GitHub Release.")
  printf 'Release PR: %s\n' "$pr_url" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
}

publish_release() {
  local branch="$1"
  local version lock_version lock_root_version
  version=$(node -p "require('./package.json').version")
  lock_version=$(node -p "require('./package-lock.json').version")
  lock_root_version=$(node -p "require('./package-lock.json').packages[''].version")

  local tag="v$version"
  if [[ ! "$tag" =~ $stable_tag_pattern ||
        "$branch" != "${release_branch_prefix}$tag" ||
        "$lock_version" != "$version" || "$lock_root_version" != "$version" ]]; then
    fail 'The release branch, package version, and lockfile version must agree.'
  fi

  local commit tag_exists=false
  commit=$(git rev-parse HEAD)
  if git show-ref --verify --quiet "refs/tags/$tag"; then
    tag_exists=true
    if [[ "$(git rev-parse "refs/tags/$tag^{commit}")" != "$commit" ]]; then
      fail "Tag $tag points to a different commit."
    fi
  fi

  local name versions published_commit published=false
  name=$(node -p "require('./package.json').name")
  versions=$(npm view "$name" versions --json --prefer-online)
  if jq -e --arg version "$version" 'index($version) != null' <<< "$versions" > /dev/null; then
    published_commit=$(npm view "$name@$version" gitHead --json --prefer-online | jq -r .)
    if [[ "$published_commit" != "$commit" ]]; then
      fail "npm already has $name@$version from a different commit."
    fi
    published=true
  else
    check_package
  fi

  if [[ "$tag_exists" == false ]]; then
    git tag "$tag"
    git push origin "refs/tags/$tag"
  fi
  if [[ "$published" == false ]]; then
    # The check already ran the commands in prepublishOnly.
    npm publish --access public --ignore-scripts
  fi

  local draft
  if draft=$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null); then
    if [[ "$draft" == true ]]; then
      gh release edit "$tag" --draft=false --verify-tag
    fi
  else
    gh release create "$tag" --verify-tag --title "$tag" --generate-notes
  fi
}

case "${1:-}" in
  prepare) prepare_release "${2:?Pass a release tag such as v1.7.0.}" ;;
  publish) publish_release "${2:?Pass the merged release branch.}" ;;
  *) fail 'Usage: bash .github/scripts/release.sh prepare <tag> | publish <branch>' ;;
esac
