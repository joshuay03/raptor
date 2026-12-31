# frozen_string_literal: true

require "bundler/gem_tasks"
require "minitest/test_task"
require "rake/extensiontask"

GEMSPEC = Gem::Specification.load("raptor.gemspec")

Minitest::TestTask.create do |task|
  if ENV["RUBY_GC_STRESS"] == "unit"
    task.test_globs = ["test/raptor/test_{http*,reactor,detached_body}.rb"]
  end
end

Rake::ExtensionTask.new("raptor_http", GEMSPEC) do |ext|
  ext.lib_dir = "lib/raptor"
end

Rake::ExtensionTask.new("raptor_http2", GEMSPEC) do |ext|
  ext.lib_dir = "lib/raptor"
end

Rake::ExtensionTask.new("raptor_native", GEMSPEC) do |ext|
  ext.lib_dir = "lib/raptor"
end

namespace :test do
  desc "Run Rails system tests"
  task rails: :compile do
    ruby "-Itest", "test/system/rails.rb"
  end
end

namespace :bpf do
  task :compile do
    if RUBY_PLATFORM.include?("linux")
      arch = `uname -m`.chomp
      Dir["ext/raptor_bpf/*.bpf.c"].each do |source|
        object = source.sub(/\.c\z/, ".o")
        sh "clang -O2 -g -target bpf -I/usr/include/#{arch}-linux-gnu -c #{source} -o #{object}"
      end
    else
      puts "Skipping bpf:compile on #{RUBY_PLATFORM}"
    end
  end
end

namespace :rbs do
  task :generate do
    puts
    sh "rm -rf sig && rbs-inline --opt-out --output lib && echo"
  end
end

task default: [:clobber, :compile, :"bpf:compile", :"rbs:generate", :test]
task build: [:clobber, :compile, :"rbs:generate"]
task ci: [:clobber, :compile, :test]
