#!/usr/bin/env bash

# Copyright (c) 2026 Status Research & Development GmbH. Licensed under
# either of:
# - Apache License, version 2.0
# - MIT license
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

SRC=vendor/jemalloc
if ! TAG="$(git -C "${SRC}" describe --tags --exact-match 2>/dev/null)"; then
  echo "${SRC} is not checked out at a release tag" >&2
  exit 1
fi
VERSION="$(git -C "${SRC}" describe --tags --long --abbrev=40)"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

curl -sSfL --retry 3 -o "${WORK_DIR}/jemalloc.tar.bz2" \
  "https://github.com/jemalloc/jemalloc/releases/download/${TAG}/jemalloc-${TAG}.tar.bz2"
tar -xjf "${WORK_DIR}/jemalloc.tar.bz2" -C "${WORK_DIR}"
RELEASE="${WORK_DIR}/jemalloc-${TAG}"

DIFF="$(diff -rq -x .git "${RELEASE}" "${SRC}" | grep -v "^Only in ${RELEASE}" || true)"
if [[ -n "${DIFF}" ]]; then
  echo "${DIFF}" >&2
  echo "The ${TAG} release sources differ from ${SRC}" >&2
  exit 1
fi

cp "${RELEASE}/configure" jemalloc/configure
sed -i.bak "s/^JEMALLOC_VERSION := .*/JEMALLOC_VERSION := ${VERSION}/" jemalloc/jemalloc.mk
rm jemalloc/jemalloc.mk.bak

echo "Updated jemalloc/configure and JEMALLOC_VERSION to ${VERSION}"
