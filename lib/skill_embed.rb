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

  # Returns a line that tells the user how to update, or nil. A failed check must not break the host command.
  def self.update_notice(dir, tool_name:, version:, **options)
    return unless installed_by_other_version?(tool_name, version)

    Installer.new(SkillSet.from_dir(dir), tool_name:, version:, **options).update_notice
  rescue ArgumentError, SystemCallError
    nil
  end

  # Reads only the recorded versions, so the usual case stays cheap enough for every run.
  def self.installed_by_other_version?(tool_name, version)
    Targets.existing_dirs.any? do |dir|
      Dir.glob("*/SKILL.md", base: dir).any? do |path|
        fields = Manifest.new(File.binread(File.join(dir, path))).fields
        fields["x-embedded-by"] == tool_name.b && fields["x-embedded-version"].to_s != version.b
      end
    end
  end
  private_class_method :installed_by_other_version?
end
