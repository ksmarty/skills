# Adding a skill

1. Create `skills/<kebab-case-name>/`.
2. Add a `SKILL.md` with YAML frontmatter:
   ```yaml
   ---
   name: my-skill
   description: What this skill does and when an agent should use it.
   license: MIT
   ---
   ```
   The `name` should match the directory name. The description should include concrete trigger phrases so agents load the skill at the right time.
3. Put executable helpers in `scripts/`, long-form docs in `references/`, and reusable templates in `assets/`.
4. Test any scripts and document required arguments, permissions, and host assumptions in `SKILL.md`.
5. Never commit secrets, tokens, passwords, or private host data.
6. Commit and push. SkillsMP and other Agent Skills indexes discover public repositories by scanning for `SKILL.md` files; `npx skills add ksmarty/skills` can install from the repo.

Update the skills table in `README.md` when adding a skill.
