{ liveSource, ... }:
{
  # Only the global instructions: Claude Code rewrites the rest of ~/.claude itself.
  home.file.".claude/CLAUDE.md".source = liveSource "modules/home/claude/CLAUDE.md" ./CLAUDE.md;
}
