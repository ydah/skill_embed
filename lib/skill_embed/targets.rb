# frozen_string_literal: true

require "pathname"

module SkillEmbed
  class Targets
    USER_DIRS = {
      "github-copilot" => ".copilot",
      "claude-code" => ".claude",
      "cursor" => ".cursor",
      "codex" => ".codex",
      "gemini" => ".gemini",
      "antigravity" => ".gemini/antigravity"
    }.freeze

    SCOPES = %w[project user].freeze

    # The home directory is not a project, so that scope can be unavailable.
    def self.existing_dirs
      SCOPES.flat_map do |scope|
        new(scope:).dirs
      rescue ArgumentError
        []
      end.uniq.select { |dir| File.directory?(dir) }
    end

    def initialize(scope: "project", agents: [], dir: nil)
      raise ArgumentError, "unknown scope #{scope.inspect}" unless SCOPES.include?(scope)
      raise ArgumentError, "empty directory" if dir == ""

      selectors = parse_agents(agents)
      if dir
        @dirs = [File.expand_path(dir, Dir.pwd.force_encoding(Encoding::UTF_8))]
        return
      end

      @root = project_root if scope == "project"
      @dirs = distinct(select(selectors).map { |path| File.join(path, "skills") })
      @dirs.each { |path| check_path(path) } if @root
    end

    # Under LC_ALL=C paths carry the locale encoding, which cannot be joined with UTF-8 skill names.
    def root = @root&.dup&.force_encoding(Encoding::UTF_8)

    def dirs = @dirs.map { |path| path.dup.force_encoding(Encoding::UTF_8) }

    private

    def parse_agents(agents)
      selectors = agents.empty? ? ["detected"] : agents.flat_map { |a| a.split(",").map(&:strip) }.reject(&:empty?)
      unknown = selectors - USER_DIRS.keys - %w[all detected]
      raise ArgumentError, "unknown agent #{unknown.first.inspect}" unless unknown.empty?
      raise ArgumentError, "no agent selected" if selectors.empty?

      selectors
    end

    def select(selectors)
      locations = USER_DIRS.keys.to_h { |name| [name, location(name)] }
      selected = selectors.flat_map do |selector|
        case selector
        when "all" then locations.values
        when "detected" then locations.values.select { |path| File.directory?(path) }
        else locations.fetch(selector)
        end
      end
      selected.empty? ? locations.values : selected
    end

    def distinct(paths)
      paths.uniq do |path|
        resolve(path)
      rescue SystemCallError
        path # A dangling link must not block the other destinations.
      end
    end

    def location(name)
      return File.join(@root, name == "claude-code" ? ".claude" : ".agents") if @root

      (claude_config_dir if name == "claude-code") || File.join(Dir.home, USER_DIRS.fetch(name))
    end

    def claude_config_dir
      config = ENV["CLAUDE_CONFIG_DIR"].to_s.strip.split(File::PATH_SEPARATOR).first
      File.expand_path(config) if config && !config.empty?
    end

    def project_root
      cwd = Pathname.pwd
      bound = cwd.ascend.find { |dir| (dir / ".git").exist? } || cwd
      chosen = cwd.ascend.find do |dir|
        dir == bound || (dir / ".agents").directory? || (dir / ".claude").directory?
      end
      if File.identical?(chosen, Dir.home)
        raise ArgumentError, "project is the home directory, use --scope user or --dir"
      end

      chosen.realpath.to_s
    end

    def check_path(path)
      relative = resolve(path).relative_path_from(Pathname(@root))
      raise ArgumentError, "#{path} leaves the project directory" if relative.each_filename.first == ".."
    end

    def resolve(path)
      path = Pathname(path)
      parent = path.ascend.find { |dir| dir.exist? || dir.symlink? || dir.root? }
      parent.realpath + path.relative_path_from(parent)
    end
  end
end
