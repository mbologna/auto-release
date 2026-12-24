# Release notes

git-cliff writes the notes from the bundled
[`share/auto-release/cliff.toml`](../share/auto-release/cliff.toml), and auto-release
puts them in the forge's Release object only. Nothing is committed to the repository.

The rule behind every choice below: a line is in the notes only if it tells the reader
something about what the release runs or does. A release with no such line is not cut.

## Groups

Commits since the last tag are grouped, newest first within each group, in this order:

1. Breaking changes: every `type!:` commit or `BREAKING CHANGE:` footer, with the footer's
   description when there is one. These commits also appear in their own group.
2. Features: `feat`.
3. Security: any type with the `security` scope.
4. Fixes: `fix`.
5. Performance: `perf`.
6. Reverts: `revert`.
7. Dependencies: `fix(deps)`, `chore(deps)` and `build(deps)`, plus the versions auto-release
   reads from the lock files and Dockerfiles (below).
8. Other changes: everything else, including commits that do not follow Conventional
   Commits.
9. Documentation: `docs`.

Each line shows the scope in bold (except `deps` and `security`), the first line of the
message and a link to the pull request (GitHub, Forgejo: `#N`) or merge request (GitLab:
`!N`) that brought the commit in, which has its description, the whole diff and its CI.
auto-release reads the request from the merge commit on the default branch (GitHub's
`Merge pull request #N`, a Renovate merge titled `… (#N)`, Forgejo's `(#N) from`, GitLab's
`See merge request <path>!N` or `(<path>!N)`), so it needs no forge API. A commit pushed
without a request links the commit itself. A request with several commits gives several
lines, one per commit, each in its type's group: one pull request can hold a feature and a
fix. When a request has a user-facing commit (a feature, fix, performance change, revert,
security or dependency update, or a breaking change), its supporting commits (docs,
refactor, test, style, chore, build) stay out: they only served that change, and the
request's link leads to them. A request made only of supporting commits keeps its lines,
so a documentation pull request still shows. A user-visible change typed as a chore (a
removed command, say) is folded away with them: type it `feat`, `fix` or `feat!`. The notes end with a compare link from the last tag to the new one.

## Dependencies: what ships, once

Dependencies lists what a user of the release runs, each package once:

- **One line per dependency.** Updates of the same dependency ("update X from A to B")
  merge into one line from the oldest version to the newest, linking every commit behind
  it (each request once), so a package bumped twice reads "from 2.32.0 to 2.34.0". The update type Renovate
  appends (`(major)`, `(minor)`, `(patch)`) is dropped. Security merges the same way.
- **Group commits count as what they list.** A Renovate group commit ("update dependencies
  (maintenance)") counts as the `- <package> from <old> to <new>` lines of its body, which
  the shared Renovate preset writes; digest pins among them are left out, and so are the
  lines the preset marks ` [tooling]` (pre-commit hooks, GitHub Actions, the copier
  template, CircleCI and GitLab CI images and includes) or ` [dev]` (dev dependencies),
  unless `AUTO_RELEASE_DEV_DEPS` is empty, which keeps them unmarked. A group commit
  that lists nothing (made before the preset listed its updates) adds no line: the lock
  file lines say what it changed.
- **Versions the release ships.** auto-release compares the runtime inputs
  (`AUTO_RELEASE_RUNTIME_PATHS`) at the last tag and at the release, and adds a line for
  every package version that changed ("idna from 3.10 to 3.11", "(added)", "(removed)",
  at most 30 per file) and for the base image of each Dockerfile in
  `AUTO_RELEASE_DOCKERFILES` ("python from 3.15.2-slim to 3.15.3-slim", or
  "python 3.15-slim (new upstream build, 1a2b3c4d5e6f to 6f5e4d3c2b1a)" when only its digest
  moved, the short digests telling one rebuild from the next). A package a commit
  line already names is not repeated. The formats read are `uv.lock`, `poetry.lock`,
  `requirements*.txt`, `package-lock.json`, `composer.lock` and `go.mod`; other files add
  nothing on their own. This is how lock file refreshes, which are left out as commits,
  still reach the notes.
- **Run-time packages only.** In a `uv.lock` that holds the project itself, only what the
  project needs to run counts: its dependencies and theirs, extras included, not its dev
  groups and not its own version. `package-lock.json` entries marked `dev` and
  `composer.lock`'s `packages-dev` are left out.

## What the notes leave out

- **Build and CI tooling.** A dependency update whose name matches `AUTO_RELEASE_DEV_DEPS`
  (default `^(copier|hook|action|runner|ci)/`: the copier template, pre-commit hooks,
  GitHub Actions and runners, GitLab CI includes, in the preset's `<manager>/<name>`
  subjects), one the manifests declare as a dev dependency (`package.json`
  `devDependencies`, `composer.json` `require-dev`, `pyproject.toml` `[dependency-groups]`
  and `[tool.uv] dev-dependencies`), and a `(deps)` commit that changes no runtime input
  (a CI image in `.circleci/`, a hook in `.pre-commit-config.yaml`). The shared preset types
  tooling updates `ci(deps)` and dev dependencies `build(dev-deps)`; both are skipped. A
  repository whose product is tooling (a workflow or template repository) sets
  `AUTO_RELEASE_DEV_DEPS` to empty and its own `AUTO_RELEASE_RUNTIME_PATHS`.
- **CI changes**: `ci` commits. They reach no user.
- **Merge commits**, whatever their subject: the forges title theirs `Merge branch …` or
  `Merge pull request …`, but Renovate titles the merge commits of the pull requests it
  merges after the pull request, which listed every update twice. auto-release passes each
  merge commit since the latest tag to git-cliff as `--skip-commit`, so a repository's own
  `cliff.toml` skips them too. The `conventional` and `security` checks read
  `git log --no-merges` for the same reason.
- `chore(release)` commits.
- **Renovate digest pins and lock-file refreshes as commits**: `(deps)` commits ending in
  `(digest)` or `(lockFileMaintenance)`, and `(deps): maintain …` commits. What they changed
  reaches Dependencies through the lock file and base image lines.
- **Filler.** There is no "No commits since …" or "No notable changes since …" line. When
  nothing in the range is left after these rules, auto-release does not release, whatever
  the strategy, and logs "Nothing a user would notice since …". A maintenance release
  needs at least one version a user runs to have changed.

## Sections added by auto-release

Some releases start with a section that does not come from the commits:

- The `security` strategy lists the CVEs a base image update fixed under "Security fixes in
  the image": one line per advisory, followed by every package it affects. CVE IDs link to
  NVD, GHSA IDs to GitHub's advisory database; other IDs (openSUSE-SU, DSA) are not linked.
- A fresh rebuild lists, in the same section, the findings of the last release's image that
  a fresh build is expected to fix. With `AUTO_RELEASE_IMAGES` the section is "Security fixes
  in the images", and each image with such findings gets its own list under its name. The
  tag message records each finding as `Expected fix: IMAGE CVE package`; a finding an
  earlier rebuild (in the last 20 tags) already listed is not listed, or released for,
  again, since that rebuild did not fix it.
- When the build metadata of `AUTO_RELEASE_METADATA_CMD` changed, "Upstream" says from
  which value to which.
- When `AUTO_RELEASE_BASE_IMAGE_PATTERN` is set and the matching lines of the root
  `Dockerfile` changed since the last tag, they follow under "Base image".

## Release days

`AUTO_RELEASE_RELEASE_DAYS` (for example `Mon`) limits the `commits` and `conventional`
strategies to those weekdays (UTC). A release run on another day logs why and releases
nothing; `plan` still prints the notes. `AUTO_RELEASE_FORCE=true` releases anyway. The
`security` strategy is never limited. Metered CI sets it, so a manual "Run now" of the
weekly schedule cannot cut a release on another day.

## Rewriting old Releases

`auto-release notes FROM TO` prints the notes the release from tag `FROM` to tag `TO`
gets under these rules, without the security sections, which depend on the scans of that
day. With `AUTO_RELEASE_FORGE=github` and `GITHUB_REPOSITORY` (or GitLab's `CI_*`
variables) set, the lines link to the commits as a release's do.

## A custom config

A repository can provide its own `cliff.toml` in the root, or point `AUTO_RELEASE_CONFIG`
at one. The tag pattern is always passed on the command line, so a custom config cannot
change which tags count as releases.
