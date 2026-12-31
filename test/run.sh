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

rm -rf test/packer/manifests
ansible-playbook -i localhost, -c local test/packer/playbooks/image.yml

arch=$(dpkg --print-architecture)
[[ "${arch}" != amd64 ]] || arch=x86_64
bom=test/packer/manifests/bom/debian_${arch}.tar.gz
listed=$(mktemp -d)
tar -xzf "${bom}" -C "${listed}"

grep -q '^rake-' <(sed 's#^default/##' "${listed}/gems.txt")
grep -q '^dpkg' "${listed}/debian_packages.txt"
[[ -s "${listed}/ruby_versions.txt" ]]
# `if`, because set -e ignores a failing `! command`.
if grep -q '^figlet' "${listed}/debian_packages.txt"; then
  echo "figlet was still installed when the role listed packages" >&2
  exit 1
fi
[[ ! -e /tmp/teak-bom && ! -e /tmp/teak-bom.tar.gz ]]
echo "ok: ${bom}"
