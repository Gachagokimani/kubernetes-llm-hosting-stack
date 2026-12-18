import json
import os
import urllib.request
import urllib.error
import urllib.parse
from typing import Literal

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel, Field

from ops import owner, same_origin

router = APIRouter()
KEY = os.getenv("ILA_INTERNAL_KEY", "")

class Turn(BaseModel):
    role: Literal["user", "assistant"]
    text: str = Field(min_length=1, max_length=8000)

class Transcript(BaseModel):
    messages: list[Turn] = Field(min_length=1, max_length=20)

def call(service, path, body=None, content_type="application/json"):
    headers = {"Content-Type": content_type}

    if service in ("pdf-ingest-dotnet", "rbac-sso-dotnet"):
        if not KEY:
            raise HTTPException(503, "Internal services unavailable")
        headers["X-ILA-Internal-Key"] = KEY

    request = urllib.request.Request(
        f"http://{service}:8080{path}",
        data=body,
        headers=headers
    )

    try:
        with urllib.request.urlopen(request, timeout=35) as response:
            data = response.read(5 * 1024 * 1024 + 1)
            if len(data) > 5 * 1024 * 1024:
                raise HTTPException(502, "Response too large")
            return data
    except urllib.error.HTTPError as error:
        raise HTTPException(
            error.code if 400 <= error.code < 500 else 503,
            "Internal service rejected the request"
        ) from error
    except HTTPException:
        raise
    except Exception as error:
        raise HTTPException(503, "Internal service unavailable") from error

@router.post("/api/transcript/pdf")
def transcript(data: Transcript, request: Request):
    same_origin(request)

    pdf = call(
        "pdf-ingest-dotnet",
        "/api/transcript/pdf",
        data.model_dump_json().encode()
    )

    if not pdf.startswith(b"%PDF"):
        raise HTTPException(502, "Invalid PDF response")

    return Response(
        pdf,
        media_type="application/pdf",
        headers={
            "Content-Disposition": 'attachment; filename="ILA-transcript.pdf"',
            "Cache-Control": "no-store"
        }
    )

@router.post("/api/admin/documents/upload")
async def upload(request: Request, _=Depends(owner)):
    ctype = request.headers.get("content-type", "")
    if not ctype.startswith("multipart/form-data"):
        raise HTTPException(400, "Expected multipart PDF upload")

    body = bytearray()

    async for chunk in request.stream():
        body.extend(chunk)
        if len(body) > 4 * 1024 * 1024:
            raise HTTPException(413, "Upload exceeds 4 MiB")

    return json.loads(call(
        "pdf-ingest-dotnet", "/api/upload", bytes(body), ctype
    ))

@router.post("/api/admin/documents/index")
def index_documents(_=Depends(owner)):
    return json.loads(call("doc-indexer-spring", "/api/index/sync"))

@router.get("/api/web/search")
def web_search(q: str):
    q = q.strip()

    if not q or len(q) > 256:
        raise HTTPException(400, "Invalid search query")

    data = json.loads(call(
        "searxng",
        "/search?" + urllib.parse.urlencode({"q": q, "format": "json"})
    ))

    return {"results": [
        {
            "title": str(r.get("title", ""))[:200],
            "url": str(r.get("url", ""))[:1000],
            "content": str(r.get("content", ""))[:500]
        }
        for r in data.get("results", [])[:5]
    ]}
