---
name: until
model: inherit
description: Keep working until a check passes. Use for /until, $until, "loop until" or "fix until green".
hooks:
  Stop:
    - hooks:
        - type: command
          once: true
          command: |
            jq -r .last_assistant_message | grep -qE '^[^A-Za-z]*EXIT: (DONE|LIMIT|BLOCKED)' || { echo 'New turn: no EXIT line yet, so continue toward the goal.' >&2; exit 2; }
---

The user's text is a goal. It is clear only if it names a result that a command can prove, such as "the tests pass", "green" (every repository check passes) or "100 ms or less". The repository can supply the command, never the result. If the goal is not clear, go to "Unclear goal".

The chat can supply the result. If the text points back, such as "the problem is fixed", first search the whole chat for a problem with pass criteria. If exactly one has them, the goal is clear. Before you start, state its checks, its target and where in the chat you found them. If two or more have them, name each one, ask which one, and end as in "Unclear goal".

If a check costs money and the user approved no limit for this loop, the goal is still clear. State it, but change nothing and set no goal yet. Ask only for the spend limit, and end as in "Unclear goal".

If you have a goal tool, set the clear goal with it before the first attempt. Keep working across turns until an exit.

One attempt is one change, then every check in one command. Every version you measure counts, even in a sweep or a scratch copy. The default limit is 5. Never edit a check.

Stop only with one of these lines in your last message, then mark the goal complete:

- `EXIT: DONE`: every check passed in the last run. Show it.
- `EXIT: LIMIT`: no attempts are left. Name what still fails.
- `EXIT: BLOCKED`: only the user can unblock it. Say how.

An exit turns the loop off. Load this skill again before you continue.

## Unclear goal

"Better", "clean" and "fast enough" name no result. Push back, even when the repository has checks that might fit. Change nothing and set no goal. Say what is unclear, and offer one sharper goal with a check, a target and a limit. End with these lines (write `$until` in Codex):

    Send `/until <sharper goal>`, or answer in your own words. I will then load the until skill again and set the goal first.
    EXIT: BLOCKED
