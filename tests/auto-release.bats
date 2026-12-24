#!/usr/bin/env bats
# Each test builds a throwaway repository, so the version rules are checked
# against real git history. curl and crane are stubbed: the stubs record what
# would have gone to the forge or registry, and tags go to a local bare repo.

bats_require_minimum_version 1.5.0

AUTO_RELEASE="${AUTO_RELEASE_BIN:-$BATS_TEST_DIRNAME/../bin/auto-release}"

setup() {
	cd "$BATS_TEST_TMPDIR"
	# Isolate from the developer's git config and hooks (commitlint, gitleaks).
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
	export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
	export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
	unset GITHUB_ACTIONS GITLAB_CI FORGEJO_ACTIONS GITEA_ACTIONS GITHUB_OUTPUT GITHUB_STEP_SUMMARY
	unset GITHUB_REF CI_COMMIT_TAG
	unset AUTO_RELEASE_STRATEGY AUTO_RELEASE_IMAGE AUTO_RELEASE_TOKEN AUTO_RELEASE_DRY_RUN
	unset AUTO_RELEASE_DOCKERFILES AUTO_RELEASE_REBUILD_DAYS AUTO_RELEASE_IMAGES
	unset AUTO_RELEASE_MAINTENANCE_DAYS AUTO_RELEASE_RUNTIME_PATHS AUTO_RELEASE_MAINTENANCE_DAYS_OVER_BUDGET
	unset AUTO_RELEASE_MINUTES_BUDGET_PCT AUTO_RELEASE_MINUTES_QUOTA AUTO_RELEASE_TODAY
	unset CI_MINUTES_TOKEN CI_SERVER_URL CI_API_GRAPHQL_URL

	mkdir -p stubs
	cat >stubs/curl <<-'EOF'
		#!/bin/sh
		# Records the URL and the JSON body; answers {} with success.
		url="" data=""
		while [ $# -gt 0 ]; do
			case $1 in
			--data) [ "$2" = @- ] && data=$(cat); shift ;;
			-X | -H) shift ;;
			http*) url=$1 ;;
			esac
			shift
		done
		printf '%s %s\n' "$url" "$data" >>"$STUB_LOG"
		echo '{}'
	EOF
	cat >stubs/crane <<-'EOF'
		#!/bin/sh
		# crane auth login: succeeds without logging in anywhere.
		exit 0
	EOF
	cat >stubs/trivy <<-'EOF'
		#!/bin/sh
		# trivy image ... IMAGE:TAG -> JSON with STUB_VULNS_<TAG> ("CVE pkg;CVE pkg"),
		# or a scan failure when STUB_VULNS_<TAG> is unset. <TAG> is the part
		# after the last colon (the digest for IMAGE:TAG@sha256:...), other
		# characters than letters and digits turned into _. A finding is in an
		# OS package unless a third word names its class ("CVE pkg lang-pkgs").
		# STUB_VULNS_REF_<IMAGE:TAG>, the whole reference so turned, wins over
		# the tag, for images released with the same tag. Logs each image.
		for last; do :; done
		printf '%s\n' "$last" >>"$TRIVY_LOG"
		tag=REF_$(printf '%s' "$last" | tr -c 'A-Za-z0-9' _)
		eval "set -- \${STUB_VULNS_$tag+x}"
		[ -n "${1:-}" ] || tag=$(printf '%s' "${last##*:}" | tr -c 'A-Za-z0-9' _)
		eval "set -- \${STUB_VULNS_$tag+x}"
		[ -n "${1:-}" ] || { echo "image not found" >&2; exit 1; }
		eval "v=\$STUB_VULNS_$tag"
		printf '%s' "$v" | tr ';' '\n' | jq -R -s -c '{Results: [split("\n")[] | select(length > 0) |
			split(" ") | {Class: (.[2] // "os-pkgs"), VulnerabilityID: .[0], PkgName: .[1]}] |
			group_by(.Class) | map({Class: .[0].Class, Vulnerabilities: map(del(.Class))})}'
	EOF
	chmod +x stubs/*
	export PATH="$BATS_TEST_TMPDIR/stubs:$PATH" STUB_LOG="$BATS_TEST_TMPDIR/stub.log"
	export TRIVY_LOG="$BATS_TEST_TMPDIR/trivy.log"
	: >"$STUB_LOG"
	: >"$TRIVY_LOG"

	git init -q --bare remote.git
	git init -q -b main repo
	cd repo
	git remote add origin "$BATS_TEST_TMPDIR/remote.git"
	commit "chore: initial commit"
}

commit() { git commit -q --allow-empty -m "$1"; }

# Writes a Dockerfile (default ./Dockerfile) from printf-style lines and stages it.
dockerfile() {
	path=${DOCKERFILE:-Dockerfile}
	mkdir -p "$(dirname "$path")"
	printf '%s\n' "$@" >"$path"
	git add "$path"
}

# Appends a line to each file (creating it and its directory) and commits
# them: touch_commit MESSAGE FILE...
touch_commit() {
	msg=$1
	shift
	for f; do
		mkdir -p "$(dirname "$f")"
		echo "$msg" >>"$f"
		git add "$f"
	done
	git commit -q -m "$msg"
}

# A Renovate update of requests that reaches uv.lock, the way a release ships
# it: requests 2.33.0 in the lock.
bump_requests() {
	uv_lock requests 2.33.0
	commit "chore(deps): update requests from 2.32.0 to 2.33.0"
}

# Tags HEAD with an annotated tag, as auto-release does, made DAYS (default 8)
# days ago.
old_tag() {
	GIT_COMMITTER_DATE="$(($(date +%s) - ${2:-8} * 86400)) +0000" git tag -a -m "$1" "$1"
}

# Writes a uv.lock with one [[package]] table per "name version" pair, the
# way uv lays them out, and stages it.
uv_lock() {
	{
		printf 'version = 1\nrequires-python = ">=3.15"\n'
		while [ $# -gt 1 ]; do
			printf '\n[[package]]\nname = "%s"\nversion = "%s"\nsource = { registry = "https://pypi.org/simple" }\n' "$1" "$2"
			printf 'dependencies = [\n    { name = "idna" },\n]\n'
			printf '\n[package.optional-dependencies]\nsocks = [\n    { name = "pysocks" },\n]\n'
			shift 2
		done
	} >uv.lock
	git add uv.lock
}

# Runs plan and leaves the proposed tag (or "none") in $next.
next_tag() {
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	next=$(printf '%s\n' "$output" | sed -n 's/^## //p' | head -n 1)
	next=${next:-none}
}

@test "fix bumps the patch" {
	git tag v1.2.3
	commit "fix: correct the retry count"
	next_tag
	[ "$next" = v1.2.4 ]
}

@test "feat bumps the minor" {
	git tag v1.2.3
	commit "fix: a"
	commit "feat(api): add an endpoint"
	next_tag
	[ "$next" = v1.3.0 ]
}

@test "type! bumps the major" {
	git tag v1.2.3
	commit "refactor(core)!: drop the old config"
	next_tag
	[ "$next" = v2.0.0 ]
}

@test "a BREAKING CHANGE footer bumps the major" {
	git tag v1.2.3
	commit "$(printf 'fix: rename the flag\n\nBREAKING CHANGE: --old is gone')"
	next_tag
	[ "$next" = v2.0.0 ]
}

@test "a breaking change before 1.0.0 goes to 1.0.0" {
	git tag v0.4.1
	commit "feat!: new storage format"
	next_tag
	[ "$next" = v1.0.0 ]
}

@test "feat before 1.0.0 bumps the minor" {
	git tag v0.4.1
	commit "feat: a"
	next_tag
	[ "$next" = v0.5.0 ]
}

@test "commits: any commit releases a patch, even chore or unconventional" {
	git tag v1.2.3
	commit "chore(deps): update x"
	commit "tidy things up"
	next_tag
	[ "$next" = v1.2.4 ]
}

@test "commits: only skipped commits release nothing, saying why" {
	git tag v1.2.3
	git checkout -q -b topic
	commit "chore(release): v9"
	git checkout -q main
	git merge -q --no-ff -m "Merge branch 'topic'" topic
	next_tag
	[ "$next" = none ]
	[[ "$stderr" == *"Nothing a user would notice since v1.2.3"* ]]
}

@test "commits: a base image digest update releases the next patch, naming the image" {
	dockerfile 'FROM php:8.5-cli@sha256:aaaa'
	commit "feat: a"
	git tag v1.3.0
	commit "chore(deps): update action/.github to 7db69c6 (digest)"
	git tag v1.3.1
	dockerfile 'FROM php:8.5-cli@sha256:bbbb'
	commit "chore(deps): update docker/php to eacc0d9 (digest)"
	next_tag
	[ "$next" = v1.3.2 ]
	[[ "$output" == *"- php 8.5-cli (new upstream build, aaaa to bbbb)"* ]]
	[[ "$output" != *"eacc0d9"* ]]
}

@test "no commits since the tag: no release" {
	git tag v1.2.3
	next_tag
	[ "$next" = none ]
}

@test "no tag yet: skip and say how to bootstrap" {
	commit "feat: a"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"push an initial tag"* ]]
	[ -z "$output" ]
}

@test "pre-release and non-semver tags are not the latest release" {
	git tag v1.2.3
	commit "feat: a"
	git tag v1.3.0-rc1
	git tag latest
	commit "fix: b"
	next_tag
	[ "$next" = v1.3.0 ]
}

@test "metadata: the tag carries the command's output as build metadata" {
	export AUTO_RELEASE_METADATA_CMD='echo up2.15.3'
	git tag v1.2.3
	commit "fix: a"
	next_tag
	[ "$next" = v1.2.4+up2.15.3 ]
}

@test "metadata: build metadata tags are releases, ordered by their version" {
	git tag v2.1.1
	commit "feat: a"
	git tag v3.0.0+up2.15.3
	commit "feat: b"
	export AUTO_RELEASE_METADATA_CMD='echo up2.15.3'
	next_tag
	[ "$next" = v3.1.0+up2.15.3 ]
	# Without the command the metadata is dropped, not carried over.
	unset AUTO_RELEASE_METADATA_CMD
	next_tag
	[ "$next" = v3.1.0 ]
}

@test "metadata: a breaking commit bumps the major, with the current metadata" {
	echo 2.15.3 >pin
	git add pin
	commit "chore: pin"
	git tag v3.0.0+up2.15.3
	echo 2.16.0 >pin
	git add pin
	commit "feat(deps)!: update rancher to 2.16.0"
	export AUTO_RELEASE_METADATA_CMD='printf up%s "$(cat pin)"'
	next_tag
	[ "$next" = v4.0.0+up2.16.0 ]
}

@test "metadata: a change releases a patch even when no commit would" {
	export AUTO_RELEASE_STRATEGY=conventional AUTO_RELEASE_METADATA_CMD='printf up%s "$(cat pin)"'
	echo 2.15.3 >pin
	git add pin
	commit "chore: pin"
	git tag v1.0.0+up2.15.3
	commit "chore(deps): update a dev tool"
	next_tag
	[ "$next" = none ]
	echo 2.15.4 >pin
	git add pin
	commit "chore(deps): update rancher to 2.15.4"
	next_tag
	[ "$next" = v1.0.1+up2.15.4 ]
	# The first tagged release after a plain tag counts as a change too.
	git tag -d v1.0.0+up2.15.3 >/dev/null
	git tag v1.0.0 HEAD~2
	next_tag
	[ "$next" = v1.0.1+up2.15.4 ]
}

@test "metadata: output that is not build metadata fails, and so does the command" {
	git tag v1.2.3
	commit "fix: a"
	AUTO_RELEASE_METADATA_CMD='echo "up 2"' run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$stderr" == *"does not match"* ]]
	AUTO_RELEASE_METADATA_CMD='printf "up1\nup2"' run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	AUTO_RELEASE_METADATA_CMD='false' run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$stderr" == *"AUTO_RELEASE_METADATA_CMD failed"* ]]
}

@test "the removed upstream command fails and says what replaced it" {
	git tag v1.2.3
	commit "fix: a"
	AUTO_RELEASE_UPSTREAM_CMD='echo 4.5.2' run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$stderr" == *"removed in 2.0.0"*"AUTO_RELEASE_METADATA_CMD"* ]]
}

@test "conventional: docs, chore and ci alone do not release" {
	export AUTO_RELEASE_STRATEGY=conventional
	git tag v1.2.3
	commit "docs: a"
	commit "chore(deps): b"
	commit "ci: c"
	next_tag
	[ "$next" = none ]
}

@test "conventional: a fix releases a patch" {
	export AUTO_RELEASE_STRATEGY=conventional
	git tag v1.2.3
	commit "docs: a"
	commit "fix(deps): update the provider"
	next_tag
	[ "$next" = v1.2.4 ]
}

@test "conventional: a breaking chore releases a major" {
	export AUTO_RELEASE_STRATEGY=conventional
	git tag v1.2.3
	commit "chore!: require terraform 1.10"
	next_tag
	[ "$next" = v2.0.0 ]
}

@test "an unknown strategy fails, the removed docker one included, even before the first tag" {
	for strategy in docker semver; do
		export AUTO_RELEASE_STRATEGY=$strategy
		run "$AUTO_RELEASE" plan
		[ "$status" -ne 0 ]
		[[ "$output" == *"unknown strategy '$strategy' (commits, conventional or security)"* ]]
	done
}

@test "notes: a merge commit titled like its pull request is listed once" {
	git tag v1.2.3
	git checkout -q -b renovate/x
	commit "chore(deps): update x from 1.0.0 to 1.0.1 (patch)"
	git checkout -q main
	git merge -q --no-ff -m "chore(deps): update x from 1.0.0 to 1.0.1 (patch) (#12)" renovate/x
	commit "fix: name the limit"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ "$(printf '%s\n' "$output" | grep -c 'update x from 1.0.0 to 1.0.1')" -eq 1 ]
	! printf '%s\n' "$output" | grep -q '(#12)'
	printf '%s\n' "$output" | grep -q '^## v1.2.4$'
}

@test "notes: grouped by type, breaking changes first, merges and releases skipped" {
	git tag v1.2.3
	commit "feat(api): add the ETA endpoint"
	commit "fix: name the limit"
	commit "fix(security): update filelock to 4.2.1"
	commit "chore(deps): update uv to 0.13.0"
	commit "docs: document the CLI"
	commit "$(printf 'refactor(core)!: drop v1 config\n\nBREAKING CHANGE: the v1 config is no longer read')"
	commit "chore(release): v9"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	notes=$(printf '%s\n' "$output" | sed -E 's/ \([0-9a-f]{7}\)$//')
	expected=$(
		cat <<-'EOF'
			## v2.0.0

			### ⚠ Breaking changes

			- **core:** the v1 config is no longer read

			### Features

			- **api:** add the ETA endpoint

			### Security

			- update filelock to 4.2.1

			### Fixes

			- name the limit

			### Dependencies

			- update uv to 0.13.0

			### Other changes

			- **core:** drop v1 config

			### Documentation

			- document the CLI
		EOF
	)
	[ "$notes" = "$expected" ]
}

@test "notes: the updates of one dependency merge into one line, with every commit" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	git tag v1.2.3
	commit "chore(deps): update template from v2.2.1 to v2.3.0 (minor)"
	commit "chore(deps): update dependencies (maintenance)"
	commit "chore(deps): update ruff from 0.15.1 to 0.15.2 (patch)"
	commit "chore(deps): update template from v2.3.0 to v2.4.2"
	commit "chore(deps): update dependencies (maintenance)"
	commit "fix: name the limit"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	url='https://github.com/example/app/commit/'
	link() { sha=$(git rev-parse "HEAD~$1"); printf '[%s](%s%s)' "${sha%"${sha#???????}"}" "$url" "$sha"; }
	expected=$(
		printf '### Dependencies\n\n'
		printf -- '- update template from v2.2.1 to v2.4.2 (%s, %s)\n' "$(link 2)" "$(link 5)"
		printf -- '- update ruff from 0.15.1 to 0.15.2 (%s)\n' "$(link 3)"
	)
	[ "$(printf '%s\n' "$output" | awk '/^### Dependencies/ { on = 1; print; next } on && /^(###|\*\*)/ { exit } on')" = "$expected" ]
	printf '%s\n' "$output" | grep -qxF -- "- name the limit ($(link 0))"
}

@test "notes: security updates of one dependency merge into one line too" {
	git tag v1.2.3
	commit "fix(security): update node-forge from 1.4.3 to 1.4.4 (patch)"
	commit "fix(security): update node-forge from 1.4.4 to 1.4.5 (patch)"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	notes=$(printf '%s\n' "$output" | sed -E 's/ \([0-9a-f]{7}(, [0-9a-f]{7})*\)$//')
	[ "$(printf '%s\n' "$notes" | sed -n '/^### Security/,$p')" = "$(printf '%s\n' '### Security' '' '- update node-forge from 1.4.3 to 1.4.5')" ]
	printf '%s\n' "$output" | grep -qE '^- update node-forge from 1.4.3 to 1.4.5 \([0-9a-f]{7}, [0-9a-f]{7}\)$'
}

@test "notes: a Renovate group commit counts as the updates its body lists, one listing none adds no line" {
	git tag v1.2.3
	commit "chore(deps): update dependencies (maintenance)"
	commit "$(printf 'chore(deps): update dependencies (maintenance)\n\n- uv from 0.13.9 to 0.13.10 (patch)\n- .github from c64d48f to 12290f8 (digest)')"
	commit "$(printf 'chore(deps): update dependencies (maintenance)\n\n- .github from 12290f8 to aa41af6 (digest)')"
	commit "$(printf 'chore(deps): update the toolchain\n\n- move the ruff config to pyproject.toml')"
	commit "$(printf 'chore(deps): update dependencies (maintenance)\n\n- uv from 0.13.10 to 0.13.13 (patch)\n- ruff from 0.15.1 to 0.15.2 (patch)')"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	sha() { git rev-parse --short=7 "HEAD~$1"; }
	expected=$(
		printf '### Dependencies\n\n'
		printf -- '- update uv from 0.13.9 to 0.13.13 (%s, %s)\n' "$(sha 0)" "$(sha 3)"
		printf -- '- update ruff from 0.15.1 to 0.15.2 (%s)\n' "$(sha 0)"
		printf -- '- update the toolchain (%s)\n' "$(sha 1)"
	)
	[ "$(printf '%s\n' "$output" | awk '/^### Dependencies/ { on = 1; print; next } on && /^(###|\*\*)/ { exit } on')" = "$expected" ]
}

@test "notes: a group commit that lists only digest pins leaves no Dependencies heading" {
	git tag v1.2.3
	commit "$(printf 'chore(deps): update dependencies (maintenance)\n\n- .github from c64d48f to 12290f8 (digest)')"
	commit "fix: name the limit"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" != *"### Dependencies"* ]]
	[[ "$output" == *"### Fixes"* ]]
}

@test "notes: documentation comes last in its own group, CI changes are left out" {
	git tag v1.2.3
	commit "ci: run the tests on pull requests"
	commit "docs(readme): explain the flags"
	commit "circleci: cache the virtualenv"
	commit "refactor: split the parser"
	commit "fix: name the limit"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	notes=$(printf '%s\n' "$output" | sed -E 's/ \([0-9a-f]{7}\)$//' | sed -n '/^### /,/^\*\*/p' | grep -v '^\*\*')
	expected=$(
		cat <<-'EOF'
			### Fixes

			- name the limit

			### Other changes

			- split the parser
			- cache the virtualenv

			### Documentation

			- **readme:** explain the flags
		EOF
	)
	[ "$notes" = "$expected" ]
}

@test "notes: a BREAKING CHANGE footer wrapped over several lines stays whole" {
	git tag v1.2.3
	commit "$(printf 'feat!: serve the feeds on their own host\n\nBREAKING CHANGE: the feeds move to feeds.example.com; old URLs\nredirect for a month, then return 404.')"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" | grep -qxF -- '- the feeds move to feeds.example.com; old URLs redirect for a month, then return 404.'
}

@test "notes: a footer line that starts with a URL stays in the footer" {
	git tag v1.2.3
	commit "$(printf 'feat!: serve the feeds on their own host\n\nBREAKING CHANGE: the feeds move to\nhttps://feeds.example.com/<feed>.xml; re-subscribe.')"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" | grep -qxF -- '- the feeds move to https://feeds.example.com/<feed>.xml; re-subscribe.'
}

@test "notes: Renovate digest and lock file refreshes are left out" {
	git tag v1.2.3
	commit "chore(deps): update action/.github to cebe9d2 (digest) [automerge] (#191)"
	commit "chore(deps): maintain terraform/ (lockFileMaintenance) [automerge] (#180)"
	commit "chore(deps): maintain lock files (#55)"
	commit "chore(deps): update python from 3.14.7 to 3.14.8 (patch) (#7)"
	next_tag
	[ "$next" = v1.2.4 ]
	[[ "$output" == *"update python from 3.14.7 to 3.14.8"* ]]
	[[ "$output" != *"(digest)"* ]]
	[[ "$output" != *"lockFileMaintenance"* ]]
	[[ "$output" != *"maintain lock files"* ]]
}

@test "notes: the base image lines are included when they changed" {
	export AUTO_RELEASE_BASE_IMAGE_PATTERN='^ARG UPSTREAM_'
	dockerfile 'ARG UPSTREAM_VERSION=4.5.1' 'FROM alpine'
	commit "feat: a Dockerfile"
	git tag v1.2.3
	commit "fix: a"
	next_tag
	[[ "$output" != *'ARG UPSTREAM_VERSION'* ]]
	dockerfile 'ARG UPSTREAM_VERSION=4.5.2' 'FROM alpine'
	commit "fix(deps): update upstream to 4.5.2"
	next_tag
	[[ "$output" == *'ARG UPSTREAM_VERSION=4.5.2'* ]]
}

@test "notes: tooling updates are left out, runtime ones stay" {
	uv_lock requests 2.32.0
	commit "chore: lock the dependencies"
	git tag v1.2.3
	touch_commit "chore(deps): update hook/ruff-pre-commit from v0.15.1 to v0.15.2" .pre-commit-config.yaml
	touch_commit "chore(deps): update ghcr.io/mbologna/commitlint-config from 0.4.1 to 0.5.0" .circleci/config.yml
	touch_commit "chore(deps): update copier/python-app-template from v2.4.1 to v2.4.2" .copier-answers.yml Dockerfile
	commit "ci(deps): update action/checkout from v6 to v7"
	commit "$(printf 'chore(deps): update dependencies (maintenance)\n\n- copier/python-app-template from v2.4.1 to v2.4.2\n- flask from 3.1.0 to 3.1.1\n- astral-sh/ruff-pre-commit from v0.15.1 to v0.15.2 [tooling]\n- stylelint from 17.0.0 to 17.1.0 [dev]\n- actions/checkout from aaa to bbb (digest) [tooling]\n')"
	uv_lock requests 2.33.0
	commit "fix(deps): update requests from 2.32.0 to 2.33.0"
	next_tag
	[ "$next" = v1.2.4 ]
	deps=$(printf '%s\n' "$output" | sed -E 's/ \([0-9a-f]{7}(, [0-9a-f]{7})*\)$//' | awk '/^### Dependencies/ { on = 1; next } on && /^###|^\*\*/ { exit } on && /^- /')
	expected=$(printf '%s\n' '- update requests from 2.32.0 to 2.33.0' '- update flask from 3.1.0 to 3.1.1')
	[ "$deps" = "$expected" ]
	[[ "$output" != *"ruff"* ]] && [[ "$output" != *"commitlint"* ]] && [[ "$output" != *"copier"* ]] && [[ "$output" != *"checkout"* ]]
	[[ "$output" != *"stylelint"* ]] && [[ "$output" != *"["* ]]
	AUTO_RELEASE_DEV_DEPS="" next_tag
	[[ "$output" == *"copier/python-app-template"* ]]
	[[ "$output" == *"- update astral-sh/ruff-pre-commit from v0.15.1 to v0.15.2 ("* ]]
	[[ "$output" != *"[tooling]"* ]] && [[ "$output" != *"actions/checkout"* ]]
}

@test "notes: updates of a manifest's dev dependencies are left out" {
	printf '{"dependencies": {"express": "^5.1.0"}, "devDependencies": {"stylelint": "^17.0.0"}}\n' >package.json
	printf '{"lockfileVersion": 3, "packages": {"": {}, "node_modules/express": {"version": "5.1.0"}, "node_modules/stylelint": {"version": "17.0.0", "dev": true}}}\n' >package-lock.json
	git add package.json package-lock.json
	commit "chore: add the manifest"
	git tag v1.2.3
	sed -i.bak 's/17.0.0/18.0.0/' package.json package-lock.json && rm -f ./*.bak
	git add package.json package-lock.json
	commit "chore(deps): update npm/stylelint from 17.0.0 to 18.0.0"
	commit "fix: a"
	next_tag
	[[ "$output" != *"stylelint"* ]]
	[[ "$output" != *"### Dependencies"* ]]
}

@test "notes: lock file versions a release ships join Dependencies once, dev packages left out" {
	cat >uv.lock <<-'EOF'
		version = 1

		[[package]]
		name = "app"
		version = "1.0.0"
		source = { editable = "." }
		dependencies = [
		    { name = "requests", extra = ["socks"] },
		]

		[package.dev-dependencies]
		dev = [
		    { name = "pytest" },
		]

		[[package]]
		name = "requests"
		version = "2.32.0"
		dependencies = [{ name = "idna" }]

		[package.optional-dependencies]
		socks = [
		    { name = "pysocks" },
		]

		[[package]]
		name = "idna"
		version = "3.10"

		[[package]]
		name = "pysocks"
		version = "1.7.1"

		[[package]]
		name = "pytest"
		version = "9.0.0"
	EOF
	git add uv.lock
	commit "chore: lock"
	git tag v1.2.3
	sed -i.bak -e 's/"2.32.0"/"2.33.0"/' -e 's/"3.10"/"3.11"/' -e 's/"9.0.0"/"9.1.0"/' -e 's/"1.0.0"/"1.1.0"/' uv.lock
	rm uv.lock.bak
	git add uv.lock
	commit "chore(deps): update requests from 2.32.0 to 2.33.0"
	commit "fix: a"
	next_tag
	deps=$(printf '%s\n' "$output" | sed -E 's/ \([0-9a-f]{7}\)$//' | awk '/^### Dependencies/ { on = 1; next } on && /^###|^\*\*/ { exit } on && /^- /')
	expected=$(printf '%s\n' '- update requests from 2.32.0 to 2.33.0' '- idna from 3.10 to 3.11')
	[ "$deps" = "$expected" ]
}

@test "release days: a release run on another day releases nothing, AUTO_RELEASE_FORCE overrides" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret AUTO_RELEASE_DISPATCH=false
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git" AUTO_RELEASE_RELEASE_DAYS="Mon"
	git tag v1.2.3
	commit "fix: a"
	AUTO_RELEASE_WEEKDAY=Tue run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ -z "$(git tag -l v1.2.4)" ]
	[[ "$stderr" == *"Releases are cut on Mon only"* ]]
	AUTO_RELEASE_WEEKDAY=Tue run --separate-stderr "$AUTO_RELEASE" plan
	[[ "$output" == "## v1.2.4"* ]]
	AUTO_RELEASE_WEEKDAY=Tue AUTO_RELEASE_FORCE=true run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ -n "$(git tag -l v1.2.4)" ]
	commit "fix: b"
	AUTO_RELEASE_WEEKDAY=Mon run --separate-stderr "$AUTO_RELEASE" release
	[ -n "$(git tag -l v1.2.5)" ]
}

@test "release days: the security strategy releases on any day" {
	export AUTO_RELEASE_RELEASE_DAYS="Mon" AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_WEEKDAY=Wed
	git tag v1.2.3
	commit "fix(security): update urllib3 from 2.5.0 to 2.6.0"
	next_tag
	[ "$next" = v1.2.4 ]
}

@test "notes command: prints the notes between two tags" {
	git tag v1.2.3
	commit "feat: a flag"
	commit "ci: cache"
	git tag v1.3.0
	commit "fix: later"
	run --separate-stderr "$AUTO_RELEASE" notes v1.2.3 v1.3.0
	[ "$status" -eq 0 ]
	[[ "$output" == *"- a flag"* ]]
	[[ "$output" != *"later"* ]] && [[ "$output" != *"cache"* ]]
}

@test "a caller's cliff.toml replaces the bundled one" {
	cat >cliff.toml <<-'EOF'
		[changelog]
		body = "custom notes"
		[git]
		conventional_commits = true
	EOF
	git tag v1.2.3
	commit "fix: a"
	next_tag
	[[ "$output" == *"custom notes"* ]]
}

@test "shallow clones are refused" {
	git tag v1.2.3
	commit "fix: a"
	commit "fix: b"
	git push -q origin main --tags
	cd ..
	git clone -q -b main --depth 1 "file://$BATS_TEST_TMPDIR/remote.git" shallow
	cd shallow
	run "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$output" == *"shallow clone"* ]]
}

@test "release without a forge is refused" {
	git tag v1.2.3
	commit "fix: a"
	run "$AUTO_RELEASE" release
	[ "$status" -ne 0 ]
	[[ "$output" == *"no forge detected"* ]]
}

@test "AUTO_RELEASE_DRY_RUN turns release into plan" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export AUTO_RELEASE_DRY_RUN=true AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	git tag v1.2.3
	commit "fix: a"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ -z "$(git ls-remote --tags "$BATS_TEST_TMPDIR/remote.git" v1.2.4)" ]
	[ ! -s "$STUB_LOG" ]
}

@test "github: pushes the tag, creates the Release, dispatches the caller" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export GITHUB_WORKFLOW_REF="example/app/.github/workflows/ci.yml@refs/heads/main"
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
	git tag v1.2.3
	commit "feat: a"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ -n "$(git ls-remote --tags "$BATS_TEST_TMPDIR/remote.git" v1.3.0)" ]
	grep -q '^https://api.github.com/repos/example/app/releases {"tag_name":"v1.3.0"' "$STUB_LOG"
	grep -q '"body":"### Features' "$STUB_LOG"
	grep -q '^https://api.github.com/repos/example/app/actions/workflows/ci.yml/dispatches {"ref":"v1.3.0"}' "$STUB_LOG"
	grep -qx 'released=true' "$GITHUB_OUTPUT"
	grep -qx 'tag=v1.3.0' "$GITHUB_OUTPUT"
	grep -q '^## Released v1.3.0' "$GITHUB_STEP_SUMMARY"
}

@test "github: a + in the tag is pushed, released and dispatched as is" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export GITHUB_WORKFLOW_REF="example/app/.github/workflows/ci.yml@refs/heads/main"
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	export AUTO_RELEASE_METADATA_CMD='echo up2.15.3'
	git tag v1.2.3+up2.15.3
	commit "fix: a"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ -n "$(git ls-remote --tags "$BATS_TEST_TMPDIR/remote.git" 'v1.2.4+up2.15.3')" ]
	grep -q '{"tag_name":"v1.2.4+up2.15.3"' "$STUB_LOG"
	grep -q 'compare/v1.2.3%2Bup2.15.3...v1.2.4%2Bup2.15.3' "$STUB_LOG"
	grep -q '/dispatches {"ref":"v1.2.4+up2.15.3"}' "$STUB_LOG"
}

@test "github: AUTO_RELEASE_DISPATCH=false skips the tag build" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export GITHUB_WORKFLOW_REF="example/app/.github/workflows/release.yml@refs/heads/main"
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git" AUTO_RELEASE_DISPATCH=false
	git tag v1.2.3
	commit "fix: a"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	! grep -q dispatches "$STUB_LOG"
}

@test "gitlab: creates the Release with the project token, no dispatch" {
	export GITLAB_CI=true CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_PROJECT_ID=42
	export CI_SERVER_HOST=gitlab.example.com CI_PROJECT_PATH=example/app
	export CI_PROJECT_URL=https://gitlab.example.com/example/app AUTO_RELEASE_TOKEN=secret
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	git tag v1.2.3
	commit "fix: a"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	grep -q '^https://gitlab.example.com/api/v4/projects/42/releases {"tag_name":"v1.2.4","name":"v1.2.4","description":"### Fixes' "$STUB_LOG"
	grep -q 'https://gitlab.example.com/example/app/-/commit/' "$STUB_LOG"
	! grep -q dispatches "$STUB_LOG"
}

@test "gitlab: no token fails before tagging" {
	export GITLAB_CI=true CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_PROJECT_ID=42
	export CI_SERVER_HOST=gitlab.example.com CI_PROJECT_PATH=example/app
	export CI_PROJECT_URL=https://gitlab.example.com/example/app
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	git tag v1.2.3
	commit "fix: a"
	run "$AUTO_RELEASE" release
	[ "$status" -ne 0 ]
	[[ "$output" == *"no token"* ]]
	[ -z "$(git tag --list v1.2.4)" ]
}

@test "forgejo: detected before github, uses the v1 API" {
	export GITHUB_ACTIONS=true FORGEJO_ACTIONS=true GITHUB_SERVER_URL=https://codeberg.org
	export GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git" AUTO_RELEASE_DISPATCH_WORKFLOW=ci.yml
	git tag v1.2.3
	commit "fix: a"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	grep -q '^https://codeberg.org/api/v1/repos/example/app/releases ' "$STUB_LOG"
	grep -q '^https://codeberg.org/api/v1/repos/example/app/actions/workflows/ci.yml/dispatches ' "$STUB_LOG"
}

@test "a failed Release still dispatches the build, then fails the job" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export GITHUB_WORKFLOW_REF="example/app/.github/workflows/ci.yml@refs/heads/main"
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	cat >"$BATS_TEST_TMPDIR/stubs/curl" <<-'EOF'
		#!/bin/sh
		for a; do case $a in *releases) echo '{"message":"Resource not accessible"}'; exit 22 ;; *dispatches) echo dispatched >>"$STUB_LOG" ;; esac; done
		cat >/dev/null
	EOF
	git tag v1.2.3
	commit "fix: a"
	run "$AUTO_RELEASE" release
	[ "$status" -ne 0 ]
	[[ "$output" == *"creating the Release for v1.2.4 failed"* ]]
	grep -qx dispatched "$STUB_LOG"
}

@test "a release run on a tag ref does nothing, so a dispatched tag build cannot loop" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	export GITHUB_REF=refs/tags/v1.2.3 AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	git tag v1.2.3
	commit "fix: a"
	run "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[[ "$output" == *"Running on tag v1.2.3"* ]]
	[ -z "$(git ls-remote --tags "$BATS_TEST_TMPDIR/remote.git")" ]
	[ ! -s "$STUB_LOG" ]
}

@test "gitlab: a tag pipeline does not release" {
	export GITLAB_CI=true CI_COMMIT_TAG=v1.2.3 AUTO_RELEASE_TOKEN=secret
	git tag v1.2.3
	commit "fix: a"
	run "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[[ "$output" == *"Running on tag v1.2.3"* ]]
}

@test "security: a Renovate fix(security) update releases at once" {
	export AUTO_RELEASE_STRATEGY=security
	git tag v1.2.3
	commit "chore(deps): update x"
	commit "fix(security): update filelock to 4.2.1"
	next_tag
	[ "$next" = v1.2.4 ]
	[[ "$output" == *"### Security"* ]]
}

@test "security: chores and features alone wait for Monday" {
	export AUTO_RELEASE_STRATEGY=security
	git tag v1.2.3
	commit "chore(deps): update python from 3.14.7 to 3.14.8"
	commit "feat: a"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"No security fix since v1.2.3"* ]]
}

@test "security: chore(security) and other types do not release" {
	export AUTO_RELEASE_STRATEGY=security
	git tag v1.2.3
	commit "chore(security): update a dev-only linter"
	commit "build(security): bump the test runner"
	next_tag
	[ "$next" = none ]
}

@test "security: a base image update that drops CVEs releases, listing them" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_3_24_3="CVE-2026-1 openssl;CVE-2026-2 zlib;CVE-2026-3 busybox"
	export STUB_VULNS_3_24_4="CVE-2026-3 busybox"
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'FROM alpine:3.24.4' 'RUN apk add --no-cache curl'
	commit "chore(deps): update alpine to 3.24.4"
	next_tag
	[ "$next" = v1.2.4 ]
	[[ "$output" == *"### Security fixes in the image"* ]]
	[[ "$output" == *'- [CVE-2026-1](https://nvd.nist.gov/vuln/detail/CVE-2026-1) in `openssl`'* ]]
	[[ "$output" == *'- [CVE-2026-2](https://nvd.nist.gov/vuln/detail/CVE-2026-2) in `zlib`'* ]]
	[[ "$output" != *"CVE-2026-3"* ]]
	grep -qx alpine:3.24.3 "$TRIVY_LOG"
	grep -qx alpine:3.24.4 "$TRIVY_LOG"
}

@test "security: one line per advisory, with every package it affects" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_3_24_3="CVE-2026-1 libc6;CVE-2026-1 libc-bin;openSUSE-SU-2026:22644-1 libgcc_s1;GHSA-abcd-efgh-ijkl requests lang-pkgs;CVE-2026-3 busybox"
	export STUB_VULNS_3_24_4="CVE-2026-3 busybox"
	dockerfile 'FROM alpine:3.24.3'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'FROM alpine:3.24.4'
	commit "chore(deps): update alpine to 3.24.4"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	expected=$(
		cat <<-'EOF'
			- [CVE-2026-1](https://nvd.nist.gov/vuln/detail/CVE-2026-1) in `libc-bin`, `libc6`
			- [GHSA-abcd-efgh-ijkl](https://github.com/advisories/GHSA-abcd-efgh-ijkl) in `requests`
			- openSUSE-SU-2026:22644-1 in `libgcc_s1`
		EOF
	)
	[ "$(printf '%s\n' "$output" | awk '/^### Security fixes in the image/ { on = 1; next } on && /^###/ { exit } on && /^- /')" = "$expected" ]
}

@test "security: global ARG defaults resolve in the base image reference" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_abc_ls12="CVE-2026-1 openssl" STUB_VULNS_abc_ls13=""
	dockerfile '# syntax=docker/dockerfile:1' 'ARG REGISTRY="docker.io"' 'ARG BASE_TAG=abc-ls12' \
		'FROM ${REGISTRY}/example/img:${BASE_TAG}' 'ARG BASE_TAG=ignored'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile '# syntax=docker/dockerfile:1' 'ARG REGISTRY="docker.io"' 'ARG BASE_TAG=abc-ls13' \
		'FROM $REGISTRY/example/img:${BASE_TAG:-latest}' 'ARG BASE_TAG=ignored'
	commit "chore(deps): update example/img to abc-ls13"
	next_tag
	[ "$next" = v1.2.4 ]
	[[ "$output" == *'- [CVE-2026-1](https://nvd.nist.gov/vuln/detail/CVE-2026-1) in `openssl`'* ]]
	grep -qx docker.io/example/img:abc-ls12 "$TRIVY_LOG"
	grep -qx docker.io/example/img:abc-ls13 "$TRIVY_LOG"
}

@test "security: the final stage is followed to the stage it builds on" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_aaa="CVE-2026-1 openssl" STUB_VULNS_bbb=""
	dockerfile 'FROM --platform=$BUILDPLATFORM golang:1.25 AS build' \
		'FROM nginx:1.29@sha256:aaa AS Base' 'RUN true' \
		'FROM base' 'COPY --from=build \' '    /out /usr/share/nginx/html'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'FROM --platform=$BUILDPLATFORM golang:1.26 AS build' \
		'FROM nginx:1.29@sha256:bbb AS Base' 'RUN true' \
		'FROM base' 'COPY --from=build \' '    /out /usr/share/nginx/html'
	commit "chore(deps): update nginx digest"
	next_tag
	[ "$next" = v1.2.4 ]
	[ "$(cat "$TRIVY_LOG")" = "$(printf 'nginx:1.29@sha256:aaa\nnginx:1.29@sha256:bbb')" ]
}

@test "security: an unchanged base image is not scanned and does not release" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-1 openssl" STUB_VULNS_latest=""
	dockerfile 'FROM python:3.14-slim' 'RUN pip install requests'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'FROM python:3.14-slim' 'RUN pip install requests httpx'
	commit "feat: add httpx"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"Base image of Dockerfile unchanged since v1.2.3: python:3.14-slim"* ]]
	[ ! -s "$TRIVY_LOG" ]
}

@test "security: a base image update without fixed CVEs does not release" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_3_24_3="CVE-2026-3 busybox"
	export STUB_VULNS_3_24_4="CVE-2026-3 busybox;CVE-2026-9 curl"
	dockerfile 'FROM alpine:3.24.3'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'FROM alpine:3.24.4'
	commit "chore(deps): update alpine to 3.24.4"
	next_tag
	[ "$next" = none ]
}

@test "security: listed Dockerfiles that do not exist are skipped" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_DOCKERFILES="Dockerfile, ./tools/Dockerfile missing/Dockerfile"
	export STUB_VULNS_1_2="CVE-2026-1 openssl;CVE-2026-2 zlib" STUB_VULNS_1_3="CVE-2026-2 zlib"
	DOCKERFILE=tools/Dockerfile dockerfile 'FROM syncthing/syncthing:1.2'
	commit "feat: add the tools image"
	git tag v1.2.3
	DOCKERFILE=tools/Dockerfile dockerfile 'FROM syncthing/syncthing:1.3'
	commit "chore(deps): update syncthing to 1.3"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *'- [CVE-2026-1](https://nvd.nist.gov/vuln/detail/CVE-2026-1) in `openssl`'* ]]
	[[ "$output" != *"CVE-2026-2"* ]]
	[[ "$stderr" != *"missing/Dockerfile"* ]]
}

@test "security: a Dockerfile added since the last version is not compared" {
	export AUTO_RELEASE_STRATEGY=security
	git tag v1.2.3
	dockerfile 'FROM alpine:3.24.4'
	commit "feat: add a Dockerfile"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"Dockerfile is new since v1.2.3"* ]]
}

@test "security: an unresolvable base image is skipped with a warning" {
	export AUTO_RELEASE_STRATEGY=security
	dockerfile 'ARG BASE' 'FROM ${BASE}'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'ARG BASE' 'FROM ${BASE}' 'RUN true'
	commit "fix(security): update requests to 2.33.0"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"cannot resolve the base image of Dockerfile"* ]]
	[[ "$output" == "## v1.2.4"* ]]
}

@test "security: a base image that cannot be scanned skips only that check" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_3_24_4=""
	dockerfile 'FROM alpine:3.24.3'
	commit "feat: add a Dockerfile"
	git tag v1.2.3
	dockerfile 'FROM alpine:3.24.4'
	commit "fix(security): update requests to 2.33.0"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"cannot scan alpine:3.24.3"* ]]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" != *"Security fixes in the image"* ]]
}

@test "security: a breaking fix(security) still bumps by the commit rules" {
	export AUTO_RELEASE_STRATEGY=security
	git tag v1.2.3
	commit "fix(security)!: drop TLS 1.1"
	next_tag
	[ "$next" = v2.0.0 ]
}

@test "rebuild: a finding only in the packages the image adds releases a patch, listing it" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-1 openssl;CVE-2026-5 curl;CVE-2026-6 nghttp2"
	export STUB_VULNS_3_24_3="CVE-2026-1 openssl"
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *"### Security fixes in the image"* ]]
	[[ "$output" == *"Rebuilding the image should fix these findings of v1.2.3:"* ]]
	[[ "$output" == *'- [CVE-2026-5](https://nvd.nist.gov/vuln/detail/CVE-2026-5) in `curl`'* ]]
	[[ "$output" == *'- [CVE-2026-6](https://nvd.nist.gov/vuln/detail/CVE-2026-6) in `nghttp2`'* ]]
	[[ "$output" != *"CVE-2026-1"* ]]
	[[ "$output" != *"No commits since"* ]]
	grep -qx ghcr.io/example/app:1.2.3 "$TRIVY_LOG"
	grep -qx alpine:3.24.3 "$TRIVY_LOG"
}

@test "rebuild: the image tag of a release tag has no +" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_3_24_3=""
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3+up2.15.3
	AUTO_RELEASE_METADATA_CMD='echo up2.15.3' run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	grep -qx ghcr.io/example/app:1.2.3 "$TRIVY_LOG"
}

@test "rebuild: findings the base image has too do not release" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-1 openssl" STUB_VULNS_3_24_3="CVE-2026-1 openssl;CVE-2026-2 zlib"
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"Fresh rebuild check: none in the packages Dockerfile installs"* ]]
}

@test "rebuild: a final stage that upgrades its packages counts the base image's findings" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-2 zlib" STUB_VULNS_3_24_3="CVE-2026-2 zlib"
	dockerfile 'FROM alpine:3.24.3' 'RUN apk upgrade --no-cache'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *'- [CVE-2026-2](https://nvd.nist.gov/vuln/detail/CVE-2026-2) in `zlib`'* ]]
	[[ "$stderr" == *"Dockerfile upgrades its OS packages"* ]]
	! grep -qx alpine:3.24.3 "$TRIVY_LOG"
}

@test "rebuild: apt-get upgrade is recognised, in a continued RUN line" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-2 zlib1g" STUB_VULNS_3_14_slim="CVE-2026-2 zlib1g"
	dockerfile 'FROM python:3.14-slim' 'RUN apt-get update \' '    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \' '    && rm -rf /var/lib/apt/lists/*'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	next_tag
	[ "$next" = v1.2.4 ]
}

@test "rebuild: an upgrade in an earlier stage or a comment does not count" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-2 zlib" STUB_VULNS_3_24_3="CVE-2026-2 zlib"
	dockerfile 'FROM alpine:3.24.3 AS build' 'RUN apk upgrade' 'FROM alpine:3.24.3' '# no apk upgrade here' 'RUN apk add --no-cache curl' 'RUN apt-get install --only-upgrade zlib1g'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	next_tag
	[ "$next" = none ]
}

@test "rebuild: language packages do not count, a rebuild keeps their versions" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-7 requests lang-pkgs" STUB_VULNS_3_14_slim=""
	dockerfile 'FROM python:3.14-slim' 'RUN pip install requests==2.0.0'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	next_tag
	[ "$next" = none ]
}

@test "rebuild: a release younger than AUTO_RELEASE_REBUILD_DAYS is not scanned" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-5 curl" STUB_VULNS_3_24_3=""
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3 6
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"v1.2.3 is 6 days old, under AUTO_RELEASE_REBUILD_DAYS=7"* ]]
	[ ! -s "$TRIVY_LOG" ]
}

@test "rebuild: AUTO_RELEASE_REBUILD_DAYS sets the age, 0 disables the check" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-5 curl" STUB_VULNS_3_24_3=""
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3 6
	AUTO_RELEASE_REBUILD_DAYS=5 next_tag
	[ "$next" = v1.2.4 ]
	: >"$TRIVY_LOG"
	AUTO_RELEASE_REBUILD_DAYS=0 next_tag
	[ "$next" = none ]
	[ ! -s "$TRIVY_LOG" ]
	AUTO_RELEASE_REBUILD_DAYS=weekly run "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$output" == *"AUTO_RELEASE_REBUILD_DAYS must be a whole number"* ]]
}

@test "rebuild: an image that cannot be scanned skips the check" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_3_24_3=""
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"cannot scan ghcr.io/example/app:1.2.3; skipping the fresh rebuild check"* ]]
	unset STUB_VULNS_3_24_3
	export STUB_VULNS_1_2_3="CVE-2026-5 curl"
	commit "fix(security): update requests to 2.33.0"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"cannot scan alpine:3.24.3; skipping the fresh rebuild check"* ]]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" != *"Security fixes in the image"* ]]
}

@test "rebuild: several Dockerfiles with one image are skipped" {
	export AUTO_RELEASE_STRATEGY=security AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export AUTO_RELEASE_DOCKERFILES="Dockerfile-master Dockerfile-minion"
	export STUB_VULNS_1_2_3="CVE-2026-5 curl" STUB_VULNS_3_24_3=""
	DOCKERFILE=Dockerfile-master dockerfile 'FROM alpine:3.24.3'
	DOCKERFILE=Dockerfile-minion dockerfile 'FROM alpine:3.24.3'
	commit "feat: add the images"
	old_tag v1.2.3
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"several Dockerfiles but one AUTO_RELEASE_IMAGE"* ]]
	[ ! -s "$TRIVY_LOG" ]
}

# Two images released with the same tag: app from Dockerfile, worker from
# worker/Dockerfile, both on alpine:3.24.3.
two_images() {
	export AUTO_RELEASE_IMAGES="ghcr.io/example/app=Dockerfile, ghcr.io/example/app/worker=worker/Dockerfile"
	export STUB_VULNS_3_24_3="CVE-2026-1 openssl"
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	DOCKERFILE=worker/Dockerfile dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache ffmpeg'
	commit "feat: add the images"
	old_tag v1.2.3
}

@test "rebuild: several images, one with findings a rebuild fixes, release and name it" {
	export AUTO_RELEASE_STRATEGY=commits
	export STUB_VULNS_REF_ghcr_io_example_app_1_2_3="CVE-2026-1 openssl"
	export STUB_VULNS_REF_ghcr_io_example_app_worker_1_2_3="CVE-2026-1 openssl;CVE-2026-8 ffmpeg"
	two_images
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *"### Security fixes in the images"* ]]
	[[ "$output" == *'Rebuilding `ghcr.io/example/app/worker` should fix these findings of v1.2.3:'* ]]
	[[ "$output" == *'- [CVE-2026-8](https://nvd.nist.gov/vuln/detail/CVE-2026-8) in `ffmpeg`'* ]]
	[[ "$output" != *'Rebuilding `ghcr.io/example/app` should fix'* ]]
	[[ "$output" != *"CVE-2026-1"* ]]
	grep -qx ghcr.io/example/app:1.2.3 "$TRIVY_LOG"
	grep -qx ghcr.io/example/app/worker:1.2.3 "$TRIVY_LOG"
	[[ "$stderr" == *"a rebuild of ghcr.io/example/app/worker should fix 1 findings"* ]]
}

@test "rebuild: several images with findings each get their own list" {
	export AUTO_RELEASE_STRATEGY=security
	export STUB_VULNS_REF_ghcr_io_example_app_1_2_3="CVE-2026-5 curl"
	export STUB_VULNS_REF_ghcr_io_example_app_worker_1_2_3="CVE-2026-8 ffmpeg"
	two_images
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *'Rebuilding `ghcr.io/example/app` should fix these findings of v1.2.3:'*'- [CVE-2026-5](https://nvd.nist.gov/vuln/detail/CVE-2026-5) in `curl`'*'Rebuilding `ghcr.io/example/app/worker` should fix'*'- [CVE-2026-8](https://nvd.nist.gov/vuln/detail/CVE-2026-8) in `ffmpeg`'* ]]
}

@test "rebuild: several images without findings a rebuild fixes do not release" {
	export AUTO_RELEASE_STRATEGY=commits
	export STUB_VULNS_REF_ghcr_io_example_app_1_2_3="CVE-2026-1 openssl"
	export STUB_VULNS_REF_ghcr_io_example_app_worker_1_2_3=""
	two_images
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"none in the packages Dockerfile installs"* ]]
	[[ "$stderr" == *"none in the packages worker/Dockerfile installs"* ]]
	[ "$(grep -c . "$TRIVY_LOG")" -eq 4 ]
}

@test "rebuild: an image of several that is missing is skipped, the others still count" {
	export AUTO_RELEASE_STRATEGY=commits
	export STUB_VULNS_REF_ghcr_io_example_app_1_2_3="CVE-2026-5 curl"
	two_images
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"warning: cannot scan ghcr.io/example/app/worker:1.2.3; skipping ghcr.io/example/app/worker"* ]]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *'- [CVE-2026-5](https://nvd.nist.gov/vuln/detail/CVE-2026-5) in `curl`'* ]]
	[[ "$output" != *"worker"* ]]
}

@test "rebuild: an image whose Dockerfile is not in the last version is skipped" {
	export AUTO_RELEASE_STRATEGY=commits
	export AUTO_RELEASE_IMAGES="ghcr.io/example/app ghcr.io/example/app/worker=./worker/Dockerfile"
	export STUB_VULNS_1_2_3="CVE-2026-5 curl" STUB_VULNS_3_24_3=""
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	commit "feat: add a Dockerfile"
	old_tag v1.2.3
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"worker/Dockerfile, which ghcr.io/example/app/worker is built from, is not in v1.2.3; skipping ghcr.io/example/app/worker"* ]]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *"### Security fixes in the images"* ]]
	[[ "$output" == *'Rebuilding `ghcr.io/example/app` should fix'* ]]
	! grep -q worker "$TRIVY_LOG"
}

@test "rebuild: the tag message names the images a fresh rebuild is for" {
	export GITLAB_CI=true CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_PROJECT_ID=1
	export CI_PROJECT_PATH=example/app CI_PROJECT_URL=https://gitlab.example.com/example/app
	export CI_SERVER_FQDN=gitlab.example.com AUTO_RELEASE_TOKEN=secret
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git" AUTO_RELEASE_STRATEGY=commits
	export STUB_VULNS_REF_ghcr_io_example_app_1_2_3="CVE-2026-1 openssl"
	export STUB_VULNS_REF_ghcr_io_example_app_worker_1_2_3="CVE-2026-8 ffmpeg"
	two_images
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ "$(git for-each-ref --format='%(contents)' refs/tags/v1.2.4)" = "$(printf 'v1.2.4\n\nFresh rebuild: ghcr.io/example/app/worker\nExpected fix: ghcr.io/example/app/worker CVE-2026-8 ffmpeg')" ]
	commit "fix: correct the retry count"
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ "$(git for-each-ref --format='%(contents)' refs/tags/v1.2.5)" = v1.2.5 ]
}

@test "rebuild: AUTO_RELEASE_IMAGES entries with a tag fail the run" {
	git tag v1.2.3
	AUTO_RELEASE_IMAGES="ghcr.io/example/app:latest=Dockerfile" run "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$output" == *"AUTO_RELEASE_IMAGES: 'ghcr.io/example/app:latest=Dockerfile' is not IMAGE=DOCKERFILE"* ]]
	AUTO_RELEASE_IMAGES="registry.example.com:5000/app=Dockerfile" run "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
}

@test "rebuild: the scheduled conventional run releases without feat or fix commits" {
	export AUTO_RELEASE_STRATEGY=conventional AUTO_RELEASE_IMAGE=registry.gitlab.com/example/app
	export STUB_VULNS_1_2_3="CVE-2026-5 curl" STUB_VULNS_aaa=""
	dockerfile 'FROM debian:13-slim@sha256:aaa' 'RUN apt-get install -y curl'
	# A lightweight tag, as before 0.4.0, counts from its commit's date.
	GIT_COMMITTER_DATE="$(($(date +%s) - 30 * 86400)) +0000" commit "feat: add a Dockerfile"
	git tag v1.2.3
	commit "chore(deps): update a dev tool"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"No feat/fix/perf/revert or breaking commit since v1.2.3."* ]]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *'- [CVE-2026-5](https://nvd.nist.gov/vuln/detail/CVE-2026-5) in `curl`'* ]]
	[[ "$output" == *"update a dev tool"* ]]
	grep -qx 'debian:13-slim@sha256:aaa' "$TRIVY_LOG"
}

@test "rebuild: the release tag is annotated, so the next run waits a week" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret AUTO_RELEASE_DISPATCH=false
	export AUTO_RELEASE_PUSH_URL="$BATS_TEST_TMPDIR/remote.git"
	export AUTO_RELEASE_STRATEGY=conventional AUTO_RELEASE_IMAGE=ghcr.io/example/app
	export STUB_VULNS_1_2_3="CVE-2026-5 curl" STUB_VULNS_1_2_4="CVE-2026-5 curl" STUB_VULNS_3_24_3=""
	# A job container without a git identity.
	unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
	export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.useConfigOnly GIT_CONFIG_VALUE_0=true
	dockerfile 'FROM alpine:3.24.3' 'RUN apk add --no-cache curl'
	GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com commit "feat: add a Dockerfile"
	old_tag_identity() { GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com old_tag "$@"; }
	old_tag_identity v1.2.3
	run --separate-stderr "$AUTO_RELEASE" release
	[ "$status" -eq 0 ]
	[ "$(git cat-file -t v1.2.4)" = tag ]
	[[ "$(git cat-file -p v1.2.4)" == *"tagger auto-release <auto-release@localhost>"* ]]
	[ "$(git for-each-ref --format='%(contents)' refs/tags/v1.2.4)" = "$(printf 'v1.2.4\n\nFresh rebuild: ghcr.io/example/app\nExpected fix: ghcr.io/example/app CVE-2026-5 curl')" ]
	[ -n "$(git ls-remote --tags "$BATS_TEST_TMPDIR/remote.git" 'v1.2.4^{}')" ]
	grep -q '"body":"### Security fixes in the image' "$STUB_LOG"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"v1.2.4 is 0 days old"* ]]
	# A week on, v1.2.4 still has the finding the rebuild was to fix: the
	# distribution's fix did not reach it, so it is not claimed again.
	GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com GIT_COMMITTER_DATE="$(($(date +%s) - 8 * 86400)) +0000" git tag -f -a -m "$(git for-each-ref --format='%(contents)' refs/tags/v1.2.4)" v1.2.4 >/dev/null
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"already listed 1 of them"* ]]
}

@test "maintenance: tooling-only changes do not release" {
	export AUTO_RELEASE_STRATEGY=conventional
	old_tag v1.2.3 30
	touch_commit "ci: run the tests on pull requests" .github/workflows/ci.yml
	touch_commit "chore(deps): update ruff to 0.15.2" .pre-commit-config.yaml
	touch_commit "docs: explain the flags" README.md docs/usage.md
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"Maintenance release: no runtime input changed since v1.2.3"* ]]
}

@test "maintenance: a runtime change one day under the threshold does not release" {
	export AUTO_RELEASE_STRATEGY=conventional
	old_tag v1.2.3 6
	bump_requests
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == *"runtime inputs changed, but v1.2.3 is 6 days old, under 7 days"* ]]
}

@test "maintenance: a weekly run that starts a few hours earlier than last week's still releases" {
	export AUTO_RELEASE_STRATEGY=conventional
	# Last week's scheduled run started at 15:00, this week's at 09:00.
	GIT_COMMITTER_DATE="$(($(date +%s) - 7 * 86400 + 6 * 3600)) +0000" git tag -a -m v1.2.3 v1.2.3
	bump_requests
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$stderr" == *"Maintenance release: v1.2.3 is 7 days old and runtime inputs changed"* ]]
}

@test "maintenance: a runtime change at the threshold releases a patch, listing the updates" {
	export AUTO_RELEASE_STRATEGY=conventional
	uv_lock requests 2.32.0
	commit "chore: lock the dependencies"
	old_tag v1.2.3 7
	uv_lock requests 2.33.0
	touch_commit "chore(deps): update requests from 2.32.0 to 2.33.0" pyproject.toml
	touch_commit "chore(deps): update python from 3.15.0 to 3.15.1" Dockerfile
	touch_commit "ci: cache the virtualenv" .gitlab-ci.yml
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$stderr" == *"Maintenance release: v1.2.3 is 7 days old and runtime inputs changed"* ]]
	notes=$(printf '%s\n' "$output" | sed -E 's/ \([0-9a-f]{7}\)$//')
	expected=$(
		cat <<-'EOF'
			## v1.2.4

			### Dependencies

			- update python from 3.15.0 to 3.15.1
			- update requests from 2.32.0 to 2.33.0
		EOF
	)
	[ "$notes" = "$expected" ]
}

@test "maintenance: a feat still releases a minor, without the maintenance section" {
	export AUTO_RELEASE_STRATEGY=conventional
	old_tag v1.2.3 30
	bump_requests
	touch_commit "feat: add the --json flag" src/app.py
	next_tag
	[ "$next" = v1.3.0 ]
	[[ "$output" != *"Maintenance release"* ]]
	[[ "$output" == *"update requests from 2.32.0 to 2.33.0"* ]]
}

# The Dependencies section of the plan in $output: its list, without the
# heading.
maintenance_list() {
	printf '%s\n' "$output" | awk '/^### Dependencies/ { on = 1; next } on && /^(###|\*\*)/ { exit } on && /^ *- /'
}

@test "maintenance: uv.lock and requirements files list each version change" {
	export AUTO_RELEASE_STRATEGY=conventional
	uv_lock certifi 2026.1.1 httpx 2.16.2 httpx 2.17.0 idna 3.20 pysocks 1.7.1
	printf '%s\n' '# uv, hash-checked' 'uv==0.13.9 \' '    --hash=sha256:aaaa' \
		'requests[socks] == 2.32.0 ; python_version >= "3.15"' >requirements-uv.txt
	git add requirements-uv.txt
	commit "chore: lock the dependencies"
	old_tag v1.2.3 7
	uv_lock httpx 2.18.0 httpx 2.19.0 idna 3.21 pysocks 1.7.1 urllib3 2.6.0
	printf '%s\n' '# uv, hash-checked' 'uv==0.13.13 \' '    --hash=sha256:bbbb' \
		'requests[socks] == 2.32.0 ; python_version >= "3.15"' >requirements-uv.txt
	git add requirements-uv.txt
	commit "chore(deps): maintain lock files"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == "## v1.2.4"* ]]
	expected=$(
		cat <<-'EOF'
			- uv from 0.13.9 to 0.13.13
			- certifi 2026.1.1 (removed)
			- httpx from 2.16.2, 2.17.0 to 2.18.0, 2.19.0
			- idna from 3.20 to 3.21
			- urllib3 2.6.0 (added)
		EOF
	)
	[ "$(maintenance_list)" = "$expected" ]
}

@test "maintenance: package-lock.json, composer.lock and go.mod list each version change" {
	export AUTO_RELEASE_STRATEGY=conventional
	npm_lock() {
		printf '{"lockfileVersion": 3, "packages": {"": {"name": "app", "version": "1.0.0"},
			"node_modules/express": {"version": "%s"},
			"node_modules/express/node_modules/qs": {"version": "%s"}}}\n' "$1" "$2" >package-lock.json
	}
	composer_lock() {
		printf '{"packages": [{"name": "monolog/monolog", "version": "%s"}],
			"packages-dev": [{"name": "phpunit/phpunit", "version": "%s"}]}\n' "$1" "$2" >composer.lock
	}
	go_mod() {
		printf 'module example.com/app\n\ngo 1.25\n\nrequire github.com/spf13/cobra v1.9.1\n\nrequire (\n\tgolang.org/x/net %s\n\tgolang.org/x/text v0.25.0 // indirect\n)\n' "$1" >go.mod
		echo "$1" >>go.sum
	}
	npm_lock 5.1.0 6.13.0
	composer_lock 3.8.0 11.0.0
	go_mod v0.40.0
	git add package-lock.json composer.lock go.mod go.sum
	commit "chore: lock the dependencies"
	old_tag v1.2.3 7
	npm_lock 5.2.0 6.14.0
	composer_lock 3.9.0 12.0.0
	go_mod v0.41.0
	git add package-lock.json composer.lock go.mod go.sum
	commit "chore(deps): maintain lock files"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	expected=$(
		cat <<-'EOF'
			- monolog/monolog from 3.8.0 to 3.9.0
			- golang.org/x/net from v0.40.0 to v0.41.0
			- express from 5.1.0 to 5.2.0
			- qs from 6.13.0 to 6.14.0
		EOF
	)
	[ "$(maintenance_list)" = "$expected" ]
}

@test "maintenance: a long list stops at 30, a file that does not parse adds nothing" {
	export AUTO_RELEASE_STRATEGY=conventional
	set --
	for i in $(seq 10 44); do set -- "$@" "pkg$i" 1.0.0; done
	uv_lock "$@"
	echo '{"packages": {}}' >package-lock.json
	printf '%s\n' 'flask==3.1.0 \' '    --hash=sha256:aaaa' >requirements.txt
	git add package-lock.json requirements.txt
	commit "chore: lock the dependencies"
	old_tag v1.2.3 7
	set --
	for i in $(seq 10 44); do set -- "$@" "pkg$i" 1.0.1; done
	uv_lock "$@"
	echo '{"packages": {' >package-lock.json
	printf '%s\n' 'flask==3.1.0 \' '    --hash=sha256:bbbb' >requirements.txt
	git add package-lock.json requirements.txt
	commit "chore(deps): maintain lock files"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	list=$(maintenance_list)
	[[ "$list" != *"package-lock.json"* ]] && [[ "$list" != *"flask"* ]]
	[ "$(printf '%s\n' "$list" | grep -c '^- pkg[0-9]* from 1.0.0 to 1.0.1$')" -eq 30 ]
	[ "$(printf '%s\n' "$list" | sed -n '1p;30p;$p')" = "$(printf '%s\n' '- pkg10 from 1.0.0 to 1.0.1' '- pkg39 from 1.0.0 to 1.0.1' '- … and 5 more')" ]
}

@test "maintenance: patterns match file names in any directory, AUTO_RELEASE_RUNTIME_PATHS replaces them" {
	export AUTO_RELEASE_STRATEGY=conventional
	old_tag v1.2.3 8
	mkdir -p tools vendor
	echo 'flask==3.1.1' >tools/requirements.txt
	git add tools/requirements.txt
	commit "chore(deps): update flask to 3.1.1"
	run --separate-stderr "$AUTO_RELEASE" plan
	[[ "$output" == "## v1.2.4"* ]]
	[[ "$output" == *'- update flask to 3.1.1'* ]]
	AUTO_RELEASE_RUNTIME_PATHS="src/*, go.mod" next_tag
	[ "$next" = none ]
	printf 'module x\n\nrequire golang.org/x/net v0.41.0\n' >vendor/go.mod
	git add vendor/go.mod
	commit "chore(deps): update golang.org/x/net to 0.41.0"
	AUTO_RELEASE_RUNTIME_PATHS="src/*, go.mod" next_tag
	[ "$next" = v1.2.4 ]
	[[ "$output" == *'- update golang.org/x/net to 0.41.0'* ]]
	[[ "$output" != *"flask"* ]]
}

@test "maintenance: an update reverted before the release changes nothing" {
	export AUTO_RELEASE_STRATEGY=conventional
	echo "requests==2.32.0" >requirements.txt
	git add requirements.txt
	commit "chore: pin requests"
	old_tag v1.2.3 30
	echo "requests==2.33.0" >requirements.txt
	git commit -q -am "chore(deps): update requests to 2.33.0"
	echo "requests==2.32.0" >requirements.txt
	git commit -q -am "chore(deps): roll back requests to 2.32.0"
	next_tag
	[ "$next" = none ]
}

@test "maintenance: AUTO_RELEASE_MAINTENANCE_DAYS sets the age, 0 disables it" {
	export AUTO_RELEASE_STRATEGY=conventional
	old_tag v1.2.3 3
	bump_requests
	AUTO_RELEASE_MAINTENANCE_DAYS=3 next_tag
	[ "$next" = v1.2.4 ]
	AUTO_RELEASE_MAINTENANCE_DAYS=0 next_tag
	[ "$next" = none ]
	AUTO_RELEASE_MAINTENANCE_DAYS=weekly run "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$output" == *"AUTO_RELEASE_MAINTENANCE_DAYS must be a whole number"* ]]
}

@test "maintenance: only conventional runs release dependency updates" {
	old_tag v1.2.3 30
	printf 'module x\n\nrequire golang.org/x/net v0.40.0\n' >go.mod
	git add go.mod
	commit "chore(deps): update golang.org/x/net to 0.40.0"
	AUTO_RELEASE_STRATEGY=security next_tag
	[ "$next" = none ]
	AUTO_RELEASE_STRATEGY=conventional next_tag
	[ "$next" = v1.2.4 ]
}

# A GitLab job on the default branch, running Monday's conventional plan,
# with curl answering the CI minutes query with STUB_GRAPHQL (or failing
# when STUB_FAIL is set). The stub logs the URL, the Authorization header and
# the body.
gitlab_minutes() {
	export GITLAB_CI=true CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_PROJECT_ID=42
	export CI_SERVER_HOST=gitlab.example.com CI_SERVER_URL=https://gitlab.example.com
	export CI_PROJECT_PATH=example/app CI_PROJECT_URL=https://gitlab.example.com/example/app
	export AUTO_RELEASE_STRATEGY=conventional
	cat >"$BATS_TEST_TMPDIR/stubs/curl" <<-'EOF'
		#!/bin/sh
		url="" data="" auth=""
		while [ $# -gt 0 ]; do
			case $1 in
			--data) [ "$2" = @- ] && data=$(cat); shift ;;
			-H) case $2 in Authorization:*) auth=$2 ;; esac; shift ;;
			-X | --retry | --max-time) shift ;;
			http*) url=$1 ;;
			esac
			shift
		done
		printf '%s %s %s\n' "$url" "$auth" "$data" >>"$STUB_LOG"
		if [ -n "${STUB_FAIL:-}" ]; then echo '{"message":"401 Unauthorized"}'; exit 22; fi
		printf '%s\n' "$STUB_GRAPHQL"
	EOF
}

# ciMinutesUsage's answer: MINUTES used in the month starting on DATE, and
# an older month that must not count.
minutes_used() {
	printf '{"data":{"ciMinutesUsage":{"nodes":[{"monthIso8601":"%s","minutes":%s},{"monthIso8601":"2020-01-01","minutes":999}]}}}' "$1" "$2"
}

@test "budget: GitLab waits 28 days when the projected CI minutes exceed the budget" {
	gitlab_minutes
	export CI_MINUTES_TOKEN=minutes-secret AUTO_RELEASE_TODAY=2026-11-10
	export STUB_GRAPHQL="$(minutes_used 2026-11-01 150)"
	old_tag v1.2.3 8
	bump_requests
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	# 150 minutes by day 10 of 30: 450 at the month's end, 112% of 400.
	[[ "$stderr" == *"CI minutes: 150 of 400 by day 10 of 30, projected 450 at the month's end (112%), budget 85%"* ]]
	[[ "$stderr" == *"CI minutes over budget, so it waits 28 days; v1.2.3 is 8 days old"* ]]
	grep -q '^https://gitlab.example.com/api/graphql Authorization: Bearer minutes-secret .*ciMinutesUsage(date: \\"2026-11-01\\")' "$STUB_LOG"
}

@test "budget: GitLab keeps 7 days under the budget" {
	gitlab_minutes
	export CI_MINUTES_TOKEN=minutes-secret AUTO_RELEASE_TODAY=2026-11-10
	export STUB_GRAPHQL="$(minutes_used 2026-11-01 100)"
	old_tag v1.2.3 8
	bump_requests
	next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"projected 300 at the month's end (75%)"* ]]
}

@test "budget: the projection counts the days of the month, leap years included" {
	gitlab_minutes
	export CI_MINUTES_TOKEN=minutes-secret
	old_tag v1.2.3 8
	bump_requests
	# 170 by day 14 of 28: 340, exactly 85%, not over.
	AUTO_RELEASE_TODAY=2027-02-14 STUB_GRAPHQL="$(minutes_used 2027-02-01 170)" next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"by day 14 of 28, projected 340 at the month's end (85%)"* ]]
	# 2028 is a leap year: 170 * 29 / 14 = 352, 88%.
	AUTO_RELEASE_TODAY=2028-02-14 STUB_GRAPHQL="$(minutes_used 2028-02-01 170)" next_tag
	[ "$next" = none ]
	[[ "$stderr" == *"by day 14 of 29, projected 352 at the month's end (88%)"* ]]
	# 1900 was not, 2000 was.
	AUTO_RELEASE_TODAY=1900-02-07 STUB_GRAPHQL="$(minutes_used 1900-02-01 10)" next_tag
	[[ "$stderr" == *"by day 7 of 28,"* ]]
	AUTO_RELEASE_TODAY=2000-02-07 STUB_GRAPHQL="$(minutes_used 2000-02-01 10)" next_tag
	[[ "$stderr" == *"by day 7 of 29,"* ]]
	# A month with no usage yet has no node: 0 minutes.
	AUTO_RELEASE_TODAY=2026-12-01 STUB_GRAPHQL="$(minutes_used 2026-11-01 400)" next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"CI minutes: 0 of 400 by day 1 of 31"* ]]
	# The quota and the budget are settings.
	AUTO_RELEASE_MINUTES_QUOTA=1000 AUTO_RELEASE_MINUTES_BUDGET_PCT=50 \
		AUTO_RELEASE_TODAY=2026-11-15 STUB_GRAPHQL="$(minutes_used 2026-11-01 300)" next_tag
	[ "$next" = none ]
	[[ "$stderr" == *"300 of 1000 by day 15 of 30, projected 600 at the month's end (60%), budget 50%"* ]]
}

@test "budget: a release 28 days old goes out without asking" {
	gitlab_minutes
	export CI_MINUTES_TOKEN=minutes-secret AUTO_RELEASE_TODAY=2026-11-10
	export STUB_GRAPHQL="$(minutes_used 2026-11-01 400)"
	old_tag v1.2.3 28
	bump_requests
	next_tag
	[ "$next" = v1.2.4 ]
	! grep -q graphql "$STUB_LOG"
	AUTO_RELEASE_MAINTENANCE_DAYS_OVER_BUDGET=30 next_tag
	[ "$next" = none ]
}

@test "budget: without CI_MINUTES_TOKEN GitLab keeps 7 days and says so" {
	gitlab_minutes
	old_tag v1.2.3 8
	bump_requests
	next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"no CI_MINUTES_TOKEN (a read_api token), so the usage is unknown; keeping 7 days"* ]]
	[ ! -s "$STUB_LOG" ]
}

@test "budget: a failed query keeps 7 days and says why" {
	gitlab_minutes
	export CI_MINUTES_TOKEN=minutes-secret
	old_tag v1.2.3 8
	bump_requests
	STUB_FAIL=1 next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"the usage query failed, keeping 7 days"*"401 Unauthorized"* ]]
	[[ "$stderr" != *"minutes-secret"* ]]
	STUB_GRAPHQL='{"errors":[{"message":"Field ciMinutesUsage needs read_api"}]}' next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"the usage query failed, keeping 7 days"*"needs read_api"* ]]
	STUB_GRAPHQL='{"data":{"ciMinutesUsage":null}}' next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"the usage query failed"* ]]
}

@test "budget: 0 turns the check off, and other forges never ask" {
	gitlab_minutes
	export CI_MINUTES_TOKEN=minutes-secret STUB_GRAPHQL="$(minutes_used 2026-11-01 400)"
	old_tag v1.2.3 8
	bump_requests
	AUTO_RELEASE_MINUTES_BUDGET_PCT=0 next_tag
	[ "$next" = v1.2.4 ]
	[[ "$stderr" == *"CI minutes check: off"* ]]
	unset GITLAB_CI
	GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app next_tag
	[ "$next" = v1.2.4 ]
	[ ! -s "$STUB_LOG" ]
	AUTO_RELEASE_MINUTES_BUDGET_PCT=most run "$AUTO_RELEASE" plan
	[ "$status" -ne 0 ]
	[[ "$output" == *"AUTO_RELEASE_MINUTES_BUDGET_PCT must be a whole number"* ]]
}

@test "links: a commit links the pull request that merged it, a direct push its commit" {
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/app GITHUB_TOKEN=secret
	git tag v1.2.3
	git checkout -q -b topic
	commit "feat: add the flag"
	commit "fix: name the flag"
	commit "chore(deps): update requests from 2.32.0 to 2.33.0"
	commit "chore(deps): update requests from 2.33.0 to 2.34.0"
	git checkout -q main
	git merge -q --no-ff -m "Merge pull request #12 from example/topic" topic
	commit "fix: a direct push"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" | grep -qxF -- '- add the flag ([#12](https://github.com/example/app/pull/12))'
	printf '%s\n' "$output" | grep -qxF -- '- name the flag ([#12](https://github.com/example/app/pull/12))'
	printf '%s\n' "$output" | grep -qxF -- '- update requests from 2.32.0 to 2.34.0 ([#12](https://github.com/example/app/pull/12))'
	sha=$(git rev-parse HEAD)
	printf '%s\n' "$output" | grep -qxF -- "- a direct push ([${sha:0:7}](https://github.com/example/app/commit/$sha))"
}

@test "links: a GitLab merge request, from its merge commit's body or subject" {
	export GITLAB_CI=true CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_PROJECT_ID=1
	export CI_PROJECT_PATH=example/app CI_PROJECT_URL=https://gitlab.example.com/example/app
	export CI_SERVER_FQDN=gitlab.example.com
	git tag v1.2.3
	git checkout -q -b one
	commit "feat: one"
	git checkout -q main
	git merge -q --no-ff -m "$(printf "Merge branch 'one' into 'main'\n\nfeat: one\n\nSee merge request example/app!7")" one
	git checkout -q -b two
	commit "fix: two"
	git checkout -q main
	git merge -q --no-ff -m "Merge request 'fix: two' (example/app!8) from two into main" two
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" | grep -qxF -- '- one ([!7](https://gitlab.example.com/example/app/-/merge_requests/7))'
	printf '%s\n' "$output" | grep -qxF -- '- two ([!8](https://gitlab.example.com/example/app/-/merge_requests/8))'
}

@test "fold: a pull request's supporting commits stay out when it has a user-facing one" {
	git tag v1.2.3
	git checkout -q -b topic
	commit "fix: keep the retry count"
	commit "docs: describe the retry count"
	commit "refactor: share the retry loop"
	commit "test: cover the retry count"
	git checkout -q main
	git merge -q --no-ff -m "Merge pull request #12 from example/topic" topic
	git checkout -q -b docs-only
	commit "docs: explain the flags"
	git checkout -q main
	git merge -q --no-ff -m "Merge pull request #13 from example/docs-only" docs-only
	commit "refactor: a direct push"
	run --separate-stderr "$AUTO_RELEASE" plan
	[ "$status" -eq 0 ]
	[[ "$output" == *"keep the retry count (#12)"* ]]
	[[ "$output" != *"describe the retry count"* ]]
	[[ "$output" != *"share the retry loop"* ]]
	[[ "$output" != *"cover the retry count"* ]]
	[[ "$output" == *"explain the flags (#13)"* ]]
	[[ "$output" == *"a direct push"* ]]
}
