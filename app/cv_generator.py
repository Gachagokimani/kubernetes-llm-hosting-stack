from io import BytesIO
from xml.sax.saxutils import escape

from reportlab.lib import colors
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.platypus import (
    SimpleDocTemplate,
    Paragraph,
    Spacer,
    KeepTogether
)

def generate(p):
    out = BytesIO()

    name = ParagraphStyle(
        "Name",
        fontName="Helvetica-Bold",
        fontSize=21,
        leading=25,
        textColor=colors.HexColor("#123b32")
    )

    heading = ParagraphStyle(
        "Section",
        fontName="Helvetica-Bold",
        fontSize=11.5,
        leading=15,
        spaceBefore=9,
        spaceAfter=3,
        textColor=colors.HexColor("#123b32"),
        keepWithNext=True
    )

    topic = ParagraphStyle(
        "Topic",
        fontName="Helvetica-Bold",
        fontSize=9.3,
        leading=12,
        spaceAfter=2,
        keepWithNext=True
    )

    body = ParagraphStyle(
        "Body",
        fontName="Helvetica",
        fontSize=8.8,
        leading=12,
        spaceAfter=5
    )

    story = [
        Paragraph(escape(p["name"]), name),
        Spacer(1, 4),
        Paragraph(
            escape(" | ".join(p["contacts"].values())),
            body
        )
    ]

    sections = {
        "identity": "Professional Profile",
        "proficiencies": "Core Competencies",
        "experience": "Professional Experience",
        "projects": "Projects",
        "education": "Education",
        "certifications": "Certifications & Credentials"
    }

    for category, label in sections.items():
        records = [
            r for r in p["records"]
            if r["category"] == category
        ]

        if not records:
            continue

        story.append(Paragraph(escape(label), heading))

        for r in records:
            story.append(KeepTogether([
                Paragraph(escape(r["topic"]), topic),
                Paragraph(
                    escape(r["content"]).replace("\n", "<br/>"),
                    body
                )
            ]))

    def footer(c, d):
        c.setFont("Helvetica", 8)
        c.drawRightString(
            A4[0] - 42,
            25,
            f'{p["name"]} | Page {d.page}'
        )

    SimpleDocTemplate(
        out,
        pagesize=A4,
        leftMargin=42,
        rightMargin=42,
        topMargin=38,
        bottomMargin=42
    ).build(
        story,
        onFirstPage=footer,
        onLaterPages=footer
    )

    return out.getvalue()
