#!/usr/bin/env bash
# Creates a git worktree of this repository at .claude/worktrees/<name>, on a new branch made from
# the branch checked out where the script is run, and gets it ready to build and test: it trusts and
# installs the worktree's mise tools, installs its packages and compiles its TypeScript.
#
# A worktree with no node_modules of its own still builds, because Bun and Vite resolve packages
# from the node_modules of any parent directory, and a worktree under .claude/worktrees sits inside
# the main checkout. It then builds with the main checkout's packages. Doing every step here gives
# the worktree its own. See create-worktree.md.
#
# Usage: scripts/create-worktree.sh <branch> <name>
#   <branch>   The new branch the worktree checks out.
#   <name>     The worktree's directory under .claude/worktrees.
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "Usage: scripts/create-worktree.sh <branch> <name>" >&2
    echo "  <branch>   The new branch the worktree checks out." >&2
    echo "  <name>     The worktree's directory under .claude/worktrees." >&2
    exit 2
fi

NEW_BRANCH="$1"
WORKTREE_NAME="$2"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKTREE_DIR="$REPO_DIR/.claude/worktrees/$WORKTREE_NAME"

BASE_BRANCH="$(git -C "$REPO_DIR" branch --show-current)"
if [ -z "$BASE_BRANCH" ]; then
    echo "ERROR: $REPO_DIR has no branch checked out (a detached HEAD), so there is no branch to make $NEW_BRANCH from. Check out a branch and run this again." >&2
    exit 1
fi

# Runs one step of the setup and stops the script when it fails, naming the step and the worktree,
# so the reader knows how far the setup got and where to carry on from.
run_step() {
    local step_name="$1"
    shift
    echo "==> $step_name"
    if ! "$@"; then
        echo "ERROR: $step_name failed in $WORKTREE_DIR. Fix the error above, then run the remaining steps in that directory." >&2
        exit 1
    fi
}

run_step "git worktree add" git -C "$REPO_DIR" worktree add -b "$NEW_BRANCH" "$WORKTREE_DIR" "$BASE_BRANCH"
run_step "mise trust" mise trust "$WORKTREE_DIR/mise.toml"
run_step "mise install" env -C "$WORKTREE_DIR" mise install
run_step "bun install" env -C "$WORKTREE_DIR" mise exec -- bun install
run_step "bun run compile" env -C "$WORKTREE_DIR" mise exec -- bun run compile

echo "Created $WORKTREE_DIR on branch $NEW_BRANCH, made from $BASE_BRANCH."
