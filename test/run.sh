#!/usr/bin/env bash
# Runs the role on a throwaway Debian trixie container, as root, from the checkout root.
set -euxo pipefail

apt-get update
apt-get install -y --no-install-recommends ansible ca-certificates git ruby ruby-bundler rake sudo figlet
# An orphan the role has to remove before it lists packages.
apt-mark auto figlet

# Installed the way an image build installs it: from git, at the commit under test.
git config --global --add safe.directory "$PWD/.git"
ansible-galaxy collection install "git+file://$PWD/.git,$(git rev-parse HEAD)"

# A checkout of its own, with a lockfile that names a package server by token.
repo=$(mktemp -d)
cp -R test/packer "${repo}/packer"
git init -q "${repo}"
printf 'GEM\n  remote: https://s3cret-token@repo.fury.io/alexsc/\n' >"${repo}/Gemfile.lock"
ansible-playbook -i localhost, -c local "${repo}/packer/playbooks/image.yml"

arch=$(dpkg --print-architecture)
[[ "${arch}" != amd64 ]] || arch=x86_64
bom=${repo}/packer/manifests/bom
listed=${bom}/${arch}

grep -q '^rake-' <(sed 's#^default/##' "${listed}/gems.txt")
grep -q '^dpkg' "${listed}/debian_packages.txt"
[[ -s "${listed}/ruby_versions.txt" ]]
# `if`, because set -e ignores a failing `! command`.
if grep -q '^figlet' "${listed}/debian_packages.txt"; then
  echo "figlet was still installed when the role listed packages" >&2
  exit 1
fi
[[ ! -e /tmp/teak-bom && ! -e /tmp/teak-bom.tar.gz ]]
grep -qx '  remote: https://repo.fury.io/alexsc/' "${listed}/repo/Gemfile.lock"
if grep -r s3cret-token "${bom}"; then
  echo "a token reached the directory that gets uploaded" >&2
  exit 1
fi
echo "ok: ${arch}"
