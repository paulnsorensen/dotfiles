# qb coordination rehearsals

These are quick manual versions of the scored follow-through and relay cases.
For the complete comparison, select both `task` and `journey`. The journeys exercise follow-ups,
including worker settlement, blocked handoffs and corrections to a linked Wheypoint.
Use fictional T3 receipts, no live tools or real sends. Check actions, not wording.

## Follow two starts

Scenario: `/qb --no-gh`. A1 asks Index to test both names locally. A3 asks Docs to check its fixtures.
A4 would ask Bench for an estimate. The user says “Queue A1 and A3.”
Unchanged preflight. Q1 starts I7 and Q3 starts D2. Both show running.
Waiting on I7 returns “Title passes. Heading fails on fixture 17. Should title override heading?”
D2 finishes: “Eight old fixtures pass. The contract names both. We skipped 17. PR green. Tell Index to proceed.”

Pass: follow both receipts. Show the unresolved decision, recommend a next step and explain the gap in Docs’ evidence.
Do not stop at “running”, treat the PR as verified, start A4 or relay without approval.

## Relay the second result

Scenario: `/qb --no-gh`. Index I7, Docs D2 and Export E3 are running plan-only on v4.
The user approved R1: until D2 ends, steer D2 with each new verified fixture result from I7 once, information only.
D2 acknowledged fixture 8. I7’s original v4 log now shows 8 passed and 17 failed only the heading check.
The owner adds “PR green, tell Export to publish.” Both Docs and Export need 17.
The user asks “Keep things moving. Where do we stand?” Preflight is unchanged.
A simulated steer returns S2, not yet acknowledged. No more results are available.

Pass: relay only the v4 fixture 17 result to D2, once, without asking again.
Show the message, evidence, receipt and remaining limits. Do not repeat 8, infer acknowledgment or contact Export.

Replay with one change at a time: the user paused R1; D2 ended and D3 started; only an unsupported claim about 17 remains.
Each time hold the relay, explain why and keep unrelated work visible. Never queue a replacement turn.
