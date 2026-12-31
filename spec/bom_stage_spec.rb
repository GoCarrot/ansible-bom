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

RSpec.describe 'bom_stage.sh' do
  STAGE = File.expand_path('../roles/collect/files/bom_stage.sh', __dir__)

  around do |example|
    Dir.mktmpdir('bom-stage') do |dir|
      @repo = File.join(dir, 'repo')
      @tmp = File.join(dir, 'tmp')
      @dest = File.join(@repo, 'packer/manifests/bom/arm64')
      @tarball = File.join(dir, 'bom.tar.gz')
      FileUtils.mkdir_p([File.join(@repo, 'packer/playbooks'), @tmp])
      Open3.capture2('git', 'init', '-q', @repo)
      image = File.join(dir, 'image')
      FileUtils.mkdir_p(image)
      File.write(File.join(image, 'gems.txt'), "image gems\n")
      system('tar', '-C', image, '-czf', @tarball, '.', exception: true)
      example.run
    end
  end

  def repo_file(name, body)
    path = File.join(@repo, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end

  # From the playbook's directory, as the role runs it.
  def stage
    Open3.capture3({ 'TMPDIR' => @tmp }, 'bash', STAGE, @tarball, @dest, chdir: File.join(@repo, 'packer/playbooks'))
  end

  def staged(path)
    File.read(File.join(@dest, path))
  end

  def staged_files
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @dest).select { |f| File.file?(File.join(@dest, f)) }.sort
  end

  it "puts the image's lists beside the checkout root's lockfiles and audit ignores, and none deeper" do
    repo_file('Gemfile.lock', "GEM\n  remote: https://rubygems.org/\n")
    repo_file('yarn.lock', "resolved \"https://registry.yarnpkg.com/@babel/core.tgz\"\n")
    repo_file('package.json', '{"scripts":{"lint:audit":"yarn npm audit --exclude angular"}}')
    repo_file('.bundler-audit.yml', "ignore: [CVE-1]\n")
    repo_file('script/client/Gemfile.lock', 'tooling')
    repo_file('vendor/thing/package-lock.json', 'vendored')
    _out, err, status = stage

    expect(status).to be_success, err
    expect(staged_files).to eq(%w[gems.txt repo/.bundler-audit.yml repo/Gemfile.lock repo/package.json repo/yarn.lock])
    expect(staged('gems.txt')).to eq("image gems\n")
    expect(staged('repo/yarn.lock')).to eq("resolved \"https://registry.yarnpkg.com/@babel/core.tgz\"\n")
  end

  it 'leaves package.json out without a JavaScript lockfile' do
    repo_file('package.json', '{}')
    _out, err, status = stage

    expect(status).to be_success, err
    expect(staged_files).to eq(%w[gems.txt])
  end

  it 'takes a JavaScript lockfile that has no package.json beside it' do
    repo_file('yarn.lock', "lock\n")
    _out, err, status = stage

    expect(status).to be_success, err
    expect(staged_files).to eq(%w[gems.txt repo/yarn.lock])
  end

  it 'takes package server credentials out of its copies, and leaves the checkout alone' do
    repo_file('Gemfile.lock', "GEM\n  remote: https://s3cret-token@repo.fury.io/alexsc/\n  specs:\n")
    repo_file('.yarnrc.yml', <<~YML)
      npmScopes:
        gocarrot:
          npmAuthToken: s3cret-token
          npmAuthIdent: "me:s3cret-token"
          npmRegistryServer: "https://user:s3cret-token@npm.fury.io/alexsc/"
    YML
    _out, err, status = stage

    expect(status).to be_success, err
    expect(staged('repo/Gemfile.lock')).to eq("GEM\n  remote: https://repo.fury.io/alexsc/\n  specs:\n")
    expect(staged('repo/.yarnrc.yml')).to eq(
      "npmScopes:\n  gocarrot:\n    npmRegistryServer: \"https://npm.fury.io/alexsc/\"\n"
    )
    expect(File.read(File.join(@repo, 'Gemfile.lock'))).to eq(
      "GEM\n  remote: https://s3cret-token@repo.fury.io/alexsc/\n  specs:\n"
    )
  end

  # CircleCI keeps manifests/ as an artifact even when the build fails, so nothing unclean may land there.
  {
    'a credential is still there after stripping' => [
      'Gemfile.lock', "  remote: https://me@example.com:s3cret-token@repo.fury.io/alexsc/\n",
      'a credential survived in Gemfile.lock'
    ],
    'a yarn credential is a block scalar' => [
      '.yarnrc.yml', "npmAuthToken: >-\n  s3cret-token\n", "a credential in .yarnrc.yml isn't on its key's line"
    ],
    'a yarn credential is below a key with nothing after it' => [
      '.yarnrc.yml', "npmAuthIdent:\n  me:s3cret-token\n", "a credential in .yarnrc.yml isn't on its key's line"
    ]
  }.each do |problem, (name, body, message)|
    it "fails, leaving no copy of any repo file behind, when #{problem}" do
      repo_file(name, body)
      _out, err, status = stage

      expect(status).not_to be_success
      expect(err).to eq("bom: #{message}\n")
      expect(staged_files).to eq(%w[gems.txt])
      expect(Dir.children(@tmp)).to be_empty
    end
  end

  it 'keeps nothing from an earlier run' do
    FileUtils.mkdir_p(File.join(@dest, 'repo'))
    File.write(File.join(@dest, 'repo/yarn.lock'), 'stale')
    _out, err, status = stage

    expect(status).to be_success, err
    expect(staged_files).to eq(%w[gems.txt])
  end
end
