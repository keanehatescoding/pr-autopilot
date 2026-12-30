#!/usr/bin/env bash
# Tests for publish.sh in a scratch repo with a local bare "GitHub", which refuses pushes to main as
# the real rules do, and gh/gitleaks stubs. Free: no network, never the real remote.
set -uo pipefail
T=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); W=$T/.work/pub
PASS=0; FAILS=()
eq()  { if [[ $2 == "$3" ]]; then PASS=$((PASS+1)); else FAILS+=("$1: expected [$2], got [${3:0:300}]"); fi; }
has() { if [[ $3 == *"$2"* ]]; then PASS=$((PASS+1)); else FAILS+=("$1: [$2] not in [${3:0:300}]"); fi; }

[[ -d $W ]] && find "$W" -mindepth 1 -delete
mkdir -p "$W/bin" "$W/repo"
export W PATH=$W/bin:$PATH GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
cat > "$W/bin/gh" <<'S'
#!/bin/bash
case "$1 $2" in
  "auth status") [[ -z ${GH_OUT:-} ]] ;;
  "pr list") cat "$W/open" 2>/dev/null; exit 0 ;;
  "pr create") [[ -z ${PR_FAIL:-} ]] || exit 1; echo "$*" >> "$W/created"; echo https://x/pull/1 | tee "$W/open" ;;
  *) exit 9 ;;
esac
S
printf '#!/bin/bash\n[[ -z ${LEAK:-} ]]\n' > "$W/bin/gitleaks"; chmod 755 "$W/bin/"*
git init -q --bare -b main "$W/hub.git"
cd "$W/repo" || exit 1
git init -q -b main && git config user.name test && git config user.email test@localhost
cp "$T/../publish.sh" .; cp "$T/../.gitleaks.toml" .; echo state/ > .gitignore
echo 1 > code; git add -A; git commit -qm "private one"; git tag -a fix1 -m x
git remote add public "$W/hub.git"
base=$(git commit-tree 'HEAD^{tree}' -m snapshot); git update-ref refs/heads/public "$base"
git push -q public refs/heads/public:refs/heads/main
cat > "$W/hub.git/hooks/pre-receive" <<'S'
#!/bin/bash
while read -r _ _ r; do [[ $r != refs/heads/main || -n $MERGE ]] || { echo "main needs a PR"; exit 1; }; done
S
chmod 755 "$W/hub.git/hooks/pre-receive"
hub() { git -C "$W/hub.git" "$@"; }
created() { wc -l < "$W/created" 2>/dev/null || echo 0; }
pub() { ./publish.sh "$@" 2>&1; }
next() { echo "$1" > code; git commit -qam "private $1"; git tag -a "fix$1" -m x; }

has "same code: nothing to do" "already has this code" "$(pub)"
next 2
has "unknown option: usage" "usage:" "$(pub --chekc)"
has "--check: scans" "scan clean" "$(pub --check)"
has "a leak: refused" "nothing published" "$(LEAK=1 pub)"
has "gh signed out: refused" "not signed in" "$(GH_OUT=1 pub)"
echo dirty >> code; has "uncommitted: refused" "uncommitted" "$(pub)"; git checkout -q code
eq "refusals: nothing pushed" main "$(hub branch --format='%(refname:short)')"
has "PR fails: says so" "couldn't be opened" "$(PR_FAIL=1 pub)"
one=$(hub rev-parse publish-fix2)
has "retry: opens the PR" "done -> https://x/pull/1" "$(pub)"
eq "retry: the same snapshot" "$one" "$(hub rev-parse publish-fix2)"
eq "one PR" 1 "$(created)"
has "the PR goes into main" "--base main --head publish-fix2" "$(cat "$W/created")"
eq "main is untouched" "$base" "$(hub rev-parse main)"
eq "the snapshot has the committed files" "$(git rev-parse 'HEAD^{tree}')" "$(hub rev-parse 'publish-fix2^{tree}')"
eq "one commit on GitHub's main" "$base" "$(hub rev-parse publish-fix2^)"
eq "no private commit message leaves" 0 "$(hub log --all --format=%B | grep -c private)"
eq "no tags leave" "" "$(hub tag)"
echo 2b > code; git commit -qam "private 2b"
has "open PR: updated" "done -> https://x/pull/1" "$(pub)"
eq "open PR: no second one" 1 "$(created)"
eq "open PR: stacked on the last snapshot" "$one" "$(hub rev-parse publish-fix2^)"

# merged with a merge commit, then a new version
m=$(git commit-tree 'refs/heads/public^{tree}' -p "$base" -p refs/heads/public -m merge)
MERGE=1 git push -q public "$m:refs/heads/main"; rm -f "$W/open"
next 3; pub >/dev/null
eq "after a merge: on top of it" "$m" "$(hub rev-parse publish-fix3^)"
# squash-merged: "public" is no longer an ancestor or descendant of main
sq=$(git commit-tree 'refs/heads/public^{tree}' -p "$m" -m squash)
MERGE=1 git push -q public "$sq:refs/heads/main"; rm -f "$W/open"
next 4; pub >/dev/null
eq "after a squash merge: on top of it" "$sq" "$(hub rev-parse publish-fix4^)"

# review fixes made on GitHub and merged there must not be undone
git clone -q "$W/hub.git" "$W/web"; ( cd "$W/web" && git config user.name w && git config user.email w@localhost &&
  echo review > code && git commit -qam review && MERGE=1 git push -q origin HEAD:main ); rm -f "$W/open"
next 5; before=$(git rev-parse refs/heads/public)
has "changes only on GitHub: refused" "would undo them" "$(pub)"
eq "changes only on GitHub: nothing pushed" "" "$(hub branch --list publish-fix5)"
eq "changes only on GitHub: public kept" "$before" "$(git rev-parse refs/heads/public)"
has "--imported: goes ahead" "done ->" "$(pub --imported)"
# commits added to the PR branch on GitHub are never overwritten
( cd "$W/web" && git fetch -q && git checkout -q publish-fix5 && echo more > code && git commit -qam more && git push -q origin publish-fix5 )
theirs=$(hub rev-parse publish-fix5); before=$(git rev-parse refs/heads/public)
echo 5b > code; git commit -qam "private 5b"
has "PR branch moved: refused" "the push failed" "$(pub --imported)"
eq "PR branch moved: kept" "$theirs" "$(hub rev-parse publish-fix5)"
eq "PR branch moved: public put back" "$before" "$(git rev-parse refs/heads/public)"

echo "$PASS passed, ${#FAILS[@]} failed  (publish.sh)"
for f in "${FAILS[@]}"; do echo "  FAIL: $f"; done
(( ${#FAILS[@]} == 0 ))
