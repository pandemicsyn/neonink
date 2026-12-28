"""The public audit.json format. Internal fields are derived during packaging."""

import datetime
import re
from typing import Annotated, Literal
from urllib.parse import urlsplit

from pydantic import (
    AfterValidator,
    BaseModel,
    ConfigDict,
    Field,
    StringConstraints,
    model_validator,
)

Text = Annotated[str, StringConstraints(min_length=1)]
Key = Annotated[str, StringConstraints(pattern=r"^[a-z][a-z0-9-]{0,62}$")]
Color = Annotated[str, StringConstraints(pattern=r"^#[0-9a-fA-F]{6}$")]
Number = Annotated[float, Field(strict=True, ge=0)]
Length = Annotated[float, Field(strict=True, gt=0)]
Box = tuple[Number, Number, Length, Length]


def public_link(value: str) -> str:
    url = urlsplit(value)
    _ = url.port  # urlsplit validates the port only on access.
    if (
        url.scheme != "https"
        or not url.hostname
        or url.username is not None
        or re.search(r"[\s\\]", value)
    ):
        raise ValueError("use a complete https:// URL without credentials")
    return value


class Record(BaseModel):
    model_config = ConfigDict(
        extra="forbid", str_strip_whitespace=True, allow_inf_nan=False
    )


class Link(Record):
    label: Text
    url: Annotated[Text, AfterValidator(public_link)]
    note: Text | None = None


class Item(Record):
    title: Text
    text: Text


class Priority(Item):
    refs: list[Text] = Field(min_length=1)


class Related(Record):
    shot: Key
    label: Text
    caption: Text


class Finding(Record):
    kind: Literal["Design", "UX"]
    level: Annotated[int, Field(strict=True, ge=1, le=3)]
    title: Text
    problem: Text
    change: Text
    check: Text
    box: Box
    witness: Box | None = None
    pin: tuple[Number, Number] | None = None


class Screen(Record):
    key: Key
    group: Text
    short: Text
    title: Text
    shot: Key
    trial: Text
    findings: list[Finding] = Field(min_length=1)
    basis: Length | None = None
    idea: Text | None = None
    more: list[Related] = []
    sources: list[Link] = []

    @model_validator(mode="after")
    def check_screen(self):
        if any(f.kind == "Design" for f in self.findings) and not self.idea:
            raise ValueError(
                f"{self.key} needs design intent in 'idea' and proposals/{self.key}.svg"
            )
        shots = [self.shot, *(item.shot for item in self.more)]
        if len(shots) != len(set(shots)):
            raise ValueError(f"{self.key} repeats a capture in the same screen")
        return self


class Concept(Record):
    key: Key
    title: Text
    idea: Text


class Plan(Record):
    label: Text
    title: Text
    intro: Text
    steps: list[Item] = Field(min_length=1)
    concepts: list[Concept] = []
    test: Text | None = None


class Swatch(Record):
    label: Text
    sample: Text
    foreground: Color
    background: Color


class Audit(Record):
    title: Text
    version: Text
    build: Text
    date: datetime.date
    environment: Text
    method: Text
    limits: Text
    headline: Text
    summary: Text
    screens: list[Screen] = Field(min_length=1)
    priorities: list[Priority] = []
    keep: list[Text] = []
    tests: list[Text] = []
    principles: list[Item] = []
    references: list[Link] = []
    plan: Plan | None = None
    swatches: list[Swatch] = []
    contrast_note: Text | None = None

    @model_validator(mode="after")
    def check_links(self):
        if self.swatches and not self.contrast_note:
            raise ValueError("describe how the colors were obtained in 'contrast_note'")
        screens = {s.key: s for s in self.screens}
        keys = [s.key for s in self.screens]
        if self.plan:
            keys.extend(c.key for c in self.plan.concepts)
        if len(keys) != len(set(keys)):
            raise ValueError("screen and concept keys must be unique")
        for priority in self.priorities:
            for ref in priority.refs:
                key, _, index = ref.partition("#")
                if (
                    key not in screens
                    or not re.fullmatch(r"[1-9][0-9]*", index)
                    or int(index) > len(screens[key].findings)
                ):
                    raise ValueError(
                        f"unknown finding {ref!r}, expected screen-key#1 or another valid number"
                    )
        return self
