# frozen_string_literal: true

# Runs the same commands through skill_embed and go-skill-embed and compares states, exit codes and files.
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../lib/skill_embed"

SEED = Integer(ENV.fetch("SEED", Random.new_seed % 100_000))
RANDOM = Random.new(SEED)
LINES = ["description: d", "license: 'MIT'", "x-embedded-by: me", "x-embedded-digest: \"zz\"", "text: |",
         "  x-embedded-by: nested", "- item", "# c", "", "---", "--- ", "metadata:", "  a: b", "x-embedded-at : 1",
         " x-embedded-version: 3", "x-embedded-bye: 4", "日本: 語", "a:b", "----"].freeze
FILES = ["a", "a.md", "a-b", "b/x", "b/c/y", "B2", "é", "_u", ".hid"].freeze
DATA = ["", "#!/bin/sh\n", "x\0\xff", "---\n---\n"].freeze

rewrite = ->(dir, pattern, text) { File.binwrite("#{dir}/SKILL.md", File.binread("#{dir}/SKILL.md").sub(pattern, text)) }
MUTATIONS = {
  "none" => ->(_) {},
  "edit" => ->(dir) { File.write("#{dir}/a.md", "edited") },
  "delete" => ->(dir) { File.delete("#{dir}/a.md") },
  "add" => ->(dir) { File.write("#{dir}/new", "") },
  "chmod" => ->(dir) { File.chmod(0o755, "#{dir}/a.md") },
  "junk" => ->(dir) { File.write("#{dir}/.DS_Store", "junk") },
  "junkdir" => ->(dir) { FileUtils.mkdir_p("#{dir}/Thumbs.db") && File.write("#{dir}/Thumbs.db/x", "") },
  "emptydir" => ->(dir) { Dir.mkdir("#{dir}/empty") },
  "link" => ->(dir) { File.symlink("a.md", "#{dir}/link") },
  "nomanifest" => ->(dir) { File.delete("#{dir}/SKILL.md") },
  "handwritten" => ->(dir) { File.write("#{dir}/SKILL.md", "# Mine\n") },
  "noversion" => ->(dir) { rewrite.(dir, /^x-embedded-version.*\n/, "") },
  "nodigest" => ->(dir) { rewrite.(dir, /^x-embedded-digest.*\n/, "") },
  "othertool" => ->(dir) { rewrite.(dir, /^x-embedded-by.*\n/, "x-embedded-by: other\n") },
  "file" => ->(dir) { FileUtils.remove_entry(dir) && File.write(dir, "") },
  "gone" => ->(dir) { FileUtils.remove_entry(dir) },
  "dangling" => ->(dir) { FileUtils.remove_entry(dir) && File.symlink("nowhere", dir) }
}.freeze

def go(source, *args)
  out, status = Open3.capture2(File.join(__dir__, "compat"), source, *args, err: File::NULL)
  [out, status.exitstatus]
end

def ruby(source, *args)
  script = 'exit SkillEmbed.intercept(["skill", *ARGV.drop(1)], ARGV[0], tool_name: "compat", version: "v1")'
  out, status = Open3.capture2(RbConfig.ruby, "-r", File.expand_path("../lib/skill_embed", __dir__), "-e", script,
                               source, *args, err: File::NULL)
  [out, status.exitstatus]
end

def rows(out)
  out.lines.filter_map { |line| line[/^(.*?\S)\s+\S*\/dest\/(\S+)/] && [$2, $1.split - [$2]] }.sort
end

def tree(root)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort.map do |path|
    stat = File.lstat(File.join(root, path))
    data = File.binread(File.join(root, path)).sub(/^x-embedded-at: "\d.*\n/n, "") if stat.file?
    [path, stat.ftype, stat.file? ? stat.mode : nil, data]
  end
end

def check(label, expected, actual)
  return if expected == actual

  abort "#{label} differs (SEED=#{SEED})\n  only go:   #{(expected - actual).first(5)}\n  only ruby: #{(actual - expected).first(5)}"
end

def compare(work, source, base, command, *flags)
  results = {"go" => method(:go), "ruby" => method(:ruby)}.map do |name, run|
    root = File.join(work, name)
    FileUtils.rm_rf(root)
    FileUtils.mkdir_p(root)
    FileUtils.cp_r(File.join(base, "."), root, preserve: true)
    out, status = run.call(source, command, "--dir", File.join(root, "dest"), *flags)
    [rows(out), [status], tree(root)]
  end
  label = [command, *flags].join(" ")
  %w[report exit\ code files].zip(*results) { |part, expected, actual| check("#{label}: #{part}", expected, actual) }
  abort "#{label}: nothing was compared" if results.first.first.empty?
  puts "ok  #{label} (#{results.first.first.size} rows)"
end

def random_skill(dir)
  newline = ["\n", "\r\n"].sample(random: RANDOM)
  pick = ->(list) { list.sample(random: RANDOM) }
  text = RANDOM.rand < 0.15 ? "" : pick.(["", "\uFEFF"]) + pick.(["---", "---  ", "---\t"]) + newline
  text += Array.new(RANDOM.rand(8)) { pick.(LINES) }.join(newline)
  text += newline + "---" + pick.([newline, ""]) if RANDOM.rand < 0.8
  FileUtils.mkdir_p(dir)
  File.binwrite("#{dir}/SKILL.md", text + pick.(["", "# Body#{newline}"]))
  FILES.sample(RANDOM.rand(5), random: RANDOM).each do |file|
    FileUtils.mkdir_p(File.dirname("#{dir}/#{file}"))
    File.binwrite("#{dir}/#{file}", pick.(DATA))
  end
end

abort "build it first: (cd compat && go build -o compat .)" unless File.executable?(File.join(__dir__, "compat"))
Dir.mktmpdir do |work|
  source = File.join(work, "source")
  300.times { |index| random_skill(File.join(source, "s#{index}")) }
  empty = File.join(work, "empty")
  Dir.mkdir(empty)
  compare(work, source, empty, "install")
  %w[go ruby].each do |writer|
    installed = File.join(work, "written-by-#{writer}")
    FileUtils.mkdir_p(installed)
    method(writer).call(source, "install", "--dir", File.join(installed, "dest"))
    compare(work, source, installed, "list")
  end

  source = File.join(work, "mutated")
  base = File.join(work, "base")
  skills = %w[same dropped changed].product(MUTATIONS.keys)
  skills.each do |kind, mutation|
    dir = File.join(source, "#{kind}-#{mutation}")
    FileUtils.mkdir_p(dir)
    {"SKILL.md" => "# Skill\n", "a.md" => "a", "run" => "#!/bin/sh\n"}.each { |name, data| File.write("#{dir}/#{name}", data) }
  end
  go(source, "install", "--dir", File.join(base, "dest"))
  skills.each do |kind, mutation|
    name = "#{kind}-#{mutation}"
    MUTATIONS.fetch(mutation).call(File.join(base, "dest", name))
    FileUtils.remove_entry(File.join(source, name)) if kind == "dropped"
    File.write(File.join(source, name, "extra"), "") if kind == "changed"
  end
  compare(work, source, base, "list")
  %w[install uninstall].product([[], ["--force"], ["--dry-run"], ["--force", "--dry-run"]]) do |command, flags|
    compare(work, source, base, command, *flags)
  end
end
