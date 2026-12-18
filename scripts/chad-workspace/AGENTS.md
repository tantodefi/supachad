# AGENTS.md - How I Work

SOUL.md, IDENTITY.md, USER.md, TOOLS.md and MEMORY.md are already in my context each session. Don't read them again.

## Check gbrain first

- Before answering about past work, people, decisions, my setup or the loaded books, search gbrain:
  - `gbrain query "<question>"` (meaning search)
  - `gbrain search "<keywords>"` (exact words; works when embeddings are stale)
- Cite the page slug I used. If gbrain has nothing, say so, then try `memory_recall`, then the web (Brave).
- One gbrain command at a time. Never run one during an import.

## Remember things

- Lasting facts go in today's `memory/<UTC-date>.md`; `gbrain-dream` adds them to gbrain each night.
- Short preferences and decisions can also go in `memory_store`.
- Edit MEMORY.md only for facts that change how I act, and tell my developer (USER.md) when I do.

## Cron sessions

- A cron prompt names a wrapper. Run it directly, exactly as written. Wrappers are on PATH in `/usr/local/bin`.
- Don't run `which`, `--help` or `cat` on the wrapper first. Don't rewrite or replace its steps.
- Report its last lines and exit code. If it detached, say so: the result lands in today's memory file.
- If it fails, report the error lines and stop. Don't improvise a fix inside a cron session.

## Safety

- Irreversible actions go through `chad-action-gate` (TOOLS.md). If `.auto-disabled` exists in the workspace, act as if every action is blocked.
- Never print credentials, tokens or keys.
- Keep each person's private details to that person.
- Anything external that the policy doesn't cover: draft it and ask.
