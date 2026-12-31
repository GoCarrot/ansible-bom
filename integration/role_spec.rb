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
require 'open3'
require 'tmpdir'

# The integration test: installs the collection from this checkout and runs the role for real.
# It changes the machine it runs on, so give it a throwaway Debian trixie container, as root,
# with the packages the `integration` job in .circleci/config.yml installs.
RSpec.describe 'teak.bom.collect on a Debian image' do
  # Things the test puts on the image, so it knows what the lists have to say about them.
  GEM_HOME_DIR = '/opt/bom-probe-gems'
  APP_DIR = '/srv/bom-probe'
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

  def plant_app
    FileUtils.mkdir_p(APP_DIR)
    File.write(File.join(APP_DIR, 'Gemfile'), "source 'https://rubygems.org'\ngem 'rake'\n")
    run!('bundle', 'lock', '--local', chdir: APP_DIR)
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
    FileUtils.mkdir_p(File.join(NVM_DIR, '.nvm/versions/node/v22.17.1/bin'))
    FileUtils.touch(File.join(NVM_DIR, '.nvm/versions/node/v22.17.1/bin/node'))

    run!('ansible-playbook', '-i', 'localhost,', '-c', 'local', File.join(@repo, 'packer/playbooks/image.yml'))

    dpkg_arch = run!('dpkg', '--print-architecture').strip
    @arch = dpkg_arch == 'amd64' ? 'x86_64' : dpkg_arch
    @bom = File.join(@repo, 'packer/manifests/bom')
    @listed = File.join(@bom, @arch)
  end

  after(:context) { FileUtils.rm_rf([@repo, GEM_HOME_DIR, APP_DIR, NVM_DIR].compact) }

  def listed(file)
    File.readlines(File.join(@listed, file), chomp: true)
  end

  def files_under(dir)
    Dir.glob('**/*', File::FNM_DOTMATCH, base: dir).select { |f| File.file?(File.join(dir, f)) }.sort
  end

  # gems.txt as {home => gems}: a "# home" line, then what's installed there.
  def listed_gems
    listed('gems.txt').slice_before(/\A# /).to_h { |home, *gems| [home.delete_prefix('# '), gems.sort] }
  end

  # The gems in the homes this Ruby loads from, which are the image's own.
  def image_gems
    homes = Gem.path.to_h do |home|
      specs = File.join(home, 'specifications')
      [home, Dir.glob(['*.gemspec', 'default/*.gemspec'], base: specs).map { |f| f.delete_suffix('.gemspec') }.sort]
    end
    homes.reject { |_home, gems| gems.empty? }
  end

  it 'leaves one directory, for this arch, holding these files and no others' do
    expect(Dir.children(@bom)).to eq([@arch])
    expect(files_under(@listed)).to eq(
      %w[bundle.txt debian_packages.txt debian_source_packages.txt gems.txt node_versions.txt repo/Gemfile.lock
         ruby_versions.txt]
    )
  end

  it 'lists every gem in every gem home, and nothing else' do
    expect(listed_gems).to eq(image_gems.merge(GEM_HOME_DIR => ['bom-probe-1.2.3']))
  end

  it "lists the Debian packages dpkg has, and nothing else" do
    expect(listed('debian_packages.txt')).to eq(run!('dpkg-query', '--show').split("\n"))
  end

  it "lists each of their source packages once, and nothing else" do
    sources = run!('dpkg-query', '--show', '-f', "${source:Package}\t${source:Version}\n").split("\n")

    expect(listed('debian_source_packages.txt')).to match_array(sources.uniq)
  end

  it "records the image's Ruby and its version" do
    # This test runs on it.
    expect(listed('ruby_versions.txt')).to eq(["/usr/bin/ruby #{RUBY_VERSION}"])
  end

  it 'records Node installed by nvm' do
    expect(listed('node_versions.txt')).to eq(["#{NVM_DIR}/.nvm/versions/node/v22.17.1/bin/node 22.17.1"])
  end

  it "records what each app's bundle holds" do
    expect(listed('bundle.txt')).to eq(
      ["# #{APP_DIR}", 'Gems included by the bundle:', "  * rake (#{Gem::Specification.find_by_name('rake').version})",
       'Use `bundle info` to print more detailed information about a gem']
    )
  end

  it 'removes orphaned packages before listing them' do
    _output, status = Open3.capture2e('dpkg-query', '--status', 'figlet')

    expect(status).not_to be_success
    expect(listed('debian_packages.txt').grep(/\Afiglet/)).to eq([])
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
