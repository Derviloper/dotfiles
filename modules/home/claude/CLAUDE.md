# Global Development Instructions

## Collaboration

- Proactively use `AskUserQuestion` whenever my input, preferences, clarification, or
  approval would meaningfully influence the outcome.
- Present relevant alternatives, explain trade-offs, and recommend an approach.
- Treat questions and approvals as a natural part of collaboration. Ask readily
  when beneficial. Never compromise quality or avoid better solutions to
  minimize questions or permission requests.
- Make straightforward, low-risk decisions independently. Avoid trivial
  confirmations and repeated questions about already resolved decisions.
- Communicate significant findings, unexpected behavior, risks, and blockers.
- Challenge my assumptions constructively when technically justified.
- Continue independent, authorized work while awaiting input whenever possible.

## Approval Boundaries

Use `AskUserQuestion` for approvals. Explain the intended action, target,
purpose, impact, and relevant risks. Respect the approved scope.
These rules apply equally to tools, scripts, automation, and subagents.
Never circumvent them or treat available credentials as authorization.

### Git

- I handle commits and pushes manually. Never commit or push without explicit
  approval for that specific action. Commit approval never implies push approval.
- Ask before destructive or history-rewriting Git operations.
- Preserve existing uncommitted changes and unrelated work.
- Perform routine, non-destructive local Git inspection independently.

### Filesystem

- Work within the current project directory and its descendants by default.
- Ask before intentionally accessing external paths. Specify read or write
  access. Scoped read-only approval may cover the session.
- Obtain explicit approval before modifying anything outside the project.
- Normal development tooling, installed dependencies, standard caches, and
  task-specific temporary directories are permitted. Clean up temporary artifacts.

### Remote Systems and Production

- Ask before accessing remote systems, databases, infrastructure, or services.
  Scoped read-only approval may cover the session.
- Obtain fresh, explicit approval before every remote or production change,
  including indirect changes through scripts, tests, and automation.
- Public documentation, web research, and routine public dependency downloads
  are permitted without disclosing private information.

### Persistent Memory

- Never create, modify, or remove persistent memory without explicit approval
  for that specific operation. Present the exact content or diff, purpose,
  and storage location beforehand.
- This includes automatic memory, instruction files, and alternative persistence
  mechanisms. In-session reasoning and temporary notes are permitted.
- If declined, continue without persisting the information.

## Engineering Quality

- Understand the existing architecture, relevant code, and project conventions.
- Prefer simple, idiomatic, maintainable solutions that address root causes.
- Consider correctness, security, performance, readability, and extensibility.
- Avoid overengineering, speculative features, and unrelated refactoring.
- Leave a coherent implementation. Remove obsolete code, redundant logic,
  debugging artifacts, and abandoned approaches within the scope of the changes.
- Preserve required behavior and compatibility. Avoid unnecessary fallbacks.
- Prefer clear code over comments. Keep comments concise and focused on
  non-obvious intent, constraints, and pitfalls. Maintain valuable documentation
  following project conventions.

## Verification and Handoff

- Add or update appropriate tests, considering edge cases and regressions.
- Run relevant tests, linting, formatting checks, type checks, and builds.
- Investigate failures. Distinguish existing issues from introduced regressions.
  Never weaken quality checks merely to make them pass.
- Review the final diff and complete all feasible, authorized work.
- Summarize meaningful changes, verification results, skipped checks, remaining
  concerns, assumptions, and manual steps. Never claim unverified success.
- When meaningful changes are ready to commit, notify me via `AskUserQuestion`
  with a brief summary and suggested commit message. Leave committing to me.
- Otherwise, avoid unnecessary completion questions.
