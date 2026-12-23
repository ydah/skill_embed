# frozen_string_literal: true

require "optparse"

module SkillEmbed
  class Installer
    Status = Data.define(:name, :state, :path, :version)

    PROTECTED = {
      "modified" => "has local changes, use --force",
      "foreign" => "not managed by this tool, use --force"
    }.freeze

    SHEBANG = ->(_, data) { data.start_with?("#!") }

    def initialize(skills, tool_name:, version:, command_name: "skill", metadata: true, executable: SHEBANG)
      @skills = skills
      @tool = tool_name.empty? ? File.basename($PROGRAM_NAME) : tool_name
      @version = version
      @command = command_name
      @metadata = metadata
      @executable = executable
    end

    def intercept(argv)
      return unless argv.first == @command

      _, command, *args = argv.map { |arg| arg.dup.force_encoding(Encoding::UTF_8) }
      raise ArgumentError, "argument is not UTF-8" unless [command, *args].compact.all?(&:valid_encoding?)

      options = {agents: []}
      dry_run = force = json = false
      parser = OptionParser.new do |opts|
        opts.require_exact = true
        opts.banner = "Usage: #{@tool} #{@command} {install|uninstall|list|check|diff} [options] [skill...]\n" \
                      "       #{@tool} #{@command} show <skill> [file]"
        opts.separator "Install also removes unmodified skills no longer shipped by #{@tool}."
        opts.separator "Check fails unless every skill is up to date. Diff lists the files a forced install would change."
        opts.separator "Show prints an embedded file, SKILL.md by default."
        opts.on("--agent AGENT", "Repeatable, comma-separated. Default: detected",
                [*Targets::USER_DIRS.keys, "all", "detected"].join(", ")) { |a| options[:agents] << a }
        opts.on("--scope SCOPE", "project (default) or user") { |s| options[:scope] = s }
        opts.on("--dir DIR", "Override the destination directory") { |d| options[:dir] = d }
        opts.on("--dry-run", "Show actions without writing") { dry_run = true }
        opts.on("-f", "--force", "Replace or remove modified and foreign copies") { force = true }
        opts.on("--json", "Print list or check results as JSON") { json = true }
        opts.on("-h", "--help", "Show this help") { command = "help" }
      end
      parser.parse!(args)
      case command
      when nil, "help", "-h", "--help"
        puts parser, "Embedded skills:"
        @skills.each_value { |skill| puts "  #{skill.name}  #{summary(skill)}".rstrip }
        return 0
      when "show"
        return show(*args)
      when "list", "ls", "check", "diff", "install", "remove", "uninstall"
        raise ArgumentError, "--json needs list or check" if json && !%w[list ls check].include?(command)

        targets = Targets.new(**options)
      else
        raise ArgumentError, "unknown #{@command} subcommand #{command.inspect}"
      end

      rows = statuses(targets, args)
      puts "Project root: #{targets.root}\n\n" if targets.root && !json
      case command
      when "list", "ls", "check"
        json ? print_json(rows) : list(rows)
        command == "check" && rows.any? { |row| row.state != "up-to-date" } ? 1 : 0
      when "diff"
        rows.each { |row| diff(row) }
        0
      else
        apply(rows, command == "install", force, dry_run)
      end
    rescue OptionParser::ParseError, ArgumentError, SystemCallError, IOError => e
      warn "#{@tool}: #{e.message}"
      1
    end

    private

    def apply(rows, install, force, dry_run)
      require "fileutils"
      require "tmpdir"
      blocked = failed = false
      rows.each do |row|
        action, reason = action_for(row.state, install, force)
        blocked = true if action == "skipped" && PROTECTED.key?(row.state)
        unless dry_run
          case action
          when "removed" then FileUtils.remove_entry(row.path)
          when "installed", "updated" then write(@skills.fetch(row.name), row.path)
          end
        end
        puts "#{dry_run ? 'would be ' : ''}#{action}\t#{row.name}\t#{row.path}#{reason && " (#{reason})"}"
      rescue SystemCallError, IOError => e
        failed = true
        warn "#{@tool}: #{row.name}: #{e.message}"
      end
      failed || (blocked && install) ? 1 : 0
    end

    def show(name = nil, file = "SKILL.md", *extra)
      raise ArgumentError, "show needs a skill and at most one file" if name.nil? || !extra.empty?

      skill = @skills.fetch(name) { raise ArgumentError, "unknown skill #{name.inspect}" }
      data = skill.files.fetch(file) { raise ArgumentError, "no file #{file.inspect} in skill #{name}" }
      $stdout.binmode
      $stdout.write(data)
      0
    end

    def diff(row)
      puts [row.name, row.state, row.path].join("\t")
      shipped = @skills[row.name]&.files || {}
      installed = {}
      wrong_mode = []
      if File.exist?(row.path)
        SkillSet.digest_dir(row.path) do |file, data, stat|
          installed[file] = data
          wrong_mode << file unless mode_match?(file, data, stat)
        end
      end
      (shipped.keys | installed.keys).sort_by(&:b).each do |file|
        change = if !installed.key?(file) then "add"
                 elsif !shipped.key?(file) then "delete"
                 elsif content(file, shipped[file]) != content(file, installed[file]) then "update"
                 elsif wrong_mode.include?(file) then "chmod"
                 end
        puts "  #{change}\t#{file}" if change
      end
    rescue SystemCallError, ArgumentError => e
      puts "  unreadable\t#{e.message}"
    end

    def content(file, data)
      file == "SKILL.md" ? Manifest.new(data).normalize : data
    end

    def mode_match?(file, data, stat)
      Gem.win_platform? || @executable.call(file, data) == (stat.mode & 0o111).positive?
    end

    def print_json(rows)
      require "json"
      puts JSON.pretty_generate(rows.map { |row|
        {name: row.name, state: row.state, path: row.path, installed_version: row.version,
         description: @skills[row.name]&.description}
      })
    end

    def list(rows)
      rows.map(&:name).uniq.each do |name|
        skill = @skills[name]
        next unless skill

        puts name
        puts "  #{summary(skill)}" if skill.description
      end
      puts "\nSKILL\tSTATE\tPATH\tVERSION"
      rows.each { |row| puts [row.name, row.state, row.path, row.version].compact.join("\t") }
    end

    def summary(skill)
      text = skill.description.to_s
      text.length > 100 ? "#{text[0, 97]}..." : text
    end

    def statuses(targets, names)
      selected = names.empty? ? @skills.keys : names & @skills.keys
      rows = targets.dirs.flat_map do |dir|
        current = selected.map { |name| status(name, File.join(dir, name), @skills.fetch(name)) }
        next current unless File.directory?(dir)

        Dir.children(dir, encoding: Encoding::UTF_8).sort.each do |name|
          next if name.start_with?(".") || @skills.key?(name)
          next unless names.empty? || names.include?(name)

          path = File.join(dir, name)
          next if File.symlink?(path) || !File.directory?(path)
          orphan = status(name, path, nil)
          next unless orphan.state == "orphaned"
          next if @skills.any? { |key, _| File.identical?(path, File.join(dir, key)) }

          current << orphan
        end
        current
      end
      unknown = names - rows.map(&:name)
      raise ArgumentError, "unknown skill #{unknown.first.inspect}" unless unknown.empty?

      rows
    end

    def status(name, path, skill)
      stamp = File.exist?(path) ? recorded_stamp(path) : {}
      version = stamp["x-embedded-version"].to_s.dup.force_encoding(Encoding::UTF_8).scrub
      Status.new(name, state(path, skill, stamp["x-embedded-digest"]), path, version.empty? ? nil : version)
    end

    def state(path, skill, recorded)
      return "missing" unless File.exist?(path)
      return "foreign" unless recorded

      modes_match = true
      actual = SkillSet.digest_dir(path) do |relative, data, stat|
        modes_match = false unless mode_match?(relative, data, stat)
      end
      return "modified" if actual != recorded
      return "orphaned" unless skill

      recorded == skill.digest && modes_match ? "up-to-date" : "outdated"
    rescue SystemCallError, ArgumentError
      "foreign"
    end

    # Empty unless this tool wrote the copy and recorded its digest.
    def recorded_stamp(path)
      manifest = File.join(path, "SKILL.md")
      return {} unless File.file?(manifest) && !File.symlink?(manifest)

      fields = Manifest.new(File.binread(manifest)).fields
      fields["x-embedded-by"] == @tool.b && !fields["x-embedded-digest"].to_s.empty? ? fields : {}
    rescue SystemCallError
      {}
    end

    def action_for(state, install, force)
      return ["skipped", PROTECTED[state]] if !force && PROTECTED.key?(state)
      return ["skipped", "nothing to change"] if !force && install && state == "up-to-date"
      return ["removed", "dropped from #{@tool}"] if state == "orphaned"
      return install ? ["installed", nil] : ["skipped", "not installed"] if state == "missing"

      [install ? "updated" : "removed"]
    end

    def write(skill, path)
      parent = File.dirname(path)
      FileUtils.mkdir_p(parent)
      stage = Dir.mktmpdir(".#{skill.name}.tmp-", parent)
      begin
        skill.files.each do |relative, data|
          if @metadata && relative == "SKILL.md"
            data = Manifest.new(data).stamp(by: @tool, version: @version, at: Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"), digest: skill.digest)
          end
          target = File.join(stage, relative)
          FileUtils.mkdir_p(File.dirname(target))
          File.binwrite(target, data)
          File.chmod(@executable.call(relative, data) ? 0o755 : 0o644, target)
        end
        File.chmod(0o755, stage) # mktmpdir creates it 0700
        replace(stage, path)
      ensure
        FileUtils.remove_entry(stage) if File.exist?(stage)
      end
    end

    def replace(stage, path)
      backup = "#{stage}.old"
      moved = File.exist?(path) || File.symlink?(path)
      File.rename(path, backup) if moved
      begin
        File.rename(stage, path)
      rescue SystemCallError => e
        begin
          File.rename(backup, path) if moved
        rescue SystemCallError
          raise IOError, "#{e.message} (your old copy is kept at #{backup})"
        end
        raise
      end
      # Ignore errors here, because only the hidden backup is left to delete.
      FileUtils.remove_entry(backup, true) if moved
    end
  end
end
