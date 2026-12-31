# teak.bom

Ansible collection that gathers what's installed on an image while Packer builds it. The
[buildomat orb](https://github.com/GoCarrot/buildomat-orb) uploads the result and tags the AMI with where it
went.

## Using it

Paths are relative to the directory holding the Packer template.

`requirements.yml`:

```yaml
collections:
  - name: https://github.com/GoCarrot/ansible-bom.git
    type: git
    version: release
```

On the template's ansible provisioner, whatever of this isn't there already:

```hcl
galaxy_file      = "${path.root}/requirements.yml"
collections_path = "${abspath(path.root)}/.galaxy/${source.name}/collections"
ansible_env_vars = [
  "ANSIBLE_COLLECTIONS_PATH=${abspath(path.root)}/.galaxy/${source.name}/collections",
]
```

The arch builds run in parallel, and two installs into the shared `~/.ansible/collections` can fail one of them, so
each build gets its own directory. `collections_path` only says where `ansible-galaxy` installs; the environment
variable is what makes the playbook read it. Add it to any `ansible_env_vars` the template already sets.

Add `.galaxy/` to `.gitignore`.

As the last play of the playbook, which sits one directory below the template (`playbooks/image.yml`):

```yaml
- hosts: all
  become: yes
  roles:
    - teak.bom.collect
```

On the CircleCI side, `enforce_bom: true` on `generate-continue` or `packer-build` (buildomat 0.1.21 or later)
fails a build that made an AMI without a BOM.

## What it leaves

`manifests/bom/debian_<arch>.tar.gz` beside the template. `<arch>` is the template's name for it, which the
manifest records as `custom_data.arch`: `x86_64` or `arm64`. The orb finds the BOM by that name.

| File | Holds |
|---|---|
| `debian_packages.txt`, `debian_source_packages.txt` | dpkg's list, by binary and by source package |
| `gems.txt` | every gem in every gem home on the image |
| `bundle.txt` | `bundle list` for each `/srv/*/Gemfile.lock` |
| `ruby_versions.txt` | `/usr/local/bin/ruby` and `/usr/bin/ruby` |
| `node_versions.txt` | Node installed by nvm; Debian's is in the package list |

Before listing, the role runs `apt-get autoremove --purge`, as our templates do after Ansible. The build fails
if it finds no Debian packages or no gems.

The orb strips credentials only from the repo files it uploads beside the tarball. The tarball goes up as it
is, so nothing in it may name a package server: no lockfiles, no package manager config.

## Releasing

Image builds follow the `release` branch, so merging to `main` changes nothing for them. To ship, open a `main`
to `release` PR. It needs an approval from someone other than its last pusher.

## Testing

`rspec` covers the collector. CI also runs shellcheck, and the role on Debian trixie (`test/`).
