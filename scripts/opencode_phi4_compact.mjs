// Optional instructions for the tiny local acceptance profile. Native Bash
// execution, argument validation and permission checks remain in OpenCode.
export default async () => ({
  "tool.definition": async (input, output) => {
    if (input.toolID === "bash") {
      output.description =
        "Execute a short shell command in the assigned Git worktree. " +
        "Use workdir to select the directory. Only permitted commands can run. " +
        "Do not use interactive commands.";
    }
  },
});
