import re

CATEGORIES = {
    "identity":
        "identity background biography profile summary overview",
    "proficiencies":
        "skills skill competencies technologies technology "
        "proficiencies expertise languages programming tools",
    "experience":
        "experience career job jobs role roles employers work "
        "worked working employment responsibilities",
    "projects":
        "projects project repository repositories repo repos "
        "github portfolio",
    "education":
        "education university degree graduate graduation thesis "
        "bsc qualifications credentials referees",
    "certifications":
        "certification certifications credential credentials "
        "certificates skillsoft istqb qualifications",
    "architecture":
        "architecture ila concierge llama inference rag gguf "
        "deployment kubernetes k8s stack",
    "security":
        "security rbac oauth sso authentication authorization hardening"
}

STOP = set(
    "a an the is are was were what which who how when where does "
    "did do has have had of for to on in and or about me tell "
    "please list describe explain show summarize brighton kimani "
    "he him his they their this that it with can you my i know "
    "detail details".split()
)

def words(s):
    return set(re.findall(r"[a-z0-9]+", s.lower())) - STOP

def portfolio(q, p, previous=""):
    ql = q.lower()

    marker = re.search(
        r"\b(brighton|kimani|his|he|him|ila|concierge|cv|resume|"
        r"portfolio|credentials|education|certifications|career|"
        r"skills|projects|this (?:[\w.-]+ ){0,3}"
        r"(?:stack|architecture))\b",
        ql
    )

    known = any(
        words(r["id"]) & words(q) - {
            "skills", "architecture", "security", "identity",
            "project", "cert", "degree", "cloud", "python",
            "ai", "framework", "english", "agile", "modules"
        }
        for r in p["records"]
        if r["category"] in ("experience", "projects")
    )

    follow = bool(
        previous and re.search(
            r"^(and |what about |tell me more|more|elaborate)",
            ql
        )
    )

    if not (marker or known or follow):
        return None, []

    w = words(q)

    if follow:
        w |= words(previous)

    if re.search(
        r"\b(contact|email|phone|linkedin|location|based)\b",
        ql
    ):
        return "\n".join(
            f"{k.title()}: {v}"
            for k, v in p["contacts"].items()
        ), ["identity"]

    groups = {
        k for k, v in CATEGORIES.items()
        if w & set(v.split())
    }

    if re.search(
        r"\b(this (?:[\w.-]+ ){0,3}(?:stack|architecture)|"
        r"how does ila|what is ila)\b",
        ql
    ):
        groups = {"architecture"}

    records = p["records"]

    exact = [
        r for r in records
        if r["category"] in ("experience", "projects")
        and any(
            len(x) > 3 and x in w
            for x in words(r["id"]) - {"project", "stack"}
        )
    ]

    if exact:
        hits = exact

    elif re.search(
        r"\b(work(?:ed|s)?|employed)\s+(?:at|for)\s+(.+)",
        ql
    ):
        hits = []

    elif groups:
        hits = [
            r for r in records
            if r["category"] in groups
        ]

        if groups == {"experience"} and w & {
            "current", "currently", "present", "now"
        }:
            hits = [
                r for r in hits
                if "present" in r["topic"].lower()
            ]

    elif not w or re.search(
        r"\b(who|background|introduce|overview|summary)\b",
        ql
    ):
        hits = [
            r for r in records
            if r["category"] in ("identity", "experience")
        ]

    else:
        hits = sorted(
            records,
            key=lambda r:
                len(w & words(r["topic"])) * 5
                + len(w & words(r["content"])),
            reverse=True
        )

        hits = [
            r for r in hits
            if w & words(r["topic"])
        ][:3]

    if not hits:
        return (
            "The approved professional profile does not "
            "specify that information.",
            []
        )

    return (
        "\n\n".join(
            r["topic"] + "\n" + r["content"]
            for r in hits
        ),
        [r["id"] for r in hits]
    )


# ILA_MARKETING_ALIASES
_ila_original_portfolio = portfolio

def portfolio(query, p, *args, **kwargs):
    import re

    def norm(value):
        return re.sub(r"[^a-z0-9]", "", str(value).lower())

    q = norm(query)

    groups = (
        ("howam",),
        ("journeypalette", "journeypalleten", "journeypallette")
    )

    aliases = [
        alias
        for group in groups
        if any(name in q for name in group)
        for alias in group
    ]

    if aliases:
        records = [
            r for r in p["records"]
            if r["category"] == "experience"
            and any(
                name in norm(r["id"] + " " + r["topic"])
                for name in aliases
            )
        ]

        if records:
            return (
                "\n\n".join(
                    r["topic"] + "\n" + r["content"]
                    for r in records
                ),
                [r["id"] for r in records]
            )

    return _ila_original_portfolio(query, p, *args, **kwargs)
