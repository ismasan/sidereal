# frozen_string_literal: true

require_relative "lib/sidereal/version"

Gem::Specification.new do |spec|
  spec.name = "sidereal"
  spec.version = Sidereal::VERSION
  spec.authors = ["Ismael Celis"]
  spec.email = ["ismaelct@gmail.com"]

  spec.summary = "Command-oriented web framework for Ruby. Server-rendered, async, reactive, multi-player by default."
  spec.description = "Command-oriented web framework for Ruby. Server-rendered, async, reactive, multi-player by default."
  spec.homepage = "https://github.com/ismasan/sidereal"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 4.0.1"

  spec.metadata["allowed_push_host"] = "TODO: Set to your gem server 'https://example.com'"
  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/ismasan/sidereal"
  spec.metadata["mailing_list_uri"]   = "https://www.rubyforum.org/tag/sidereal"
  # spec.metadata["changelog_uri"] = "TODO: Put your gem's CHANGELOG.md URL here."

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  gemspec = File.basename(__FILE__)
  spec.files = IO.popen(%w[git ls-files -z], chdir: __dir__, err: IO::NULL) do |ls|
    ls.readlines("\x0", chomp: true).reject do |f|
      (f == gemspec) ||
        f.start_with?(*%w[bin/ Gemfile .gitignore .rspec spec/ examples/])
    end
  end
  spec.bindir = 'exe'
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  # 0.6.0 adds reference attributes, the payload attributes a store indexes
  # (Sidereal::CLI::Commands shows them in `sid commands`).
  spec.add_dependency('sourced-message', '>= 0.6.0')
  # Direct, not transitive. Sidereal requires plumb itself (Sidereal::Types),
  # and app authors register their own encoders on Plumb::Codec::JSON and
  # Plumb::Codec::Forms, so the codec API is part of Sidereal's public surface.
  # Forms are rendered from half-filled commands, whose invalid payloads 0.5.2 encodes.
  spec.add_dependency('plumb', '~> 0.5', '>= 0.5.2')
  # Sidereal's configuration is a sourced-component tree (Sidereal.config).
  spec.add_dependency('sourced-component', '~> 0.1', '>= 0.1.6')
  spec.add_dependency('rack', '~> 3')
  spec.add_dependency('rack-session')
  spec.add_dependency('phlex')
  spec.add_dependency('datastar', '~> 1.0.6')
  spec.add_dependency('brotli')
  spec.add_dependency('async')
  # Sidereal::Dependencies orders factories with it. A default gem today, but
  # declared so a Ruby that demotes it to a bundled gem still resolves it.
  spec.add_dependency('tsort')
  # Sidereal::Signer encodes tokens with it. A bundled gem since Ruby 3.4.
  spec.add_dependency('base64')
  # The `sid` command line, and an app's bin/sid.
  spec.add_dependency('samovar')
  # For more information and examples about making a new gem, check out our
  # guide at: https://bundler.io/guides/creating_gem.html
end
