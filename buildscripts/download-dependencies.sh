#!/bin/sh
# Copyright  observIQ, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# This script downloads common dependencies (plugins + the JMX receiver jar)
# Into the directory specified by the first argument. If no argument is specified,
# the dependencies will be downloaded into the current working directory.
#
# Pass --aix to build only the AIX supervisor from the custom fork.
# Without --aix, builds all non-AIX platform supervisors from upstream.
set -e

AIX_MODE=false
DOWNLOAD_DIR="${1:-.}"
shift || true
for arg in "$@"; do
    case "$arg" in
        --aix) AIX_MODE=true ;;
    esac
done
BASEDIR="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
PROJECT_BASE="$BASEDIR/.."

# HACK(dakota): workaround for getting supervisor binaries until releases are supported
# https://github.com/open-telemetry/opentelemetry-collector-contrib/issues/24293
# download contrib repo and manually build supervisor repos

mkdir -p "$DOWNLOAD_DIR/supervisor_bin"

if [ "$AIX_MODE" = true ]; then
    # Build supervisor for AIX from custom fork with AIX compatibility patches
    echo "Cloning AIX supervisor repo (custom fork)"
    AIX_SUPERVISOR_REPO="https://github.com/observIQ/opentelemetry-collector-contrib.git"
    # Tag on the patch/aix_config-<version>.x branch: the upstream supervisor
    # version plus our AIX patches. Bump it with SUPERVISOR_VERSION below.
    AIX_SUPERVISOR_TAG="v0.162.0-aix.3"
    AIX_PLATFORMS=("aix/ppc64")

    mkdir "$DOWNLOAD_DIR/opentelemetry-collector-contrib-aix"
    cd $DOWNLOAD_DIR/opentelemetry-collector-contrib-aix
    git init
    git remote add origin "$AIX_SUPERVISOR_REPO"
    git config core.sparseCheckout true
    echo "cmd/opampsupervisor" >> .git/info/sparse-checkout
    # Same local replace directives as the upstream path below.
    echo "extension/basicauthextension" >> .git/info/sparse-checkout
    echo "extension/bearertokenauthextension" >> .git/info/sparse-checkout
    echo "extension/oauth2clientauthextension" >> .git/info/sparse-checkout
    echo "extension/internal" >> .git/info/sparse-checkout
    git fetch origin --depth 1 tag "$AIX_SUPERVISOR_TAG"
    git checkout "$AIX_SUPERVISOR_TAG"

    cd "cmd/opampsupervisor"
    for PLATFORM in "${AIX_PLATFORMS[@]}"; do
        IFS="/" read -r GOOS GOARCH <<< "${PLATFORM}"
        echo "Building AIX supervisor for $GOOS/$GOARCH"
        GOOS="$GOOS" GOARCH="$GOARCH" CGO_ENABLED=0 go build -o $PROJECT_BASE/$DOWNLOAD_DIR/supervisor_bin/opampsupervisor_${GOOS}_${GOARCH} .
    done
    $(cd $PROJECT_BASE/$DOWNLOAD_DIR && rm -rf opentelemetry-collector-contrib-aix)
else
    # Build supervisor for all non-AIX platforms from upstream, pinned to a
    # release tag so upstream main churn can't break our release prep. Bump this
    # to match the collector version when updating OTel.
    SUPERVISOR_VERSION="v0.162.0"
    echo "Cloning upstream supervisor repo at $SUPERVISOR_VERSION"
    SUPERVISOR_REPO="https://github.com/open-telemetry/opentelemetry-collector-contrib.git"
    PLATFORMS=("linux/amd64" "linux/arm64" "linux/ppc64" "linux/ppc64le" "linux/s390x" "darwin/amd64" "darwin/arm64" "windows/amd64" "windows/arm64")

    mkdir "$DOWNLOAD_DIR/opentelemetry-collector-contrib"
    cd $DOWNLOAD_DIR/opentelemetry-collector-contrib
    git init
    git remote add origin "$SUPERVISOR_REPO"
    git config core.sparseCheckout true
    echo "cmd/opampsupervisor" >> .git/info/sparse-checkout
    # The supervisor wires in auth extensions whose go.mod uses local replace
    # directives (../../extension/...), so those sibling modules (and the
    # internal modules they in turn replace) must be present in the checkout.
    echo "extension/basicauthextension" >> .git/info/sparse-checkout
    echo "extension/bearertokenauthextension" >> .git/info/sparse-checkout
    echo "extension/oauth2clientauthextension" >> .git/info/sparse-checkout
    echo "extension/internal" >> .git/info/sparse-checkout
    # v0.162.0 is an annotated tag, so fetch + checkout rather than pull (which
    # would try to fast-forward a branch ref to the tag object and fail).
    git fetch origin --depth 1 tag "$SUPERVISOR_VERSION"
    git checkout "$SUPERVISOR_VERSION"

    cd "cmd/opampsupervisor"
    for PLATFORM in "${PLATFORMS[@]}"; do
        IFS="/" read -r GOOS GOARCH <<< "${PLATFORM}"
        if [ "$GOOS" == "windows" ]; then
            EXT=".exe"
        else
            EXT=""
        fi
        echo "Building supervisor for $GOOS/$GOARCH"
        GOOS="$GOOS" GOARCH="$GOARCH" CGO_ENABLED=0 go build -o $PROJECT_BASE/$DOWNLOAD_DIR/supervisor_bin/opampsupervisor_${GOOS}_${GOARCH}${EXT} .
    done
    $(cd $PROJECT_BASE/$DOWNLOAD_DIR && rm -rf opentelemetry-collector-contrib)
fi
