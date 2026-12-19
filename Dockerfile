# The one artifact every forge runs: GitHub and Forgejo as a job container,
# GitLab as the job image. No ENTRYPOINT, so each CI system's shell runs.

# trivy (a static binary) for the security strategy's image scans; Alpine
# stable does not package it.
FROM ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36 AS trivy

FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS runtime

# Unpinned on purpose: the Alpine release fixes their versions, and Renovate
# moves the base image digest.
# hadolint ignore=DL3018
RUN apk add --no-cache ca-certificates crane curl git git-cliff jq
COPY --from=trivy /usr/local/bin/trivy /usr/local/bin/trivy
COPY bin/auto-release /usr/local/bin/auto-release
COPY share/auto-release/ /usr/local/share/auto-release/

# CI builds this stage to run the tests against the installed layout and the
# exact tool versions above.
FROM runtime AS test
# hadolint ignore=DL3018
RUN apk add --no-cache bats
COPY tests/ /src/tests/
RUN AUTO_RELEASE_BIN=/usr/local/bin/auto-release bats /src/tests

FROM runtime
# Alpine's security fixes published since the base image was built; the
# fresh rebuild check counts the base image's findings because of this line.
RUN apk upgrade --no-cache
