# skill_embed

Ship agent skills with a Ruby command. Requires Ruby 3.3 or newer and has no runtime gem dependencies.

## Set up your command

Add the dependency to your command's gemspec and package each `skills/<name>/SKILL.md` with its resources.

```ruby
spec.add_dependency "skill_embed", "~> 0.2.0"
spec.files += Dir["skills/**/*"].select { |path| File.file?(path) }
```

This pattern leaves out files whose names start with a dot. If a skill needs them, use `Dir.glob("skills/**/*", File::FNM_DOTMATCH)` instead.

Call the installer from your executable in `exe/` before parsing the command's other arguments.

```ruby
require "skill_embed"

status = SkillEmbed.intercept(ARGV, File.expand_path("../skills", __dir__), tool_name: "examplelint", version: "0.1.0")
exit status if status
```

`intercept` returns `nil` without reading the skills unless the first argument is `skill`. Pass `command_name:` to use another word, for example when `skill` could be a file name in your command. Your own help does not list this command, so mention it there.

Installed skills do not change when the user upgrades your gem. To tell users about it, print the update notice after `intercept`.

```ruby
if $stderr.tty?
  notice = SkillEmbed.update_notice(File.expand_path("../skills", __dir__), tool_name: "examplelint", version: "0.1.0")
  warn notice if notice
end
```

The notice names the command that updates the outdated skills. It does not cover edited skills or skills installed with `--dir`. The check reads the installed `SKILL.md` files on each run, and compares the contents only if another version of your gem installed them.

To catch an invalid skill before release, call `SkillEmbed::SkillSet.from_dir("skills")` in your tests. It raises an error that names the problem.

Use a stable, unique tool name. A full install removes unmodified skills that this tool previously installed and no longer ships. A named install limits changes to the selected skills. Edited or foreign skills require `--force`. Try `--dry-run` first.

```sh
examplelint skill list
examplelint skill install --agent codex,claude-code --dry-run
examplelint skill install --scope user --agent codex
examplelint skill uninstall --dir ./custom/skills example-skill
examplelint skill check --json
examplelint skill diff --patch example-skill
examplelint skill show example-skill references/usage.md
```

| Command | Purpose |
| --- | --- |
| `list` | Print the state of each skill. Add `--json` for scripts. |
| `check` | Like `list`, but exit with 1 unless every skill is up to date. Use it in CI when you commit installed skills. |
| `diff` | List the files that a forced install would add, update, delete or chmod. Add `--patch` to see the changed lines, which needs git. |
| `show` | Print an embedded file without installing the skill. The default file is `SKILL.md`. |

Project installs use the nearest `.agents` or `.claude` directory up to the repository root. With no markers they use the repository root, or the working directory outside a repository. Agent detection defaults to all agents if none are found. Use `skill help` to see the available agents.

The manifest and digest format follow [go-skill-embed](https://github.com/mpyw/go-skill-embed/tree/9b14cbff102e). Run `bundle install` and `bundle exec rake` in this repository to check compatibility.

## Releases

Configure RubyGems Trusted Publishing for `ydah/skill_embed`, workflow `release.yml` and environment `rubygems`. The release workflow verifies that the `vX.Y.Z` tag matches the gemspec and runs the tests before publishing.
