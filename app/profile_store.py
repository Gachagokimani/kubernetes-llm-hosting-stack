import os
import json
import tempfile
import fcntl

from pathlib import Path
from contextlib import contextmanager
from pydantic import BaseModel, Field
from typing import Literal

APP = Path(__file__).resolve().parent

DATA = Path(
    os.getenv("ILA_DATA_DIR", str(APP.parent / ".ila-data"))
)

class Record(BaseModel):
    id: str = Field(pattern=r"^[a-z0-9][a-z0-9-]{0,63}$")

    category: Literal[
        "identity",
        "proficiencies",
        "experience",
        "projects",
        "education",
        "certifications",
        "architecture",
        "security"
    ]

    topic: str = Field(min_length=1, max_length=200)
    content: str = Field(min_length=1, max_length=2400)

@contextmanager
def lock():
    DATA.mkdir(parents=True, exist_ok=True)

    with (DATA / ".lock").open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield

def write(data):
    fd, tmp = tempfile.mkstemp(
        dir=DATA,
        prefix=".profile-"
    )

    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())

        os.replace(tmp, DATA / "profile.json")

    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)

def read_unlocked():
    path = DATA / "profile.json"

    if not path.exists():
        write(json.loads(
            (APP / "data/profile.json").read_text()
        ))

    data = json.loads(path.read_text())

    for r in data["records"]:
        Record.model_validate(r)

    if len({r["id"] for r in data["records"]}) != len(data["records"]):
        raise ValueError("Duplicate profile IDs")

    return data

def profile():
    with lock():
        return read_unlocked()

class Conflict(Exception):
    pass

def approve(record, revision):
    with lock():
        p = read_unlocked()

        if p["revision"] != revision:
            raise Conflict(
                "Profile changed. Reload and review again."
            )

        r = record.model_dump()

        for i, old in enumerate(p["records"]):
            if old["id"] == r["id"]:
                p["records"][i] = r
                break
        else:
            p["records"].append(r)

        p["revision"] += 1
        write(p)

        return p

# ILA_CAREER_RESTORE_2026

import re as _ila_career_re

_ILA_CAREER_RECORDS = [{'id': 'howam-productions', 'category': 'experience', 'topic': 'Howam Productions — Social Media Manager (Jun 2024 – Oct 2024)', 'content': "At Howam Productions, Brighton managed social media channels and developed social media content to support the brand's communication and online presence."}, {'id': 'journeypalette', 'category': 'experience', 'topic': 'JourneyPalette — Content Marketing (May 2024 – Aug 2024)', 'content': 'At JourneyPalette, Brighton wrote travel-focused blog posts and created content for digital marketing, including editorial content on slow travel and volunteer appreciation.'}]

def _ila_career_normalize(value):
    return _ila_career_re.sub(
        r"[^a-z0-9]", "", str(value).lower()
    )

def _ila_merge_career(document):
    existing = document["records"]
    additions = []

    for record in _ILA_CAREER_RECORDS:
        aliases = (
            ("howam",)
            if record["id"] == "howam-productions"
            else ("journeypalette", "journeypallette", "journeypalleten")
        )

        if any(
            item["category"] == "experience"
            and any(
                alias in _ila_career_normalize(
                    item["id"] + " " + item["topic"]
                )
                for alias in aliases
            )
            for item in existing
        ):
            continue

        if any(item["id"] == record["id"] for item in existing):
            raise ValueError("Conflicting career record ID: " + record["id"])

        additions.append(dict(record))

    if not additions:
        return document, False

    return {
        **document,
        "records": [*existing, *additions],
        "revision": document["revision"] + 1
    }, True

_ila_previous_read = read_unlocked

def read_unlocked():
    current = _ila_previous_read()
    updated, changed = _ila_merge_career(current)

    if changed:
        write(updated)

    return updated
