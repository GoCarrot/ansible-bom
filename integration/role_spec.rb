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
  def run!(*command)
    output, status = Open3.capture2e(*command)
    raise "#{command.join(' ')} failed:\n#{output}" unless status.success?

    output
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
    File.write(File.join(@repo, 'Gemfile.lock'), "GEM\n  remote: https://s3cret-token@repo.fury.io/alexsc/\n")
    run!('ansible-playbook', '-i', 'localhost,', '-c', 'local', File.join(@repo, 'packer/playbooks/image.yml'))

    arch = run!('dpkg', '--print-architecture').strip
    @bom = File.join(@repo, 'packer/manifests/bom')
    @listed = File.join(@bom, arch == 'amd64' ? 'x86_64' : arch)
  end

  after(:context) { FileUtils.rm_rf(@repo) if @repo }

  def listed(file)
    File.readlines(File.join(@listed, file), chomp: true)
  end

  it "lists the image's gems" do
    expect(listed('gems.txt').grep(%r{\A(default/)?rake-})).not_to be_empty
  end

  it "lists the image's Debian packages" do
    expect(listed('debian_packages.txt').grep(/\Adpkg\t/)).not_to be_empty
  end

  it "records the image's Ruby" do
    expect(listed('ruby_versions.txt')).not_to be_empty
  end

  it 'removes orphaned packages before listing them' do
    expect(listed('debian_packages.txt').grep(/\Afiglet/)).to be_empty
  end

  it 'leaves nothing behind in /tmp on the image' do
    expect(Dir.glob('/tmp/teak-bom*')).to be_empty
  end

  it "copies the checkout's lockfile without its credential" do
    expect(listed('repo/Gemfile.lock')).to include('  remote: https://repo.fury.io/alexsc/')
  end

  it 'puts no credential anywhere in the directory that gets uploaded' do
    files = Dir.glob('**/*', File::FNM_DOTMATCH, base: @bom).map { |f| File.join(@bom, f) }.select { |f| File.file?(f) }

    expect(files).not_to be_empty
    expect(files.select { |f| File.binread(f).include?('s3cret-token') }).to be_empty
  end
end
