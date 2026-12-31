#!/usr/bin/env bash

# Copyright 2026 Teak.io, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Runs on the machine running packer, from inside the checkout the image is built from.
# `bom_stage.sh TARBALL DEST` lays out the directory that gets uploaded: the image's lists from
# TARBALL, and in repo/ the checkout root's lockfiles and audit ignores, credentials stripped.

Fail() {
  echo "bom: $1" >&2
  exit 1
}

CollectRepo() {
  local root file
  root=$(git rev-parse --show-toplevel)
  for file in Gemfile.lock yarn.lock package-lock.json .bundler-audit.yml .yarnrc.yml; do
    [[ ! -f "${root}/${file}" ]] || cp "${root}/${file}" "$1/"
  done
  # Carrot keeps its yarn audit ignores in package.json's scripts.
  if [[ -f "$1/yarn.lock" || -f "$1/package-lock.json" ]]; then
    [[ ! -f "${root}/package.json" ]] || cp "${root}/package.json" "$1/"
  fi
}

# Some lockfiles name a package server as https://<token>@host.
StripCredentials() {
  local file
  for file in "$1"/* "$1"/.[!.]*; do
    [[ -f "${file}" ]] || continue
    # A value on the line below its key would survive the delete.
    ! grep -qE "npmAuth(Token|Ident)[\"']?[[:space:]]*:[[:space:]]*([|>][0-9+-]*)?[[:space:]]*(#.*)?\$" "${file}" ||
      Fail "a credential in ${file##*/} isn't on its key's line"
    sed -E -e "s#(https?://)[^/@[:space:]\"']+@#\1#g" -e '/npmAuth(Token|Ident)/d' "${file}" >"${file}.clean"
    mv "${file}.clean" "${file}"
    ! grep -qE "https?://[^/[:space:]\"']*@" "${file}" || Fail "a credential survived in ${file##*/}"
  done
}

BomStage() {
  local tarball="$1" dest="$2"

  rm -rf "${dest}"
  mkdir -p "${dest}"
  tar -xzf "${tarball}" -C "${dest}"

  # Stripped elsewhere and moved in only once clean: CI keeps manifests/ even when a build fails.
  BOM_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/teak-bom-repo.XXXXXX")
  trap 'rm -rf "${BOM_STAGE}"' EXIT
  CollectRepo "${BOM_STAGE}"
  StripCredentials "${BOM_STAGE}"
  mv "${BOM_STAGE}" "${dest}/repo"
}

if [[ -z "${BOM_SOURCE_ONLY:-}" ]]; then
  set -euo pipefail
  BomStage "$@"
fi
