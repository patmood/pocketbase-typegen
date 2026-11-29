#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/release.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GITHUB_REPOSITORY=example/project GITHUB_STEP_SUMMARY="$fixture/summary"
mkdir "$fixture/bin"
cd "$fixture"
git init -q --bare origin.git
git init -q -b main repo
cd repo
git config user.name Test
git config user.email test@example.invalid
git remote add origin "$fixture/origin.git"
cat > package.json <<'JSON'
{
  "name": "release-test",
  "version": "1.0.0"
}
JSON
cat > package-lock.json <<'JSON'
{
  "name": "release-test",
  "version": "1.0.0",
  "packages": {
    "": {
      "version": "1.0.0"
    }
  }
}
JSON
git add .
git commit -qm base
base=$(git rev-parse HEAD)
tag=v1.1.0

expect_failure() {
  if "$@" > "$fixture/log" 2>&1; then
    echo "Expected failure: $*" >&2
    exit 1
  fi
}

# The API fixtures include a fork with the same branch and a conflicting local PR.
cat > "$fixture/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -eu
case "$1 $2" in
  'api --method') cat "$PR_FIXTURE" ;;
  'pr create') echo created >> "$GH_CALLS"; echo https://example.invalid/pull/2 ;;
  'release view') exit 1 ;;
  'release create') echo released >> "$GH_CALLS" ;;
  *) exit 2 ;;
esac
MOCK
export REAL_NPM
REAL_NPM=$(command -v npm)
cat > "$fixture/bin/npm" <<'MOCK'
#!/usr/bin/env bash
set -eu
case "$1" in
  view)
    case "$3" in
      versions) echo "$VERSIONS" ;;
      gitHead) echo "$PUBLISHED_COMMIT" ;;
      *) exit 2 ;;
    esac ;;
  pkg|pack) exec "$REAL_NPM" "$@" ;;
  publish) echo published >> "$NPM_CALLS" ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$fixture/bin/"*
export PATH="$fixture/bin:$PATH" PR_FIXTURE="$fixture/prs" GH_CALLS="$fixture/gh-calls" NPM_CALLS="$fixture/npm-calls"
export npm_config_cache="$fixture/npm-cache"
cat > "$PR_FIXTURE" <<'JSON'
[{"head":{"ref":"release/v1.1.0","repo":{"full_name":"example/project"}},"user":{"login":"maintainer"}}]
JSON
expect_failure bash "$script" open-pr "$tag"
grep -q 'different author' "$fixture/log"
sed 's|example/project|contributor/fork|' "$PR_FIXTURE" > "$fixture/fork"
mv "$fixture/fork" "$PR_FIXTURE"
bash "$script" open-pr "$tag"
[[ "$(cat "$GH_CALLS")" == created ]]
merged=$(git rev-parse HEAD)
cat > "$PR_FIXTURE" <<'JSON'
[{"head":{"ref":"release/v1.1.0","repo":{"full_name":"example/project"}},"user":{"login":"github-actions[bot]"},"html_url":"https://example.invalid/pull/2"}]
JSON
bash "$script" open-pr "$tag"
grep -q 'Release PR already open: https://example.invalid/pull/2' "$GITHUB_STEP_SUMMARY"
[[ "$(cat "$GH_CALLS")" == created ]]

# Use the pre-push base even when an unrelated commit precedes a clean bump.
git checkout -q --detach "$base"
echo changed > source.js
git add source.js
git commit -qm unrelated
git cherry-pick "$merged"
mixed=$(git rev-parse HEAD)
git checkout -q --detach "$base"
expect_failure bash "$script" verify "$tag" "$mixed"
grep -q 'expected manifest version bump' "$fixture/log"

git checkout -q --detach "$merged"
node -e 'const fs=require("fs"), file="package-lock.json", lock=require("./"+file); lock.packages[""].license="MIT"; fs.writeFileSync(file, JSON.stringify(lock, null, 2)+"\n")'
git commit -qam 'extra lockfile change'
mixed=$(git rev-parse HEAD)
git checkout -q --detach "$base"
expect_failure bash "$script" verify "$tag" "$mixed"
git restore --source=HEAD --staged --worktree package.json package-lock.json

bash "$script" verify "$tag" "$merged"
[[ "$(git rev-parse HEAD)" == "$merged" ]]
export VERSIONS='["1.0.0"]'
bash "$script" pack "$fixture/artifact"
archive="$fixture/artifact/package.tgz"
[[ "$(tar -xOzf "$archive" package/package.json | jq -r .gitHead)" == "$merged" ]]
git restore package.json
bash "$script" publish "$tag" "$archive"
[[ "$(cat "$NPM_CALLS")" == published ]]

npm pkg set name=wrong-package
bash "$script" pack "$fixture/wrong"
git restore package.json
expect_failure bash "$script" publish "$tag" "$fixture/wrong/package.tgz"
grep -q 'Packed manifest differs' "$fixture/log"
export VERSIONS='["1.0.0","1.1.0"]' PUBLISHED_COMMIT
PUBLISHED_COMMIT=$(jq -Rn --arg sha "$base" '$sha')
expect_failure bash "$script" publish "$tag" "$archive"
PUBLISHED_COMMIT=$(jq -Rn --arg sha "$merged" '$sha')
bash "$script" publish "$tag" "$fixture/missing-artifact.tgz"
[[ "$(cat "$NPM_CALLS")" == published ]]
bash "$script" finish "$tag"
[[ "$(git --git-dir="$fixture/origin.git" rev-parse "$tag")" == "$merged" ]]
grep -q released "$GH_CALLS"
echo 'Release workflow checks passed.'
