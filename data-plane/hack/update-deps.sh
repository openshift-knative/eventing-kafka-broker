#!/usr/bin/env bash

# Copyright 2026 The Knative Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# One-stop shop for updating the maven-lockfile lockfiles after a dependency
# change (pom.xml version bumps, jars added/removed). Run it from anywhere in
# the data-plane directory:
#
#   ./hack/update-deps.sh
#
# Steps:
#   0. Compare the Maven version of the hermetic builder image with the mvnw
#      wrapper and align the wrapper if they differ. Default lifecycle plugin
#      versions (e.g. maven-jar-plugin) come from Maven itself, so a wrapper
#      older/newer than the image's mvn records the wrong ones in the
#      lockfile and the offline build then fails to resolve them.
#   1. Regenerate every release-reactor module's lockfile.json with
#      maven-lockfile (via mvnw, so the wrapper's Maven version is used -- see
#      step 0). ``-Drelease`` keeps the reactor identical to the hermetic
#      image builds (receiver-loom / dispatcher-loom): benchmarks and tests
#      are excluded, matching the lockfile set the Konflux pipelines prefetch.
#   2. Run hack/hermeto-lockfile-fixup.py, which merges everything the
#      hermetic (Konflux) build needs but maven-lockfile cannot record:
#      parent-POM chains, imported-BOM chains, local-parent rewrites and
#      empty-resolution backfills.
#
# Environment knobs (all optional):
#   JAVA_BUILDER_IMAGE       image whose mvn the hermetic build uses; default
#                            registry.access.redhat.com/ubi9/openjdk-21 (what
#                            the Konflux build-images task passes as
#                            JAVA_BUILDER). Needs podman or docker to inspect.
#   LOCKFILE_PLUGIN_VERSION  maven-lockfile version; default 5.19.1 (parallel
#                            checksum pre-warm makes it ~8x faster than the
#                            5.18.x line; validated in testing)
#   MAVEN_ARGS               extra arguments for the generate step
#
# Afterwards review the diff (git diff --stat) and commit the lockfiles
# together with the pom change that caused them.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

JAVA_BUILDER_IMAGE="${JAVA_BUILDER_IMAGE:-registry.access.redhat.com/ubi9/openjdk-21}"
LOCKFILE_PLUGIN_VERSION="${LOCKFILE_PLUGIN_VERSION:-5.19.1}"

function log() {
  printf '\033[0;32m=== %s ===\033[0m\n' "$*"
}

# python.org macOS builds ship without CA certificates, which breaks the
# fixup's remote checksum/pom fetches with TLS verification errors. Point
# Python at the system bundle; no-op where verification already works and on
# Linux where the path does not exist.
if [[ -z "${SSL_CERT_FILE:-}" && -f /etc/ssl/cert.pem ]]; then
  export SSL_CERT_FILE=/etc/ssl/cert.pem
fi

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "WARNING: working tree is dirty; the lockfile diff will be hard to review." >&2
fi

function wrapper_maven_version() {
  sed -n 's#.*/apache-maven-\([0-9][^/]*\)-bin\.zip#\1#p' .mvn/wrapper/maven-wrapper.properties
}

function image_maven_version() {
  local runtime
  if command -v podman >/dev/null 2>&1; then
    runtime=podman
  elif command -v docker >/dev/null 2>&1; then
    runtime=docker
  else
    echo ""
    return
  fi
  "${runtime}" run --rm "${JAVA_BUILDER_IMAGE}" mvn --version 2>/dev/null |
    awk '/^Apache Maven/ {print $3; exit}'
}

log "Step 0/2: checking Maven version parity with ${JAVA_BUILDER_IMAGE}"
IMAGE_MVN="$(image_maven_version || true)"
WRAPPER_MVN="$(wrapper_maven_version)"
if [[ -z "${IMAGE_MVN}" ]]; then
  echo "WARNING: could not determine the image's Maven version (no podman/docker, or VM not running);" >&2
  echo "         skipping the parity check. Make sure the wrapper matches the builder image's mvn:" >&2
  echo "         wrapper=${WRAPPER_MVN}" >&2
elif [[ "${IMAGE_MVN}" != "${WRAPPER_MVN}" ]]; then
  echo "Maven version mismatch: wrapper=${WRAPPER_MVN}, ${JAVA_BUILDER_IMAGE}=${IMAGE_MVN}."
  echo "Aligning the wrapper to ${IMAGE_MVN} via maven-wrapper-plugin (default lifecycle plugin"
  echo "versions must match the hermetic builder, e.g. maven-jar-plugin). Note: this also"
  echo "refreshes the mvnw scripts and wrapper properties to the latest wrapper layout."
  ./mvnw -q wrapper:wrapper -Dmaven="${IMAGE_MVN}"
else
  echo "Maven versions match (${WRAPPER_MVN})."
fi

QUARKUS_VERSION="$(sed -n 's/.*<quarkus.version>\([^<]*\)<.*/\1/p' pom.xml)"
VERTX_VERSION="$(sed -n 's/.*<vertx.version>\([^<]*\)<.*/\1/p' pom.xml)"
log "Updating lockfiles: Quarkus ${QUARKUS_VERSION}, Vert.x ${VERTX_VERSION}"

log "Step 1/2: regenerating lockfiles with maven-lockfile ${LOCKFILE_PLUGIN_VERSION}"
# shellcheck disable=SC2086  # MAVEN_ARGS is intentionally word-split
./mvnw -q -DskipTests -Drelease ${MAVEN_ARGS:-} \
  "io.github.chains-project:maven-lockfile:${LOCKFILE_PLUGIN_VERSION}:generate"

log "Step 2/2: running hermeto lockfile fixup"
python3 hack/hermeto-lockfile-fixup.py

log "Done in ${SECONDS}s"

echo
echo "Changed lockfiles:"
git status --short -- '*lockfile.json'
