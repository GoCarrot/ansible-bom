#!/usr/bin/env python3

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

"""Runs as root on the image packer is building. Writes what's installed to $BOM_OUT/bom.json and tars
it for the role to download.

Each key of bom.json is a section. An extension is a Python file, in $BOM_EXTENSIONS, that registers more."""

import importlib.machinery
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time

# Prefixes every path read. Empty on a real image; specs point it at a fake one.
ROOT = os.environ.get("BOM_ROOT", "")
OUT = os.environ.get("BOM_OUT") or "/tmp/teak-bom"

# bom.json's keys, each with the function that lists what goes under it.
SECTIONS = {}


def section(name):
    """Registers the function that lists what bom.json holds under name."""
    if not isinstance(name, str):
        # A bare @section would register nothing, without a word.
        fail('@section needs a name: @section("...")')

    def register(lister):
        if name in SECTIONS:
            fail(f"section {name!r} is already taken")
        SECTIONS[name] = lister
        return lister
    return register


def fail(message):
    sys.exit(f"bom: {message}")


def on_image(path):
    """The path as the running server will know it."""
    return path[len(ROOT):]


def output(command, **options):
    """A command's stdout. One that fails, fails the build with its own status and message."""
    result = subprocess.run(command, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True, **options)
    if result.returncode != 0:
        sys.stdout.write(result.stdout)
        sys.exit(result.returncode)
    return result.stdout


@section("debian_packages")
def debian_packages():
    fields = "${binary:Package}\t${Version}\t${source:Package}\t${source:Version}\t${db:Status-Status}\n"
    rows = [line.split("\t") for line in output(["dpkg-query", "--show", "-f", fields]).splitlines()]
    # A removed package that left its config behind is still in dpkg's list.
    packages = [
        {"package": package, "version": version, "source": source, "source_version": source_version}
        for package, version, source, source_version, status in rows
        if status != "config-files"
    ]
    if not packages:
        fail("no Debian packages listed")
    return packages


def scan_image(*tests):
    # Services are running, so directories can vanish mid-walk. find says so, walks on and exits 1,
    # which mustn't fail the build.
    command = ["find", ROOT or "/", "-xdev", *tests, "-print0"]
    found = subprocess.run(command, stdout=subprocess.PIPE, text=True, errors="surrogateescape").stdout
    return [path for path in found.split("\0") if path]


def gem_homes():
    """Every directory with gems installed in it: each has a specifications/ dir. One inside another's
    installed gems is a fixture that gem ships, not something installed."""
    # The home is what's left of the last specifications/, which a directory higher up may be called too.
    specs = scan_image("-type", "f", "-path", "*/specifications/*.gemspec")
    homes = sorted({
        match.group(1)
        for match in (re.match(r"(.*)/specifications(?:/default)?/[^/]*\.gemspec$", path, re.S) for path in specs)
        if match
    })
    return [
        home for home in homes
        if not any(home.startswith((f"{other}/gems/", f"{other}/bundler/gems/")) for other in homes)
    ]


def read_gem(path):
    """Name, version and platform, from the stub line RubyGems writes at the top of a gemspec."""
    with open(path, "rb") as spec:
        for _ in range(3):
            line = spec.readline().decode("utf-8", "replace")
            if line.startswith("# stub: "):
                return line.split()[2:5]
    # Not written by RubyGems. A filename can't be split for certain, so say the version is unknown.
    return os.path.basename(path)[: -len(".gemspec")], None, None


# Read off disk: `gem list` adds the default gems of the Ruby running it to whatever home it's pointed at.
@section("gems")
def gems():
    listed = []
    for home in gem_homes():
        for directory, default in (("specifications", False), ("specifications/default", True)):
            specs = os.path.join(home, directory)
            if not os.path.isdir(specs):
                continue
            for file in sorted(os.listdir(specs)):
                if file.startswith(".") or not file.endswith(".gemspec"):
                    continue
                try:
                    name, version, platform = read_gem(os.path.join(specs, file))
                except FileNotFoundError:
                    # A dangling link, or removed since it was listed. Neither is installed.
                    continue
                listed.append({"home": on_image(home), "name": name, "version": version,
                               "platform": platform, "default": default})
    if not listed:
        fail("no gems listed")
    return listed


def bundle_command(app):
    # Debian's own Ruby, without ruby-bundler, only has a versioned name (bundle3.3).
    command = shutil.which("bundle")
    if command:
        return command
    for directory in os.get_exec_path():
        if os.path.isdir(directory):
            for name in sorted(os.listdir(directory)):
                if re.fullmatch(r"bundle[0-9.]+", name):
                    return os.path.join(directory, name)
    fail(f"no bundle command for {on_image(app)}")


# The gem homes don't show git sourced gems, so ask each app's bundle too.
@section("bundles")
def bundles():
    listed = []
    srv = f"{ROOT}/srv"
    for name in sorted(os.listdir(srv)) if os.path.isdir(srv) else []:
        app = f"{srv}/{name}"
        if name.startswith(".") or not os.path.isfile(f"{app}/Gemfile.lock"):
            continue
        for line in output([bundle_command(app), "list"], cwd=app).splitlines():
            if not line.startswith("  * "):
                continue
            # "  * name (1.0.0)", with a git revision after the version for a git sourced gem.
            gem = re.fullmatch(r"  \* (\S+) \(([^ )]+)(?: ([^)]+))?\)", line)
            if not gem:
                fail(f"can't read bundle list's line {line!r}")
            listed.append({"app": on_image(app), "name": gem[1], "version": gem[2], "revision": gem[3]})
    return listed


@section("rubies")
def rubies():
    listed = []
    for path in ("/usr/local/bin/ruby", "/usr/bin/ruby"):
        if os.access(ROOT + path, os.X_OK):
            listed.append({"path": path, "version": output([ROOT + path, "-e", "print RUBY_VERSION"])})
    return listed


@section("nodes")
def nodes():
    """Node from nvm. Debian's is in the package list already."""
    directories = scan_image("-type", "d", "-path", "*/.nvm/versions/node/v*", "-prune")
    return [
        {"path": f"{on_image(directory)}/bin/node", "version": directory.rsplit("/v", 1)[1]}
        for directory in sorted(directories)
    ]


def read_text(path):
    with open(path, errors="replace") as file:
        return file.read()


def head_of(git_dir):
    """The branch HEAD is on (None when detached) and the commit it points at (None when unreadable).
    Read from the files, since git is often purged from an image before the BOM is collected."""
    head = read_text(f"{git_dir}/HEAD").strip()
    ref = re.fullmatch(r"ref: refs/heads/(\S+)", head)
    if not ref:
        return None, head if re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", head) else None
    revision = None
    if os.path.isfile(f"{git_dir}/refs/heads/{ref[1]}"):
        revision = read_text(f"{git_dir}/refs/heads/{ref[1]}").strip()
    elif os.path.isfile(f"{git_dir}/packed-refs"):
        packed = re.search(rf"^([0-9a-f]{{40}}|[0-9a-f]{{64}}) refs/heads/{re.escape(ref[1])}$",
                           read_text(f"{git_dir}/packed-refs"), re.M)
        revision = packed[1] if packed else None
    return ref[1], revision if revision and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", revision) else None


def origin_of(git_dir):
    """Where the checkout was cloned from, with any user:token@ taken out of a URL with a scheme."""
    config = read_text(f"{git_dir}/config") if os.path.isfile(f"{git_dir}/config") else ""
    found = re.search(r'^\[remote "origin"\][^\[]*?^\s*url\s*=\s*(\S+)', config, re.M | re.S)
    if not found:
        return None
    url = re.sub(r"([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s]+@", r"\1", found[1])
    if re.search(r"[A-Za-z][A-Za-z0-9+.-]*://[^/\s]*@", url):
        fail(f"a credential survived in the origin URL of {on_image(git_dir)}")
    return url


@section("checkouts")
def checkouts():
    """Every git checkout on the image: where it is and what it's at, for code that came from a clone."""
    listed = []
    for git_dir in sorted(scan_image("-type", "d", "-name", ".git", "-prune")):
        if not os.path.isfile(f"{git_dir}/HEAD"):
            continue  # A directory that happens to be called .git.
        branch, revision = head_of(git_dir)
        listed.append({"path": on_image(os.path.dirname(git_dir)), "revision": revision, "branch": branch,
                       "remote": origin_of(git_dir)})
    return listed


@section("build")
def build():
    """What built the image, from what the role passed in: every BOM_BUILD_<NAME> variable, as <name> lowercased, so
    a build can record what it finds useful. service, image, branch and commit are always there, null when the build
    didn't have one (as outside CI); an empty value counts as not given. built_at, when this ran in UTC, and image
    are the role's and win over a variable of the same name."""
    prefix = "BOM_BUILD_"
    given = {name[len(prefix):].lower(): value for name, value in sorted(os.environ.items())
             if name.startswith(prefix) and len(name) > len(prefix) and value}
    built = {"service": None, "image": None, "branch": None, "commit": None}
    built.update(given)
    built["built_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    return built


def load_extensions():
    directory = os.environ.get("BOM_EXTENSIONS")
    for file in sorted(os.listdir(directory)) if directory else []:
        # Named loader and all, so a file is loaded whatever it's called.
        loader = importlib.machinery.SourceFileLoader(f"bom_extension_{file}", os.path.join(directory, file))
        module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
        # dataclasses, among others, look a module up by name while it's being defined.
        sys.modules[loader.name] = module
        taken = len(SECTIONS)
        loader.exec_module(module)
        if len(SECTIONS) == taken:
            fail(f"extension {file} registered no section")


def collect():
    # The ssh user has to be able to download what root writes.
    os.umask(0o022)
    tarball = f"{OUT}.tar.gz"
    shutil.rmtree(OUT, ignore_errors=True)
    if os.path.exists(tarball):
        os.remove(tarball)
    os.makedirs(OUT)

    load_extensions()
    bom = {name: lister() for name, lister in SECTIONS.items()}
    with open(f"{OUT}/bom.json", "w", encoding="utf-8") as file:
        json.dump(bom, file, indent=2)
        file.write("\n")

    with tarfile.open(tarball, "w:gz") as archive:
        archive.add(f"{OUT}/bom.json", arcname="bom.json")


if __name__ == "__main__":
    # An extension's `from bom_collect import section` has to reach this registry, not a second copy.
    sys.modules["bom_collect"] = sys.modules[__name__]
    collect()
