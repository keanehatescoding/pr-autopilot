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
  "pr list") echo "$*" >> "$W/listed"; [[ -s $W/open ]] || echo '[]' > "$W/open"
    f=. l=30; while (($#)); do [[ $1 != --jq ]] || f=$2; [[ $1 != --limit ]] || l=$2; shift; done
    jq --argjson l "$l" '.[:$l]' "$W/open" | jq -r "$f" ;;
  "pr create") [[ -z ${PR_FAIL:-} ]] || exit 1; echo "$*" >> "$W/created"
    while [[ $1 != --head ]]; do shift; done
    printf '[{"url":"https://x/pull/1","headRefName":"%s","isCrossRepository":false}]' "$2" > "$W/open"; echo https://x/pull/1 ;;
  *) exit 9 ;;
esac
S
printf '#!/bin/bash\n[[ -z ${MEANWHILE:-} ]] || { echo unscanned > code; git commit -qam unscanned; }\n[[ -z ${LEAK:-} ]]\n' > "$W/bin/gitleaks"; chmod 755 "$W/bin/"*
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
# commits added to the PR branch on GitHub are never overwritten, and are built on once they are here
( cd "$W/web" && git fetch -q && git checkout -q publish-fix5 && echo more > code && git commit -qam more && git push -q origin publish-fix5 )
theirs=$(hub rev-parse publish-fix5); before=$(git rev-parse refs/heads/public)
echo 5b > code; git commit -qam "private 5b"
out=$(pub)
has "PR branch moved: refused" "GitHub's publish-fix5 has changes" "$out"
eq "PR branch moved: main, imported before, is not asked about again" 0 "$(grep -c "GitHub's main has" <<<"$out")"
( cd "$W/web" && git checkout -q --detach origin/main && echo hot > code && git commit -qam hot && MERGE=1 git push -q origin HEAD:main )
out=$(pub)
has "both moved: the PR branch is named" "GitHub's publish-fix5 has changes" "$out"
has "both moved: main is named too" "GitHub's main has changes" "$out"
eq "PR branch moved: kept" "$theirs" "$(hub rev-parse publish-fix5)"
eq "PR branch moved: public kept" "$before" "$(git rev-parse refs/heads/public)"
has "PR branch imported: updated" "done ->" "$(pub --imported)"
eq "PR branch imported: on top of it" "$theirs" "$(hub rev-parse publish-fix5^)"
# main moved on while the PR is open: the snapshot joins both
tip=$(hub rev-parse publish-fix5); b=$(hub rev-parse main)
m=$(git commit-tree "$b^{tree}" -p "$b" -m other); MERGE=1 git push -q public "$m:refs/heads/main"
echo 5c > code; git commit -qam "private 5c"; pub >/dev/null; pub --imported >/dev/null
eq "main moved: joins the PR and main" "$tip $m" "$(hub log -1 --format=%P publish-fix5)"
# a refused push puts "public" back
echo 5d > code; git commit -qam "private 5d"; before=$(git rev-parse refs/heads/public)
printf '#!/bin/bash\nexit 1\n' > "$W/hub.git/hooks/update"; chmod 755 "$W/hub.git/hooks/update"
has "push fails: says so" "the push failed" "$(pub --imported)"
eq "push fails: public put back" "$before" "$(git rev-parse refs/heads/public)"
rm "$W/hub.git/hooks/update"; pub --imported >/dev/null

# squash-merged with its branch left behind, and more work under the same version
b=$(hub rev-parse main); sq=$(git commit-tree 'refs/heads/public^{tree}' -p "$b" -m squash)
MERGE=1 git push -q public "$sq:refs/heads/main"; left=$(hub rev-parse publish-fix5)
echo 5e > code; git commit -qam "private 5e"
printf '[{"url":"https://x/evil","headRefName":"publish-fix5","isCrossRepository":true}]' > "$W/open"
out=$(pub)
has "squash-merged, branch kept: a fresh branch" "to publish-fix5-2" "$out"
eq "a fork's PR of that name is not ours" 0 "$(grep -c evil <<<"$out")"
eq "fresh branch: on GitHub's main" "$sq" "$(hub rev-parse publish-fix5-2^)"
eq "fresh branch: the old one is untouched" "$left" "$(hub rev-parse publish-fix5)"
echo 5f > code; git commit -qam "private 5f"
has "fresh branch: its open PR is reused" "to publish-fix5-2" "$(pub)"

# a failed PR after --imported: the retry it names works
rm -f "$W/open"; ( cd "$W/web" && git fetch -q && git checkout -q --detach origin/main && echo r2 > code && git commit -qam r2 && MERGE=1 git push -q origin HEAD:main )
next 6; pub >/dev/null; has "PR fails after --imported: the retry keeps it" "run again: ./publish.sh --imported" "$(PR_FAIL=1 pub --imported)"
has "that retry opens the PR" "done ->" "$(pub --imported)"
# a revert made on GitHub has files that were here once: that is not an import
merge() { local b; b=$(hub rev-parse main); MERGE=1 git push -q public "$(git commit-tree "$1^{tree}" -p "$b" -m "$2"):refs/heads/main"; rm -f "$W/open"; }
a=$(git rev-parse HEAD); merge refs/heads/public squash
next 7; pub >/dev/null; merge refs/heads/public squash; merge "$a" revert
next 8
has "a revert on GitHub: refused" "would undo them" "$(pub)"
eq "a revert on GitHub: nothing pushed" "" "$(hub branch --list 'publish-fix8*')"
git checkout -q "$a" -- code; git commit -qm "private revert"; echo 8b > code; git commit -qam "private 8b"
has "a revert committed here too: goes ahead" "done ->" "$(pub)"
merge refs/heads/public squash

# the reverted files in a local topic, merged with nothing taken from it, are not an import either
next 10; a=$(git rev-parse HEAD); next 11
git checkout -q -b topic "$a"; git commit -q --allow-empty -m "private topic"; git checkout -q main
pub >/dev/null; merge refs/heads/public squash; merge "$a" revert
next 12; git merge -q -s ours -m "private merge" topic
has "a revert, its files in a merged topic: refused" "would undo them" "$(pub)"
eq "a revert, its files in a merged topic: nothing pushed" "" "$(hub branch --list publish-fix12)"
pub --imported >/dev/null; merge refs/heads/public squash

# an older snapshot of ours, merged while a newer one is pending
next 13; pub >/dev/null; rm -f "$W/open"; s13=$(git rev-parse refs/heads/public)
next 14; pub >/dev/null; rm -f "$W/open"; b=$(hub rev-parse main)
at() { MERGE=1 git push -qf public "$1:refs/heads/main"; }   # set GitHub's main
m=$(git commit-tree "$s13^{tree}" -p "$b" -p "$s13" -m merge); sq=$(git commit-tree "$s13^{tree}" -p "$b" -m squash)
back=$(git commit-tree "$b^{tree}" -p "$m" -m revert); edit=$(git commit-tree "$(git rev-parse "$theirs^{tree}")" -p "$m" -m edit)
again=$(git commit-tree "$s13^{tree}" -p "$edit" -m again)
next 15; keep=$(git rev-parse refs/heads/public)
at "$back"; has "older snapshot merged, then reverted: refused" "would undo them" "$(pub)"
at "$edit"; has "older snapshot merged, then edited: refused" "would undo them" "$(pub)"
at "$again"; has "older snapshot merged, edited and put back: refused" "would undo them" "$(pub)"
at "$sq"; has "older snapshot squash-merged late: goes ahead" "done ->" "$(pub)"
rm -f "$W/open"; hub branch -qD publish-fix15; git update-ref refs/heads/public "$keep"
at "$m"; has "older snapshot merged late: goes ahead" "done ->" "$(pub)"
merge refs/heads/public squash

# a version with regex characters still finds its open PR
echo 9 > code; git commit -qam "private 9"; git tag -a v1.0.0+1 -m x; pub >/dev/null
( cd "$W/web" && git fetch -q && git checkout -q publish-v1.0.0_1 && echo r9 > code && git commit -qam r9 && git push -q origin publish-v1.0.0_1 )
echo 9b > code; git commit -qam "private 9b"
has "regex characters in the version: the open PR is seen" "GitHub's publish-v1.0.0_1 has changes" "$(pub)"
eq "regex characters in the version: no second branch" "" "$(hub branch --list 'publish-v1.0.0_1-2')"

# a private revert to GitHub's code while the PR is open: the PR must not keep the reverted change
pub --imported >/dev/null; merge refs/heads/public squash
next 20; pub >/dev/null; a=$(git rev-parse HEAD~); git checkout -q "$a" -- code; git commit -qm "private undo"
has "undone while the PR is open: says so" "changes nothing now" "$(pub)"
eq "undone while the PR is open: the PR is emptied" "$(hub rev-parse 'main^{tree}')" "$(hub rev-parse 'publish-fix20^{tree}')"
tip=$(hub rev-parse publish-fix20); pub >/dev/null
eq "undone while the PR is open: a rerun adds nothing" "$tip" "$(hub rev-parse publish-fix20)"
rm -f "$W/open"; has "undone and the PR closed: nothing to do" "already has this code" "$(pub)"

# this version's PR comes after hundreds of others
next 21; pub >/dev/null; n=$(created)
jq '[range(1500) | {url: "https://x/o/\(.)", headRefName: "other-\(.)", isCrossRepository: false}] + .' "$W/open" > "$W/many"; mv "$W/many" "$W/open"
echo 21b > code; git commit -qam "private 21b"; pub >/dev/null
eq "many open PRs: ours is still found" "$n" "$(created)"
merge refs/heads/public squash

# publish-fix22-2 is fix22's second branch, not the first of a version named fix22-2
next 22; pub >/dev/null; merge refs/heads/public squash
echo 22b > code; git commit -qam "private 22b"; pub >/dev/null
tip=$(hub rev-parse publish-fix22-2)
next 22-2; has "a version named like a branch suffix: its own branch" "to publish-fix22-2-2" "$(PR_FAIL=1 pub)"
eq "a version named like a branch suffix: the other PR is kept" "$tip" "$(hub rev-parse publish-fix22-2)"
rm -f "$W/open"; has "a version named like a branch suffix: also with that PR closed" "to publish-fix22-2-2" "$(pub)"
echo 22c > code; git commit -qam "private 22c"
has "a version named like a branch suffix: its PR is reused" "to publish-fix22-2-2" "$(pub)"
# a new tag on the code of a pending PR
git tag -a fix23 -m x; rm -f "$W/open"; pub >/dev/null; n=$(created); pub >/dev/null
eq "a new version of the same code: its PR is found again" "$n" "$(created)"

# awk takes the version 0 for false; fix23's snapshot is still pending under it
echo 24 > code; git commit -qam "private 24"; git tag -a 0 -m x; rm -f "$W/open"; pub >/dev/null; n=$(created)
echo 24b > code; git commit -qam "private 24b"
has "version 0: its PR is reused" "to publish-0"$'\n' "$(pub)"
eq "version 0: no second PR" "$n" "$(created)"

# a second run while the first one's push hangs and then fails; the hook's child outlives the push
echo 25 > code; git commit -qam "private 25"; before=$(git rev-parse refs/heads/public); rm -f "$W/in" "$W/go"
cat > "$W/hub.git/hooks/update" <<'S'
#!/bin/bash
[[ ! -e $W/in ]] || exit 0
sleep 20 >/dev/null 2>&1 & echo $! > "$W/child"
touch "$W/in"; for ((i=0; i<200; i++)); do [[ -e $W/go ]] && break; sleep 0.05; done; exit 1
S
chmod 755 "$W/hub.git/hooks/update"
pub > "$W/first" & first=$!
for ((i=0; i<200; i++)); do [[ -e $W/in ]] && break; sleep 0.05; done
has "a second run at the same time: refused" "another publish is running" "$(pub)"
has "a second run at the same time: --check still works" "scan clean" "$(pub --check)"
touch "$W/go"; wait "$first"
has "the first run: its push failed" "the push failed" "$(cat "$W/first")"
eq "the first run: public put back" "$before" "$(git rev-parse refs/heads/public)"
has "after it: the lock is free" "done ->" "$(pub)"
eq "after it: public is what was published" "$(hub rev-parse publish-0)" "$(git rev-parse refs/heads/public)"
kill "$(cat "$W/child")" 2>/dev/null; rm "$W/hub.git/hooks/update"

# a commit made while the scan runs was not scanned
echo 26 > code; git commit -qam "private 26"
has "a commit during the scan: the run goes on" "done ->" "$(MEANWHILE=1 pub)"
eq "a commit during the scan: only the scanned one is published" 26 "$(hub show publish-0:code)"
has "a commit during the scan: published by the next run" "done ->" "$(pub)"
eq "a commit during the scan: then it is there" unscanned "$(hub show publish-0:code)"

# --imported vouches only for the commits a refusal named
merge refs/heads/public squash; pub >/dev/null
web() { ( cd "$W/web" && git fetch -q && git checkout -q --detach origin/main && echo "$1" > "$2" && git add -A && git commit -qm "$1" && MERGE=1 git push -q origin HEAD:main ); }
web A fileA; next 30
has "--imported before any refusal: refused" "would undo them" "$(pub --imported)"
echo A > fileA; git add fileA; git commit -qm "private import A"; web B fileB
out=$(pub --imported)
has "--imported, GitHub moved on since: refused" "would undo them" "$out"
has "--imported, GitHub moved on since: names the new commit" "git diff $(hub rev-parse main) HEAD" "$out"
eq "--imported, GitHub moved on since: nothing pushed" "" "$(hub branch --list publish-fix30)"
echo B > fileB; git add fileB; git commit -qm "private import B"
has "--imported, all of it brought here: goes ahead" "done ->" "$(pub --imported)"
merge refs/heads/public squash

# a version with a "/" next to a branch named like its first part
next 31; pub >/dev/null; merge refs/heads/public squash
echo 31a > code; git commit -qam "private 31a"; pub >/dev/null; rm -f "$W/open"   # takes publish-fix31-2
echo 31b > code; git commit -qam "private 31b"; git tag -a fix31-2/sub -m x
has "a slash in the version: published" "done ->" "$(pub)"
eq "a slash in the version: its branch" "$(git rev-parse 'HEAD^{tree}')" "$(hub rev-parse 'publish-fix31-2_sub^{tree}')"
n=$(created); echo 31c > code; git commit -qam "private 31c"; pub >/dev/null
eq "a slash in the version: its PR is reused" "$n" "$(created)"

eq "every gh call names the public repo" "" "$(cat "$W/listed" "$W/created" | grep -v -- '--repo pub/hub ')"

echo "$PASS passed, ${#FAILS[@]} failed  (publish.sh)"
for f in "${FAILS[@]}"; do echo "  FAIL: $f"; done
(( ${#FAILS[@]} == 0 ))
