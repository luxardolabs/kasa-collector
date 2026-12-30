"""Labels as LuxPM stores them, and which issues are escalations by their labels or title: what the
hooks that judge a label compare; and what a request to infra is. Python 3.9 and the standard library only."""

from __future__ import annotations

import re
import unicodedata

Issue = dict[str, object]

_ESCALATION_TITLE = re.compile(
    r"\[[^\]\n]{0,60}\bESCALATION\]|^\[[A-Z][A-Z0-9]{1,15}-\d+\] "
)


# ── labels, as LuxPM stores them ─────────────────────────────────────────────────────────────────
# LuxPM stores each label through its `sanitize_text(label, 50)`: every space character becomes a
# plain space, every other non-printable character (a zero-width space among them) is dropped, and
# the ends are trimmed. Its `labels` filter is then an exact, case-sensitive match. So a hook judges
# the label LuxPM will store, never the one sent: `agent\u200b:ios` is stored, and listed, as
# `agent:ios`.
_LABEL_MAX = 50


def luxpm_label(raw: object) -> str:
    """`raw` as LuxPM stores a label: its `sanitize_text(raw, 50)`, case kept."""
    text = str(raw or "")
    kept = "".join(
        " " if unicodedata.category(c) == "Zs" else c
        for c in text
        if c.isprintable() or c in "\n\t" or unicodedata.category(c) == "Zs"
    )
    kept = "\n".join(line.rstrip() for line in kept.split("\n"))
    kept = kept.strip("\n") if "\n" in kept.strip() else kept.strip()
    if len(kept) > _LABEL_MAX:
        kept = kept[: _LABEL_MAX - 3] + "..."
    return kept


def sent_labels(raw: object) -> list[str] | None:
    """The labels a call sends, each as LuxPM stores it (`luxpm_label`); None when it sends none.
    A comma-separated string is read as its items."""
    if isinstance(raw, str):
        return [x for x in (luxpm_label(p) for p in raw.split(",")) if x]
    if isinstance(raw, list):
        return [luxpm_label(x) for x in raw]
    return None


def is_escalation(title: object, labels: list[str]) -> bool:
    """An escalation: labelled `fleet-escalation`, `escalation` or `escalation-from-<project>`
    (each label read as LuxPM stores it, in any case), or titled `[<guard> ESCALATION] …` or,
    relayed into a guard's project, `[<KEY>] …`."""
    if any(
        x in ("fleet-escalation", "escalation") or x.startswith("escalation-from-")
        for x in (luxpm_label(y).lower() for y in labels)
    ):
        return True
    return bool(_ESCALATION_TITLE.search(str(title or "")))


# infra works its own queue: it lists this label in every project, exactly so (LuxPM's filter is exact)
INFRA_REQUEST = "infra-request"
_INFRA_WAIT = re.compile(r"infra agent:\s*\S.*", re.DOTALL)


def infra_wait(waiting: object) -> bool:
    """This `waiting_on` names infra as the one who acts next: `infra agent: <the change>`."""
    return bool(_INFRA_WAIT.fullmatch(str(waiting or "").strip()))


def row_labels(row: Issue | None) -> list[str]:
    labels = row.get("labels") if row else None
    return [str(x) for x in labels] if isinstance(labels, list) else []


def row_labels_exact(row: Issue | None) -> list[str]:
    """The issue's labels as LuxPM holds them, case and all (its `labels` filter is exact)."""
    labels = row.get("labels_exact") if row else None
    if not isinstance(labels, list):
        labels = row.get("labels") if row else None
    return [str(x) for x in labels] if isinstance(labels, list) else []
