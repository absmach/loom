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
  "tool.execute.after": async (input, output) => {
    if (input.tool !== "bash" || !Number.isInteger(output?.metadata?.exit)) return;
    // OpenCode keeps the exit code in UI metadata, but sends only output text
    // back to the model. Make silent command failures visible in that history.
    output.output += `\n\n[exit code: ${output.metadata.exit}]`;
  },
});
