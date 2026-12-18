# Release notes

git-cliff writes the notes from the bundled
[`share/auto-release/cliff.toml`](../share/auto-release/cliff.toml), and auto-release
puts them in the forge's Release object only. Nothing is committed to the repository.

## Groups

Commits since the last tag are grouped, newest first within each group, in this order:

1. Breaking changes: every `type!:` commit or `BREAKING CHANGE:` footer, with the footer's
   description when there is one. These commits also appear in their own group.
2. Features: `feat`.
3. Security: any type with the `security` scope.
4. Fixes: `fix`.
5. Performance: `perf`.
6. Reverts: `revert`.
7. Dependencies: `fix(deps)`, `chore(deps)` and `build(deps)`.
8. Other changes: everything else, including commits that do not follow Conventional
   Commits.
9. Documentation: `docs`.
10. CI: `ci`.

Documentation and CI come last: they reach no user, but stay listed.

Each line shows the scope in bold (except `deps` and `security`), the first line of the
message and a link to the commit. The notes end with a compare link from the last tag to
the new one.

Dependencies and Security have one line per dependency. Updates of the same dependency
("update X from A to B") merge into one line that goes from the oldest version to the
newest, so a template bumped twice reads "from v2.2.1 to v2.4.2". Repeated subjects, such
as two Renovate group updates, also merge into one line. A merged line links to every
commit behind it. The update type Renovate appends (`(major)`, `(minor)`, `(patch)`) is
dropped: the versions already show it, and hand-written updates do not have one.

A Renovate group commit ("update dependencies (maintenance)") counts as the updates its
body lists, one `- <package> from <old> to <new>` line each, which the shared Renovate
preset writes. Those updates merge with the rest, and the digest pins among them are left
out like digest commits. A group commit without such lines (one made before the preset
listed them) keeps its own subject; one that lists only digest pins adds no line, and a
group with no line gets no heading.

## What the notes leave out

- Merge commits, whatever their subject: the forges title theirs `Merge branch …` or
  `Merge pull request …`, but Renovate titles the merge commits of the pull requests it
  merges after the pull request, which listed every update twice. auto-release passes each
  merge commit since the latest tag to git-cliff as `--skip-commit`, so a repository's own
  `cliff.toml` skips them too. Pull and merge requests merge with a merge commit on every
  forge, so the commits of the request appear individually. The `conventional` and `security` checks read
  `git log --no-merges` for the same reason.
- `chore(release)` commits.
- Renovate digest pins and lock-file refreshes: `(deps)` commits ending in `(digest)` or
  `(lockFileMaintenance)`, and `(deps): maintain …` commits. Version updates such as "from
  3.14.7 to 3.14.8" stay.

## Sections added by auto-release

Some releases start with a section that does not come from the commits:

- The `security` strategy lists the CVEs a base image update fixed under "Security fixes in
  the image": one line per advisory, followed by every package it affects. CVE IDs link to
  NVD, GHSA IDs to GitHub's advisory database; other IDs (openSUSE-SU, DSA) are not linked.
- A fresh rebuild lists, in the same section, the findings of the last release's image that
  a fresh build is expected to fix. With `AUTO_RELEASE_IMAGES` the section is "Security fixes
  in the images", and each image with such findings gets its own list under its name.
- A maintenance release starts with "Maintenance release" and lists the runtime inputs
  (`AUTO_RELEASE_RUNTIME_PATHS`) that changed since the last tag. Under each file it can
  read, it lists the package versions that changed ("cryptography from 50.0.2 to 51.0.1",
  "(added)", "(removed)"), at most 30 per file. Those files are `uv.lock`, `poetry.lock`,
  `requirements*.txt`, `package-lock.json`, `composer.lock` (without `packages-dev`) and
  `go.mod`. Other files, and files that do not parse, are listed by name only. This list
  matters because the lock-file refreshes behind most of these changes are left out of
  the notes. The release's `chore(deps)` commits still appear under Dependencies.
- When `AUTO_RELEASE_BASE_IMAGE_PATTERN` is set, the matching lines of the root
  `Dockerfile` follow under "Base image", in every release.

When no commit produced a line, the notes say "No commits since …" or "No notable changes
since …".

## A custom config

A repository can provide its own `cliff.toml` in the root, or point `AUTO_RELEASE_CONFIG`
at one. The tag pattern is always passed on the command line, so a custom config cannot
change which tags count as releases.
