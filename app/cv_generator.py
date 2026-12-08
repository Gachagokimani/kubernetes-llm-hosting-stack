import json
import re
from pathlib import Path
from xml.sax.saxutils import escape

from reportlab.lib import colors
from reportlab.lib.enums import TA_LEFT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle, getSampleStyleSheet
from reportlab.lib.units import mm
from reportlab.platypus import (
    SimpleDocTemplate, Paragraph, Spacer, HRFlowable, KeepTogether
)

EXCLUDED_DIRS = {
    ".git", ".venv", "venv", "node_modules", "__pycache__"
}

MATCH_NAME = re.compile(
    r"(cv|resume|brighton[-_ ]?kimani).*\.pdf$", re.I
)


def locate_existing_cv(app_dir: Path):
    app_dir = Path(app_dir)
    candidates = []

    for path in app_dir.rglob("*.pdf"):
        if any(part in EXCLUDED_DIRS for part in path.parts):
            continue
        if MATCH_NAME.search(path.name):
            candidates.append(path)

    return sorted(
        candidates,
        key=lambda p: (len(p.parts), p.name.lower())
    )[0] if candidates else None


def _read_json(path):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, list) else []
    except (OSError, json.JSONDecodeError):
        return []


def _portfolio_entries(app_dir: Path):
    merged = []
    seen = set()

    sources = [
        app_dir / "knowledge_base.json",
        app_dir / "data" / "knowledge_base.json",
        Path("/shared/kb/knowledge_base.json"),
    ]

    for source in sources:
        for item in _read_json(source):
            if not isinstance(item, dict):
                continue

            topic = str(item.get("topic", "")).strip()

            if topic and topic not in seen:
                seen.add(topic)
                merged.append(item)

    return merged


def _contact_details(html_path: Path):
    details = {
        "location": "Nairobi, Kenya",
        "phone": "+254 115 482 990",
        "email": "gachagokimani@gmail.com",
        "github": "github.com/Gachagokimani",
        "linkedin": "linkedin.com/in/brighton-kimani",
    }

    if html_path.exists():
        html = html_path.read_text(
            encoding="utf-8",
            errors="ignore"
        )

        email = re.search(
            r"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}",
            html,
            re.I
        )

        phone = re.search(r"\+254[\s0-9-]{8,}", html)

        if email:
            details["email"] = email.group(0)

        if phone:
            details["phone"] = " ".join(phone.group(0).split())

    return details


def generate_portfolio_cv(app_dir: Path):
    app_dir = Path(app_dir)
    entries = _portfolio_entries(app_dir)

    if not entries:
        raise RuntimeError("No portfolio knowledge-base entries were found.")

    output = app_dir / "Brighton_Kimani_CV.pdf"
    contacts = _contact_details(app_dir / "index.html")

    styles = getSampleStyleSheet()

    styles.add(ParagraphStyle(
        name="CVName",
        parent=styles["Title"],
        fontName="Helvetica-Bold",
        fontSize=21,
        leading=25,
        alignment=TA_LEFT,
        textColor=colors.HexColor("#123b32"),
        spaceAfter=3
    ))

    styles.add(ParagraphStyle(
        name="CVContact",
        parent=styles["Normal"],
        fontSize=8.5,
        leading=12,
        textColor=colors.HexColor("#475569"),
        spaceAfter=8
    ))

    styles.add(ParagraphStyle(
        name="CVSection",
        parent=styles["Heading2"],
        fontName="Helvetica-Bold",
        fontSize=11.5,
        leading=14,
        textColor=colors.HexColor("#123b32"),
        spaceBefore=9,
        spaceAfter=4
    ))

    styles.add(ParagraphStyle(
        name="CVTopic",
        parent=styles["Heading3"],
        fontName="Helvetica-Bold",
        fontSize=9.2,
        leading=11.5,
        textColor=colors.HexColor("#172554"),
        spaceBefore=4,
        spaceAfter=2
    ))

    styles.add(ParagraphStyle(
        name="CVBody",
        parent=styles["BodyText"],
        fontSize=8.6,
        leading=12,
        textColor=colors.HexColor("#263238"),
        spaceAfter=4
    ))

    contact_line = " | ".join([
        contacts["location"],
        contacts["phone"],
        contacts["email"],
        contacts["github"],
        contacts["linkedin"],
    ])

    story = [
        Paragraph("Brighton Kimani", styles["CVName"]),
        Paragraph(escape(contact_line), styles["CVContact"]),
        HRFlowable(
            width="100%",
            thickness=1,
            color=colors.HexColor("#cbd5e1")
        ),
        Spacer(1, 5),
    ]

    by_category = {}

    for item in entries:
        category = str(item.get("category", "other")).lower()
        by_category.setdefault(category, []).append(item)

    sections = [
        ("Professional Profile", ("identity",)),
        ("Core Competencies", ("proficiencies",)),
        ("Professional Experience", ("experience",)),
        ("Selected Projects", ("projects",)),
        ("Education", ("education",)),
        ("Certifications & Credentials", ("certifications", "credentials")),
    ]

    for heading, categories in sections:
        selected = [
            item
            for category in categories
            for item in by_category.get(category, [])
        ]

        if not selected:
            continue

        story.append(
            Paragraph(escape(heading), styles["CVSection"])
        )

        for item in selected:
            topic = str(item.get("topic", "")).strip()
            content = str(item.get("content", "")).strip()

            if not content:
                continue

            story.append(KeepTogether([
                Paragraph(escape(topic), styles["CVTopic"]),
                Paragraph(
                    escape(content).replace("\n", "<br/>"),
                    styles["CVBody"]
                )
            ]))

    document = SimpleDocTemplate(
        str(output),
        pagesize=A4,
        rightMargin=17 * mm,
        leftMargin=17 * mm,
        topMargin=15 * mm,
        bottomMargin=15 * mm,
        title="Brighton Kimani CV",
        author="Brighton Kimani"
    )

    document.build(story)
    return output
