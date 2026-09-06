#!/bin/bash
#
# Mirror a public workspace image into this deployment's Artifact Registry.
#
# Workspace pods pull through Cloud NAT, so the whole cluster presents a single
# source address to Docker Hub and shares one anonymous pull allowance of 100
# per six hours. Mirroring moves those pulls onto a registry in the same region
# and project, which also removes them from the cold-start path of a node pool
# that scales to zero.
#
# The copy is registry-to-registry via `docker buildx imagetools`, and never
# round-trips through the local image store. That is not an optimisation. The
# obvious `docker pull --platform linux/amd64 && docker tag && docker push`
# is silently wrong on an arm64 workstation: the classic image store keys a tag
# by name alone, so if any copy of that tag is already present the pull
# short-circuits with "Image is up to date" and --platform is ignored. The push
# then puts an arm64 image in the registry, the script exits 0, and the failure
# surfaces much later as CrashLoopBackOff with "exec format error" on a node.
#
# Usage: mirror-image.sh <source-ref> <registry-url> [target-repo]
#   mirror-image.sh codercom/enterprise-base:ubuntu-20260831 \
#     europe-west1-docker.pkg.dev/proj/coder-abcde enterprise-base
#
set -euo pipefail

readonly PLATFORM_OS="linux"
readonly PLATFORM_ARCH="amd64"

readonly SOURCE="${1:?source image reference required}"
readonly REGISTRY="${2:?artifact registry url required}"
TARGET_REPO="${3:-}"

# Default the target repository name to the source's, so that
# codercom/enterprise-base:ubuntu-x lands at <registry>/enterprise-base:ubuntu-x.
if [[ -z "${TARGET_REPO}" ]]; then
  TARGET_REPO="${SOURCE%:*}"
  TARGET_REPO="${TARGET_REPO##*/}"
fi

readonly TAG="${SOURCE##*:}"
readonly TARGET="${REGISTRY}/${TARGET_REPO}:${TAG}"
readonly SOURCE_REPO="${SOURCE%:*}"

if [[ "${TAG}" == "${SOURCE}" ]]; then
  echo "Refusing to mirror an untagged reference: ${SOURCE}" >&2
  echo "Pin a tag, so that the template can pull with IfNotPresent." >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  echo "Docker is not running. Start it and retry." >&2
  exit 1
fi

# The registry host is the first path segment of the URL.
readonly REGISTRY_HOST="${REGISTRY%%/*}"

echo "Authenticating to ${REGISTRY_HOST}"
gcloud auth configure-docker "${REGISTRY_HOST}" --quiet

# Resolve the source tag to the digest of its linux/amd64 manifest. Upstream
# publishes a multi-platform index, so the tag alone names every architecture;
# copying it wholesale would mirror the arm64 half too, and pinning the digest
# is what makes the architecture explicit rather than incidental.
echo "Resolving ${PLATFORM_OS}/${PLATFORM_ARCH} digest for ${SOURCE}"
digest="$(
  docker buildx imagetools inspect --raw "${SOURCE}" |
    python3 -c '
import json, sys
index = json.load(sys.stdin)
manifests = index.get("manifests")
if not manifests:
    # Single-platform image: the tag already names one manifest, and there is
    # nothing to select. Verified against the config below either way.
    sys.exit(0)
for m in manifests:
    p = m.get("platform", {})
    if (p.get("os"), p.get("architecture")) == ("'"${PLATFORM_OS}"'", "'"${PLATFORM_ARCH}"'"):
        print(m["digest"])
        break
'
)"

if [[ -z "${digest}" ]]; then
  echo "No ${PLATFORM_OS}/${PLATFORM_ARCH} manifest found in ${SOURCE}." >&2
  echo "Either the image does not publish one -- the GKE nodes are ${PLATFORM_ARCH}, so it" >&2
  echo "could not run there -- or it is a single-platform image whose architecture this" >&2
  echo "script cannot confirm from the index. Both deserve a human, not a mirror." >&2
  exit 1
fi

echo "Copying ${SOURCE_REPO}@${digest}"
echo "     -> ${TARGET}"
docker buildx imagetools create --tag "${TARGET}" "${SOURCE_REPO}@${digest}"

# Assert on what actually landed, read back from the registry rather than from
# any local state -- this script exists because a plausible success message is
# not evidence.
#
# `imagetools create` re-wraps the copy in a fresh index rather than preserving
# the source manifest's digest, so the wrapper's own digest proves nothing. What
# matters is the set of manifests inside it: exactly one platform, ours, at the
# digest that was selected. Checking the index is also what avoids the trap that
# produced the earlier arm64 mistake -- an index states each manifest's platform
# outright, whereas a bare single-platform manifest keeps its architecture in a
# config blob that `inspect` will not show.
echo "Verifying pushed manifest"
docker buildx imagetools inspect --raw "${TARGET}" |
  DIGEST="${digest}" WANT="${PLATFORM_OS}/${PLATFORM_ARCH}" python3 -c "
import json, os, sys

want = os.environ['WANT']
selected = os.environ['DIGEST']
doc = json.load(sys.stdin)
manifests = doc.get('manifests')

if manifests is None:
    sys.exit('Pushed a bare manifest, not an index; cannot confirm it is ' + want + '.')

platforms = set()
for m in manifests:
    p = m.get('platform', {})
    platforms.add(str(p.get('os')) + '/' + str(p.get('architecture')))

if platforms != {want}:
    sys.exit('Pushed platforms ' + repr(sorted(platforms)) + ', expected exactly [' + want + '].')

if selected not in {m.get('digest') for m in manifests}:
    sys.exit('Pushed index does not contain the selected manifest ' + selected + '.')
" || {
  echo "The registry does not hold the ${PLATFORM_OS}/${PLATFORM_ARCH} image that was selected." >&2
  echo "Delete it before anything consumes it:" >&2
  echo "  gcloud artifacts docker images delete ${TARGET} --delete-tags --quiet" >&2
  exit 1
}

echo
echo "Mirrored: ${TARGET}"
echo "  ${PLATFORM_OS}/${PLATFORM_ARCH}, digest ${digest}"
echo "Set WORKSPACE_IMAGE_TAG to '${TAG}' in Taskfile.yml, then re-push the template."
