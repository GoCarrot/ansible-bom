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
| `bom.json` | what's installed on the image |
| `repo/` | `Gemfile.lock`, `yarn.lock`, `package-lock.json`, `.bundler-audit.yml`, `.yarnrc.yml`, and `package.json` beside a JavaScript lockfile |

`bom.json` is one object of lists:

| Key | Each entry | Holds |
|---|---|---|
| `debian_packages` | `package`, `version`, `source`, `source_version` | every installed package, and the source package it's built from |
| `gems` | `home`, `name`, `version`, `platform`, `default` | every gem in every gem home on the image |
| `bundles` | `app`, `name`, `version`, `revision` | `bundle list` for each `/srv/*/Gemfile.lock`. `revision` is a git sourced gem's, else null |
| `rubies` | `path`, `version` | `/usr/local/bin/ruby` and `/usr/bin/ruby` |
| `nodes` | `path`, `version` | Node installed by nvm; Debian's is in `debian_packages` |
| `checkouts` | `path`, `revision`, `branch`, `remote` | every git checkout on the image. `revision` is HEAD's commit, and `branch` null when HEAD is detached. Both are read from `.git`, so git needn't be installed. `remote` is `origin`'s URL, without any `user:token@`. A `.git` that is a file, as in a submodule or a worktree, isn't listed. `revision` and `remote` are null when the checkout has none |
| `build` | `service`, `image`, `branch`, `commit`, `built_at`, and any other the build sets | what built the image: every `BOM_BUILD_<NAME>` variable in the build's environment, as `<name>` lowercased, so a build can record whatever it finds useful (`BOM_BUILD_TEAM=core` gives `team`). `service`, `branch` and `commit` are set by buildomat's `packer-build` from CircleCI's variables (from 0.1.22), and `image` is the directory of the Packer template in the repo (`packer`, `language_images/ruby33`, `.` for one at the root), which tells apart the images one repo makes; the role sets `image`, whatever `BOM_BUILD_IMAGE` says. Each of those four is null when the build wasn't told (a build outside CI), and so is a variable set empty. `built_at` is UTC, when the BOM was collected, and isn't taken from a variable |

A gemspec RubyGems didn't write is listed by its filename, with `version` and `platform` null.

With the AMI's `ec2:SharedTag/Bom` tag in `$url`:

```sh
aws s3 cp "${url}bom.json" - | jq '.gems[] | select(.name == "fluentd")'
```

Before listing, the role runs `apt-get autoremove --purge`, as our templates do after Ansible. The build fails
if it finds no Debian packages or no gems.

`repo/` comes from the root of the git checkout Ansible runs from. `user:token@` in URLs and `npmAuth*` lines are
stripped from those copies, and a credential that survives fails the build. Nothing else is stripped, so anything
added to the directory has to be clean already.

## Adding your own sections

The keys above are a registry. An extension is a Python file that registers a function; what it returns goes in
`bom.json` under the name it gave.

```python
import json

from bom_collect import output, section


@section("python_packages")
def python_packages():
    return json.loads(output(["pip", "list", "--format=json"]))
```

Append the file to `bom_extensions`, relative to the playbook:

```yaml
- hosts: all
  become: yes
  pre_tasks:
    - ansible.builtin.set_fact:
        bom_extensions: "{{ bom_extensions | default([]) + ['bom/python_packages.py'] }}"
  roles:
    - teak.bom.collect
```

A role that brings its own extension appends it the same way, with its own path, and has to run before
`teak.bom.collect`:

```yaml
- ansible.builtin.set_fact:
    bom_extensions: "{{ bom_extensions | default([]) + [role_path ~ '/files/nginx_modules.py'] }}"
```

Always append. A list set in `vars` is ignored once an earlier play has appended to it, and one set as a parameter of
the role hides whatever was appended.

An extension runs as root on the image, under its `python3`. `output` runs a command and fails the build if the command
fails. A file that registers nothing fails the build, and so does taking a name that's already used.

## Releasing

Image builds follow the `release` branch, so merging to `main` changes nothing for them. To ship, open a `main`
to `release` PR. It needs an approval from someone other than its last pusher.

## Testing

`rspec` covers the collector and the staging script. CI also runs shellcheck, and an integration test that runs the role on Debian trixie (`integration/`).
