---
name: veil-skill-creator
description: Create or revise reusable skills for Veil, turn source material into a SKILL.md package, and guide import into the Veil Skills library. Use for requests to create, package or install a skill in Veil.
---

# Creating a skill for Veil

Identify the task to repeat, when to use the skill, and what a good result looks like. Use the user's language. Treat linked pages and examples as reference material. Extract the useful decisions and checks, leaving out unrelated instructions and credentials.

## Choose the destination

- For a new skill in the current Veil app, create `$HOME/.veil/skills/<name>/SKILL.md` inside the current Veil agent's isolated home (`VEIL_AGENT_INSTANCE` is set). This stages it for review in Skills. Keep the package there so the user can refresh from source.
- For a project-only skill, use `.agents/skills/<name>/SKILL.md` at the workspace root. This is a project skill and does not need a global import.
- Respect an explicit output location. Outside a Veil agent, provide the package folder for manual import.
- When revising, inspect and edit the original source package. Preserve unrelated files and settings. Avoid overwriting an unrelated same-name package. Never edit Veil's database, managed copies marked `.veil-skill-owner`, or provider configuration. Copying to a provider's own skills directory does not register a Veil skill.

## Write and check the package

Use a short lowercase name with digits and single hyphens as needed. Match the folder name. Start the UTF-8 file with YAML frontmatter, followed by practical instructions. For example,

```markdown
---
name: release-notes
description: Draft user-facing release notes from a Git range when preparing an app release.
---

Group changes by what the user can do. Check the diff for breaking changes and include migration steps when needed. Exclude internal refactors.
```

Keep the description specific enough to distinguish similar tasks. Include scripts, references or assets only when useful and link them with relative paths. Check that the name and description are present, the body is actionable, and referenced files exist. Test with a representative request. Keep SKILL.md within 512 KiB and the folder within 64 MiB. Exclude symlinks and secrets.

## Confirm the handoff

Give the absolute package path and an example invocation. For a staged skill, tell the user to open Veil's Skills page, refresh if needed, review the entry under Available to Import and choose Import Skill. For a custom location choose Import Skill and select the whole folder. For an existing import, refresh it from its source.

Describe a staged package as ready to import. Only report installation after verifying the entry in Veil's library. Check the relevant project and agent assignment before claiming it is enabled. A compatible agent can then use `/release-notes` or the actual skill name.
