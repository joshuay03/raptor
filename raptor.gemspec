# frozen_string_literal: true

require_relative "lib/raptor/version"

Gem::Specification.new do |spec|
  spec.name = "raptor"
  spec.version = Raptor::VERSION
  spec.authors = ["Joshua Young"]
  spec.email = ["djry1999@gmail.com"]

  spec.summary = "A high-performance Ruby web server (rawr 🦖)"
  spec.homepage = "https://github.com/joshuay03/raptor"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 4.0.0"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"

  spec.files = Dir["lib/**/*.rb", "ext/**/*.{rb,c,h}", "sig/**/*.rbs", "README.md", "CHANGELOG.md", "LICENSE.txt"]
  spec.bindir = "exe"
  spec.executables = ["raptor"]
  spec.require_paths = ["lib"]
  spec.extensions = ["ext/raptor_http/extconf.rb", "ext/raptor_http2/extconf.rb", "ext/raptor_native/extconf.rb"]

  spec.add_dependency "rack", ">= 3.2.0"
  spec.add_dependency "io-event"
  spec.add_dependency "atomic-ruby"
  spec.add_dependency "concurrent-ruby"
  spec.add_dependency "ractor-pool"
  spec.add_dependency "red-black-tree"
  spec.add_dependency "mmap-ruby"
  spec.add_dependency "libbpf-ruby"
end
