# teak.bom

Ansible collection that gathers an image's bill of materials while Packer builds it: what's installed, and the
repo's lockfiles. The [buildomat orb](https://github.com/GoCarrot/buildomat-orb) uploads the directory it leaves
and tags the AMI with where it went.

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

`manifests/bom/<arch>/` beside the template. `<arch>` is the template's name for it, which the manifest records as
`custom_data.arch`: `x86_64` or `arm64`. The orb uploads each directory, as it is, for the AMI of that arch. What's
in it is up to this collection.

| File | Holds |
|---|---|
| `debian_packages.txt`, `debian_source_packages.txt` | dpkg's list, by binary and by source package |
| `gems.txt` | every gem in every gem home on the image |
| `bundle.txt` | `bundle list` for each `/srv/*/Gemfile.lock` |
| `ruby_versions.txt` | `/usr/local/bin/ruby` and `/usr/bin/ruby` |
| `node_versions.txt` | Node installed by nvm; Debian's is in the package list |
| `repo/` | `Gemfile.lock`, `yarn.lock`, `package-lock.json`, `.bundler-audit.yml`, `.yarnrc.yml`, and `package.json` beside a JavaScript lockfile |

Before listing, the role runs `apt-get autoremove --purge`, as our templates do after Ansible. The build fails
if it finds no Debian packages or no gems.

`repo/` comes from the root of the git checkout Ansible runs from. `user:token@` in URLs and `npmAuth*` lines are
stripped from those copies, and a credential that survives fails the build. Nothing else is stripped, so anything
added to the directory has to be clean already.

## Releasing

Image builds follow the `release` branch, so merging to `main` changes nothing for them. To ship, open a `main`
to `release` PR. It needs an approval from someone other than its last pusher.

## Testing

`rspec` covers the collector and the staging script. CI also runs shellcheck, and an integration test that runs the role on Debian trixie (`integration/`).
