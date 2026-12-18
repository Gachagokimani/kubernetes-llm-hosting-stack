import os
import json
import secrets
import urllib.request
import logging

from typing import Literal
import time
from fastapi import Request
from ops import owner, router as ops_router, record_engagement
from booking_proxy import router as booking_router
from technical_reference import lookup

from fastapi import FastAPI, HTTPException, Header, Depends
from fastapi.responses import FileResponse, Response
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

from profile_store import APP, Record, profile, approve, Conflict
from concierge import portfolio
from cv_generator import generate

log = logging.getLogger("ila")

URL = (
    os.getenv("LLM_URL")
    or os.getenv("LLAMA_URL")
    or "http://llama-server:8080/v1/chat/completions"
)


app = FastAPI(title="ILA")

app.mount(
    "/static",
    StaticFiles(directory=APP / "static"),
    name="static"
)

app.mount(
    "/public",
    StaticFiles(directory=APP.parent / "public"),
    name="public"
)

def llm(system, user, history=None, max_tokens=250):
    messages = [{"role": "system", "content": system}]

    if history:
        messages += [
            {"role": t.role, "content": t.text[:300]}
            for t in history[-2:]
        ]

    messages.append({
        "role": "user",
        "content": user[:1400]
    })

    payload = json.dumps(dict(
        model="qwen2.5-0.5b",
        messages=messages,
        temperature=0.1,
        max_tokens=max_tokens,
        stream=False
    )).encode()

    req = urllib.request.Request(
        URL,
        data=payload,
        headers={"Content-Type": "application/json"}
    )

    with urllib.request.urlopen(req, timeout=60) as resp:
        answer = json.loads(
            resp.read(1024 * 1024)
        )["choices"][0]["message"]["content"].strip()

    if not answer:
        raise RuntimeError("Empty model response")

    return answer

class Turn(BaseModel):
    role: Literal["user", "assistant"]
    text: str = Field(max_length=3000)

class Chat(BaseModel):
    query: str = Field(min_length=1, max_length=1500)
    history: list[Turn] = Field(
        default_factory=list,
        max_length=6
    )

class Edit(BaseModel):
    record: Record
    expected_revision: int = Field(ge=1)

class Draft(Edit):
    instruction: str = Field(
        min_length=1,
        max_length=1000
    )

@app.get("/")
def index():
    return FileResponse(APP / "index.html")

@app.get("/health")
def health():
    return {
        "status": "healthy",
        "profile_revision": profile()["revision"]
    }

@app.get("/api/profile")
def get_profile():
    return profile()

@app.get("/api/cv/download")
def cv():
    p = profile()

    return Response(
        generate(p),
        media_type="application/pdf",
        headers={
            "Content-Disposition":
                'attachment; filename="Brighton_Kimani_CV.pdf"',
            "Cache-Control": "no-store",
            "X-Profile-Revision": str(p["revision"])
        }
    )

@app.post("/api/chat")
def chat(req: Chat, request: Request):
    started=time.monotonic()
    p = profile()
    q = req.query.strip()

    if not q:
        raise HTTPException(422, "Enter a question")

    previous = next(
        (
            t.text for t in reversed(req.history)
            if t.role == "user"
        ),
        ""
    )

    prior_profile = (
        previous
        if previous and portfolio(previous, p)[0] is not None
        else ""
    )

    answer, ids = portfolio(q, p, prior_profile)

    if q.lower().rstrip("!.") in ("hi", "hello", "hey"):
        answer = (
            "Hello! Ask about Brighton's career, credentials, "
            "projects or the ILA architecture."
        )

    mode = "profile"

    reference_source = None
    if answer is None:
        reference = lookup(q)
        if reference:
            answer, reference_source = reference
            mode = "reference"

    if answer is None:
        try:
            answer = llm(
                "You are ILA, a concise technical assistant. "
                "Explain technical topics. Never invent facts "
                "about Brighton.",
                q,
                req.history if not prior_profile else None
            )

            mode = "llm"

        except Exception:
            log.warning("Inference unavailable")

            answer = (
                "The technical model is starting or unavailable. "
                "I can still answer questions about Brighton's "
                "approved profile and generate his CV."
            )

            mode = "degraded"

    source_topics = [r["topic"] for r in p["records"] if r["id"] in ids]
    if reference_source:
        source_topics.append(reference_source)
    record_engagement(
        request, mode, p["revision"], source_topics,
        (time.monotonic()-started)*1000
    )
    return dict(answer=answer,mode=mode,profile_revision=p["revision"],
                local_sources=source_topics,web_sources=[])

@app.post(
    "/api/profile/propose",
    dependencies=[Depends(owner)]
)
def propose(req: Draft):
    p = profile()

    if p["revision"] != req.expected_revision:
        raise HTTPException(409, "Reload profile first")

    try:
        content = llm(
            "Rewrite one CV record using only the supplied record "
            "and explicit owner instructions. No invented metrics, "
            "dates, employers or credentials. Output revised content only.",
            json.dumps(dict(
                instruction=req.instruction,
                record=req.record.model_dump()
            )),
            max_tokens=450
        )

        r = Record(**{
            **req.record.model_dump(),
            "content": content
        })

    except Exception:
        raise HTTPException(
            503,
            "AI drafting unavailable; edit manually"
        )

    return dict(
        record=r,
        expected_revision=p["revision"],
        saved=False
    )

@app.post(
    "/api/profile/approve",
    dependencies=[Depends(owner)]
)
def save(req: Edit):
    try:
        return dict(
            saved=True,
            profile=approve(
                req.record,
                req.expected_revision
            )
        )
    except Conflict as e:
        raise HTTPException(409, str(e))

# ILA_MILESTONE_2
app.include_router(ops_router)
app.include_router(booking_router)

@app.middleware("http")
async def private_responses(request: Request, call_next):
    response = await call_next(request)
    if request.url.path.startswith(("/api/admin", "/api/booking", "/admin")):
        response.headers["Cache-Control"] = "no-store"
        response.headers["Referrer-Policy"] = "no-referrer"
    return response

# ILA_LEGACY_SERVICES
from legacy_services import router as legacy_router
app.include_router(legacy_router)
