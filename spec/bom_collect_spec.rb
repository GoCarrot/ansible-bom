# frozen_string_literal: true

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

require 'fileutils'
require 'json'
require 'open3'
require 'time'
require 'tmpdir'

RSpec.describe 'bom_collect.py' do
  COLLECT = File.expand_path('../roles/collect/files/bom_collect.py', __dir__)

  around do |example|
    Dir.mktmpdir('bom-collect') do |dir|
      @root = File.join(dir, 'image')
      @bin = File.join(dir, 'bin')
      @out = File.join(dir, 'teak-bom')
      @extensions = File.join(dir, 'extensions')
      FileUtils.mkdir_p([@root, @bin])

      dpkg(%w[libssl3:arm64 3.5.0-1 openssl 3.5.0-1 installed], %w[openssl 3.5.0-1 openssl 3.5.0-1 installed])
      stub('bundle', 'echo "Gems included by the bundle:"; echo "  * from-$(basename "$PWD") (1.0.0)"')
      example.run
    end
  end

  def stub(name, body, dir: @bin)
    path = File.join(dir, name)
    FileUtils.mkdir_p(dir)
    File.write(path, "#!/bin/sh\n#{body}")
    File.chmod(0o755, path)
  end

  # One row per package, as dpkg-query prints the format asked for.
  def dpkg(*rows)
    stub('dpkg-query', rows.map { |row| "printf '%s\\t%s\\t%s\\t%s\\t%s\\n' #{row.join(' ')}" }.join("\n"))
  end

  # A gemspec with the header RubyGems writes, from the full name its filename has.
  def gemspec(path, platform: 'ruby')
    name, version = File.basename(path, '.gemspec').delete_suffix("-#{platform}").split(/-(?=[^-]*\z)/)
    image_file(path, "# -*- encoding: utf-8 -*-\n# stub: #{name} #{version} #{platform} lib\n")
  end

  def gem_entry(home, name, version, platform: 'ruby', default: false)
    { 'home' => home, 'name' => name, 'version' => version, 'platform' => platform, 'default' => default }
  end

  def extension(name, body)
    FileUtils.mkdir_p(@extensions)
    File.write(File.join(@extensions, name), body)
  end

  def image_file(path, body = '')
    full = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, body)
  end

  # What a directory can be called, odd characters and all.
  NAME_CHARS = [*'a'..'z', *'A'..'Z', *'0'..'9', *' -_.[]*?#$\'"\\'.chars].freeze

  # Seeded from the run, so `rspec --seed` puts everything back where it was.
  def rng
    @rng ||= Random.new(RSpec.configuration.seed)
  end

  def random_dir(depth)
    names = Array.new(depth) do
      name = Array.new(rng.rand(1..10)) { NAME_CHARS.sample(random: rng) }.join
      name.match?(/\A\.+\z/) ? "#{name}x" : name
    end
    names.join('/')
  end

  # The homes debian13_base and a service image end up with.
  def gems
    gemspec('opt/fluent/specifications/fluentd-1.19.4.gemspec')
    gemspec('opt/teak-configurator/specifications/config_o_mat-0.5.11.gemspec')
    gemspec('usr/lib/ruby/gems/3.3.0/specifications/default/json-2.6.3.gemspec')
    gemspec('srv/app/vendor/bundle/ruby/3.3.0/specifications/rails-8.0.1.gemspec')
  end

  # What gems lays out, as listed.
  def laid_out
    [gem_entry('/opt/fluent', 'fluentd', '1.19.4'),
     gem_entry('/opt/teak-configurator', 'config_o_mat', '0.5.11'),
     gem_entry('/srv/app/vendor/bundle/ruby/3.3.0', 'rails', '8.0.1'),
     gem_entry('/usr/lib/ruby/gems/3.3.0', 'json', '2.6.3', default: true)]
  end

  # A second Ruby, with its own version of a default gem.
  def second_ruby
    gemspec('usr/local/lib/ruby/gems/4.0.0/specifications/default/json-2.18.3.gemspec')
  end

  def collect(**build)
    env = { 'BOM_ROOT' => @root, 'BOM_OUT' => @out, 'PATH' => "#{@bin}:#{ENV.fetch('PATH')}" }
    build.each { |name, value| env["BOM_BUILD_#{name.upcase}"] = value }
    env['BOM_EXTENSIONS'] = @extensions if File.directory?(@extensions)
    Open3.capture3(env, 'python3', COLLECT)
  end

  def bom(list)
    JSON.parse(File.read(File.join(@out, 'bom.json'))).fetch(list)
  end

  it 'lists every gem home on the image, not the fixtures a gem ships' do
    gems
    second_ruby
    gemspec('opt/fluent/gems/fluentd-1.19.4/test/fixture/specifications/fake-9.9.9.gemspec')
    gemspec('srv/app/vendor/bundle/ruby/3.3.0/bundler/gems/git-abc123/spec/specifications/fake-9.9.9.gemspec')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to eq(
      laid_out + [gem_entry('/usr/local/lib/ruby/gems/4.0.0', 'json', '2.18.3', default: true)]
    )
  end

  it 'finds gems and nvm Node wherever they are installed' do
    # Numbered at the top, so none lands inside another. The first is deeper than a real image goes.
    homes = Array.new(8) do |i|
      ["#{i}-#{random_dir(1)}", random_dir(i.zero? ? 12 : rng.rand(0..5))].reject(&:empty?).join('/')
    end
    expected = homes.each_with_index.flat_map do |home, i|
      gemspec("#{home}/specifications/gem#{i}-1.0.0.gemspec")
      gemspec("#{home}/specifications/default/json-2.#{i}.0.gemspec")
      [gem_entry("/#{home}", "gem#{i}", '1.0.0'), gem_entry("/#{home}", 'json', "2.#{i}.0", default: true)]
    end
    nodes = Array.new(3) { |i| "#{i}-node/#{random_dir(rng.rand(1..6))}/.nvm/versions/node/v22.#{i}.0" }
    nodes.each { |node| image_file("#{node}/bin/node") }
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to match_array(expected)
    expect(bom('nodes')).to eq(
      nodes.each_with_index.map { |node, i| { 'path' => "/#{node}/bin/node", 'version' => "22.#{i}.0" } }
    )
  end

  it 'lists a gem home under a directory named specifications' do
    gemspec('opt/specifications/g/specifications/rake-13.2.1.gemspec')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to eq([gem_entry('/opt/specifications/g', 'rake', '13.2.1')])
  end

  it "takes a gem's name and platform from its gemspec, not by splitting the filename" do
    gemspec('opt/g/specifications/nokogiri-1.18.0-x86_64-darwin-23.gemspec', platform: 'x86_64-darwin-23')
    gemspec('opt/g/specifications/activerecord5-redshift-adapter-1.0.1.gemspec')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to eq(
      [gem_entry('/opt/g', 'activerecord5-redshift-adapter', '1.0.1'),
       gem_entry('/opt/g', 'nokogiri', '1.18.0', platform: 'x86_64-darwin-23')]
    )
  end

  it 'leaves the version unknown for a gemspec RubyGems did not write' do
    image_file('opt/g/specifications/handmade-1.0.gemspec', "Gem::Specification.new\n")
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to eq([gem_entry('/opt/g', 'handmade-1.0', nil, platform: nil)])
  end

  it "asks each app's bundle, and no lockfile deeper than the app's own" do
    gems
    image_file('srv/app/Gemfile.lock')
    image_file('srv/teakflake/Gemfile.lock')
    image_file('srv/app/script/client/Gemfile.lock')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('bundles')).to eq(
      [{ 'app' => '/srv/app', 'name' => 'from-app', 'version' => '1.0.0', 'revision' => nil },
       { 'app' => '/srv/teakflake', 'name' => 'from-teakflake', 'version' => '1.0.0', 'revision' => nil }]
    )
  end

  it "keeps a git sourced gem's revision apart from its version" do
    gems
    image_file('srv/app/Gemfile.lock')
    stub('bundle', 'echo "  * clockwork-admin (0.3.0 1a2b3c4)"')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('bundles')).to eq(
      [{ 'app' => '/srv/app', 'name' => 'clockwork-admin', 'version' => '0.3.0', 'revision' => '1a2b3c4' }]
    )
  end

  it "fails the build on a bundle line it can't read, rather than drop the gem" do
    gems
    image_file('srv/app/Gemfile.lock')
    stub('bundle', 'echo "  * rails 8.0.1"')
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to eq("bom: can't read bundle list's line '  * rails 8.0.1'\n")
  end

  it 'records Ruby, nvm Node and Debian packages, and tars it all' do
    gems
    stub('ruby', 'printf 3.3.14', dir: File.join(@root, 'usr/local/bin'))
    image_file('root/.nvm/versions/node/v22.17.1/bin/node')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('rubies')).to eq([{ 'path' => '/usr/local/bin/ruby', 'version' => '3.3.14' }])
    expect(bom('nodes')).to eq([{ 'path' => '/root/.nvm/versions/node/v22.17.1/bin/node', 'version' => '22.17.1' }])
    expect(bom('debian_packages')).to eq(
      [{ 'package' => 'libssl3:arm64', 'version' => '3.5.0-1', 'source' => 'openssl', 'source_version' => '3.5.0-1' },
       { 'package' => 'openssl', 'version' => '3.5.0-1', 'source' => 'openssl', 'source_version' => '3.5.0-1' }]
    )

    listed, = Open3.capture2('tar', '-tzf', "#{@out}.tar.gz")
    expect(listed).to eq("bom.json\n")
  end

  it 'leaves out a removed package that only left its config' do
    gems
    dpkg(%w[openssl 3.5.0-1 openssl 3.5.0-1 installed], %w[oldlib 1.0 oldlib 1.0 config-files])
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('debian_packages').map { |p| p['package'] }).to eq(['openssl'])
  end

  it 'keeps going when a directory vanishes under the scan' do
    gems
    image_file('root/.nvm/versions/node/v22.17.1/bin/node')
    # find walks on past a path that disappears, then exits 1.
    stub('find', '/usr/bin/find "$@"; echo "find: gone: No such file or directory" >&2; exit 1')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to eq(laid_out)
    expect(bom('nodes')).to eq([{ 'path' => '/root/.nvm/versions/node/v22.17.1/bin/node', 'version' => '22.17.1' }])
  end

  it 'skips a gemspec that is gone by the time it is read' do
    gemspec('opt/g/specifications/rake-13.2.1.gemspec')
    File.symlink('/nonexistent', File.join(@root, 'opt/g/specifications/zz-1.0.gemspec'))
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems')).to eq([gem_entry('/opt/g', 'rake', '13.2.1')])
  end

  it 'fails the build when it finds no gems' do
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to eq("bom: no gems listed\n")
  end

  it 'fails the build when it finds no Debian packages' do
    gems
    stub('dpkg-query', 'exit 0')
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to eq("bom: no Debian packages listed\n")
  end

  it "fails the build when an app's bundle can't be listed" do
    gems
    image_file('srv/app/Gemfile.lock')
    stub('bundle', 'echo "Could not find rails" >&2; exit 7')
    _out, err, status = collect

    expect(status.exitstatus).to eq(7)
    expect(err).to eq("Could not find rails\n")
  end

  it "finds Debian's bundler when there is only the versioned name, as on thezoo" do
    gems
    image_file('srv/app/Gemfile.lock')
    stub('bundle3.3', 'echo "  * versioned (1.0.0)"')
    FileUtils.rm(File.join(@bin, 'bundle'))
    # Only what the collector itself runs, so no bundle on this machine can answer.
    %w[python3 find].each do |tool|
      path, = Open3.capture2('sh', '-c', "command -v #{tool}")
      File.symlink(path.strip, File.join(@bin, tool))
    end
    env = { 'BOM_ROOT' => @root, 'BOM_OUT' => @out, 'PATH' => @bin }
    _out, err, status = Open3.capture3(env, File.join(@bin, 'python3'), COLLECT)

    expect(status).to be_success, err
    expect(bom('bundles').map { |gem| gem['name'] }).to eq(['versioned'])
  end

  # A checkout as git leaves it, written by hand so the tests can say what's in each file.
  def git_checkout(path, head:, config: nil, refs: {}, packed: nil)
    git_dir = File.join(path, '.git')
    image_file("#{git_dir}/HEAD", "#{head}\n")
    image_file("#{git_dir}/config", config) if config
    refs.each { |ref, sha| image_file("#{git_dir}/#{ref}", "#{sha}\n") }
    image_file("#{git_dir}/packed-refs", packed) if packed
  end

  it "lists each git checkout's branch, commit and where it was cloned from" do
    gems
    sha = 'a' * 40
    git_checkout('srv/app', head: 'ref: refs/heads/main', refs: { 'refs/heads/main' => sha },
                            config: "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@github.com:GoCarrot/app.git\n")
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('checkouts')).to eq(
      [{ 'path' => '/srv/app', 'revision' => sha, 'branch' => 'main', 'remote' => 'git@github.com:GoCarrot/app.git' }]
    )
  end

  it 'reads a commit from packed-refs, and a detached HEAD, and leaves a missing one null' do
    gems
    sha = 'b' * 40
    git_checkout('srv/packed', head: 'ref: refs/heads/main', packed: "# pack-refs with: peeled\n#{sha} refs/heads/main\n")
    git_checkout('srv/detached', head: 'c' * 40)
    git_checkout('srv/unborn', head: 'ref: refs/heads/main')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('checkouts')).to eq(
      [{ 'path' => '/srv/detached', 'revision' => 'c' * 40, 'branch' => nil, 'remote' => nil },
       { 'path' => '/srv/packed', 'revision' => sha, 'branch' => 'main', 'remote' => nil },
       { 'path' => '/srv/unborn', 'revision' => nil, 'branch' => 'main', 'remote' => nil }]
    )
  end

  it 'agrees with git about a commit and its branch' do
    gems
    repo = File.join(@root, 'srv/real')
    FileUtils.mkdir_p(repo)
    git = ->(*args) { Open3.capture2('git', '-C', repo, *args).first.strip }
    git.call('init', '-q', '-b', 'release')
    git.call('-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'commit.gpgsign=false', 'commit', '-q', '--allow-empty', '-m', 'one')
    git.call('remote', 'add', 'origin', 'https://github.com/GoCarrot/real.git')
    git.call('pack-refs', '--all')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('checkouts')).to eq(
      [{ 'path' => '/srv/real', 'revision' => git.call('rev-parse', 'HEAD'), 'branch' => 'release',
         'remote' => 'https://github.com/GoCarrot/real.git' }]
    )
  end

  it "takes a credential out of an http origin URL, and doesn't list a directory that only is called .git" do
    gems
    git_checkout('srv/app', head: 'c' * 40,
                            config: "[remote \"origin\"]\n\turl = https://alex:s3cret@github.com/GoCarrot/app.git\n")
    image_file('srv/notes/.git/readme.txt', 'not a repository')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('checkouts').map { |c| c['remote'] }).to eq(['https://github.com/GoCarrot/app.git'])
    expect(File.read(File.join(@out, 'bom.json'))).not_to include('s3cret')
  end

  it 'takes a credential out of an origin URL whatever its scheme' do
    gems
    git_checkout('srv/app', head: 'c' * 40,
                            config: "[remote \"origin\"]\n\turl = ssh://alex:s3cret@git.example.com/GoCarrot/app.git\n")
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('checkouts').map { |c| c['remote'] }).to eq(['ssh://git.example.com/GoCarrot/app.git'])
    expect(File.read(File.join(@out, 'bom.json'))).not_to include('s3cret')
  end

  it 'fails the build when a credential is left in an origin URL' do
    gems
    git_checkout('srv/app', head: 'c' * 40,
                            config: "[remote \"origin\"]\n\turl = https://a:b@c@github.com/GoCarrot/app.git\n")
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to include('a credential survived in the origin URL of /srv/app/.git')
  end

  it 'records what built the image, and when' do
    gems
    _out, err, status = collect(service: 'debian13_base', image: 'language_images/ruby33', branch: 'develop', commit: 'd' * 40)

    expect(status).to be_success, err
    built = bom('build')
    expect(built).to include('service' => 'debian13_base', 'image' => 'language_images/ruby33', 'branch' => 'develop',
                                'commit' => 'd' * 40)
    expect(built['built_at']).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
    expect(Time.parse(built['built_at'])).to be_within(60).of(Time.now)
  end

  it 'leaves null what the build was not told, as outside CI, and an empty value too' do
    gems
    _out, err, status = collect(service: '', branch: 'main')

    expect(status).to be_success, err
    expect(bom('build')).to include('service' => nil, 'image' => nil, 'branch' => 'main', 'commit' => nil)
  end

  it 'records any BOM_BUILD_ variable a build sets, named in lowercase' do
    gems
    _out, err, status = collect(team: 'core', release_train: '2027-01')

    expect(status).to be_success, err
    expect(bom('build')).to include('team' => 'core', 'release_train' => '2027-01', 'service' => nil)
  end

  it 'takes built_at from the run, not from a variable' do
    gems
    _out, err, status = collect(built_at: 'yesterday')

    expect(status).to be_success, err
    expect(bom('build')['built_at']).to match(/\A\d{4}-/)
  end

  it 'adds the section an extension registers, after ours' do
    gems
    extension('000_python.py', <<~PYTHON)
      from bom_collect import output, section


      @section("python_packages")
      def python_packages():
          return output(["echo", "ansible boto3"]).split()
    PYTHON
    _out, err, status = collect

    expect(status).to be_success, err
    expect(JSON.parse(File.read(File.join(@out, 'bom.json'))).keys).to eq(
      %w[debian_packages gems bundles rubies nodes checkouts build python_packages]
    )
    expect(bom('python_packages')).to eq(%w[ansible boto3])
  end

  it 'refuses an extension that takes a section name already in use' do
    gems
    extension('000_mine.py', <<~PYTHON)
      from bom_collect import section


      @section("gems")
      def mine():
          return []
    PYTHON
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to eq("bom: section 'gems' is already taken\n")
  end

  it 'refuses an extension that registers nothing' do
    gems
    extension('000_forgot.py', "def python_packages():\n    return []\n")
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to eq("bom: extension 000_forgot.py registered no section\n")
  end

  it 'refuses @section without a name, even beside one that has its own' do
    gems
    extension('000_mixed.py', <<~PYTHON)
      from bom_collect import section


      @section("python_packages")
      def python_packages():
          return []


      @section
      def nginx_modules():
          return []
    PYTHON
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to eq(%(bom: @section needs a name: @section("...")\n))
  end

  it 'loads an extension that defines a dataclass with postponed annotations' do
    gems
    extension('000_tools.py', <<~PYTHON)
      from __future__ import annotations

      from dataclasses import asdict, dataclass

      from bom_collect import section


      @dataclass
      class Tool:
          name: str


      @section("tools")
      def tools():
          return [asdict(Tool("jq"))]
    PYTHON
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('tools')).to eq([{ 'name' => 'jq' }])
  end
end
