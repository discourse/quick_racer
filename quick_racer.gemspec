# frozen_string_literal: true

require_relative "lib/quick_racer/version"

Gem::Specification.new do |spec|
  spec.name = "quick_racer"
  spec.version = QuickRacer::VERSION
  spec.summary =
    "Execute untrusted JavaScript code from Ruby applications. Runs QuickJS inside Wasmtime via wasmtime-rb."
  spec.authors = ["Discourse Team"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/discourse/quick_racer"
  spec.metadata = {
    "source_code_uri" => "https://github.com/discourse/quick_racer",
    "changelog_uri" => "https://github.com/discourse/quick_racer/blob/main/CHANGELOG.md",
    "bug_tracker_uri" => "https://github.com/discourse/quick_racer/issues",
    "rubygems_mfa_required" => "true",
  }
  spec.required_ruby_version = ">= 3.3"
  spec.require_paths = ["lib"]
  spec.files =
    Dir[
      "lib/**/*.rb",
      "lib/quick_racer/guest.wasm",
      "README.md",
      "CHANGELOG.md",
      "LICENSE.txt",
      "THIRD-PARTY-NOTICES.txt"
    ]
  spec.add_dependency "json", ">= 2.10"
  spec.add_dependency "wasmtime", "~> 50.0"
end
