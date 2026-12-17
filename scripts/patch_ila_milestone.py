"""Apply small, checked integration edits to the deployed lean 5caaa36 application."""
from pathlib import Path
import re
app=Path("app")
f=app/"rag_app.py"; s=f.read_text()
if "# ILA_MILESTONE_2" not in s:
    if "def chat(req: Chat)" not in s or "def owner(" not in s or "class Turn" not in s:
        raise SystemExit("Unrecognized rag_app.py; stop rather than override newer code.")
    s=s.replace("from typing import Literal","from typing import Literal\nimport time\nfrom fastapi import Request\nfrom ops import owner, router as ops_router, record_engagement\nfrom booking_proxy import router as booking_router\nfrom technical_reference import lookup")
    s=re.sub(r'^TOKEN\s*=.*\n','',s,flags=re.M)
    start=s.index("def owner("); end=s.index("class Turn",start)
    s=s[:start]+s[end:]
    s=s.replace("def chat(req: Chat):","def chat(req: Chat, request: Request):\n    started=time.monotonic()")
    # Ref answers are separate from both profile retrieval and unverified LLM output.
    start=s.index("def chat(req: Chat, request: Request)")
    end=s.index('@app.post(\n    "/api/profile/propose"',start) if '@app.post(\n    "/api/profile/propose"' in s[start:] else s.index('@app.post("/api/profile/propose"',start)
    chat=s[start:end]
    marker=re.search(r'^    mode\s*=\s*"profile"\s*$',chat,re.M)
    if not marker: raise SystemExit("Chat mode marker not found")
    chat=chat[:marker.end()]+'''
    reference_source = None
    if answer is None:
        reference = lookup(q)
        if reference:
            answer, reference_source = reference
            mode = "reference"
'''+chat[marker.end():]
    ret=chat.index("    return dict(")
    chat=chat[:ret]+'''    source_topics = [r["topic"] for r in p["records"] if r["id"] in ids]
    if reference_source:
        source_topics.append(reference_source)
    record_engagement(
        request, mode, p["revision"], source_topics,
        (time.monotonic()-started)*1000
    )
    return dict(answer=answer,mode=mode,profile_revision=p["revision"],
                local_sources=source_topics,web_sources=[])

'''.rstrip()+"\n\n"
    s=s[:start]+chat+s[end:]
    s+='''\n# ILA_MILESTONE_2
app.include_router(ops_router)
app.include_router(booking_router)

@app.middleware("http")
async def private_responses(request: Request, call_next):
    response = await call_next(request)
    if request.url.path.startswith(("/api/admin", "/api/booking", "/admin")):
        response.headers["Cache-Control"] = "no-store"
        response.headers["Referrer-Policy"] = "no-referrer"
    return response
'''
    f.write_text(s)
f=app/"index.html"; s=f.read_text()
if 'id="book-session"' not in s:
    if 'id="profile-editor"' not in s or 'id="projects"' not in s: raise SystemExit("Unrecognized portfolio HTML")
    s=s.replace("</head>",'<link rel="stylesheet" href="/static/milestone.css">\n<script defer src="/static/milestone.js"></script>\n</head>')
    s=re.sub(r'<label>\s*Owner token\s*<input[^>]*id="owner-token"[^>]*>\s*</label>','<p>Profile changes require an authenticated owner session. <a href="/admin" class="ila-admin-link">Open operations center</a></p>',s,flags=re.S)
    if 'id="owner-token"' in s: raise SystemExit("Legacy owner input not removed")
    s=s.replace('<div class="ila-editor">','<div class="ila-editor" hidden>')
    # Keep sign-in accessible when edit controls are hidden.
    s=s.replace('<summary>Owner: review and update profile</summary>','<summary>Owner: review and update profile</summary><p><a href="/admin" class="ila-admin-link">Owner sign-in / operations center</a></p>')
    idx=s.index('    <section id="projects"')
    booking='''    <section id="book-session" class="card">
      <h2 class="section-title">Book a session with Brighton</h2>
      <p>Live calendar availability. Occupied times cannot be selected; free future dates are offered below.</p>
      <p class="booking-privacy">Only free/busy status is shown. Your name and email are sent to Google Calendar to create the invitation. ILA records pseudonymous chat performance metadata, not conversation text.</p>
      <div class="booking-grid">
        <div>
          <label for="booking-date">Date (Nairobi time)</label>
          <input type="date" id="booking-date">
          <button type="button" class="btn-secondary" id="calendar-load">Check calendar</button>
          <div id="slots" aria-label="Times and availability"></div>
          <h3>Future free dates</h3><div id="future-dates"></div>
        </div>
        <form id="booking-form">
          <p id="selected-slot">Select a free future slot.</p>
          <label for="booking-name">Your name</label><input id="booking-name" required maxlength="100" autocomplete="name">
          <label for="booking-email">Email for calendar invitation</label><input id="booking-email" required type="email" maxlength="254" autocomplete="email">
          <p>Confirming creates a calendar event and requests an invitation to this email.</p>
          <button type="submit" id="reserve" class="btn-primary" disabled>Confirm booking</button>
          <button type="button" id="cancel-booking" hidden class="btn-secondary">Cancel this session</button>
        </form>
      </div>
      <p id="booking-status" role="status" aria-live="polite">Choose a date to check Google Calendar.</p>
    </section>
'''
    s=s[:idx]+booking+s[idx:]
    # Place actionable links immediately after hero/chat before booking.
    idx=s.index('    <section id="book-session"')
    s=s[:idx]+'''<div class="booking-actions"><button type="button" class="btn-primary" id="ila-book-trigger">Book a session</button> <a href="/admin" class="btn-secondary ila-admin-link">Owner operations</a></div>\n'''+s[idx:]
    f.write_text("\n".join(x.rstrip() for x in s.splitlines())+"\n")
f=app/"static/ila.js"; s=f.read_text()
if "structuredResponse(el, role, text, meta)" not in s:
    # Remove legacy bearer auth and property from disabled field list.
    s,n=re.subn(r'\s*if\s*\(auth\)\s*(\{)?\s*opts\.headers\.Authorization\s*=\s*"Bearer "\s*\+\s*\$\("owner-token"\)\.value;(?(1)\s*\})',"",s)
    if n!=1: raise SystemExit("Legacy auth JS did not match")
    s=re.sub(r',\s*"owner-token"','',s)
    s,n=re.subn(r'el\.textContent\s*=\s*\(role\s*===\s*"user"\s*\?\s*"You: "\s*:\s*"ILA: "\)\s*\+\s*text;', 'structuredResponse(el, role, text, meta);',s)
    if n!=1: raise SystemExit("Response renderer marker did not match")
    s,n=re.subn(r'opts\.headers\s*=\s*\{"Content-Type"\s*:\s*"application/json"\};','opts.headers = {"Content-Type":"application/json","X-ILA-Session":ilaSessionId()};',s,count=1)
    if n!=1: raise SystemExit("Chat session header marker not found")
    f.write_text("\n".join(x.rstrip() for x in s.splitlines())+"\n")
print("Milestone integration edits applied.")
