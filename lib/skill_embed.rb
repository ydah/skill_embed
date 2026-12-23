# frozen_string_literal: true

module SkillEmbed
  autoload :Installer, "#{__dir__}/skill_embed/installer"
  autoload :Manifest, "#{__dir__}/skill_embed/manifest"
  autoload :Skill, "#{__dir__}/skill_embed/skill_set"
  autoload :SkillSet, "#{__dir__}/skill_embed/skill_set"
  autoload :Targets, "#{__dir__}/skill_embed/targets"

  # Runs on every start of the host command, so nothing is loaded or read unless argv is ours.
  def self.intercept(argv, dir, tool_name:, version:, command_name: "skill", **options)
    return unless argv.first == command_name

    begin
      skills = SkillSet.from_dir(dir)
    rescue ArgumentError, SystemCallError => e
      warn "#{tool_name}: cannot load the embedded skills: #{e.message}"
      return 1
    end
    Installer.new(skills, tool_name:, version:, command_name:, **options).intercept(argv)
  end
end
