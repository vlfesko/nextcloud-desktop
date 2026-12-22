#!/bin/zsh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Brings a version of the official client into MacCloud, on a branch of its own.
#
#   update_maccloud.sh            what is new upstream, and which files would conflict; changes nothing
#   update_maccloud.sh <ref>      merge a tag or branch of upstream (v36.0.0, master) into update/<ref>, then test
#
# The branch `packages` stays as it is until the update is reviewed, tried with a test account and merged by hand.
set -u
cd ${0:A:h:h:h}
B=${NCFORK_BUILD:-$HOME/Library/Caches/nextcloud-desktop-build}
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream https://github.com/nextcloud/desktop.git
git fetch --quiet --no-tags upstream '+refs/heads/master:refs/remotes/upstream/master' || exit 1

conflicts() { git merge-tree --write-tree --name-only --no-messages packages $1 2>/dev/null | tail -n +2; }

if [ $# = 0 ]; then
  echo "Releases:"; git ls-remote --tags --refs upstream 'v*' | sed 's#.*/##' | grep -vE 'rc|beta|daily' | sort -V | tail -4
  echo "New on master since the last update: $(git rev-list --count packages..upstream/master) commits"
  echo "Files which would conflict with master:"; conflicts upstream/master
  echo "Packages upstream (nextcloud/desktop#11615): $(gh pr view 11615 -R nextcloud/desktop --json state --jq .state 2>/dev/null || echo unknown)"
  exit
fi

[ -z "$(git status --porcelain)" ] || { echo "Commit or drop your changes first."; exit 1; }
git fetch --quiet --no-tags upstream $1 || exit 1
new=$(git rev-parse FETCH_HEAD)
git config rerere.enabled true   # a conflict solved once is solved the same way next time
git switch --quiet --create update/${1//\//-} packages || exit 1
if ! git merge --no-edit -m "Merge $1 of the official client" $new; then
  echo; echo "Solve these, then git commit, then run the tests (FORK.md, Updating):"; git diff --name-only --diff-filter=U
  exit 1
fi
cd shell_integration/MacOSX/NextcloudFileProviderKit && swift test --scratch-path $B/kit
