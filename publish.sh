#!/usr/bin/env bash
# publish.sh: propose the current code to the public GitHub repo as ONE new snapshot commit in a PR.
#
# The local history (branch main, the fixN tags) never leaves this machine: old commits hold
# things that must stay private. Only the branch "public" is pushed, as "publish-fixN" on GitHub; each
# publish adds one commit there with the files exactly as they are committed here now, and opens a
# pull request into main (GitHub's rules refuse a direct push). It never merges: you do.
# state/, logs/, repos/ and worktrees/ are never committed, so they are never published.
#
#   ./publish.sh            scan, then push the committed code and open (or update) its PR
#   ./publish.sh --check    scan only; publish nothing
#   ./publish.sh --imported the same as no option, when GitHub's main has changes made there (review
#                           fixes) and you have already brought them into the code here
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); cd "$HERE"
REMOTE=public
GREP=/usr/bin/grep
mode=${1:-}
[[ $# -le 1 && ( -z $mode || $mode == --check || $mode == --imported ) ]] || { echo "usage: ./publish.sh [--check|--imported]"; exit 2; }

git remote get-url "$REMOTE" >/dev/null 2>&1 || { echo "publish: no git remote named '$REMOTE'"; exit 1; }
[[ -z $(git status --porcelain) ]] || { echo "publish: there are uncommitted or untracked files; commit them first (git status)"; exit 1; }

# 1. nothing secret in what would be published
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git archive HEAD | tar -x -C "$tmp"
bad=0
if command -v gitleaks >/dev/null; then
  gitleaks detect --no-git --no-banner --redact -c "$HERE/.gitleaks.toml" -s "$tmp" >"$tmp.leaks" 2>&1 || { echo "publish: gitleaks found something:"; tail -n 30 "$tmp.leaks"; bad=1; }
  rm -f "$tmp.leaks"
else
  # fail closed: without gitleaks the scan is only the bot's own secrets, which is not enough to publish
  echo "publish: gitleaks is not installed, so the public copy can't be scanned; install it, then publish again"; bad=1
fi
# the bot's own secrets (state/) must not appear in any tracked file
while IFS= read -r -d '' f; do
  # every line, not just the first: a .env may hold more than one secret
  while IFS= read -r line || [[ -n $line ]]; do
    s=${line%$'\r'}
    [[ ${f##*/} == .env ]] && [[ $s =~ ^[[:space:]]*(#|$) ]] && continue
    s=${s#*=}
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    if [[ ( $s == \"*\" && $s == *\" ) || ( $s == \'*\' && $s == *\' ) ]] && (( ${#s} >= 2 )); then
      s=${s:1:${#s}-2}
    elif [[ ${f##*/} == .env && $s == *#* ]]; then
      s=${s%%#*}
      s=${s%"${s##*[![:space:]]}"}
    fi
    (( ${#s} >= 12 )) || continue
    if $GREP -rqF -- "$s" "$tmp"; then echo "publish: a secret in ${f#"$HERE"/} appears in a tracked file"; bad=1; break; fi
  done < "$f"
done < <(find state -maxdepth 3 -type f \( -name 'claude-token' -o -name 'ntfy-topic' -o -name 'ntfy-auth' -o -name '.env' \) -print0 2>/dev/null)
if $GREP -rlE '^-----BEGIN [A-Z ]*PRIVATE KEY-----$' "$tmp" | $GREP -q .; then
  echo "publish: a private key is in a tracked file"; bad=1
fi
(( bad == 0 )) || { echo "publish: nothing published"; exit 1; }
echo "publish: scan clean ($(git ls-files | wc -l) files)"
[[ $mode == --check ]] && exit 0

# 2. where GitHub is now
command -v gh >/dev/null && gh auth status >/dev/null 2>&1 || { echo "publish: gh is missing or not signed in (gh auth login); nothing published"; exit 1; }
main=refs/remotes/$REMOTE/main
git fetch -q --no-tags "$REMOTE" "+refs/heads/main:$main" || { echo "publish: couldn't fetch $REMOTE; nothing published"; exit 1; }
tree=$(git rev-parse 'HEAD^{tree}')
if [[ $(git rev-parse "$main^{tree}") == "$tree" ]]; then
  git update-ref refs/heads/public "$main"
  echo "publish: GitHub's main already has this code"; exit 0
fi
# A snapshot replaces every file, so changes made on GitHub and never brought here would be undone.
trees=$(git log --format=%T HEAD)
if [[ $mode != --imported ]] && ! $GREP -qxF -- "$(git rev-parse "$main^{tree}")" <<<"$trees"; then
  echo "publish: GitHub's main has changes that were never committed here; this would undo them."
  echo "publish: compare with: git diff $main HEAD"
  echo "publish: once they are in the code here, run: ./publish.sh --imported"; exit 1
fi

# 3. one snapshot commit on the branch "public" (the working tree and main are not touched), on top of
# GitHub's main, or of the last snapshot while its PR is still open
old=$(git rev-parse -q --verify refs/heads/public || true)
parent=$(git rev-parse "$main")
[[ -n $old ]] && git merge-base --is-ancestor "$parent" "$old" && parent=$old
ver=$(git describe --tags --abbrev=0 2>/dev/null || git rev-parse --short HEAD)
if [[ $(git rev-parse "$parent^{tree}") == "$tree" ]]; then c=$parent
else c=$(git commit-tree "$tree" -p "$parent" -m "pr-autopilot $ver"); fi
git update-ref refs/heads/public "$c"

# 4. push that branch only: no tags, no other branch, never forced
branch=publish-$ver
if ! git push --no-tags "$REMOTE" "refs/heads/public:refs/heads/$branch"; then
  # doctor takes the branch "public" for what was published
  if [[ -n $old ]]; then git update-ref refs/heads/public "$old"; else git update-ref -d refs/heads/public; fi
  echo "publish: the push failed; nothing published (if $branch has commits made on GitHub, bring them here first)"; exit 1
fi
echo "publish: pushed snapshot $(git rev-parse --short "$c") to $branch"

# 5. its pull request; running this again after a failure here finishes the job
url=$(gh pr list --head "$branch" --base main --state open --json url --jq '.[0].url // empty') &&
  { [[ -n $url ]] || url=$(gh pr create --base main --head "$branch" --title "pr-autopilot $ver" \
      --body "Snapshot of pr-autopilot $ver, made by publish.sh."); } ||
  { echo "publish: $branch is pushed, but its PR couldn't be opened; run ./publish.sh again"; exit 1; }
echo "publish: done -> $url"
echo "publish: CodeRabbit doesn't review it by itself, and its skipped check looks passed: comment \"@coderabbitai full review\" on the PR, then merge it"
