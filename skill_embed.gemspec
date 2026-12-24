# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = "skill_embed"
  spec.version = "0.2.0"
  spec.authors = ["Yudai Takada"]
  spec.email = ["t.yudai92@gmail.com"]
  spec.summary = "Install agent skills shipped with a Ruby command"
  spec.description = "Adds a skill subcommand to your Ruby command. It installs, updates, checks and removes " \
                     "the agent skills packaged in your gem, for Claude Code, Codex, Cursor and other agents, " \
                     "without overwriting copies that users have edited."
  spec.homepage = "https://github.com/ydah/skill_embed"
  spec.license = "MIT"
  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/master/CHANGELOG.md",
    "rubygems_mfa_required" => "true"
  }
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["lib/**/*.rb", "README.md", "CHANGELOG.md", "LICENSE.txt", base: __dir__]
end
