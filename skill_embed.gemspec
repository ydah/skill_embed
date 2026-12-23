# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = "skill_embed"
  spec.version = "0.1.0"
  spec.authors = ["Yudai Takada"]
  spec.summary = "Install agent skills shipped with a Ruby command"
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
