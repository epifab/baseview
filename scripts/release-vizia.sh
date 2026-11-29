#!/usr/bin/env bash
# Cut the vizia flavour of a release: tag vX.Y.Z with the package renamed
# to `baseview`, tagged vizia/vX.Y.Z and pushed.
#
# vizia pins `baseview` by git URL, and cargo applies a [patch] only when
# the patch's package name matches the one requested, so a vizia consumer
# (truce-vizia) can swap this fork in only under the name `baseview`,
# which the crates.io package can't use. Each release therefore gets a
# renamed twin on a tag, for the consumer's [patch] to pin:
#
#   [patch."https://github.com/vizia/baseview.git"]
#   baseview = { git = "https://github.com/truce-audio/baseview.git", tag = "vizia/vX.Y.Z" }
#
# Usage:
#   scripts/release-vizia.sh [vX.Y.Z] [--no-push]
#
# The release tag defaults to Cargo.toml's version and must exist. The
# twin is built in a temporary worktree and checked with `cargo check`
# before it's tagged. Idempotent: an existing vizia tag is checked, not
# recreated. scripts/release.sh runs this after pushing the release tag;
# --no-push makes the tags locally and pushes nothing.
#
# The `baseview-truce-vizia` branch follows the latest twin for anyone
# tracking it by branch. Before the branch first moves off a commit with
# no vizia tag, that commit is tagged (vizia/v<its version>), so a
# lockfile pinned to it through the branch keeps resolving.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

cd "$(git rev-parse --show-toplevel)"

remote=truce
branch=baseview-truce-vizia

push=1
tag=""
for arg in "$@"; do
    case "$arg" in
        --no-push) push=0 ;;
        v*) tag="$arg" ;;
        *)
            echo "Usage: scripts/release-vizia.sh [vX.Y.Z] [--no-push]"
            exit 1
            ;;
    esac
done
if [[ -z "$tag" ]]; then
    tag="v$(awk -F\" '/^version = "/ { print $2; exit }' Cargo.toml)"
fi
vizia_tag="vizia/$tag"

if ! release=$(git rev-parse -q --verify "$tag^{commit}"); then
    echo "No release tag $tag. Run scripts/release.sh first."
    exit 1
fi

# The version a commit declares in its Cargo.toml.
version_at() {
    git show "$1:Cargo.toml" | awk -F\" '/^version = "/ { print $2; exit }'
}

# --- The renamed twin ----------------------------------------------------------

if twin=$(git rev-parse -q --verify "$vizia_tag^{commit}"); then
    if [[ "$(git rev-parse "$twin^")" != "$release" ]]; then
        echo "$vizia_tag exists but isn't $tag plus the rename. Check it by hand."
        exit 1
    fi
    echo "$vizia_tag already exists. Skipping the build."
else
    # Build the twin against the repo's own target dir, so its
    # dependencies aren't rebuilt from scratch every release.
    export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
    worktree=$(mktemp -d "${TMPDIR:-/tmp}/baseview-vizia.XXXXXX")
    trap 'git worktree remove --force "$worktree" >/dev/null 2>&1 || true' EXIT
    git worktree add --quiet --detach "$worktree" "$tag"

    (
        cd "$worktree"

        # The package, then each example's dependency on it.
        if [[ "$(grep -c '^name = "baseview-truce"$' Cargo.toml)" != 1 ]]; then
            echo "Cargo.toml has no single 'name = \"baseview-truce\"' line to rename."
            exit 1
        fi
        perl -0pi -e 's/^name = "baseview-truce"\n/# The vizia flavour of this release (scripts\/release-vizia.sh), named\n# `baseview` so a [patch] on the baseview vizia pins can substitute it.\n# Never published.\nname = "baseview"\n/m' Cargo.toml
        renamed=0
        for manifest in examples/*/Cargo.toml; do
            if grep -q 'package = "baseview-truce", ' "$manifest"; then
                perl -pi -e 's/package = "baseview-truce", //' "$manifest"
                renamed=$((renamed + 1))
            fi
        done
        # Comments may still mention the crates.io name; code mustn't.
        if leftover=$(grep -rnE --include=Cargo.toml '^[^#]*baseview-truce' .); then
            echo "A manifest still names baseview-truce after the rename:"
            echo "$leftover"
            exit 1
        fi
        echo "Renamed the package and $renamed example dependencies."

        echo "Checking the renamed tree..."
        "$CARGO" check --quiet --workspace --all-targets --all-features

        git add -u
        git commit --quiet -m "Rename the package to baseview for vizia ($tag)" -m \
            "The vizia flavour of $tag, for a [patch] on vizia's pinned baseview.
Tagged $vizia_tag by scripts/release-vizia.sh; never published."
        git tag -a "$vizia_tag" -m "vizia flavour of $tag (package renamed to baseview)"
    )
    twin=$(git rev-parse "$vizia_tag^{commit}")
    echo "Tagged $vizia_tag."
fi

# --- Keep the branch's old tip reachable ---------------------------------------

old_tip=""
if git fetch --quiet "$remote" "refs/heads/$branch" 2>/dev/null; then
    old_tip=$(git rev-parse FETCH_HEAD)
fi
# The old tip's vizia tag: one it already has, or a new one. Either way it
# is pushed below - a tag that exists only locally (say, from an earlier
# --no-push run) would otherwise leave the tip unreferenced on the remote
# once the branch moves.
keep_tag=""
if [[ -n "$old_tip" && "$old_tip" != "$twin" ]]; then
    tip_tags=$(git tag --points-at "$old_tip" --list 'vizia/*')
    keep_tag=${tip_tags%%$'\n'*}
    if [[ -z "$keep_tag" ]]; then
        keep_tag="vizia/v$(version_at "$old_tip")"
        if existing=$(git rev-parse -q --verify "$keep_tag^{commit}"); then
            if [[ "$existing" != "$old_tip" ]]; then
                echo "$keep_tag exists at another commit; can't tag $branch's tip with it."
                exit 1
            fi
        else
            git tag -a "$keep_tag" "$old_tip" -m "Former $branch tip, kept for lockfiles that pinned it"
            echo "Tagged $branch's current tip as $keep_tag."
        fi
    fi
fi

# --- Push --------------------------------------------------------------------

if (( ! push )); then
    echo
    echo "Made $vizia_tag${keep_tag:+ and $keep_tag} locally (--no-push). To publish:"
    echo "  scripts/release-vizia.sh $tag"
    exit 0
fi

echo "Pushing to $remote..."
if [[ -n "$keep_tag" ]]; then
    git push "$remote" "refs/tags/$keep_tag"
fi
git push "$remote" "refs/tags/$vizia_tag"
git push --force-with-lease="refs/heads/$branch:$old_tip" "$remote" "$twin:refs/heads/$branch"

echo
echo "Released $vizia_tag; $branch now follows it."
