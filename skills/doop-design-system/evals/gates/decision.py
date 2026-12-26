"""Check the decision against the staged question. The judge grades the explanation."""

import json
from pathlib import Path

# The runner stages the input files, not the request or case ID. Related tasks
# share their evidence, so select the decision by question, not by the answer.
DECISIONS = {
    "invoice-target": "undecided",
    "invoice-evidence": "unknown",
    "checkout-review": "needs_review",
    "label-update": "F8",
    "save-source": "sketch",
    "field-error": "absent",
    "divider-token": "var(--border-subtle)",
    "directory-source": "none",
    "publication": "0",
    "cart-version": "v2",
    "email-signoff": "withhold",
    "error-width": "34",
    "visitor-board": "H12",
    "dispatch-board": "H11 H13",
    "phone-priority": "Confirm",
    "desktop-priority": "Move date",
    "booking-start": "2",
    "session-time": "read-only",
    "queue-action": "adjust filters",
    "lost-connection": "check status",
    "licensing-pair": "C",
    "licensing-canvas": "Licensing",
    "locker-starts": "L2 L9",
    "locker-selection": "B",
    "critique-channel": "chat",
    "print-phone": "clipped",
    "print-wide": "full",
}


def correct_decision() -> bool:
    questions = list(Path("evals/files/questions").glob("*.txt"))
    if len(questions) != 1:
        return False

    try:
        answer = Path("output/answer.txt").read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return False
    decision, _, explanation = answer.partition("\n")
    expected = DECISIONS.get(questions[0].stem)
    return decision.strip() == expected and bool(explanation.strip())


if __name__ == "__main__":
    print(json.dumps({"score": int(correct_decision())}))
