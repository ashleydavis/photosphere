# create-worktree.sh

Creates a git worktree of this repository and gets it ready to build and test. It is the only way worktrees are created here, because a worktree under `.claude/worktrees` with no `node_modules` of its own builds with the main checkout's packages: packages resolve from the `node_modules` of any parent directory.

## Using it

```
bash scripts/create-worktree.sh <branch> <name>
```

Run it from the checkout whose branch the new one is made from. It runs these steps in order and stops at the first one that fails, naming the step:

1. `git worktree add -b <branch> .claude/worktrees/<name> <current branch>`
2. `mise trust` on the worktree's `mise.toml`
3. `mise install` in the worktree
4. `bun install` in the worktree
5. `bun run compile` in the worktree

When a step fails, the worktree is left as far as the setup got. Fix the error and run the remaining steps in the worktree.

## Arguments

- `<branch>`: the new branch the worktree checks out, made from the branch checked out where the script is run.
- `<name>`: the worktree's directory under `.claude/worktrees`.
