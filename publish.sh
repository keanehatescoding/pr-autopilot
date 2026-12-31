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
#   ./publish.sh --imported the same as no option, after a run refused because of changes made on GitHub
#                           (review fixes) and you brought them into the code here; it accepts only the
#                           commits that run named, not newer ones
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); cd "$HERE"
REMOTE=public
GREP=/usr/bin/grep
mode=${1:-}
[[ $# -le 1 && ( -z $mode || $mode == --check || $mode == --imported ) ]] || { echo "usage: ./publish.sh [--check|--imported]"; exit 2; }

git remote get-url "$REMOTE" >/dev/null 2>&1 || { echo "publish: no git remote named '$REMOTE'"; exit 1; }
[[ -z $(git status --porcelain) ]] || { echo "publish: there are uncommitted or untracked files; commit them first (git status)"; exit 1; }

src=$(git rev-parse HEAD)   # this commit is scanned and published, even if another one is made meanwhile

# 1. nothing secret in what would be published
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git archive "$src" | tar -x -C "$tmp"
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
# One run at a time from here: a failed push puts "public" back, which could undo another run's record.
# fetch and push don't get the lock, as a background gc or ssh they leave behind would keep it.
gitdir=$(git rev-parse --git-common-dir)
exec 9>>"$gitdir/publish.lock"
flock -n 9 || { echo "publish: another publish is running; nothing published"; exit 1; }
main=refs/remotes/$REMOTE/main
git fetch -q --prune --no-tags "$REMOTE" "+refs/heads/main:$main" "+refs/heads/publish-*:refs/remotes/$REMOTE/publish-*" 9>&- ||
  { echo "publish: couldn't fetch $REMOTE; nothing published"; exit 1; }
tree=$(git rev-parse "$src^{tree}")
# gh would otherwise pick a repo itself when there is another GitHub remote
[[ $(git remote get-url "$REMOTE") =~ ([^/:]+/[^/:]+)$ ]] || { echo "publish: no OWNER/REPO in the URL of $REMOTE"; exit 1; }
repo=${BASH_REMATCH[1]%.git}
ver=$(git describe --tags --abbrev=0 "$src" 2>/dev/null || git rev-parse --short "$src")
stem=publish-${ver//[^A-Za-z0-9._-]/_}   # a "/" could clash with another branch, and the pre-push hook allows only these
# the version of the newest snapshot in $1 that isn't in GitHub's main; empty if there is none
snapver() { git log --first-parent --format=%s "$1" "^$main" | awk '!found && /^pr-autopilot [^ ]+$/ { v = $2; found = 1 } END { print v }'; }
# This version's open PR, if any. One from a fork can use the same branch name and is not ours, and
# publish-fix2-2 can be the second branch of fix2 or the first of fix2-2: its snapshot tells.
prs=$(gh pr list --repo "$repo" --base main --state open --limit 1000000 --json url,headRefName,isCrossRepository |
  jq -r --arg b "$stem" '.[] | select((.isCrossRepository | not) and (.headRefName | . == $b or
    (startswith($b + "-") and (.[($b | length) + 1:] | test("^[0-9]+$"))))) | "\(.headRefName) \(.url)"') ||
  { echo "publish: couldn't list the PRs of $repo; nothing published"; exit 1; }
branch= url= head=
while read -r b u; do
  [[ -n $b ]] || continue
  h=$(git rev-parse -q --verify "refs/remotes/$REMOTE/$b") || { echo "publish: $b has a PR but wasn't fetched; run this again"; exit 1; }
  v=$(snapver "$h")
  [[ -z $v || $v == "$ver" ]] || continue
  branch=$b url=$u head=$h; break
done <<<"$prs"
same=; [[ $(git rev-parse "$main^{tree}") != "$tree" ]] || same=1
if [[ -n $same && -z $head ]]; then
  git update-ref refs/heads/public "$main"
  echo "publish: GitHub's main already has this code"; exit 0
fi
# A snapshot replaces every file, so changes made on GitHub and never brought here would be undone.
# Known here: what the last snapshot already contains, its files, and files committed here since then.
# Files from before it don't count: on GitHub they are a revert. Nor do those of a merged local topic.
old=$(git rev-parse -q --verify refs/heads/public || true) known= unseen=
if [[ -n $old ]]; then
  last=$(git rev-parse "$old^{tree}")   # awk reads to the end: leaving early would fail git log
  known=$(git log --first-parent --format=%T "$src" | awk -v t="$last" '!found { print } $0 == t { found = 1 } END { exit !found }') || known=$last
fi
# true if, since it left "public", $1 only moved forward through our snapshots: an older one merged late
only_ours() {
  local new seq c p i=0
  new=$(git log --first-parent --reverse --format='%H %T' "$1" "^$old") && [[ -n $new ]] || return 1
  p=$(git rev-parse -q --verify "${new%% *}^") || return 1
  mapfile -t seq < <(git log --first-parent --reverse --format='%H %T' "$old")
  while (( i < ${#seq[@]} )) && ! git merge-base --is-ancestor "$p" "${seq[i]% *}"; do i=$((i+1)); done
  while read -r _ c; do
    while (( i < ${#seq[@]} )) && [[ ${seq[i]#* } != "$c" ]]; do i=$((i+1)); done
    (( i < ${#seq[@]} )) || return 1
  done <<<"$new"
}
asked=$gitdir/publish-asked   # the GitHub commits the last refusal named: all that --imported vouches for
tips=()
for r in "$main" ${head:+"refs/remotes/$REMOTE/$branch"}; do   # name them all: --imported vouches for each
  tip=$(git rev-parse "$r")
  [[ -n $old ]] && git merge-base --is-ancestor "$tip" "$old" && continue
  [[ -n $known ]] && $GREP -qxF -- "$(git rev-parse "$tip^{tree}")" <<<"$known" && continue
  [[ -n $old ]] && only_ours "$tip" && continue
  tips+=("$tip")
  [[ $mode == --imported && -f $asked ]] && $GREP -qxF -- "$tip" "$asked" && continue
  unseen=1
  echo "publish: GitHub's ${r##*/} has changes that were not committed here since the last publish; this would undo them."
  echo "publish: compare with: git diff $tip HEAD"
done
if [[ -n $unseen ]]; then
  printf '%s\n' "${tips[@]}" > "$asked"
  echo "publish: once they are all in the code here, run: ./publish.sh --imported"; exit 1
fi

# 3. one snapshot commit on the branch "public" (the working tree and main are not touched): on top of
# the open PR, or of the last snapshot if it isn't merged yet, or of GitHub's main
parents=("$(git rev-parse "$main")")
if [[ -n $head ]]; then
  if git merge-base --is-ancestor "$main" "$head"; then parents=("$head"); else parents=("$head" "${parents[0]}"); fi
elif [[ -n $old ]] && git merge-base --is-ancestor "$main" "$old"; then parents=("$old"); fi
if (( ${#parents[@]} == 1 )) && [[ $(git rev-parse "${parents[0]}^{tree}") == "$tree" ]] &&
   [[ -n $head || $(snapver "${parents[0]}") == "$ver" ]]; then c=${parents[0]}
else c=$(git commit-tree "$tree" $(printf -- '-p %s ' "${parents[@]}") -m "pr-autopilot $ver"); fi
if [[ -z $head ]]; then   # a branch left from a squash-merged or closed PR can't take this commit, and one of another version isn't ours: use the next name
  branch=$stem n=1
  while h=$(git rev-parse -q --verify "refs/remotes/$REMOTE/$branch"); do
    v=$(snapver "$h")
    [[ -z $v || $v == "$ver" ]] && git merge-base --is-ancestor "$h" "$c" && break
    branch=$stem-$((++n))
  done
fi
git update-ref refs/heads/public "$c"

# 4. push that branch only: no tags, no other branch, never forced
if ! git push --no-tags "$REMOTE" "refs/heads/public:refs/heads/$branch" 9>&-; then
  # doctor takes the branch "public" for what was published
  if [[ -n $old ]]; then git update-ref refs/heads/public "$old"; else git update-ref -d refs/heads/public; fi
  echo "publish: the push failed; nothing published"; exit 1
fi
echo "publish: pushed snapshot $(git rev-parse --short "$c") to $branch"

# 5. its pull request; running this again after a failure here finishes the job
[[ -n $url ]] || url=$(gh pr create --repo "$repo" --base main --head "$branch" --title "pr-autopilot $ver" \
    --body "Snapshot of pr-autopilot $ver, made by publish.sh.") ||
  { echo "publish: $branch is pushed, but its PR couldn't be opened; run again: ./publish.sh${mode:+ $mode}"; exit 1; }
echo "publish: done -> $url"
[[ -z $same ]] || { echo "publish: GitHub's main already has this code, so that PR changes nothing now: close it"; exit 0; }
echo "publish: CodeRabbit doesn't review it by itself, and its skipped check looks passed: comment \"@coderabbitai full review\" on the PR, then merge it"
