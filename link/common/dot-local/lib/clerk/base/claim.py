from dataclasses import dataclass, field
from typing import Optional


@dataclass(frozen=True)
class Claim:
    code_tree: Optional[str]
    at: Optional[str] = None
    facts: dict = field(default_factory=dict)

    @classmethod
    def from_record(cls, record):
        if not record:
            return None
        facts = {k: v for k, v in record.items() if k not in ("code_tree", "at")}
        return cls(record.get("code_tree"), record.get("at"), facts)

    def holds_at(self, code_tree):
        return self.code_tree == code_tree

    def record(self):
        return {"code_tree": self.code_tree, "at": self.at, **self.facts}
