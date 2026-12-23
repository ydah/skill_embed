// Runs the reference implementation as a command: compat SKILLS_DIR SUBCOMMAND [ARGS...]
package main

import (
	"context"
	"fmt"
	"os"

	skillembed "github.com/mpyw/go-skill-embed"
)

func main() {
	skills, err := skillembed.SkillsFromFS(os.DirFS(os.Args[1]), ".")
	if err == nil {
		installer := skillembed.NewInstaller(skills, skillembed.WithToolName("compat"), skillembed.WithVersion("v1"))
		err = installer.Run(context.Background(), os.Args[2:])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
