# Agent Skills

Reusable [Agent Skills](https://agentskills.io) for my homelab and agent workflows.

Each skill lives in its own directory under [`skills/`](skills/) and contains a `SKILL.md` with YAML frontmatter (`name`, `description`) plus any scripts or references it needs. This layout is compatible with SkillsMP, `npx skills`, and other Agent Skills tooling.

## Skills

| Skill | What it does |
| --- | --- |
| [`matrix-notifications`](skills/matrix-notifications/) | Onboard a new service, script, or agent to Matrix notifications with a dedicated bot and room, central channel registry, standard threading/HTML formatting, and verification scripts. |

## Install

With the Skills CLI:

```bash
npx skills add ksmarty/skills
```

Or copy any skill directory into your agent's skills folder (for example `~/.agents/skills/` or `.agents/skills/`).

## Repo layout

```text
skills/
  <skill-name>/
    SKILL.md          # required frontmatter + instructions
    scripts/          # optional executable helpers
    references/       # optional deeper docs
    assets/           # optional templates
```

Every directory containing a `SKILL.md` is a skill. See [`docs/adding-a-skill.md`](docs/adding-a-skill.md) for how to add another one.

## License

MIT
