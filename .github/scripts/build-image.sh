#!/usr/bin/env bash
# Build and push a documentserver image. Run from the repository root.
#
# Used by 4testing-build.yml and secure-rebuild.yml. secure-rebuild runs the copy
# from the release tag with the workflow from the default branch, so the path of
# this script, the variables and metadata.json below are a contract: the command
# may change freely, but do not rename or drop them, and do not add required ones.
#
# Required variables:
#   COMPANY_NAME, PRODUCT_NAME
#   PRODUCT_EDITION   empty (Community), -ee or -de; must be set even when empty
#   PACKAGE_VERSION   version of the .deb package, e.g. 10.0.5-12 or 10.0.5
#   TAG               image tag
#   PLATFORM          one platform or a comma-separated list
# Optional variables:
#   PREFIX_NAME       image name prefix, e.g. 4testing-
#   PACKAGE_BASEURL   non-public package URL; the public one is used when empty
#   NO_CACHE          true: pull the base image again and build without cache
#
# Result: metadata.json in the current directory, in the "docker buildx build"
# format: "image.name" and "containerimage.digest" at the top level.

set -euo pipefail

: "${COMPANY_NAME:?}" "${PRODUCT_NAME:?}" "${PRODUCT_EDITION?}"
: "${PACKAGE_VERSION:?}" "${TAG:?}" "${PLATFORM:?}"

export COMPANY_NAME PRODUCT_NAME PRODUCT_EDITION PACKAGE_VERSION TAG PLATFORM
export PREFIX_NAME="${PREFIX_NAME:-}"
export PACKAGE_BASEURL="${PACKAGE_BASEURL:-}"

BAKE_TARGET=documentserver
BAKE_METADATA="$(mktemp)"
trap 'rm -f "${BAKE_METADATA}"' EXIT

CACHE_ARGS=()
if [ "${NO_CACHE:-false}" = true ]; then
  CACHE_ARGS=(--pull --no-cache)
fi

docker buildx bake \
  --file docker-bake.hcl \
  --sbom=true \
  --provenance=mode=max \
  --metadata-file "${BAKE_METADATA}" \
  "${CACHE_ARGS[@]}" \
  --push \
  "${BAKE_TARGET}"

# bake nests the metadata under the target name
jq -e --arg target "${BAKE_TARGET}" '.[$target]' "${BAKE_METADATA}" > metadata.json
