# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/autorun"
require "minitest/mock"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../lib/skill_embed"

class SkillEmbedTest < Minitest::Test
  DIGEST = "sha256:b899d17b90272404a4abed72c9e93779d2902f4912a2bbc06562df023bb2638e"
  PROBE = <<~MANIFEST
    ---
    name: probe-skill
    description: A skill used to compare two implementations of the digest.
    ---

    # Probe
  MANIFEST

  def setup
    @root = Dir.mktmpdir
    @src = File.join(@root, "source")
    @dest = File.join(@root, "dest")
    @probe = File.join(@src, "probe-skill")
    @copy = File.join(@dest, "probe-skill")
    FileUtils.mkdir_p(File.join(@probe, "b"))
    {"SKILL.md" => PROBE, "a.md" => "a\n", "ab.md" => "ab\n", "b.md" => "top level b\n",
     "b/c.md" => "inside b\n"}.each do |path, data|
      File.binwrite(File.join(@probe, path), data)
    end
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_reference_digest
    assert_equal DIGEST, SkillEmbed::SkillSet.from_dir(@src).fetch("probe-skill").digest
  end

  def test_manifest_round_trip
    samples = ["# Body\n", "---\n---\nBody", "\xef\xbb\xbf---\r\nlicense: 'MIT'\r\ntext: |\r\n  x-embedded-by: me\r\n---\r\n本文"]
    samples.each do |original|
      stamp = {by: "examplelint", version: "v1", at: "2026-12-19T12:00:00Z", digest: DIGEST}
      stamped = SkillEmbed::Manifest.new(original).stamp(**stamp)
      assert_includes stamped, "x-embedded-at: \"2026-12-19T12:00:00Z\"\n"
      assert_equal DIGEST, SkillEmbed::Manifest.new(stamped).fields["x-embedded-digest"]
      assert_equal stamped, SkillEmbed::Manifest.new(stamped).stamp(**stamp)
      assert_equal original.delete_prefix("---\n---\n").b, SkillEmbed::Manifest.new(stamped).normalize
    end
  end

  def installer(source = @src, **options)
    set = SkillEmbed::SkillSet.from_dir(source)
    SkillEmbed::Installer.new(set, tool_name: "examplelint", version: "v1", **options)
  end

  def cli(*arguments, subject: installer, status: 0)
    actual = nil
    out, err = capture_io { actual = subject.intercept(["skill", *arguments]) }
    assert_equal status, actual, err
    assert_empty err if status.zero?
    out
  end

  def custom(command, *args, **options)
    cli(command, "--dir", @dest, *args, **options)
  end

  def test_lifecycle_and_force
    assert_match(/probe-skill\s+missing/, custom("ls"))
    assert_includes custom("install", "--dry-run"), "would be installed"
    refute_path_exists @dest
    assert_includes custom("install"), "installed"
    assert_equal DIGEST, SkillEmbed::SkillSet.digest_dir(@copy)
    assert_includes custom("list"), "up-to-date"
    assert_includes custom("install"), "skipped"
    File.binwrite(File.join(@copy, ".DS_Store"), "junk")
    assert_includes custom("list"), "up-to-date"

    File.binwrite(File.join(@probe, "new"), "new")
    assert_includes custom("list"), "outdated"
    assert_includes custom("install"), "updated"
    File.binwrite(File.join(@copy, "new"), "local")
    assert_includes custom("list"), "modified"
    assert_includes custom("install", status: 1), "--force"
    assert_includes custom("remove"), "skipped"
    assert_equal "local", File.binread(File.join(@copy, "new"))
    assert_includes custom("install", "-f"), "updated"
    assert_includes custom("uninstall"), "removed"
    refute_path_exists @copy
  end

  def test_foreign_and_partial_install
    custom("install", subject: installer(tool_name: "another-tool"))
    assert_includes custom("list"), "foreign"
    add_skill("other")
    assert_includes custom("install", status: 1), "installed"
    assert_path_exists File.join(@dest, "other")
    assert_includes custom("uninstall", "probe-skill"), "skipped"
    assert_includes custom("remove", "--force", "probe-skill"), "removed"
    assert_path_exists File.join(@dest, "other")
    refute_path_exists @copy
  end

  def test_sweep_only_unchanged_orphans
    %w[gone edited foreign].each { |name| add_skill(name) }
    custom("install", "foreign", subject: installer(tool_name: "another-tool"))
    custom("install", "gone", "edited")
    FileUtils.cp_r(File.join(@dest, "gone"), File.join(@dest, ".old-rescue"))
    File.binwrite(File.join(@dest, "edited", "SKILL.md"), "mine")
    next_version = installer(@probe)
    assert_match(/gone\s+orphaned/, custom("ls", subject: next_version))
    custom("install", "probe-skill", subject: next_version)
    assert_path_exists File.join(@dest, "gone")
    assert_includes custom("install", "--dry-run", subject: next_version), "would be removed"
    assert_path_exists File.join(@dest, "gone")
    custom("install", "--force", subject: next_version)
    refute_path_exists File.join(@dest, "gone")
    %w[edited foreign .old-rescue].each { |name| assert_path_exists File.join(@dest, name) }
  end

  def test_named_orphan
    add_skill("gone")
    custom("install")
    custom("remove", "gone", subject: installer(@probe))
    refute_path_exists File.join(@dest, "gone")
    assert_path_exists @copy
  end

  def test_name_checks_and_unrelated_files
    File.binwrite(File.join(@src, ".DS_Store"), "junk")
    assert_equal ["probe-skill"], SkillEmbed::SkillSet.from_dir(@src).keys
    File.binwrite(File.join(@probe, ".DS_Store"), "junk")
    assert_raises(ArgumentError) { installer }
    %w[../escape x/y .hidden].each do |name|
      dir = add_skill("candidate", "---\nname: #{name}\n---\n")
      assert_raises(ArgumentError) { installer(dir) }
    end
    Dir.mkdir(@dest)
    assert_raises(ArgumentError) { installer(@dest) }
  end

  def test_case_collisions
    %w[PROBE-skill probe-skill].each do |name|
      add_skill("candidate", "---\nname: #{name}\n---\n")
      assert_raises(ArgumentError) { installer }
    end
  end

  def test_project_detected_and_all
    Dir.mkdir(File.join(@root, ".git"))
    nested = File.join(@root, "nested")
    FileUtils.mkdir_p(File.join(nested, ".claude"))
    Dir.chdir(@probe) do
      out = cli("list", "--agent", "all", "--agent", "codex,cursor")
      assert_equal 2, out.scan(/missing/).size
      assert_includes out, "Project root: #{File.realpath(@root)}"
    end
    Dir.chdir(nested) do
      cli("install")
      assert_path_exists ".claude/skills/probe-skill"
      refute_path_exists ".agents"
    end
  end

  def test_project_refuses_home_and_user_scope_honors_claude_config
    saved = ENV.to_hash.slice("HOME", "USERPROFILE", "CLAUDE_CONFIG_DIR")
    ENV["HOME"] = ENV["USERPROFILE"] = @root
    ENV["CLAUDE_CONFIG_DIR"] = [@dest, @src].join(File::PATH_SEPARATOR)
    Dir.chdir(@root) do
      cli("install", "--agent", "codex", status: 1)
      cli("install", "--agent", "claude-code", "--scope", "user")
      assert_path_exists File.join(@dest, "skills", "probe-skill")
      refute_path_exists ".agents"
    end
  ensure
    %w[HOME USERPROFILE CLAUDE_CONFIG_DIR].each { |key| ENV[key] = saved[key] }
  end

  def test_project_links
    project = File.join(@root, "project")
    Dir.mkdir(project)
    Dir.mkdir(@dest)
    Dir.chdir(project) do
      symlink(@dest, ".agents")
      cli("install", "--agent", "codex", status: 1)
      refute_path_exists File.join(@dest, "skills")
      Dir.mkdir("shared")
      symlink("shared", ".claude")
      cli("install", "--agent", "claude-code")
      assert_path_exists "shared/skills/probe-skill"
    end
  end

  def test_linked_destinations_are_handled_once
    Dir.mkdir(File.join(@root, ".git"))
    Dir.chdir(@root) do
      FileUtils.mkdir_p([".agents/skills", ".claude"])
      symlink("../.agents/skills", ".claude/skills")
      assert_equal 1, cli("install").scan(/^installed/).size
      assert_equal 1, cli("uninstall").scan(/^removed/).size
      FileUtils.remove_entry(".claude")
      FileUtils.remove_entry(".agents/skills")
      symlink(".agents", ".claude")
      assert_equal 1, cli("install").scan(/^installed/).size
    end
  end

  def test_dangling_link_does_not_block_listing
    saved = ENV.to_hash.slice("HOME", "USERPROFILE", "CLAUDE_CONFIG_DIR")
    ENV["HOME"] = ENV["USERPROFILE"] = @root
    ENV.delete("CLAUDE_CONFIG_DIR")
    FileUtils.mkdir_p([File.join(@root, ".claude"), File.join(@root, ".codex")])
    symlink(File.join(@root, "absent"), File.join(@root, ".claude", "skills"))
    assert_equal 2, cli("list", "--scope", "user").scan("missing").size
  ensure
    %w[HOME USERPROFILE CLAUDE_CONFIG_DIR].each { |key| ENV[key] = saved[key] }
  end

  def test_descriptions
    {
      "日本語の説明" => "日本語の説明",
      ">-\n  Folded text\n  continues." => "Folded text continues.",
      "Plain text\n  continues." => "Plain text continues.",
      "Use when: invalid YAML" => "Use when: invalid YAML",
      "Use when: invalid\n  over lines" => "Use when: invalid",
      "2026-12-24" => "2026-12-24",
      "'It''s quoted'" => "It's quoted",
      '"a \"b\" c"' => 'a "b" c',
      '"plain: quoted" # note' => "plain: quoted",
      "text # note" => "text",
      "  >\n  Extra spaces" => "Extra spaces",
      "C# and a:b" => "C# and a:b",
      "#{"長" * 101}" => "#{"長" * 97}..."
    }.each do |source, expected|
      add_skill("日本", "---\nname: 日本\ndescription: #{source}\n---\n")
      assert_includes cli("help"), "日本  #{expected}\n"
      assert_includes custom("list"), "日本\n  #{expected}\n"
    end
    assert_nil SkillEmbed::Manifest.new("# Body\n").description
    assert_equal "\uFFFD", SkillEmbed::Manifest.new("---\ndescription: \xff\n---\n").description
  end

  def test_c_locale_with_non_ascii_paths
    add_skill("日本", "---\nname: 日本\ndescription: 説明\n---\n")
    project = File.join(@root, "作業")
    FileUtils.mkdir_p(File.join(project, ".git"))
    script = 'exit SkillEmbed.intercept(ARGV, "../source", tool_name: "examplelint", version: "v1")'
    [%w[install], %w[check --json], %w[install --dir 出力], %w[diff --dir 出力 日本], %w[show 日本]].each do |args|
      out, status = Open3.capture2e({"LC_ALL" => "C"}, RbConfig.ruby, "-r", File.expand_path("../lib/skill_embed", __dir__),
                                    "-e", script, "skill", *args, chdir: project)
      assert status.success?, "#{args}: #{out}"
    end
    assert_path_exists File.join(project, ".agents/skills/日本/SKILL.md")
    assert_path_exists File.join(project, "出力/日本/SKILL.md")
  end

  def test_parallel_runs
    script = <<~RUBY
      $stdout.sync = true
      puts "ready"
      $stdin.gets
      codes = Array.new(15) do
        SkillEmbed.intercept(ARGV, "source", tool_name: "examplelint", version: "v1")
      end
      exit codes.sum
    RUBY
    %w[install uninstall].each do |command|
      runs = Array.new(4) do
        Open3.popen2e(RbConfig.ruby, "-r", File.expand_path("../lib/skill_embed", __dir__),
                      "-e", script, "skill", command, "--force", "--dir", "dest", chdir: @root)
      end
      runs.each { |_, out, _| assert_equal "ready\n", out.gets }
      runs.each { |input, _, _| input.puts }
      runs.each do |input, out, thread|
        text = out.read
        assert thread.value.success?, text
        [input, out].each(&:close)
      end
      assert_equal command == "install" ? ["probe-skill"] : [], Dir.children(@dest)
    end
  end

  def test_works_without_rubygems
    script = 'exit SkillEmbed.intercept(ARGV, "source", tool_name: "examplelint", version: "v1")'
    %w[install check diff uninstall].each do |command|
      out, status = Open3.capture2e(RbConfig.ruby, "--disable=gems", "-r", File.expand_path("../lib/skill_embed", __dir__),
                                    "-e", script, "skill", command, "--dir", "dest", chdir: @root)
      assert status.success?, "#{command}: #{out}"
    end
  end

  def test_foreign_install_with_symlink_is_repairable
    custom("install")
    symlink(@src, File.join(@copy, "link"))
    assert_includes custom("ls"), "foreign"
    custom("install", "--force")
    refute_path_exists File.join(@copy, "link")
    assert_path_exists @probe
  end

  def test_mode_repair_without_force
    skip "no POSIX executable bits" if Gem.win_platform?

    File.binwrite(File.join(@probe, "run"), "#!/bin/sh\n")
    custom("install")
    assert_equal 0o755, File.stat(@copy).mode & 0o777
    script = File.join(@copy, "run")
    assert_equal 0o755, File.stat(script).mode & 0o777
    File.chmod(0o644, script)
    assert_includes custom("ls"), "outdated"
    assert_includes custom("diff"), "chmod\trun"
    custom("install")
    assert File.executable?(script)
  end

  def test_intercept
    assert_nil installer.intercept(["--verbose", "skill"])
    assert_nil installer.intercept(["\xff".b])
    assert_includes cli("help"), "--agent"
    assert_includes cli("install", "--help"), "probe-skill"
    cli("bad-command", status: 1)
    ["--dir", "--scope", "--agent"].each { |key| cli("install", key, "", status: 1) }
    custom("install", "unknown", status: 1)
    custom("install", "--agent", "unknown", status: 1)
    refute_path_exists @dest
  end

  def test_show
    assert_equal PROBE, cli("show", "probe-skill")
    assert_equal "inside b\n", cli("show", "probe-skill", "b/c.md")
    [[], %w[absent], %w[probe-skill ../a.md], %w[probe-skill a.md b.md]].each { |args| cli("show", *args, status: 1) }
  end

  def test_check_and_json
    row = JSON.parse(custom("check", "--json", status: 1)).fetch(0)
    assert_equal ["probe-skill", "missing", File.expand_path(@copy)], row.values_at("name", "state", "path")
    assert_includes row["description"], "compare two implementations"
    custom("install")
    assert_includes custom("check"), "up-to-date"
    assert_equal ["up-to-date"], JSON.parse(custom("list", "--json")).map { |r| r["state"] }
    custom("install", "--json", status: 1)
    assert_match(/up-to-date\t.+\tv1$/, custom("list"))
    assert_equal ["v1"], JSON.parse(custom("list", "--json")).map { |r| r["installed_version"] }
    assert_nil row.fetch("installed_version")
    File.binwrite(File.join(@copy, "a.md"), "edited")
    assert_includes custom("check", status: 1), "modified"
  end

  def test_diff
    assert_match(/missing.*add\tSKILL.md\n/m, custom("diff"))
    custom("install")
    assert_equal "probe-skill\tup-to-date\t#{File.expand_path(@copy)}\n", custom("diff")
    File.binwrite(File.join(@copy, "a.md"), "edited")
    File.binwrite(File.join(@copy, "mine"), "mine")
    File.delete(File.join(@copy, "b.md"))
    assert_equal "probe-skill\tmodified\t#{File.expand_path(@copy)}\n  update\ta.md\n  add\tb.md\n  delete\tmine\n", custom("diff")
    symlink(@src, File.join(@copy, "link"))
    assert_includes custom("diff"), "unreadable\tunsupported file type: link"
  end

  def test_diff_patch
    custom("install")
    refute_includes custom("diff", "--patch"), "@@"
    File.binwrite(File.join(@copy, "SKILL.md"), File.binread(File.join(@copy, "SKILL.md")).sub("# Probe", "# 自分用"))
    File.binwrite(File.join(@copy, "mine"), "\0binary")
    File.delete(File.join(@copy, "b/c.md"))
    out = custom("diff", "-p")
    assert_includes out, "  update\tSKILL.md\n"
    assert_includes out, "--- installed/SKILL.md\n+++ shipped/SKILL.md\n"
    assert_includes out, "-# 自分用\n+# Probe\n"
    assert_includes out, "+inside b\n"
    assert_includes out, "Binary files installed/mine and /dev/null differ"
    refute_includes out, "x-embedded"
    custom("list", "--patch", status: 1)
  end

  def test_diff_patch_without_git
    path = ENV["PATH"]
    ENV["PATH"] = @root
    _, err = capture_io { assert_equal 1, installer.intercept(["skill", "diff", "--patch", "--dir", @dest]) }
    assert_includes err, "--patch needs git"
  ensure
    ENV["PATH"] = path
  end

  def test_unknown_names_list_the_choices
    [%w[install nope], %w[show nope]].each do |args|
      _, err = capture_io { assert_equal 1, installer.intercept(["skill", *args, "--dir", @dest]) }
      assert_includes err, "available: probe-skill"
    end
  end

  def test_lazy_intercept
    options = {tool_name: "examplelint", version: "v1"}
    assert_nil SkillEmbed.intercept(["lib"], File.join(@root, "absent"), **options)
    assert_nil SkillEmbed.intercept([], File.join(@root, "absent"), **options)
    out, = capture_io { assert_equal 0, SkillEmbed.intercept(%w[skill help], @src, **options) }
    assert_includes out, "probe-skill"
  end

  def test_restore_after_failed_rename
    custom("install")
    assert_raises(Errno::ENOENT) { installer.send(:replace, File.join(@dest, "missing-stage"), @copy) }
    assert_equal DIGEST, SkillEmbed::SkillSet.digest_dir(@copy)
  end

  def test_leftover_backup_is_not_a_failure
    skip "no POSIX permissions" if Gem.win_platform? || Process.uid.zero?

    custom("install")
    locked = File.join(@copy, "b")
    File.chmod(0o555, locked)
    assert_includes custom("install", "--force"), "updated"
    assert_includes custom("list"), "up-to-date"
  ensure
    Dir.glob(File.join(@dest, "{*,.*.old}/b")).each { |dir| File.chmod(0o755, dir) }
  end

  def test_failed_restore_names_the_backup
    custom("install")
    rename = File.method(:rename)
    fail_after_first = lambda do |from, to|
      raise Errno::EACCES, from unless from == @copy

      rename.call(from, to)
    end
    err = File.stub(:rename, fail_after_first) do
      capture_io { assert_equal 1, installer.intercept(["skill", "install", "-f", "--dir", @dest]) }.last
    end
    backup = err[/your old copy is kept at (.+)\)/, 1]
    assert_equal DIGEST, SkillEmbed::SkillSet.digest_dir(backup)
  end

  def test_failure_does_not_stop_other_destinations
    skip "no POSIX permissions" if Gem.win_platform? || Process.uid.zero?

    Dir.mkdir(File.join(@root, ".git"))
    locked = File.join(@root, ".agents")
    Dir.mkdir(locked, 0o555)
    Dir.chdir(@root) do
      _, err = capture_io { assert_equal 1, installer.intercept(%w[skill install --agent all]) }
      assert_includes err, "Permission denied"
      assert_path_exists ".claude/skills/probe-skill"
    end
  end

  def test_interrupt_finishes_the_current_skill
    skip "no POSIX signals" if Gem.win_platform?

    add_skill("another")
    signaled = false
    interrupt = lambda do |_, _|
      Process.kill(:INT, Process.pid) unless signaled
      signaled = true
      sleep 0.05
      false
    end
    previous = trap("INT", "DEFAULT")
    out, err = capture_io do
      assert_equal 130, installer(executable: interrupt).intercept(["skill", "install", "--dir", @dest])
    end
    assert_equal "DEFAULT", trap("INT", previous)
    assert_includes out, "installed\tanother"
    assert_includes err, "interrupted"
    assert_equal ["another"], Dir.children(@dest)
  end

  def test_swap_waits_for_a_parallel_run
    skip "directories cannot be locked" if Gem.win_platform?

    custom("install")
    File.binwrite(File.join(@copy, "a.md"), "old")
    run = File.open(@dest) do |lock|
      lock.flock(File::LOCK_EX)
      thread = Thread.new { custom("install", "--force") }
      refute thread.join(0.3)
      assert_equal "old", File.binread(File.join(@copy, "a.md"))
      thread
    end
    assert_includes run.value, "updated"
    assert_equal "a\n", File.binread(File.join(@copy, "a.md"))
  end

  def test_unreadable_manifest_is_foreign
    skip "no POSIX permissions" if Gem.win_platform? || Process.uid.zero?

    custom("install")
    File.chmod(0, File.join(@copy, "SKILL.md"))
    assert_includes custom("list"), "foreign"
    assert_includes custom("diff"), "unreadable"
    assert_includes custom("install", "--force"), "updated"
  end

  def test_update_notice
    saved = ENV.to_hash.slice("HOME", "USERPROFILE", "CLAUDE_CONFIG_DIR")
    ENV["HOME"] = ENV["USERPROFILE"] = File.join(@root, "home")
    ENV.delete("CLAUDE_CONFIG_DIR")
    project = File.join(@root, "project")
    FileUtils.mkdir_p([File.join(project, ".git"), File.join(@root, "home")])
    notice = ->(version, source = @src) { SkillEmbed.update_notice(source, tool_name: "examplelint", version:) }
    Dir.chdir(project) do
      assert_nil notice.call("v2")
      cli("install", "--agent", "codex")
      cli("install", "--agent", "codex", "--scope", "user")
      assert_nil notice.call("v1", File.join(@root, "absent"))
      assert_nil notice.call("v2")

      File.binwrite(File.join(@probe, "new"), "new")
      assert_equal "examplelint: installed skills are outdated, run: " \
                   "examplelint skill install --scope project probe-skill && " \
                   "examplelint skill install --scope user probe-skill", notice.call("v2")
      assert_nil notice.call("v2", File.join(@root, "absent"))
      cli("install", "--scope", "project", "probe-skill")
      assert_equal "examplelint: installed skills are outdated, run: " \
                   "examplelint skill install --scope user probe-skill", notice.call("v2")

      File.binwrite(File.join(@root, "home/.codex/skills/probe-skill/a.md"), "edited")
      assert_nil notice.call("v2")
    end
    Dir.chdir(File.join(@root, "home")) { assert_nil notice.call("v2") }
  ensure
    %w[HOME USERPROFILE CLAUDE_CONFIG_DIR].each { |key| ENV[key] = saved[key] }
  end

  def test_missing_package_files_are_reported
    _, err = capture_io do
      assert_equal 1, SkillEmbed.intercept(%w[skill list], File.join(@root, "absent"), tool_name: "examplelint", version: "v1")
    end
    assert_match(/\Aexamplelint: cannot load the embedded skills: /, err)
  end

  def test_command_name
    options = {tool_name: "examplelint", version: "v1", command_name: "agent-skill"}
    assert_nil SkillEmbed.intercept(%w[skill help], @src, **options)
    out, = capture_io { assert_equal 0, SkillEmbed.intercept(%w[agent-skill help], @src, **options) }
    assert_includes out, "examplelint agent-skill show"
  end

  def test_failed_write_reports_no_success
    File.binwrite(@dest, "not a directory")
    refute_includes custom("install", status: 1), "installed"
    assert_equal "not a directory", File.binread(@dest)
  end

  def test_symlinked_skill_and_orphan
    Dir.mkdir(@dest)
    other = File.join(@root, "other")
    cli("install", "--dir", other)
    original = File.join(other, "probe-skill")
    symlink(original, @copy)
    symlink(original, File.join(@dest, "not-ours"))
    assert_includes custom("list"), "up-to-date"
    custom("uninstall")
    assert_path_exists File.join(@dest, "not-ours")
    assert_path_exists original
    refute_path_exists @copy
  end

  def test_missing_digest_is_foreign
    custom("install")
    file = File.join(@copy, "SKILL.md")
    File.binwrite(file, File.binread(file).sub(DIGEST, ""))
    assert_includes custom("ls"), "foreign"
  end

  def test_no_metadata
    custom("install", subject: installer(metadata: false))
    assert_equal PROBE, File.binread(File.join(@copy, "SKILL.md"))
    assert_includes custom("ls"), "foreign"
  end

  def test_custom_executable_rule
    skip "no POSIX executable bits" if Gem.win_platform?

    custom_rule = installer(executable: ->(path, _) { path == "b/c.md" })
    custom("install", subject: custom_rule)
    assert File.executable?(File.join(@copy, "b/c.md"))
    assert_includes custom("ls", subject: custom_rule), "up-to-date"
    assert_includes custom("ls"), "outdated"
  end

  def test_invalid_arguments_are_not_used_as_paths
    custom("install", "--fo", status: 1)
    cli("install", "--dir", "\xff".b, status: 1)
    refute_path_exists @dest
  end

  private

  def symlink(source, dest)
    File.symlink(source, dest)
  rescue Errno::EPERM, Errno::EACCES, NotImplementedError
    skip "symlinks unavailable"
  end

  def add_skill(name, source = "# No frontmatter\n")
    dir = File.join(@src, name)
    FileUtils.mkdir_p(dir)
    File.binwrite(File.join(dir, "SKILL.md"), source)
    dir
  end
end
