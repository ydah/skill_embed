# frozen_string_literal: true

require "optparse"

module SkillEmbed
  class Installer
    Status = Data.define(:name, :state, :path, :version)

    PROTECTED = {
      "modified" => "has local changes, use --force",
      "foreign" => "not managed by this tool, use --force"
    }.freeze

    # Gem.win_platform? is missing when Ruby starts without RubyGems.
    WINDOWS = !File::ALT_SEPARATOR.nil?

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

      command, *args = argv.drop(1).map { |arg| arg.dup.force_encoding(Encoding::UTF_8) }
      raise ArgumentError, "argument is not UTF-8" unless [command, *args].compact.all?(&:valid_encoding?)

      flags = {agents: []}
      parser = option_parser(flags)
      parser.parse!(args)
      return help(parser) if flags[:help]
      raise ArgumentError, "--patch needs diff" if flags[:patch] && command != "diff"

      run(command, args, flags, parser)
    rescue OptionParser::ParseError, ArgumentError, SystemCallError, IOError => e
      warn "#{@tool}: #{e.message}"
      1
    end

    def update_notice
      commands = Targets::SCOPES.filter_map do |scope|
        names = outdated_names(scope)
        "#{@tool} #{@command} install --scope #{scope} #{names.join(" ")}" unless names.empty?
      end
      "#{@tool}: installed skills are outdated, run: #{commands.join(" && ")}" unless commands.empty?
    end

    private

    def outdated_names(scope)
      rows = survey([], {agents: [], scope:, json: true})
      rows.select { |row| %w[outdated orphaned].include?(row.state) }.map(&:name).uniq
    rescue ArgumentError
      []
    end

    def option_parser(flags)
      OptionParser.new do |opts|
        opts.require_exact = true
        opts.banner = "Usage: #{@tool} #{@command} {install|uninstall|list|check|diff} [options] [skill...]\n" \
                      "       #{@tool} #{@command} show <skill> [file]"
        opts.separator "Install also removes unmodified skills no longer shipped by #{@tool}."
        opts.separator "Check fails unless every skill is up to date. Diff lists the files a forced install would change."
        opts.separator "Show prints an embedded file, SKILL.md by default."
        opts.on("--agent AGENT", "Repeatable, comma-separated. Default: detected",
                [*Targets::USER_DIRS.keys, "all", "detected"].join(", ")) { |a| flags[:agents] << a }
        opts.on("--scope SCOPE", "project (default) or user") { |s| flags[:scope] = s }
        opts.on("--dir DIR", "Override the destination directory") { |d| flags[:dir] = d }
        opts.on("--dry-run", "Show actions without writing") { flags[:dry_run] = true }
        opts.on("-f", "--force", "Replace or remove modified and foreign copies") { flags[:force] = true }
        opts.on("--json", "Print list or check results as JSON") { flags[:json] = true }
        opts.on("-p", "--patch", "Add line changes to diff, needs git") { flags[:patch] = true }
        opts.on("-h", "--help", "Show this help") { flags[:help] = true }
      end
    end

    def run(command, args, flags, parser)
      case command
      when nil, "help", "-h", "--help" then help(parser)
      when "show" then show(*args)
      when "list", "ls"
        list(args, flags)
        0
      when "check"
        list(args, flags).all? { |row| row.state == "up-to-date" } ? 0 : 1
      when "diff" then diff(args, flags)
      when "install" then apply(args, flags, install: true)
      when "remove", "uninstall" then apply(args, flags, install: false)
      else raise ArgumentError, "unknown #{@command} subcommand #{command.inspect}, see #{@tool} #{@command} help"
      end
    end

    def help(parser)
      puts parser, "Embedded skills:"
      @skills.each_value { |skill| puts "  #{skill.name}  #{summary(skill)}".rstrip }
      0
    end

    def list(names, flags)
      rows = survey(names, flags)
      flags[:json] ? print_json(rows) : print_table(rows)
      rows
    end

    def show(name = nil, file = "SKILL.md", *extra)
      raise ArgumentError, "show needs a skill and at most one file" if name.nil? || !extra.empty?

      skill = @skills.fetch(name) { unknown_skill(name) }
      data = skill.files.fetch(file) { raise ArgumentError, "no file #{file.inspect} in skill #{name}" }
      $stdout.binmode
      $stdout.write(data)
      0
    end

    def unknown_skill(name)
      raise ArgumentError, "unknown skill #{name.inspect}, available: #{@skills.keys.join(", ")}"
    end

    def diff(names, flags)
      reject_json(flags)
      survey(names, flags).each { |row| diff_row(row, flags[:patch]) }
      0
    end

    def diff_row(row, patch)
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
        change = change_for(file, shipped[file], installed[file]) || ("chmod" if wrong_mode.include?(file))
        puts "  #{change}\t#{file}" if change
      end
      print patch_between(installed, shipped) if patch && row.state != "up-to-date"
    rescue SystemCallError, ArgumentError => e
      puts "  unreadable\t#{e.message}"
    end

    def change_for(file, shipped, installed)
      return "add" unless installed
      return "delete" unless shipped

      "update" if content(file, shipped) != content(file, installed)
    end

    def patch_between(installed, shipped)
      require "fileutils"
      require "open3"
      require "tmpdir"
      Dir.mktmpdir do |dir|
        {"installed" => installed, "shipped" => shipped}.each do |side, files|
          Dir.mkdir(File.join(dir, side))
          files.each do |file, data|
            target = File.join(dir, side, file)
            FileUtils.mkdir_p(File.dirname(target))
            File.binwrite(target, content(file, data))
          end
        end
        git_diff(dir)
      end
    end

    # Git exits with 1 when the directories differ. User settings must not change the output.
    def git_diff(dir)
      out, err, status = Open3.capture3(
        {"GIT_DIR" => nil, "GIT_WORK_TREE" => nil},
        "git", "-c", "core.autocrlf=false", "-c", "core.quotePath=false", "diff", "--no-index", "--no-color",
        "--no-ext-diff", "--no-textconv", "--no-renames", "--no-prefix", "installed", "shipped", chdir: dir, binmode: true
      )
      raise IOError, "git diff failed: #{err.strip}" unless [0, 1].include?(status.exitstatus)

      out.force_encoding(Encoding::UTF_8)
    rescue Errno::ENOENT
      raise IOError, "--patch needs git"
    end

    def content(file, data)
      file == "SKILL.md" ? Manifest.new(data).normalize : data
    end

    def mode_match?(file, data, stat)
      WINDOWS || @executable.call(file, data) == (stat.mode & 0o111).positive?
    end

    def apply(names, flags, install:)
      reject_json(flags)
      rows = survey(names, flags)
      require "fileutils"
      require "tmpdir"
      outcomes = until_interrupted(rows) { |row| apply_row(row, flags, install) }
      if outcomes.size < rows.size
        warn "#{@tool}: interrupted"
        return 130
      end
      outcomes.include?(:failed) || (install && outcomes.include?(:blocked)) ? 1 : 0
    end

    # Stopping between skills leaves no temporary directory behind.
    def until_interrupted(rows)
      interrupted = false
      previous = trap("INT") { interrupted = true }
      rows.each_with_object([]) do |row, outcomes|
        break outcomes if interrupted

        outcomes << yield(row)
      end
    ensure
      trap("INT", previous || "DEFAULT")
    end

    def apply_row(row, flags, install)
      action, reason = action_for(row.state, install, flags[:force])
      perform(action, row) unless flags[:dry_run]
      puts "#{flags[:dry_run] ? 'would be ' : ''}#{action}\t#{row.name}\t#{row.path}#{reason && " (#{reason})"}"
      :blocked if action == "skipped" && PROTECTED.key?(row.state)
    rescue SystemCallError, IOError => e
      warn "#{@tool}: #{row.name}: #{e.message}"
      :failed
    end

    def perform(action, row)
      case action
      when "removed" then locked(row.path) { FileUtils.remove_entry(row.path) if present?(row.path) }
      when "installed", "updated" then write(@skills.fetch(row.name), row.path)
      end
    end

    def reject_json(flags)
      raise ArgumentError, "--json needs list or check" if flags[:json]
    end

    def print_json(rows)
      require "json"
      puts JSON.pretty_generate(rows.map { |row|
        {name: row.name, state: row.state, path: row.path, installed_version: row.version,
         description: @skills[row.name]&.description}
      })
    end

    def print_table(rows)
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

    def survey(names, flags)
      targets = Targets.new(**flags.slice(:agents, :scope, :dir))
      rows = targets.dirs.flat_map { |dir| shipped_rows(dir, names) + orphaned_rows(dir, names) }
      unknown = names - rows.map(&:name)
      unknown_skill(unknown.first) unless unknown.empty?

      puts "Project root: #{targets.root}\n\n" if targets.root && !flags[:json]
      rows
    end

    def shipped_rows(dir, names)
      selected = names.empty? ? @skills.keys : names & @skills.keys
      selected.map { |name| status(name, File.join(dir, name), @skills.fetch(name)) }
    end

    def orphaned_rows(dir, names)
      return [] unless File.directory?(dir)

      candidates = Dir.children(dir, encoding: Encoding::UTF_8).sort.reject { |name| name.start_with?(".") } - @skills.keys
      candidates &= names unless names.empty?
      candidates.filter_map do |name|
        path = File.join(dir, name)
        next if File.symlink?(path) || !File.directory?(path)

        row = status(name, path, nil)
        row if row.state == "orphaned" && !shipped_path?(dir, path)
      end
    end

    # A case-insensitive file system can list a shipped skill under another spelling.
    def shipped_path?(dir, path)
      @skills.any? { |name, _| File.identical?(path, File.join(dir, name)) }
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
      return ["removed", "dropped from #{@tool}"] if state == "orphaned"
      return ["skipped", PROTECTED[state]] if !force && PROTECTED.key?(state)

      install ? install_action(state, force) : uninstall_action(state)
    end

    def install_action(state, force)
      return ["installed"] if state == "missing"
      return ["skipped", "nothing to change"] if state == "up-to-date" && !force

      ["updated"]
    end

    def uninstall_action(state)
      state == "missing" ? ["skipped", "not installed"] : ["removed"]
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
        locked(path) { replace(stage, path) }
      ensure
        FileUtils.remove_entry(stage) if File.exist?(stage)
      end
    end

    def replace(stage, path)
      backup = "#{stage}.old"
      moved = present?(path)
      rename(path, backup) if moved
      begin
        rename(stage, path)
      rescue SystemCallError => e
        restore(backup, path, e) if moved
        raise
      end
      # Ignore errors here, because only the hidden backup is left to delete.
      FileUtils.remove_entry(backup, true) if moved
    end

    # Keeps parallel runs from swapping the same skill at once.
    def locked(path)
      open_lock(File.dirname(path)) do |lock|
        begin
          lock.flock(File::LOCK_EX)
        rescue SystemCallError
          nil # Some network file systems have no locks.
        end
        yield
      end
    end

    # Windows cannot open a directory, and a lock file next to the skills would be clutter.
    def open_lock(dir, &block)
      return File.open(dir, &block) unless WINDOWS

      name = "skill_embed-#{Digest::SHA256.hexdigest(File.realpath(dir).downcase)}.lock"
      File.open(File.join(Dir.tmpdir, name), File::RDWR | File::CREAT, &block)
    end

    # Windows refuses to rename a directory while another process reads its files, and reports EACCES or EXDEV.
    def rename(from, to)
      attempts ||= 0
      File.rename(from, to)
    rescue Errno::EACCES, Errno::EXDEV
      raise if !WINDOWS || (attempts += 1) > 20

      sleep 0.05
      retry
    end

    def present?(path)
      File.exist?(path) || File.symlink?(path)
    end

    def restore(backup, path, cause)
      rename(backup, path)
    rescue SystemCallError
      raise IOError, "#{cause.message} (your old copy is kept at #{backup})"
    end
  end
end
