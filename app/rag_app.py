import os
import json
import secrets
import urllib.request
import logging

from typing import Literal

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

TOKEN = os.getenv("ILA_ADMIN_TOKEN", "")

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

def owner(authorization: str = Header(default="")):
    if len(TOKEN) < 24:
        raise HTTPException(503, "Owner editing is disabled")

    if not secrets.compare_digest(
        authorization.encode(),
        ("Bearer " + TOKEN).encode()
    ):
        raise HTTPException(401, "Invalid owner token")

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
def chat(req: Chat):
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

    return dict(
        answer=answer,
        mode=mode,
        profile_revision=p["revision"],
        local_sources=[
            r["topic"] for r in p["records"]
            if r["id"] in ids
        ],
        web_sources=[]
    )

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
