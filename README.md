# release-action

Composite GitHub Action that creates the next `vX.Y.Z` GitHub release with auto-generated release notes, and can move a floating major tag (`v1`) for action repos. Extracted from the duplicated `Create GitHub release` block in the homelab's `*-docker` build workflows.

## What it does

1. Reads the repo's latest release (`initial-version` only if there is **none**, i.e. HTTP 404; any other error fails the step).
2. Bumps it: `patch` (default), `minor` (resets patch) or `major` (resets both). Refuses a latest tag that isn't a clean `vX.Y.Z`.
3. Reads whether that version already has a tag or a release, then creates the release at the workflow's commit with auto-generated release notes. It finishes a half-made release and refuses anything else that exists ([If creating the release fails](#if-creating-the-release-fails)).
4. With `move-major-tag: true`, points `v<MAJOR>` at the same commit, creating it if absent. A `major` bump therefore creates `v2` and leaves `v1` where it is.

Pairs with the homelab's image-tagging convention: git tags use `vX.Y.Z`, Docker image tags use `X.Y.Z` (the `docker/metadata-action` `type=semver,pattern={{version}}` default strips the `v`).

## Usage

```yaml
- name: Generate app token
  id: app-token
  uses: actions/create-github-app-token@v3
  with:
    app-id: ${{ vars.CICD_APP_ID }}
    private-key: ${{ secrets.CICD_APP_PRIVATE_KEY }}

- name: Auto-bump release
  uses: dvystrcil/release-action@v1
  with:
    token: ${{ steps.app-token.outputs.token }}
```

## Inputs

| Name | Required | Default | Description |
| --- | --- | --- | --- |
| `token` | yes | — | GitHub token with `contents: write`. Typically minted via `actions/create-github-app-token@v3` from the homelab CICD App; a `secrets.GITHUB_TOKEN` also works for same-repo releases. |
| `initial-version` | no | `v0.0.0` | The starting tag when the repo has no prior releases. A `patch` bump makes the first release `v0.0.1`. |
| `bump` | no | `patch` | `patch`, `minor` or `major`. |
| `move-major-tag` | no | `false` | `true` for action repos whose consumers pin `@v1`: moves (or creates) `v<MAJOR>` to the release commit. |
| `target` | no | workflow commit | Commit SHA to release. |
| `create-release` | no | `true` | `false`: create no release, only deploy `version`. |
| `version` | no | the release just created | Tag to deploy (`vX.Y.Z` or `X.Y.Z`). |
| `deploy-repo` | no | — | `owner/name` of the kustomize deploy repo. Empty: no deploy. |
| `deploy-images` | no | — | Image names whose `newTag` moves. Each must appear in the deploy repo. |
| `deploy-token` | no | `token` | `contents: write` (+ `pull-requests: write` for the kill switch) on `deploy-repo`. |
| `auto-deploy` | no | `true` | Kill switch: `false` opens a bump PR instead. Pass `${{ vars.AUTO_DEPLOY }}`. |
| `tag-suffix` | no | (empty) | A fixed build suffix on every tag, e.g. `-rocm-homelab`. Versions and deployed tags must be `X.Y.Z<suffix>`. |

## Outputs

| Name | Description |
| --- | --- |
| `tag` | The release created, or the one that already existed for this commit, e.g. `v1.2.3`. |
| `major-tag` | The floating tag moved, e.g. `v1`. Empty unless `move-major-tag`. |
| `deploy-result` | `committed`, `noop` (deploy repo already at or past it), `pr` (kill switch), or empty. |

## If creating the release fails

GitHub can answer `POST /releases` with a 5xx and still create the tag, the release, or both. After a 5xx or no answer, the action waits 10 seconds, reads what exists, and tries again only if there is still no release, 3 tries at most. A 4xx is never retried. What it finds for the new version decides, on the first try and on a re-run:

| Tag | Release | Result |
| --- | --- | --- |
| none | none | Creates the release (the normal case). |
| this commit | none | Half made: creates the release for the tag. |
| this commit | published | Creates nothing; goes on (outputs, major tag, deploy). |
| another commit | none | Refuses, and prints the command that finishes that release. |
| another commit | published | Refuses. Another run took the version: re-run. |
| none | published | Refuses: the release's commit is unknown. |
| any | draft or prerelease | Refuses: a person may have made it on purpose. |

It never moves or deletes a version tag and never creates a second release for a version. An annotated tag is followed to its commit. If any of these reads fails, the step fails.

For a tag on another commit, **first** make sure that no other run is still releasing that version and that nobody made the tag on purpose. Then:

1. Re-run the failed run for that commit, or run `gh release create <tag> --repo <owner/name> --verify-tag --generate-notes --notes-start-tag <previous release>`.
2. Re-run the run that was refused.

## Deploy: merge = release = deploy

With `deploy-repo` set, the released tag is committed **straight to the deploy repo's `main`** (no bump PR). See [homelab#2320](https://github.com/dvystrcil/homelab/issues/2320). `deploy.py` does it, and each guard below has a test in `tests/test_deploy.py`:

- **newTag lines only.** It edits the `newTag:` under `- name: <image>` in every `kustomization.yaml` that lists the image, as a text edit, never a YAML round-trip. `git diff -U0` must then show only paired `newTag:` lines.
- **Validation.** It renders every kustomize root (bases and Components excluded, as kustomize-validate-action does) before and after the edit. Every render must succeed, the renders may differ only in image references, and at least one must change. main already passed the deploy repo's required `manifests` check, so an image-only render diff cannot break the schema.
- **Image references in other fields.** A changed render line passes if it is an `image:` line, or if the only difference from the line it replaces is one deployed image moving to the release: `<image>:<old>` → `<image>:<version>`, for an image in `deploy-images`, `<old>` below `<version>`, whatever field it sits in. That covers a `replacements:` copy of the image into an env `value:` ([gpu-batch#16](https://github.com/dvystrcil/gpu-batch/issues/16)). Removed and added lines are paired one-to-one within a hunk. A hunk with unequal counts gets no pairing, so every line in it must be an `image:` line. Still refused: a reference to another image or tag, an image not in `deploy-images`, a downgrade, a line with more than one deployed reference, and any other change on the line.
- **Never downgrade.** A tag already at or past the release is left alone (`noop`). A tag it cannot compare (`latest`, a digest, a prerelease) is refused, not overwritten. An image the deploy repo doesn't list fails the step.
- **Re-read main, retry on non-fast-forward.** Each attempt starts from a fresh clone of `main`. A push rejected as non-fast-forward starts over from the new `main`, up to 5 times. Any other refusal (ruleset, auth) fails at once, without retrying and without falling back to a PR.
- **Concurrency.** A composite action cannot declare `concurrency:`, so the calling job must (example below). The guards above keep correctness without it: an older release that loses a race finds main already past it and does nothing. GitHub concurrency groups are scoped to one repo, so two *different* source repos writing one deploy repo are serialized only by the retry.
- **Majors go to review.** A release whose major differs from a tag it would replace (`0.0.381` → `1.0.0`) opens a PR instead of committing, as `bin/bump-image-tag.py`'s constraint never crossed a major.
- **Build suffix, declared.** A tag like `0.40.3-rocm-homelab` is semver plus build info. Docker tags can't carry `+build`, so the info follows a `-`, where it looks just like a prerelease. It deploys only with `tag-suffix: -rocm-homelab`: the version and every tag it replaces must end in exactly that suffix, and ordering (no downgrade, majors to review) uses the `X.Y.Z`. A bare tag or another suffix on main is refused. Undeclared, `0.0.6-rc1` is still refused.
- **Kill switch.** `auto-deploy: false` makes the same validated commit, pushes it to `deploy/<image>-<version>` and opens a PR. Anything other than `true`, `false` or empty is refused.

Commits are authored `homelab-bump-bot` (homelab's auto-merge gate keys on it for the PR path). The push needs a **ruleset bypass for the token's App** on the deploy repo's `main`.

Call it **after the image tag exists**. In a `*-docker` repo that is the `release: published` workflow, after promote:

```yaml
jobs:
  deploy:
    needs: promote
    runs-on: tor-dice-docker-runner
    concurrency:
      group: deploy-dvystrcil/tor-dice
      cancel-in-progress: false   # one pending run: the latest release wins
    steps:
      - uses: actions/create-github-app-token@v3
        id: app-token
        with:
          client-id: ${{ env.CICD_APP_CLIENT_ID }}
          private-key: ${{ env.CICD_APP_PRIVATE_KEY }}
          owner: ${{ github.repository_owner }}
          repositories: tor-dice
      - uses: dvystrcil/release-action@v1
        with:
          token: ${{ steps.app-token.outputs.token }}
          create-release: false
          version: ${{ github.event.release.tag_name }}
          deploy-repo: dvystrcil/tor-dice
          deploy-images: harbor.sirddail.net/ai/tor-dice
          auto-deploy: ${{ vars.AUTO_DEPLOY }}
```

The runner needs `git` and `python3` (stdlib only). `kubectl` is installed if absent.

## Action repos: release on demand, move `v1`

For a repo consumed as `@v1`, moving `v1` IS the release to every consumer, so trigger it on purpose instead of on merge:

```yaml
on:
  workflow_dispatch:
    inputs:
      bump: {type: choice, options: [patch, minor, major], default: patch}
permissions:
  contents: write
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - uses: dvystrcil/release-action@v1
        with:
          token: ${{ github.token }}
          bump: ${{ inputs.bump }}
          move-major-tag: true
          initial-version: v1.0.0
```

## Releasing this action

`gh workflow run release.yaml --repo dvystrcil/release-action -f bump=minor`. It releases with `uses: ./`, this commit's own code, so each release is also the end-to-end test of the API calls. `tests/test-release.sh` covers the version math, and the decisions around creating a release against a stub of the API. `python3 -m unittest discover -s tests` runs the deploy guards against a real bare git repo.

## setup-buildx

`dvystrcil/release-action/setup-buildx@v1` is `docker/setup-buildx-action` (docker-container driver) with the fleet's one [`buildkitd.toml`](setup-buildx/buildkitd.toml), replacing the `buildkitd-config-inline` block copy-pasted into every `*-docker` build workflow:

```yaml
- uses: dvystrcil/release-action/setup-buildx@v1
```

The config trusts the system CA bundle for `harbor-core.harbor.svc.cluster.local` (the push target) and sends Docker Hub `FROM` pulls through Harbor's `dockerhub-proxy` cache ([homelab#2764](https://github.com/dvystrcil/homelab/issues/2764)). If Harbor is down, buildkit falls back to Docker Hub on its own: at once on a 5xx or refused connection, after a 10s TLS-handshake or 30s dial timeout per request on a hung one. Output: `name` (the builder). It ships with this repo's `v1`, so releasing moves it too.

## Version policy

Consumers pin the floating major tag, **`@v1`**, never `@main` or a SHA (homelab's own-actions policy: a fix ships fleet-wide by moving the tag, with no Renovate PR per repo). Every release of this action moves `v1` (`move-major-tag: true` in `release.yaml`), so a release *is* the rollout. That is why releasing is manual.

- A breaking change is a **major** bump: it creates `v2` and leaves `v1` where it was, so no `@v1` consumer gets it by accident.
- Rollback: point `v1` back at the previous release, `git push -f origin <previous release sha>:refs/tags/v1`.
- An exact tag (`@v1.0.0`) still works for a consumer that must not move.

The action's own release cadence follows the homelab convention: git release tags are `vX.Y.Z`. Patch = backwards-compatible change to the bump logic; minor = new input or behavior; major = breaking change to inputs or default behavior.

## Why it exists

The patch-bump release block was copy-pasted across 7+ `*-docker` repos during the homelab#236 migration. Extracting it cuts each consumer from ~20 lines to 3 and centralizes the maintenance.

## Related

- [dvystrcil/homelab#236](https://github.com/dvystrcil/homelab/issues/236) — the migration that surfaced the duplication
- [dvystrcil/homelab#237](https://github.com/dvystrcil/homelab/issues/237) — the extraction tracking issue
