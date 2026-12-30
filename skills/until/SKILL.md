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

If the result is clear and only a side limit is vague, such as "faster than X without too much memory", the goal is clear. Do not ask. Choose a number for the side limit, close to what the change needs. State it before you start, use it as one of the checks, and let the user change it later. This rule never covers money, or a second vague result such as "and the code is clean".

The chat can supply the result. If the text points back, such as "the problem is fixed", first search the whole chat for a problem with pass criteria. If exactly one has them, the goal is clear. Before you start, state its checks, its target and where in the chat you found them. If two or more have them, name each one as a lettered exit, and end as in "Unclear goal".

If a check costs money and the user approved no limit for this loop, or only a vague one, the goal is still clear. State it, but change nothing and set no goal yet. Offer lettered exits that keep every check and the full target, and change only the attempts and the spend. Each spend must pay for all of its attempts. End as in "Unclear goal".

If you have a goal tool, set the clear goal with it before the first attempt. Keep working across turns until an exit.

One attempt is one change, then every check in one command. Every version you measure counts, even in a sweep or a scratch copy. The default limit is 5. Never edit a check.

Stop only with one of these lines in your last message, then mark the goal complete:

- `EXIT: DONE`: every check passed in the last run. Show it.
- `EXIT: LIMIT`: the attempts, the approved spend or the exit's own stop rule is used up, or the rest cannot pay for one more attempt. Name what still fails. Offer next steps as lettered exits in the full form from "Unclear goal", and end with its reply line.
- `EXIT: BLOCKED`: only the user can unblock it, and no other work toward the goal is left. Say how.

An exit turns the loop off. Load this skill again before you continue.

## Unclear goal

"Better", "clean" and "fast enough" name no result. Push back, even when the repository has checks that might fit. Change nothing and set no goal. Say what is unclear in one or two sentences. Then offer two to four lettered exits, with the one you recommend first. Each exit is one line with a check, a target and a limit, so that a letter alone is a clear goal. If a check costs money, the limit states the total spend. Make the exits prove different things, not the same thing with other numbers. For open-ended work, the limit can be "two attempts in a row with no gain".

Use this form:

    A. (recommended) <check> shows <target>; limit 5 attempts
    B. <check> shows <target>; limit 5 attempts

    Reply with a letter, a change such as `B, 10 attempts`, or your own words. I will then load the until skill again with that goal and start.
    EXIT: BLOCKED

A letter is the user's approval of that exit, with only the limit and the spend that it states. More attempts do not raise the spend. Load this skill again with the full text of the exit as the goal, then start. Do not ask again.
