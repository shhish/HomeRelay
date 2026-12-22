# HomeRelay agent notes

This repository is public. Never commit personal values: names, emails, home IPs or host names, signing team IDs, tokens. Put machine-specific settings in `Config/Local.xcconfig` or environment variables; both stay out of git. If `AGENTS.local.md` exists, read it too: it holds the owner's local notes.

- `docs/API.md` is the contract for clients. Keep it in sync with `Packages/HomeRelayCore` and don't rename wire fields casually.
- `docs/DESIGN.md` records what's in and out of scope.
- Run `cd Packages/HomeRelayCore && swift test` after changes. `scripts/smoke.py` checks a running instance; only use `--write` on an accessory that's fine to toggle.
- Never print, log or commit token values.
- Publishing: this repo is mirrored to GitHub by CI after every push to `main` and every `v*` tag, so anything that reaches `main` is public at once. Never push to GitHub directly. Pull requests land fast-forward only, so a merge commit with a private identity can't reach `main`. When `main` has moved, rebase the branch in a checkout that commits with the public identity, not with the server's update button.
- Commit subjects use Conventional Commits, because every commit goes public as written: `type(scope): what changed`, at most 72 characters, no final period (`feat(bridge): publish States into Apple Home`, `fix(core): reuse no seq after restart`). Types: feat, fix, perf, refactor, docs, test, build, ci, chore, style, revert. Release commits are `chore(release): v1.2.0`. The commit-msg hook checks it.
- **README:** it is the front page, written for people, not agents. Lead with what it does (a picture, a "you say → what happens" table, the real integrations by name), keep it short, and fold setup and development detail into `<details>` or `docs/`. Add each user-visible feature to it in the same change.
