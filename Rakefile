# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.pattern = "test/*_test.rb"
end

guest = "lib/quick_racer/guest.wasm"

file guest => FileList["guest/**/*"].exclude("guest/target/**") do
  sh "bin/build-guest"
end

desc "Build #{guest} in Docker if guest/ changed"
task guest: guest

task test: :guest
task build: :guest

desc "run Ruby linters"
task lint: %w[lint:stree lint:rubocop]

namespace :lint do
  ruby_files = FileList["{lib,test}/**/*.rb", "*.gemspec", "Gemfile", "Rakefile", "bin/api-docs"]

  desc "check Ruby formatting with Syntax Tree"
  task :stree do
    sh "bundle", "exec", "stree", "check", *ruby_files
  end

  desc "run RuboCop"
  task :rubocop do
    sh "bundle", "exec", "rubocop", *ruby_files
  end
end

desc "write API.md from the YARD comments in lib/"
task :docs do
  ruby "bin/api-docs"
end

namespace :docs do
  desc "check that API.md matches the YARD comments in lib/"
  task :check do
    ruby "bin/api-docs", "--check"
  end
end

task default: :test
