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

# The integration test: installs the collection from this checkout and runs the role for real.
# It changes the machine it runs on, so give it a throwaway Debian trixie container, as root,
# with the packages the `integration` job in .circleci/config.yml installs.
RSpec.describe 'teak.bom.collect on a Debian image' do
  # Things the test puts on the image, so it knows what the lists have to say about them.
  GEM_HOME_DIR = '/opt/bom-probe-gems'
  APP_DIR = '/srv/bom-probe'
  REMOVED_PACKAGE = 'teak-bom-probe'
  NVM_DIR = '/opt/bom-probe-node'
  TOKEN_LOCKFILE = "GEM\n  remote: https://s3cret-token@repo.fury.io/alexsc/\n"

  def run!(*command, **options)
    output, status = Open3.capture2e(*command, **options)
    raise "#{command.join(' ')} failed:\n#{output}" unless status.success?

    output
  end

  def plant_gem(workdir)
    File.write(File.join(workdir, 'bom-probe.gemspec'), <<~GEMSPEC)
      Gem::Specification.new do |s|
        s.name = 'bom-probe'
        s.version = '1.2.3'
        s.summary = 'Something for the BOM to find'
        s.authors = ['teak']
        s.files = []
      end
    GEMSPEC
    run!('gem', 'build', 'bom-probe.gemspec', chdir: workdir)
    run!('gem', 'install', '--local', '--install-dir', GEM_HOME_DIR, 'bom-probe-1.2.3.gem', chdir: workdir)
  end

  # A package removed but not purged: dpkg still lists it, for the config it left.
  def plant_removed_package(workdir)
    package = File.join(workdir, REMOVED_PACKAGE)
    FileUtils.mkdir_p([File.join(package, 'DEBIAN'), File.join(package, 'etc')])
    File.write(File.join(package, 'DEBIAN/control'), <<~CONTROL)
      Package: #{REMOVED_PACKAGE}
      Version: 1.0
      Architecture: all
      Maintainer: teak <ops@teak.io>
      Description: something for the BOM to leave out
    CONTROL
    File.write(File.join(package, 'DEBIAN/conffiles'), "/etc/#{REMOVED_PACKAGE}.conf\n")
    File.write(File.join(package, "etc/#{REMOVED_PACKAGE}.conf"), '')
    run!('dpkg-deb', '--build', package, "#{package}.deb")
    run!('dpkg', '--install', "#{package}.deb")
    run!('dpkg', '--remove', REMOVED_PACKAGE)
  end

  def plant_app
    FileUtils.mkdir_p(APP_DIR)
    File.write(File.join(APP_DIR, 'Gemfile'), "source 'https://rubygems.org'\ngem 'rake'\n")
    run!('bundle', 'lock', '--local', chdir: APP_DIR)
    # Cloned from a URL that holds a token, as a private repo's would be.
    run!('git', 'init', '-q', '-b', 'release', APP_DIR)
    run!('git', '-C', APP_DIR, 'remote', 'add', 'origin', 'https://alex:s3cret-token@github.com/GoCarrot/bom-probe.git')
    run!('git', '-C', APP_DIR, '-c', 'user.name=t', '-c', 'user.email=t@example.com', 'commit', '-q', '--allow-empty', '-m', 'one')
  end

  before(:context) do
    checkout = File.expand_path('..', __dir__)
    # An orphan the role has to remove before it lists packages.
    run!('dpkg-query', '--status', 'figlet')
    run!('apt-mark', 'auto', 'figlet')

    # Installed the way an image build installs it: from git, at the commit under test.
    run!('git', 'config', '--global', '--add', 'safe.directory', "#{checkout}/.git")
    head = run!('git', '-C', checkout, 'rev-parse', 'HEAD').strip
    run!('ansible-galaxy', 'collection', 'install', "git+file://#{checkout}/.git,#{head}")

    # A checkout of its own, with a lockfile that names a package server by token.
    @repo = Dir.mktmpdir('image-repo')
    FileUtils.cp_r(File.join(__dir__, 'packer'), @repo)
    run!('git', 'init', '-q', @repo)
    File.write(File.join(@repo, 'Gemfile.lock'), TOKEN_LOCKFILE)

    plant_gem(@repo)
    plant_app
    plant_removed_package(@repo)
    FileUtils.mkdir_p(File.join(NVM_DIR, '.nvm/versions/node/v22.17.1/bin'))
    FileUtils.touch(File.join(NVM_DIR, '.nvm/versions/node/v22.17.1/bin/node'))

    # As buildomat's packer-build sets them for a build.
    ci = { 'BOM_BUILD_SERVICE' => 'bom-probe', 'BOM_BUILD_BRANCH' => 'develop', 'BOM_BUILD_COMMIT' => 'e' * 40,
           'BOM_BUILD_TEAM' => 'core', 'BOM_BUILD_IMAGE' => 'not-the-role' }
    run!(ci, 'ansible-playbook', '-i', 'localhost,', '-c', 'local', File.join(@repo, 'packer/playbooks/image.yml'))

    dpkg_arch = run!('dpkg', '--print-architecture').strip
    @arch = dpkg_arch == 'amd64' ? 'x86_64' : dpkg_arch
    @bom = File.join(@repo, 'packer/manifests/bom')
    @listed = File.join(@bom, @arch)
  end

  after(:context) do
    FileUtils.rm_rf([@repo, GEM_HOME_DIR, APP_DIR, NVM_DIR].compact)
    Open3.capture2e('dpkg', '--purge', REMOVED_PACKAGE)
  end

  def bom(list)
    JSON.parse(File.read(File.join(@listed, 'bom.json'))).fetch(list)
  end

  def files_under(dir)
    Dir.glob('**/*', File::FNM_DOTMATCH, base: dir).select { |f| File.file?(File.join(dir, f)) }.sort
  end

  def gem_entry(home, spec, default: false)
    { 'home' => home, 'name' => spec.name, 'version' => spec.version.to_s, 'platform' => spec.platform.to_s,
      'default' => default }
  end

  # The gems in a home, each as RubyGems itself loads its gemspec.
  def gems_in(home)
    { 'specifications/*.gemspec' => false, 'specifications/default/*.gemspec' => true }.flat_map do |pattern, default|
      Dir.glob(pattern, base: home).map do |file|
        gem_entry(home, Gem::Specification.load(File.join(home, file)), default: default)
      end
    end
  end

  # What dpkg has, the removed package's leftover included.
  def dpkg_rows
    format = "${binary:Package}\t${Version}\t${source:Package}\t${source:Version}\n"
    run!('dpkg-query', '--show', '-f', format).split("\n").map do |line|
      %w[package version source source_version].zip(line.split("\t")).to_h
    end
  end

  it 'leaves one directory, for this arch, holding these files and no others' do
    expect(Dir.children(@bom)).to eq([@arch])
    expect(files_under(@listed)).to eq(%w[bom.json repo/Gemfile.lock])
  end

  it 'lists every gem in every gem home, and nothing else' do
    # The homes this Ruby loads from are the image's own.
    homes = Gem.path + [GEM_HOME_DIR]

    expect(bom('gems')).to match_array(homes.flat_map { |home| gems_in(home) })
    expect(bom('gems')).to include(
      { 'home' => GEM_HOME_DIR, 'name' => 'bom-probe', 'version' => '1.2.3', 'platform' => 'ruby', 'default' => false }
    )
  end

  it 'lists the Debian packages that are installed, each with its source package' do
    rows = dpkg_rows
    expect(rows.map { |row| row['package'] }).to include(REMOVED_PACKAGE)

    expect(bom('debian_packages')).to eq(rows.reject { |row| row['package'] == REMOVED_PACKAGE })
  end

  it "records the image's Ruby and its version" do
    # This test runs on it.
    expect(bom('rubies')).to eq([{ 'path' => '/usr/bin/ruby', 'version' => RUBY_VERSION }])
  end

  it 'records Node installed by nvm' do
    expect(bom('nodes')).to eq(
      [{ 'path' => "#{NVM_DIR}/.nvm/versions/node/v22.17.1/bin/node", 'version' => '22.17.1' }]
    )
  end

  it "records what each app's bundle holds" do
    rake = Gem::Specification.find_by_name('rake').version.to_s

    expect(bom('bundles')).to eq([{ 'app' => APP_DIR, 'name' => 'rake', 'version' => rake, 'revision' => nil }])
  end

  it "records each git checkout's commit and branch, and where it came from without the token" do
    expect(bom('checkouts')).to include(
      { 'path' => APP_DIR, 'revision' => run!('git', '-C', APP_DIR, 'rev-parse', 'HEAD').strip, 'branch' => 'release',
        'remote' => 'https://github.com/GoCarrot/bom-probe.git' }
    )
  end

  it 'records what built the image: the CI environment, and the template directory in the checkout' do
    expect(bom('build')).to include(
      'service' => 'bom-probe', 'image' => 'packer', 'branch' => 'develop', 'commit' => 'e' * 40
    )
    expect(Time.parse(bom('build').fetch('built_at'))).to be_within(600).of(Time.now)
  end

  it 'records a BOM_BUILD_ variable of any name, and lets the role name the image' do
    expect(bom('build')).to include('team' => 'core', 'image' => 'packer')
  end

  it "carries the sections that the playbook's and a role's extensions register" do
    # Both files are called probe.py.
    expect(bom('probe_from_playbook')).to eq(['playbook'])
    expect(bom('probe_from_role')).to eq(['role'])
  end

  it 'removes orphaned packages before listing them' do
    _output, status = Open3.capture2e('dpkg-query', '--status', 'figlet')

    expect(status).not_to be_success
    expect(bom('debian_packages').select { |row| row['package'].start_with?('figlet') }).to eq([])
  end

  it 'leaves nothing behind in /tmp on the image' do
    expect(Dir.glob('/tmp/teak-bom*')).to eq([])
  end

  it "copies the checkout's lockfile, changed only by taking its credential out" do
    expect(File.read(File.join(@listed, 'repo/Gemfile.lock'))).to eq(TOKEN_LOCKFILE.sub('s3cret-token@', ''))
  end

  it 'puts no credential anywhere in the directory that gets uploaded' do
    holding = files_under(@bom).select { |f| File.binread(File.join(@bom, f)).include?('s3cret-token') }

    expect(files_under(@bom)).not_to eq([])
    expect(holding).to eq([])
  end
end
