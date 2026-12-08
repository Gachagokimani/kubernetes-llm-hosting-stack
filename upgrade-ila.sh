#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"

BRANCH="$(git branch --show-current)"

if [[ "$BRANCH" != "main" ]]; then
  echo "Expected main branch. Found: $BRANCH"
  exit 1
fi

DIRTY="$(git status --porcelain --untracked-files=all | grep -vF '?? upgrade-ila.sh' || true)"
if [[ -n "$DIRTY" ]]; then
  echo "Working tree has unrelated changes. Stop and inspect:"
  printf '%s\n' "$DIRTY"
  exit 1
fi

for f in app/rag_app.py app/index.html app/knowledge_base.json \
         app/data/knowledge_base.json requirements.txt manifests/ai-stack.yaml; do
  [[ -f "$f" ]] || { echo "Missing required file: $f"; exit 1; }
done

BACKUP="/tmp/ila-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"
cp app/rag_app.py app/index.html requirements.txt manifests/ai-stack.yaml "$BACKUP/"
echo "Backup: $BACKUP"

python3 - <<'PY'
from pathlib import Path

root = Path.cwd()
p = root / "app/rag_app.py"
s = p.read_text(encoding="utf-8")

# Fix KB initialization: define the PVC path before using it.
old = '''SEED_KB_PATH = os.path.join(os.path.dirname(__file__), "data", "knowledge_base.json")

def _sync_seed_kb():
    if not os.path.exists(SEED_KB_PATH):
        return
    os.makedirs(os.path.dirname(KB_FILE), exist_ok=True)
    with open(SEED_KB_PATH, "r", encoding="utf-8") as f:
        seeded = json.load(f)
    existing = []
    if os.path.exists(KB_FILE):
        try:
            with open(KB_FILE, "r", encoding="utf-8") as f:
                existing = json.load(f)
        except Exception:
            existing = []
    by_topic = {item.get("topic", ""): item for item in existing if isinstance(item, dict)}
    for item in seeded:
        by_topic[item["topic"]] = item
    with open(KB_FILE, "w", encoding="utf-8") as f:
        json.dump(list(by_topic.values()), f, indent=2)

try:
    _sync_seed_kb()
except Exception as _seed_err:
    print("KB seed warning:", _seed_err)
'''

new = '''APP_DIR = Path(__file__).resolve().parent
SHARED_KB_PATH = Path("/shared/kb/knowledge_base.json")
KB_FILE = str(SHARED_KB_PATH)
SEED_KB_PATH = APP_DIR / "data" / "knowledge_base.json"


def _read_kb_file(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        return data if isinstance(data, list) else []
    except (OSError, json.JSONDecodeError, TypeError):
        return []


def _sync_seed_kb():
    """Add missing bundled topics without overwriting persistent PVC entries."""
    SHARED_KB_PATH.parent.mkdir(parents=True, exist_ok=True)

    merged = []
    seen = set()

    # Existing PVC entries take precedence. Repository files add missing topics.
    sources = [
        SHARED_KB_PATH,
        APP_DIR / "knowledge_base.json",
        SEED_KB_PATH,
    ]

    for source in sources:
        for item in _read_kb_file(source):
            if not isinstance(item, dict):
                continue

            topic = str(item.get("topic", "")).strip()
            content = str(item.get("content", "")).strip()

            if not topic or not content or topic in seen:
                continue

            merged.append(item)
            seen.add(topic)

    current = _read_kb_file(SHARED_KB_PATH)

    if merged != current:
        SHARED_KB_PATH.write_text(
            json.dumps(merged, ensure_ascii=False, indent=2),
            encoding="utf-8"
        )

    return len(merged)


try:
    _sync_seed_kb()
except Exception as _seed_err:
    print("KB seed warning:", _seed_err)
'''

if old in s:
    s = s.replace(old, new, 1)
elif 'SHARED_KB_PATH = Path("/shared/kb/knowledge_base.json")' not in s:
    raise SystemExit("Could not safely locate the original KB initialization block.")

# APP_DIR is now defined before initialization.
s = s.replace(
    'APP_DIR = Path(__file__).resolve().parent\nPROPOSALS_PATH',
    'PROPOSALS_PATH',
    1
)

# Use the safe merge instead of copying only the main KB file.
old_baseline = '''def ensure_baseline_kb():
    src = APP_DIR / "knowledge_base.json"
    dst = Path("/shared/kb/knowledge_base.json")
    try:
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.exists() and not dst.exists():
            shutil.copy2(src, dst)
    except Exception:
        pass


ensure_baseline_kb()
'''

new_baseline = '''def ensure_baseline_kb():
    try:
        return _sync_seed_kb()
    except Exception as exc:
        print("KB initialization warning:", exc)
        return 0


ensure_baseline_kb()
'''

if old_baseline in s:
    s = s.replace(old_baseline, new_baseline, 1)

# Always retrieve from the merged PVC knowledge base.
old_sources = '''    sources = [
        Path("/shared/kb/knowledge_base.json") if Path("/shared/kb/knowledge_base.json").exists() else (APP_DIR / "knowledge_base.json"),
        PROPOSALS_PATH,
    ]'''

s = s.replace(
    old_sources,
    '    sources = [SHARED_KB_PATH, PROPOSALS_PATH]',
    1
)

# Improve ILA's grounding and identity instructions.
start = s.index('    system_prompt = ', s.index('def chat(req: ChatRequest):'))
end = s.index('\n\n    payload = json.dumps({', start)

s = s[:start] + '''    system_prompt = (
        "You are ILA (Intelligent Lookup & Architecture), a portfolio and "
        "technical-architecture assistant for Brighton Kimani. You are NOT "
        "Brighton; refer to him in the third person. "
        "Answer questions about his documented identity, skills, experience, "
        "education, certifications, projects, and Kubernetes architecture. "
        "Use only the supplied portfolio context for claims about Brighton. "
        "Do not invent employers, dates, qualifications, metrics, technologies, "
        "or project details. If the context does not contain the answer, say "
        "that the available portfolio records do not specify it. "
        "For general technical questions, distinguish general explanations "
        "from facts about Brighton's own work. Keep answers direct and concise. "
        "Use short bullets when listing items. If external web results are "
        "supplied, identify them as external information rather than portfolio facts.\\n\\n"
        "RETRIEVED CONTEXT:\\n"
        f"{context_block if context_block else 'No relevant portfolio context was retrieved.'}"
    )''' + s[end:]

s = s.replace(
    '"temperature": 0.3,\n        "max_tokens": 600,',
    '"temperature": 0.2,\n        "max_tokens": 500,',
    1
)

# Add the CV generator import.
if 'from cv_generator import locate_existing_cv, generate_portfolio_cv' not in s:
    s = s.replace(
        'from pydantic import BaseModel\n',
        'from pydantic import BaseModel\nfrom cv_generator import locate_existing_cv, generate_portfolio_cv\n',
        1
    )

# Add the download endpoint once.
if '@app.get("/api/cv/download")' not in s:
    anchor = '''@app.get("/health")
def health():
    return {"status": "healthy", "service": "rag-frontend"}
'''

    route = anchor + '''

@app.get("/api/cv/download")
def download_cv(mode: str = "auto"):
    """Serve a repository CV if present, otherwise generate one from portfolio data."""
    if mode not in {"auto", "file", "generate"}:
        raise HTTPException(
            status_code=400,
            detail="mode must be auto, file, or generate"
        )

    existing = locate_existing_cv(APP_DIR) if mode != "generate" else None

    if existing:
        return FileResponse(
            str(existing),
            media_type="application/pdf",
            filename="Brighton_Kimani_CV.pdf"
        )

    if mode == "file":
        raise HTTPException(
            status_code=404,
            detail="No CV PDF exists in the repository. Use mode=generate."
        )

    try:
        output = generate_portfolio_cv(APP_DIR)
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"CV generation failed: {exc}")

    return FileResponse(
        str(output),
        media_type="application/pdf",
        filename="Brighton_Kimani_CV.pdf"
    )
'''

    if anchor not in s:
        raise SystemExit("Could not find the health endpoint.")

    s = s.replace(anchor, route, 1)

p.write_text(s, encoding="utf-8")


# Create the CV generator.
cv = root / "app" / "cv_generator.py"

cv.write_text(r'''import json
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
''', encoding="utf-8")


# Add the CV button to the existing portfolio hero.
html_path = root / "app" / "index.html"
html = html_path.read_text(encoding="utf-8")

cta = '''          <a href="https://github.com/Gachagokimani?tab=repositories" target="_blank" rel="noopener" class="btn-secondary">Browse GitHub Profile <i data-lucide="external-link"></i></a>'''

new_cta = cta + '''
          <a href="/api/cv/download" class="btn-secondary" download="Brighton_Kimani_CV.pdf">Generate / Download Brighton CV <i data-lucide="file-down"></i></a>'''

if "Generate / Download Brighton CV" not in html:
    if cta not in html:
        raise SystemExit("Could not find the existing GitHub CTA.")
    html = html.replace(cta, new_cta, 1)

html_path.write_text(html, encoding="utf-8")


# Add PDF generation dependency.
req = root / "requirements.txt"
requirements = req.read_text(encoding="utf-8")

if "reportlab==4.2.5" not in requirements:
    req.write_text(
        requirements.rstrip() + "\nreportlab==4.2.5\n",
        encoding="utf-8"
    )


# Copy repository-level CV PDFs into the frontend container.
manifest = root / "manifests" / "ai-stack.yaml"
yaml = manifest.read_text(encoding="utf-8")

old_args = '''args:
          - |
            git clone --depth 1 https://github.com/Gachagokimani/kubernetes-llm-hosting-stack.git /tmp/repo && \\
            cp -r /tmp/repo/app/* /app/ && \\
            cp /tmp/repo/requirements.txt /app/requirements.txt'''

new_args = '''args:
          - |
            git clone --depth 1 https://github.com/Gachagokimani/kubernetes-llm-hosting-stack.git /tmp/repo && \\
            cp -r /tmp/repo/app/* /app/ && \\
            cp /tmp/repo/requirements.txt /app/requirements.txt && \\
            find /tmp/repo -type f \\( -iname "*cv*.pdf" -o -iname "*resume*.pdf" -o -iname "*brighton-kimani*.pdf" \\) -not -path "*/.git/*" -exec cp -n \\{\\} /app/ \\;'''

if "find /tmp/repo -type f" not in yaml:
    if old_args not in yaml:
        raise SystemExit("Could not locate the frontend initContainer in the manifest.")
    yaml = yaml.replace(old_args, new_args, 1)

manifest.write_text(yaml, encoding="utf-8")
PY

# Add the one-command bootstrap entry point for future deployments.
cat > a.sh <<'AEOF'
#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "$0")"

command -v kubectl >/dev/null 2>&1 || {
  echo "kubectl is required and must be configured."
  exit 1
}

[[ -x ./bootstrap.sh ]] || chmod +x ./bootstrap.sh

echo "=== Kubernetes node capacity ==="
kubectl get nodes -o wide
kubectl describe nodes | sed -n '/Capacity:/,/Allocatable:/p' || true

if kubectl top nodes >/dev/null 2>&1; then
  echo "=== Current node usage ==="
  kubectl top nodes
else
  echo "Metrics API unavailable; skipping live CPU/memory usage."
fi

echo "=== Storage classes ==="
kubectl get storageclass || true

echo "=== Deploying ILA stack ==="
exec ./bootstrap.sh "$@"
AEOF

chmod +x a.sh

# Validate Python without creating bytecode files.
python3 - <<'PY'
from pathlib import Path

for name in ("app/rag_app.py", "app/cv_generator.py"):
    compile(Path(name).read_text(encoding="utf-8"), name, "exec")

print("Python syntax validation passed.")
PY

python3 -m json.tool app/knowledge_base.json >/dev/null
python3 -m json.tool app/data/knowledge_base.json >/dev/null
git diff --check

# Test PDF generation in a temporary directory, not in the repository.
if python3 -c 'import reportlab' >/dev/null 2>&1; then
  TEST_DIR="$(mktemp -d)"
  mkdir -p "$TEST_DIR/data"

  cp app/knowledge_base.json "$TEST_DIR/knowledge_base.json"
  cp app/data/knowledge_base.json "$TEST_DIR/data/knowledge_base.json"
  cp app/index.html "$TEST_DIR/index.html"

  PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$ROOT/app" TEST_DIR="$TEST_DIR" python3 - <<'PY'
import os
from pathlib import Path
from cv_generator import generate_portfolio_cv

pdf = generate_portfolio_cv(Path(os.environ["TEST_DIR"]))

assert pdf.exists()
assert pdf.stat().st_size > 500
assert pdf.read_bytes().startswith(b"%PDF")

print("CV PDF generation test passed.")
PY

  rm -rf "$TEST_DIR"
else
  echo "ReportLab will be installed inside the frontend container during rollout."
fi

echo "=== Files being committed ==="
git status --short

git add a.sh app/rag_app.py app/index.html app/cv_generator.py \
        requirements.txt manifests/ai-stack.yaml

if ! git diff --cached --quiet; then
  git commit -m "Improve ILA portfolio RAG and add CV download"
else
  echo "No new source changes to commit."
fi

# Push before deployment: the frontend initContainer fetches GitHub main.
git push origin "$BRANCH"

# Apply the changed initContainer and restart only the frontend.
kubectl apply -f manifests/ai-stack.yaml

kubectl rollout restart deployment/rag-frontend -n ai-stack

kubectl rollout status deployment/rag-frontend \
  -n ai-stack --timeout=240s

echo
echo "=== ILA rollout ==="
kubectl get pods -n ai-stack -o wide
kubectl get svc rag-frontend -n ai-stack

echo
echo "Upgrade complete."
echo "CV endpoint: /api/cv/download"
echo "Force generated CV: /api/cv/download?mode=generate"
echo "Require existing repository PDF: /api/cv/download?mode=file"
