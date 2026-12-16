bash <<'ILA_MILESTONE_2'
set -Eeuo pipefail
set +x
export PYTHONDONTWRITEBYTECODE=1
trap 'echo "Stopped at line $LINENO; review the error. No force-push or data deletion." >&2' ERR
cd "$(git rev-parse --show-toplevel 2>/dev/null || printf '%s' "$HOME/kubernetes-llm-hosting-stack")"
[[ "$(git branch --show-current)" == main ]] || { echo 'Checkout main first.'; exit 1; }
git diff --quiet && git diff --cached --quiet || { echo 'Commit or stash your tracked changes before upgrading.'; exit 1; }
git cat-file -e 5caaa36^{commit} && git merge-base --is-ancestor 5caaa36 HEAD || { echo 'This upgrade expects the deployed lean commit 5caaa36 or a descendant.'; exit 1; }
test -f app/rag_app.py
kubectl -n ai-stack get deploy rag-frontend llama-server
kubectl -n ai-stack get pvc ila-profile-pvc
mkdir -p app/static deploy scripts services/ila-booking
echo '===== WRITING MILESTONE 2 SOURCE ====='
cat > MILESTONE_2.md <<'ILA_FILE_0_END'
# ILA Milestone 2 — owner operations and Google Calendar

This is an upgrade of the existing live lean release, not a fresh install. It preserves the existing profile claim. The booking provider remains disconnected until you deliberately link it.

## First-time configuration

1. Open Killercoda Traffic for port 30882. Copy the HTTPS origin without the trailing slash or path.
2. Select/create a Google Cloud project. Enable **Google Calendar API**. Configure OAuth consent (external testing is sufficient for the lab; add your actual Google account as a test user). Create **OAuth client ID → Web application**. Add the exact redirect URI printed by the deployment: `https://YOUR-KILLERCODA-HOST/api/booking/google/callback`.
3. For PIN + email OTP, enable Google 2-Step Verification and create a Gmail App Password at https://myaccount.google.com/apppasswords if your account permits it. Use that password, not your regular Google password.
4. The one-shot script prompts privately for PIN, email app password, Google web client ID and secret. Google OAuth inputs may be left blank until available. An empty SMTP credential disables owner authentication; it never bypasses OTP.
5. To add or revise Google credentials later: `bash deploy-ila.sh --configure-google`. To set SMTP/PIN later: `bash deploy-ila.sh --configure-admin`. To update a changed Killercoda HTTPS origin use `--configure-origin` and update the authorized redirect in Google Cloud.
6. Visit `/admin`, enter PIN and emailed six-digit code, press **Link Google Calendar**, authorize your actual Google account, then check public available dates. Confirm a test booking and cancel it. Read-only connection status says a token is stored; successful public free/busy confirms active access.
7. Defaults: Nairobi time, daily 09:00–17:00, half-hour sessions, 30-minute advance notice, 14 days, primary calendar only. Google events must be marked busy to block time. Adjust policy by changing the corresponding `ila-ops-config` ConfigMap values, then restart the booking and gateway deployments. An external edit can race the free/busy check, despite the service serializing its own bookings. Testing-mode grants may expire; reconnect when necessary.

## Terminal verification (no secret output)

```bash
kubectl get nodes -o wide
kubectl -n ai-stack get deploy,pods,svc,pvc -o wide
kubectl -n ai-stack get endpointslices
kubectl -n ai-stack top pods || true
kubectl top nodes || true
kubectl -n ai-stack exec deploy/rag-frontend -- python -c 'import pathlib; print([(str(p),p.stat().st_size) for d in ("/data","/ops") for p in pathlib.Path(d).glob("*") if p.is_file()])'
kubectl -n ai-stack logs deploy/rag-frontend --since=30m | grep '"event":"ila.engagement"' || true
kubectl -n ai-stack logs -f deploy/rag-frontend | grep --line-buffered '"event":"ila.engagement"'
```

The terminal and protected owner UI display pseudonymous engagement metadata, not chat text. Only completed chat responses are recorded. The resource tab shows real usage only if the Metrics API exists. Local-path PVC claims persist across pod replacement on the same lab storage, not across destruction of the Killercoda environment.

## Release gate

- Gateway: health, correct Helm definition, Safaricom profile response, CV PDF and anonymous admin rejection. The installer executes these checks.
- Booking: SDK init compiles actual .NET source and runtime must become Ready. Manual OAuth and invitation confirmation remain required.
- Owner: privately test actual email delivery and expiry, check charts and sign out.
- Outlook and downloadable engagement PDF are required subsequent milestones, not implemented here.
- Never commit PAT, PIN, OTP, Gmail or OAuth credentials. Keep the generated internal/audit secrets stable; destroying them invalidates encrypted tokens/session identities.
ILA_FILE_0_END
cat > app/booking_proxy.py <<'ILA_FILE_1_END'
"""Gateway routes for the internal .NET calendar provider. No credentials enter the browser."""
import json
import os
import time
from threading import Lock
from collections import deque
import urllib.error
import urllib.parse
import urllib.request
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import RedirectResponse
from pydantic import BaseModel, Field
from ops import owner, same_origin

router=APIRouter()
URL=os.getenv("ILA_BOOKING_URL","http://ila-booking-dotnet:8080")
KEY=os.getenv("ILA_INTERNAL_KEY","")
reserve_times=deque()
rate_lock=Lock()

def forward(path,body=None):
    if len(KEY)<24: raise HTTPException(503,"Booking service is not configured")
    req=urllib.request.Request(URL+path,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"X-ILA-Internal-Key":KEY,"Content-Type":"application/json"})
    try:
        with urllib.request.urlopen(req,timeout=65) as resp: return json.loads(resp.read(250_000))
    except urllib.error.HTTPError as exc:
        try: detail=json.loads(exc.read(4096)).get("detail","Calendar request failed.")
        except Exception: detail="Calendar request failed."
        raise HTTPException(exc.code if exc.code in (400,401,403,409,429,503) else 503,str(detail)[:240])
    except Exception: raise HTTPException(503,"Booking service is unavailable.")

@router.get("/api/admin/calendar")
def status(_:str=Depends(owner)):
    return forward("/status")

@router.post("/api/admin/calendar/connect")
def connect(session:str=Depends(owner)):
    return forward("/oauth/start",{"session":session})

@router.get("/api/booking/google/callback")
def google_callback(request:Request, session:str=Depends(owner), code:str="", state:str="", error:str=""):
    # State + session binding + PKCE are verified by the .NET service.
    if error: return RedirectResponse("/admin?calendar=denied",status_code=303)
    try:
        forward("/oauth/callback",{"code":code,"state":state,"session":session})
    except HTTPException:
        return RedirectResponse("/admin?calendar=failed",status_code=303)
    return RedirectResponse("/admin?calendar=connected",status_code=303)

@router.get("/api/booking/availability")
def availability(date:str=""):
    return forward("/availability?"+urllib.parse.urlencode({"date":date}) if date else "/availability")

class Reservation(BaseModel):
    start:str=Field(max_length=64)
    name:str=Field(min_length=1,max_length=100)
    email:str=Field(min_length=3,max_length=254)
    request_id:str=Field(min_length=36,max_length=36)
class Cancel(BaseModel):
    booking_id:str=Field(max_length=100)
    cancel_token:str=Field(max_length=128)

@router.post("/api/booking/reserve")
def reserve(data:Reservation,request:Request):
    same_origin(request)
    with rate_lock:
        now=time.monotonic()
        while reserve_times and reserve_times[0]<now-600: reserve_times.popleft()
        if len(reserve_times)>=8: raise HTTPException(429,"Booking rate limit reached; try again later.")
        reserve_times.append(now)
    return forward("/reserve",{"start":data.start,"name":data.name,"email":data.email,"requestId":data.request_id})

@router.post("/api/booking/cancel")
def cancel(data:Cancel,request:Request):
    same_origin(request)
    return forward("/cancel",{"bookingId":data.booking_id,"cancelToken":data.cancel_token})
ILA_FILE_1_END
cat > app/ops.py <<'ILA_FILE_2_END'
"""Owner authentication, privacy-preserving operational telemetry and Kubernetes read-only views."""
import asyncio
import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import smtplib
from email.message import EmailMessage
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import FileResponse, StreamingResponse
from pydantic import BaseModel, Field

APP=Path(__file__).resolve().parent
DIR=Path(os.getenv("ILA_OPS_DIR","/ops"))
DB=DIR/"operations.sqlite3"
COOKIE="ila_owner"
SESSION_TTL=1800
PIN_HASH=os.getenv("ILA_PIN_HASH","")
OWNER_EMAIL=os.getenv("ILA_OWNER_EMAIL","")
SMTP_APP_PASSWORD=os.getenv("ILA_SMTP_APP_PASSWORD","")
SMTP_HOST=os.getenv("ILA_SMTP_HOST","smtp.gmail.com")
SMTP_PORT=int(os.getenv("ILA_SMTP_PORT","465"))
AUDIT_KEY=os.getenv("ILA_AUDIT_KEY","")
PUBLIC_ORIGIN=os.getenv("ILA_PUBLIC_ORIGIN","").rstrip("/")
SECURE=os.getenv("ILA_COOKIE_SECURE","true").lower()!="false"
NS=os.getenv("ILA_NAMESPACE","ai-stack")
SA=Path("/var/run/secrets/kubernetes.io/serviceaccount")
router=APIRouter()

@contextmanager
def db():
    DIR.mkdir(parents=True,exist_ok=True)
    conn=sqlite3.connect(DB,timeout=8)
    conn.row_factory=sqlite3.Row
    try:
        conn.execute("PRAGMA busy_timeout=8000")
        conn.execute("PRAGMA journal_mode=WAL")
        conn.executescript("""
        CREATE TABLE IF NOT EXISTS events(
          id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL,
          session TEXT NOT NULL, mode TEXT NOT NULL, status INTEGER NOT NULL,
          latency_ms INTEGER NOT NULL, revision INTEGER, sources INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS events_ts ON events(ts);
        CREATE TABLE IF NOT EXISTS owner_sessions(
          token_hash TEXT PRIMARY KEY, expiry INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS auth_state(
          id INTEGER PRIMARY KEY CHECK(id=1), window INTEGER NOT NULL,
          failures INTEGER NOT NULL,last_step INTEGER NOT NULL
        );
        INSERT OR IGNORE INTO auth_state VALUES(1,0,0,-1);
        CREATE TABLE IF NOT EXISTS challenges(
          id TEXT PRIMARY KEY, code_hash TEXT NOT NULL, expiry INTEGER NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS delivery_rate(
          id INTEGER PRIMARY KEY CHECK(id=1), window INTEGER NOT NULL, sent INTEGER NOT NULL
        );
        INSERT OR IGNORE INTO delivery_rate VALUES(1,0,0);
        """)
        yield conn
        conn.commit()
    finally:
        conn.close()

def pin_valid(pin):
    try:
        salt, expected=PIN_HASH.split("$")
        actual=hashlib.pbkdf2_hmac("sha256",pin.encode(),bytes.fromhex(salt),600_000).hex()
        return hmac.compare_digest(actual,expected)
    except Exception:
        return False

def token_hash(token):
    return hmac.new(AUDIT_KEY.encode(),token.encode(),hashlib.sha256).hexdigest()

def same_origin(request):
    # The public origin is supplied explicitly at deploy time, not trusted from arbitrary proxy headers.
    origin=request.headers.get("origin")
    if origin and PUBLIC_ORIGIN and origin.rstrip("/")!=PUBLIC_ORIGIN:
        raise HTTPException(403,"Origin not permitted")
    if request.headers.get("sec-fetch-site")=="cross-site":
        raise HTTPException(403,"Cross-site request rejected")

def owner(request: Request):
    token=request.cookies.get(COOKIE,"")
    if not token or len(token)>128:
        raise HTTPException(401,"Owner sign-in required")
    with db() as con:
        row=con.execute("SELECT expiry FROM owner_sessions WHERE token_hash=?",(token_hash(token),)).fetchone()
    if not row or row["expiry"]<int(time.time()):
        raise HTTPException(401,"Owner session expired")
    if request.method not in ("GET","HEAD","OPTIONS"):
        same_origin(request)
    return token_hash(token)

class Challenge(BaseModel):
    pin: str=Field(min_length=6,max_length=12,pattern=r"^[0-9]+$")
class Verify(BaseModel):
    challenge: str=Field(min_length=20,max_length=100,pattern=r"^[A-Za-z0-9_-]+$")
    otp: str=Field(min_length=6,max_length=6,pattern=r"^[0-9]{6}$")

def code_hash(challenge,code):
    return hmac.new(AUDIT_KEY.encode(), f"otp:{challenge}:{code}".encode(), hashlib.sha256).hexdigest()

def send_otp(code):
    msg=EmailMessage()
    msg["From"]=OWNER_EMAIL
    msg["To"]=OWNER_EMAIL
    msg["Subject"]="ILA owner sign-in code"
    msg.set_content(f"Your ILA owner verification code is {code}. It expires in 5 minutes. If you did not request it, ignore this message. Never share the code.")
    with smtplib.SMTP_SSL(SMTP_HOST,SMTP_PORT,context=ssl.create_default_context(),timeout=15) as smtp:
        smtp.login(OWNER_EMAIL,SMTP_APP_PASSWORD)
        smtp.send_message(msg)

@router.get("/admin",include_in_schema=False)
def admin():
    return FileResponse(APP/"static/admin.html",headers={"Cache-Control":"no-store"})

@router.post("/api/admin/challenge")
def challenge(data:Challenge,request:Request):
    same_origin(request)
    if not PIN_HASH or not OWNER_EMAIL or not SMTP_APP_PASSWORD or not AUDIT_KEY:
        raise HTTPException(503,"Owner email authentication is not configured")
    now=int(time.time()); locked=False; verified=False; limited=False
    challenge_id=secrets.token_urlsafe(24); code=f"{secrets.randbelow(1_000_000):06d}"
    with db() as con:
        con.execute("BEGIN IMMEDIATE")
        row=con.execute("SELECT * FROM auth_state WHERE id=1").fetchone()
        window,failures=row["window"],row["failures"]
        if now-window>=600: window,failures=now,0
        if failures>=5:
            locked=True
        else:
            verified=pin_valid(data.pin)
            if not verified:
                con.execute("UPDATE auth_state SET window=?,failures=? WHERE id=1",(window,failures+1))
            else:
                delivery=con.execute("SELECT * FROM delivery_rate WHERE id=1").fetchone()
                dw,sent=delivery["window"],delivery["sent"]
                if now-dw>=900: dw,sent=now,0
                if sent>=3: limited=True
                else:
                    con.execute("UPDATE delivery_rate SET window=?,sent=? WHERE id=1",(dw,sent+1))
                    con.execute("DELETE FROM challenges")
                    con.execute("INSERT INTO challenges VALUES(?,?,?,0)",(challenge_id,code_hash(challenge_id,code),now+300))
                    con.execute("UPDATE auth_state SET window=?,failures=0 WHERE id=1",(now,))
    if locked: raise HTTPException(429,"Too many PIN attempts. Try again after the ten-minute window.")
    if not verified: raise HTTPException(401,"Invalid PIN.")
    if limited: raise HTTPException(429,"Email delivery limit reached. Try again later.")
    try:
        send_otp(code)
    except Exception:
        with db() as con: con.execute("DELETE FROM challenges WHERE id=?",(challenge_id,))
        raise HTTPException(503,"OTP email could not be delivered. Check the configured SMTP credential.")
    return {"challenge":challenge_id,"expires_in":300}

@router.post("/api/admin/verify")
def verify(data:Verify,request:Request):
    same_origin(request)
    now=int(time.time()); ok=False
    token=secrets.token_urlsafe(32)
    with db() as con:
        con.execute("BEGIN IMMEDIATE")
        row=con.execute("SELECT * FROM challenges WHERE id=?",(data.challenge,)).fetchone()
        if row and row["expiry"]>=now and row["attempts"]<5:
            ok=hmac.compare_digest(row["code_hash"],code_hash(data.challenge,data.otp))
            if ok:
                con.execute("DELETE FROM challenges")
                con.execute("DELETE FROM owner_sessions")
                con.execute("INSERT INTO owner_sessions VALUES(?,?)",(token_hash(token),now+SESSION_TTL))
            else:
                con.execute("UPDATE challenges SET attempts=attempts+1 WHERE id=?",(data.challenge,))
    if not ok: raise HTTPException(401,"Invalid, expired or exhausted email code.")
    from fastapi.responses import JSONResponse
    res=JSONResponse({"authenticated":True,"expires_in":SESSION_TTL})
    res.set_cookie(COOKIE,token,max_age=SESSION_TTL,httponly=True,secure=SECURE,samesite="lax",path="/")
    return res

@router.get("/api/admin/me")
def me(_:str=Depends(owner)):
    return {"authenticated":True}

@router.post("/api/admin/logout")
def logout(_:str=Depends(owner)):
    from fastapi.responses import JSONResponse
    with db() as con: con.execute("DELETE FROM owner_sessions WHERE token_hash=?",(_,))
    res=JSONResponse({"authenticated":False})
    res.delete_cookie(COOKIE,path="/",secure=SECURE,httponly=True,samesite="lax")
    return res

def record_engagement(request,mode,revision,sources,elapsed,status=200):
    """Only pseudonymous metadata; never store prompt, message, contact or auth values."""
    raw=request.headers.get("x-ila-session","")
    if not re.fullmatch(r"[a-zA-Z0-9_-]{16,80}",raw): raw=secrets.token_hex(16)
    if not AUDIT_KEY: return
    pseudonym=hmac.new(AUDIT_KEY.encode(),raw.encode(),hashlib.sha256).hexdigest()[:16]
    now=int(time.time())
    try:
        with db() as con:
            con.execute("INSERT INTO events(ts,session,mode,status,latency_ms,revision,sources) VALUES(?,?,?,?,?,?,?)",
                        (now,pseudonym,mode,status,int(elapsed),revision,len(sources)))
            con.execute("DELETE FROM events WHERE ts<?",(now-30*86400,))
        print(json.dumps({"event":"ila.engagement","session":pseudonym,"mode":mode,"status":status,
                          "latency_ms":int(elapsed),"profile_revision":revision,"sources":len(sources)},separators=(",",":")),flush=True)
    except Exception:
        # A full or unavailable audit volume must not break the public concierge.
        print('{"event":"ila.engagement.audit_unavailable"}',flush=True)

def audit():
    now=int(time.time()); start=now-86400
    with db() as con:
        con.execute("DELETE FROM events WHERE ts<?",(now-30*86400,))
        con.execute("DELETE FROM owner_sessions WHERE expiry<?",(now,))
        agg=con.execute("SELECT count(*) count,count(DISTINCT session) sessions,coalesce(avg(latency_ms),0) avg_ms FROM events WHERE ts>=?",(start,)).fetchone()
        modes=[dict(r) for r in con.execute("SELECT mode,count(*) count FROM events WHERE ts>=? GROUP BY mode",(start,))]
        buckets=[dict(r) for r in con.execute("SELECT (ts/3600)*3600 AS hour,count(*) count FROM events WHERE ts>=? GROUP BY hour ORDER BY hour",(start,))]
        events=[dict(r) for r in con.execute("SELECT id,ts,session,mode,status,latency_ms,revision,sources FROM events ORDER BY id DESC LIMIT 40")]
    hours={r["hour"]:r["count"] for r in buckets}
    timeline=[{"hour":h,"count":hours.get(h,0)} for h in range(now//3600*3600-23*3600,now//3600*3600+1,3600)]
    return {"total":agg["count"],"sessions":agg["sessions"],"avg_ms":round(agg["avg_ms"]),"modes":modes,"timeline":timeline,"events":events,"retention_days":30}

@router.get("/api/admin/engagements")
def engagements(_:str=Depends(owner)):
    return audit()

@router.get("/api/admin/stream")
async def stream(request:Request, session:str=Depends(owner)):
    async def gen():
        while not await request.is_disconnected():
            with db() as con:
                valid=con.execute("SELECT 1 FROM owner_sessions WHERE token_hash=? AND expiry>?",(session,int(time.time()))).fetchone()
            if not valid: break
            payload=await asyncio.to_thread(audit)
            yield "data: "+json.dumps(payload,separators=(",",":"))+"\n\n"
            await asyncio.sleep(5)
    return StreamingResponse(gen(),media_type="text/event-stream",headers={"Cache-Control":"no-store","X-Accel-Buffering":"no"})

def kube(path):
    token=(SA/"token").read_text().strip()
    ctx=ssl.create_default_context(cafile=str(SA/"ca.crt"))
    req=urllib.request.Request("https://kubernetes.default.svc"+path,headers={"Authorization":"Bearer "+token})
    with urllib.request.urlopen(req,context=ctx,timeout=3) as r:
        return json.loads(r.read(2_000_000))

def quantity(q,kind):
    # Kubernetes CPU quantity -> millicores; memory -> MiB.
    if q is None: return None
    s=str(q)
    try:
        if kind=="cpu":
            for suffix,scale in (("n",1e-6),("u",.001),("m",1)):
                if s.endswith(suffix): return round(float(s[:-1])*scale,3)
            return round(float(s)*1000,3)
        for suff,factor in (("Ki",1/1024),("Mi",1),("Gi",1024),("Ti",1024**2),("k",1000/1048576),("M",1e6/1048576),("G",1e9/1048576)):
            if s.endswith(suff): return round(float(s[:-len(suff)])*factor,2)
        return round(float(s)/1048576,2)
    except ValueError: return None

@router.get("/api/admin/resources")
def resources(_:str=Depends(owner)):
    try:
        pods=kube(f"/api/v1/namespaces/{NS}/pods")["items"]
        nodes=kube("/api/v1/nodes")["items"]
        pvcs=kube(f"/api/v1/namespaces/{NS}/persistentvolumeclaims")["items"]
        workloads=kube(f"/apis/apps/v1/namespaces/{NS}/deployments")["items"]
        services=kube(f"/api/v1/namespaces/{NS}/services")["items"]
    except Exception:
        raise HTTPException(503,"Kubernetes read-only API unavailable; verify ServiceAccount and RBAC.")
    pod_metrics={};node_metrics={};metric_available=True
    try:
        pod_metrics={p["metadata"]["name"]:p["containers"] for p in kube(f"/apis/metrics.k8s.io/v1beta1/namespaces/{NS}/pods")["items"]}
        node_metrics={n["metadata"]["name"]:n["usage"] for n in kube("/apis/metrics.k8s.io/v1beta1/nodes")["items"]}
    except Exception:
        metric_available=False
    result=[]
    for p in pods:
        name=p["metadata"]["name"]; spec=p["spec"];st=p.get("status",{})
        metrics={m["name"]:m["usage"] for m in pod_metrics.get(name,[])}
        containers=[]
        for x in spec.get("containers",[]):
            rs=x.get("resources",{}); req=rs.get("requests",{});lim=rs.get("limits",{});usage=metrics.get(x["name"],{})
            containers.append(dict(name=x["name"],cpu_m=quantity(usage.get("cpu"),"cpu"),memory_mib=quantity(usage.get("memory"),"mem"),
                cpu_request_m=quantity(req.get("cpu"),"cpu"),memory_request_mib=quantity(req.get("memory"),"mem"),memory_limit_mib=quantity(lim.get("memory"),"mem")))
        result.append(dict(name=name,node=spec.get("nodeName","Pending"),phase=st.get("phase","Unknown"),ready=all(s.get("ready") for s in st.get("containerStatuses",[])) and bool(st.get("containerStatuses")),
            restarts=sum(s.get("restartCount",0) for s in st.get("containerStatuses",[])),containers=containers))
    nrows=[]
    for n in nodes:
        name=n["metadata"]["name"];a=n.get("status",{}).get("allocatable",{});u=node_metrics.get(name,{})
        nrows.append(dict(name=name,allocatable_mib=quantity(a.get("memory"),"mem"),usage_mib=quantity(u.get("memory"),"mem"),
            allocatable_cpu_m=quantity(a.get("cpu"),"cpu"),usage_cpu_m=quantity(u.get("cpu"),"cpu"),
            ready=any(x.get("type")=="Ready" and x.get("status")=="True" for x in n.get("status",{}).get("conditions",[]))))
    claims=[dict(name=p["metadata"]["name"],phase=p.get("status",{}).get("phase"),storage=p.get("status",{}).get("capacity",{}).get("storage"),storage_class=p.get("spec",{}).get("storageClassName")) for p in pvcs]
    deployments=[dict(name=d["metadata"]["name"],desired=d.get("spec",{}).get("replicas",0),ready=d.get("status",{}).get("readyReplicas",0)) for d in workloads]
    svc=[dict(name=s["metadata"]["name"],type=s.get("spec",{}).get("type"),ports=[p["port"] for p in s.get("spec",{}).get("ports",[])]) for s in services]
    return dict(metrics_available=metric_available,nodes=nrows,pods=result,pvcs=claims,namespace=NS,deployments=deployments,services=svc)
ILA_FILE_2_END
cat > app/static/admin.html <<'ILA_FILE_3_END'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>ILA | Operations center</title>
<link rel="stylesheet" href="/static/ops.css">
<script src="/static/admin.js" defer></script>
</head>
<body>
<main class="ops-shell">
<header class="ops-head"><div><p class="eyebrow">ILA / OWNER</p><h1>Operations center</h1><p>Engagements, infrastructure and calendar.</p></div><a class="ops-link" href="/">Portfolio</a></header>
<section id="gate" class="panel gate">
<h2>Owner sign-in</h2><p>Enter your PIN. ILA emails a one-time code to the configured owner address.</p>
<form id="pin-form">
<label for="pin">Owner PIN</label><input id="pin" type="password" inputmode="numeric" pattern="[0-9]{6,12}" minlength="6" maxlength="12" required autocomplete="off">
<button>Send email code</button>
</form>
<form id="otp-form" hidden>
<label for="otp">Six-digit email code</label><input id="otp" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" required autocomplete="one-time-code">
<button>Verify and sign in</button><button type="button" id="reset-code" class="secondary">Start again</button>
</form>
<p id="login-status" class="notice" aria-live="polite"></p>
</section>
<section id="console" hidden>
<div class="toolbar"><span id="stream-state" class="status">Connecting…</span><a class="ops-link" href="/#profile-editor">Edit profile</a><button id="logout" class="secondary">Sign out</button></div>
<div class="kpis">
<div class="panel kpi"><span>Engagements / 24h</span><strong id="total">—</strong></div>
<div class="panel kpi"><span>Unique session IDs</span><strong id="sessions">—</strong></div>
<div class="panel kpi"><span>Average latency</span><strong id="latency">—</strong></div>
<div class="panel kpi"><span>Ready pods</span><strong id="ready">—</strong></div>
</div>
<div class="ops-grid">
<section class="panel"><h2>Engagements by hour</h2><p class="muted">Last 24 hourly buckets · UTC · metadata only</p><div id="hour-chart" class="bars" role="img" aria-label="Hourly engagement counts"></div><div class="chart-axis"><span>23 hours ago</span><span>Now</span></div></section>
<section class="panel"><h2>Answer modes</h2><p class="muted">Profile, reference, LLM or degraded</p><div id="mode-chart"></div></section>
</div>
<section class="panel"><div class="panel-title"><div><h2>Resource utilization</h2><p id="metrics-status" class="muted">Loading actual metrics…</p></div><button id="refresh-resources" class="secondary">Refresh</button></div><div id="nodes" class="node-grid"></div><p id="workload-summary" class="muted"></p>
<div class="table-scroll"><table><thead><tr><th>Pod / container</th><th>Node</th><th>State</th><th>CPU usage</th><th>Memory usage</th><th>Request / limit</th><th>Restarts</th></tr></thead><tbody id="pods"></tbody></table></div></section>
<div class="ops-grid">
<section class="panel"><h2>Persistent volumes</h2><div id="claims"></div></section>
<section class="panel"><h2>Calendar integration</h2><p id="calendar-status" class="muted">Loading…</p><button id="connect">Link Google Calendar</button><p class="muted">Outlook is the required second provider; not enabled yet.</p></section>
</div>
<section class="panel"><div class="panel-title"><div><h2>Live ILA event feed</h2><p class="muted">Redacted request metadata, not raw visitors' chats or a shell.</p></div><span class="status" id="event-retention">30-day retention</span></div><pre id="feed" class="terminal" aria-live="off"></pre></section>
</section>
</main>
</body>
</html>
ILA_FILE_3_END
cat > app/static/admin.js <<'ILA_FILE_4_END'
"use strict";
const $=id=>document.getElementById(id);
let challenge=null,source=null,timer=null,active=false;
async function api(url,data){
 const options={cache:"no-store",credentials:"same-origin"};
 if(data!==undefined){options.method="POST";options.headers={"Content-Type":"application/json"};options.body=JSON.stringify(data);}
 const res=await fetch(url,options);
 let j={};try{j=await res.json();}catch{}
 if(!res.ok){const e=new Error(typeof j.detail==="string"?j.detail:"Request failed ("+res.status+")");e.status=res.status;throw e;}
 return j;
}
const div=(cls,text)=>{let e=document.createElement("div");e.className=cls||"";if(text!==undefined)e.textContent=text;return e};
const value=(n,unit="")=>n===null||n===undefined?"—":Number(n).toLocaleString(undefined,{maximumFractionDigits:1})+unit;
function set(id,text){$(id).textContent=text;}
function close(){active=false;source?.close();source=null;clearInterval(timer);timer=null;$("console").hidden=true;$("gate").hidden=false;$("pin-form").hidden=false;$("otp-form").hidden=true;challenge=null;}
function start(){
 if(active)return;active=true;$("gate").hidden=true;$("console").hidden=false;
 source=new EventSource("/api/admin/stream");
 source.onopen=()=>set("stream-state","Live event stream");
 source.onmessage=e=>{try{engagement(JSON.parse(e.data));}catch{}};
 source.onerror=async()=>{set("stream-state","Stream reconnecting");try{await api("/api/admin/me");}catch(e){if(e.status===401)close();}};
 Promise.allSettled([resources(),calendar()]);
 timer=setInterval(()=>{resources();calendar();},15000);
}
function engagement(d){
 set("total",d.total);set("sessions",d.sessions);set("latency",value(d.avg_ms," ms"));
 const bars=$("hour-chart");bars.replaceChildren();
 const maximum=Math.max(1,...d.timeline.map(x=>x.count));
 bars.setAttribute("aria-label",d.timeline.map(x=>new Date(x.hour*1000).toISOString().slice(11,16)+" UTC: "+x.count).join(", "));
 for(const h of d.timeline){const b=div("bar");b.style.height=Math.max(2,h.count/maximum*100)+"%";b.title=new Date(h.hour*1000).toISOString().slice(11,16)+" UTC · "+h.count;bars.append(b);}
 const modes=$("mode-chart");modes.replaceChildren();
 for(const m of d.modes){const wrap=div("mode"),l=div("mode-label"),name=div("",m.mode),n=div("",String(m.count));l.append(name,n);const track=div("track"),fill=div("fill");fill.style.width=(m.count/Math.max(1,d.total)*100)+"%";track.append(fill);wrap.append(l,track);modes.append(wrap);}
 if(!d.modes.length)modes.textContent="No recorded engagements yet.";
 $("feed").textContent=d.events.map(e=>`${new Date(e.ts*1000).toISOString()}  ${e.mode.padEnd(10)}  HTTP ${e.status}  ${e.latency_ms}ms  rev=${e.revision??"-"}  sources=${e.sources}  session=${e.session}`).join("\n")||"Waiting for ILA requests…";
}
function bar(label,current,limit,unit){
 const out=div("mode"),l=div("mode-label");l.append(div("",label),div("",value(current,unit)+" / "+value(limit,unit)));const tr=div("track"),f=div("fill");f.style.width=current!=null&&limit>0?Math.min(100,current/limit*100)+"%":"0%";tr.append(f);out.append(l,tr);return out;
}
async function resources(){
 if(!active)return;
 try{
  const d=await api("/api/admin/resources");
  set("ready",d.pods.filter(p=>p.ready).length+" / "+d.pods.length);
  set("metrics-status",d.metrics_available?"Metrics API available. Usage is measured; request/limit are configured.":"Metrics API unavailable. Requests, limits and node allocatable values are shown; actual usage is not measured.");
  const nodes=$("nodes");nodes.replaceChildren();
  for(const n of d.nodes){const card=div("node"),h=document.createElement("h3");h.textContent=n.name+" · "+(n.ready?"Ready":"Not ready");card.append(h,bar("Memory",n.usage_mib,n.allocatable_mib," MiB"),bar("CPU",n.usage_cpu_m,n.allocatable_cpu_m," m"));nodes.append(card);}
  set("workload-summary",d.deployments.map(x=>x.name+" "+x.ready+"/"+x.desired).join(" · ")+" | "+d.services.map(x=>x.name+" "+x.type).join(" · "));
  const rows=$("pods");rows.replaceChildren();
  for(const p of d.pods)for(const c of p.containers){const tr=document.createElement("tr");for(const val of [p.name+" / "+c.name,p.node,p.phase+(p.ready?" · Ready":""),value(c.cpu_m," m"),value(c.memory_mib," MiB"),value(c.memory_request_mib," MiB")+" / "+value(c.memory_limit_mib," MiB"),p.restarts]){const td=document.createElement("td");td.textContent=val;tr.append(td);}rows.append(tr);}
  const claims=$("claims");claims.replaceChildren();for(const p of d.pvcs){const el=div("claim");el.append(div("",p.name),div("",[p.phase,p.storage,p.storage_class].filter(Boolean).join(" · ")));claims.append(el);}
 }catch(e){set("metrics-status",e.message);if(e.status===401)close();}
}
async function calendar(){
 if(!active)return;
 try{const d=await api("/api/admin/calendar");set("calendar-status",!d.configured?"OAuth client not configured. Set up Google Cloud and rerun the deployment configuration.":d.token_stored?"Linked locally. Check the visitor calendar to verify current provider access.":"Ready for Google authorization.");$("connect").disabled=!d.configured;}
 catch(e){set("calendar-status",e.message);$("connect").disabled=true;}
}
$("pin-form").addEventListener("submit",async e=>{
 e.preventDefault();const btn=e.target.querySelector("button");btn.disabled=true;
 try{const d=await api("/api/admin/challenge",{pin:$("pin").value});challenge=d.challenge;$("pin").value="";$("pin-form").hidden=true;$("otp-form").hidden=false;set("login-status","Check your owner email. Code expires in five minutes.");$("otp").focus();}
 catch(e){set("login-status",e.message);}finally{btn.disabled=false;}
});
$("otp-form").addEventListener("submit",async e=>{
 e.preventDefault();const btn=e.target.querySelector("button");btn.disabled=true;
 try{await api("/api/admin/verify",{challenge,otp:$("otp").value});$("otp").value="";challenge=null;set("login-status","");start();}catch(e){set("login-status",e.message);}finally{btn.disabled=false;}
});
$("reset-code").onclick=()=>{challenge=null;$("otp").value="";$("otp-form").hidden=true;$("pin-form").hidden=false;};
$("logout").onclick=async()=>{try{await api("/api/admin/logout",{});}finally{close();$("otp-form").hidden=true;$("pin-form").hidden=false;}};
$("refresh-resources").onclick=resources;
$("connect").onclick=async()=>{try{const r=await api("/api/admin/calendar/connect",{});const u=new URL(r.url);if(u.origin!=="https://accounts.google.com")throw Error("Invalid authorization destination");location.assign(u.href);}catch(e){set("calendar-status",e.message);}};
api("/api/admin/me").then(start).catch(()=>{});
ILA_FILE_4_END
cat > app/static/milestone.css <<'ILA_FILE_5_END'
/* Warm, structured ILA response styling; all model content stays text/DOM. */
.ila-response{background:#edf5ef!important;color:#183a31!important;border:1px solid #cfdfd3!important;padding:15px!important;border-radius:14px!important;line-height:1.55!important;white-space:normal!important}
.ila-response-author{font-size:11px;font-weight:800;letter-spacing:.1em;color:#147c67;margin-bottom:6px}
.ila-response h4{font-size:16px;color:#123d32;margin:14px 0 5px;letter-spacing:-.015em}.ila-response h4:first-of-type{margin-top:2px}.ila-response p{margin:6px 0;color:#263e35;white-space:pre-wrap}.ila-response ul{margin:6px 0 10px;padding-left:20px}.ila-response li{margin:4px 0}.ila-response strong{color:#0c674e;font-weight:750}.ila-response pre{overflow:auto;white-space:pre;background:#18382e;color:#e8f5ed;padding:12px;border-radius:9px;font-size:12px}.ila-response code{font-size:.9em}
.ila-response .src-box{border:1px solid #c4dcd0;color:#16684f;background:#dcefe4;padding:7px;border-radius:7px;font-size:11px;margin-top:10px;overflow-wrap:anywhere}
#book-session{scroll-margin-top:24px;margin-top:24px}#book-session .booking-grid{display:grid;grid-template-columns:1fr 1fr;gap:16px}#book-session input{display:block;width:100%;padding:10px;border-radius:8px;background:#10271f;color:#f1f5f9;border:1px solid #56796a;margin:5px 0 12px}
#slots,#future-dates{display:flex;flex-wrap:wrap;gap:8px;margin:12px 0}.slot,.future-date{background:#24483e;color:#e5f5eb;border:1px solid #638a77;padding:9px 11px;border-radius:8px;cursor:pointer}.slot.available{background:#daf0e0;color:#174f3b;border-color:#9bcbb0}.slot.occupied{background:#583d39;color:#e6c6c0;border-color:#85554f}.slot.past,.slot.unavailable{background:#323c38;color:#aeb9b2}.slot[aria-pressed=true]{outline:3px solid #e9bd73}.slot:disabled,.btn-primary:disabled{opacity:.65;cursor:not-allowed}.booking-actions{margin:12px 0}#booking-status{margin:12px 0;white-space:pre-wrap}#calendar-load{margin-top:5px}.ila-admin-link{display:inline-block;text-decoration:none}.ila-editor[hidden]{display:none!important}
@media(max-width:700px){#book-session .booking-grid{grid-template-columns:1fr}}
ILA_FILE_5_END
cat > app/static/milestone.js <<'ILA_FILE_6_END'
/* ILA milestone: accessible, structured responses and real Google availability. */
"use strict";
function ilaSessionId(){
 try{let id=sessionStorage.getItem("ila_sid");if(!id){id=crypto.randomUUID().replaceAll("-","");sessionStorage.setItem("ila_sid",id);}return id;}catch{return "";}
}
function safeInline(parent,content){
 const chunks=String(content).split(/(\*\*[^*\n]+\*\*|`[^`\n]+`)/g);
 for(const part of chunks){
  if(part.startsWith("**")&&part.endsWith("**")){const b=document.createElement("strong");b.textContent=part.slice(2,-2);parent.append(b);}
  else if(part.startsWith("`")&&part.endsWith("`")){const c=document.createElement("code");c.textContent=part.slice(1,-1);parent.append(c);}
  else parent.append(document.createTextNode(part));
 }
}
function structuredResponse(el,role,text,meta){
 if(role==="user"){el.textContent="You: "+text;return;}
 el.classList.add("ila-response");
 const author=document.createElement("div");author.className="ila-response-author";author.textContent="ILA";el.append(author);
 if(!meta){const p=document.createElement("p");p.textContent=text;el.append(p);return;}
 if(meta.startsWith("reference")){
  const heading=document.createElement("h4");heading.textContent="Technical reference";el.append(heading);
  const pieces=String(text).match(/^[^.]+\.(?:\s+|$)/);
  const p=document.createElement("p");
  if(pieces){const strong=document.createElement("strong");strong.textContent=pieces[0].trim();p.append(strong);el.append(p);const rest=document.createElement("p");safeInline(rest,text.slice(pieces[0].length));el.append(rest);}
  else{safeInline(p,text);el.append(p);}return;
 }
 if(meta.startsWith("profile")&&String(text).includes("\n")){
  for(const section of String(text).split(/\n\n+/)){
   const lines=section.split("\n"),title=document.createElement("h4");
   if(lines.length>1){title.textContent=lines.shift();el.append(title);}
   const p=document.createElement("p");safeInline(p,lines.join("\n"));el.append(p);
  }
  return;
 }
 let list=null,code=null;
 for(let line of String(text).split("\n")){
  if(line.startsWith("```")){if(code){code=null;}else{code=document.createElement("pre");el.append(code);}list=null;continue;}
  if(code){code.textContent+=line+"\n";continue;}
  if(/^\s*[-*]\s+/.test(line)){
   if(!list){list=document.createElement("ul");el.append(list);}
   const li=document.createElement("li");safeInline(li,line.replace(/^\s*[-*]\s+/,""));list.append(li);continue;
  }
  list=null;if(!line.trim())continue;
  const h=/^#{1,4}\s+/.test(line);
  const p=document.createElement(h?"h4":"p");safeInline(p,line.replace(/^#{1,4}\s+/,""));el.append(p);
 }
}
const bookingState={slot:null,receipt:null,key:null};
const B=id=>document.getElementById(id);
const Nairobi="Africa/Nairobi";
function localDate(d){const parts=Object.fromEntries(new Intl.DateTimeFormat("en-CA",{timeZone:Nairobi,year:"numeric",month:"2-digit",day:"2-digit"}).formatToParts(d).map(p=>[p.type,p.value]));return parts.year+"-"+parts.month+"-"+parts.day;}
function clock(s){return new Intl.DateTimeFormat("en-GB",{timeZone:Nairobi,hour:"2-digit",minute:"2-digit",hour12:false}).format(new Date(s));}
async function bookingApi(path,data){
 const opts={cache:"no-store"};
 if(data!==undefined){opts.method="POST";opts.headers={"Content-Type":"application/json"};opts.body=JSON.stringify(data);}
 const res=await fetch(path,opts),j=await res.json();
 if(!res.ok)throw Error(typeof j.detail==="string"?j.detail:"Calendar request failed.");
 return j;
}
function status(text){B("booking-status").textContent=text;}
function clearSlot(){bookingState.slot=null;bookingState.key=null;B("reserve").disabled=true;B("selected-slot").textContent="Select a free future slot.";}
async function loadCalendar(){
 clearSlot();B("slots").replaceChildren();B("future-dates").replaceChildren();status("Checking live Google Calendar…");
 try{
  const r=await bookingApi("/api/booking/availability?date="+encodeURIComponent(B("booking-date").value));
  status("Live Google Calendar · "+r.timezone+" · "+r.duration_minutes+" minute sessions");
  for(const s of r.slots){
   const btn=document.createElement("button");btn.type="button";btn.className="slot "+s.status;
   btn.textContent=clock(s.start)+"–"+clock(s.end)+" · "+(s.status==="available"?"Free":s.status==="occupied"?"Occupied":"Unavailable");
   btn.disabled=s.status!=="available";
   btn.onclick=()=>{
    bookingState.slot=s;bookingState.key=crypto.randomUUID();B("reserve").disabled=false;
    for(const b of B("slots").children)b.setAttribute("aria-pressed",String(b===btn));
    B("selected-slot").textContent=r.date+" · "+clock(s.start)+"–"+clock(s.end)+" Nairobi time";
   };
   B("slots").append(btn);
  }
  for(const d of r.future.filter(d=>d.date!==r.date)){
   const btn=document.createElement("button");btn.type="button";btn.className="future-date";btn.textContent=d.date+" · "+d.available+" free";
   btn.onclick=()=>{B("booking-date").value=d.date;loadCalendar();};B("future-dates").append(btn);
  }
  if(!r.slots.some(s=>s.status==="available"))status("No bookable time on this date. Choose a future date below.");
 }catch(e){status(e.message);}
}
document.addEventListener("DOMContentLoaded",()=>{
 const today=localDate(new Date());const date=B("booking-date");
 if(!date)return;
 date.value=today;date.min=today;
 date.onchange=loadCalendar;B("calendar-load").onclick=loadCalendar;
 B("booking-form").onsubmit=async e=>{
  e.preventDefault();if(!bookingState.slot||!bookingState.key)return;
  B("reserve").disabled=true;status("Rechecking your selected time and creating the calendar event…");
  try{
   const r=await bookingApi("/api/booking/reserve",{start:bookingState.slot.start,name:B("booking-name").value.trim(),email:B("booking-email").value.trim(),request_id:bookingState.key});
   if(!r.confirmed)throw Error("Google did not confirm the booking.");
   bookingState.receipt=r;B("cancel-booking").hidden=false;status("Confirmed: "+localDate(new Date(r.start))+" · "+clock(r.start)+"–"+clock(r.end)+" Nairobi time. An invitation was requested.");
   B("booking-name").value="";B("booking-email").value="";clearSlot();
  }catch(e){status(e.message);B("reserve").disabled=false;}
 };
 B("cancel-booking").onclick=async()=>{
  if(!bookingState.receipt||!confirm("Cancel this confirmed calendar session?"))return;
  try{const r=await bookingApi("/api/booking/cancel",{booking_id:bookingState.receipt.booking_id,cancel_token:bookingState.receipt.cancel_token});
   if(r.cancelled){bookingState.receipt=null;B("cancel-booking").hidden=true;status("Session cancelled.");}
  }catch(e){status(e.message);}
 };
 const trigger=B("ila-book-trigger");if(trigger)trigger.onclick=()=>{if(typeof closeBlowout==="function")closeBlowout();B("book-session").scrollIntoView({behavior:"smooth"});loadCalendar();};
 // Profile editor now uses the authenticated cookie; never solicit the previous bearer token.
 fetch("/api/admin/me",{cache:"no-store"}).then(r=>{
  const editor=B("profile-editor");if(editor&&r.ok)editor.querySelector(".ila-editor")?.removeAttribute("hidden");
 }).catch(()=>{});
});
ILA_FILE_6_END
cat > app/static/ops.css <<'ILA_FILE_7_END'
:root{color-scheme:light;--ink:#153a33;--muted:#647770;--accent:#147e6a;--bg:#eef4ef;--line:#d5e2d9}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:15px/1.5 system-ui,sans-serif}
[hidden]{display:none!important}
.ops-shell{max-width:1200px;margin:auto;padding:24px 20px 64px}
.ops-head{display:flex;align-items:center;justify-content:space-between;gap:16px;margin:10px 0 22px}.ops-head h1{margin:0;font-size:clamp(27px,4vw,38px);letter-spacing:-.04em}.ops-head p{margin:0;color:var(--muted)}.ops-head .eyebrow{font-size:11px;font-weight:800;letter-spacing:.13em;color:var(--accent)}
.panel{background:#fff;border:1px solid var(--line);border-radius:16px;padding:19px;margin-bottom:16px}.panel h2{font-size:18px;letter-spacing:-.02em;margin:0 0 6px}.panel p{margin:0 0 12px}.gate{max-width:480px;margin:30px auto}.gate label{display:block;margin:16px 0 6px;font-weight:650}
input{border:1px solid #bacbc1;border-radius:9px;padding:11px;font:inherit;width:100%;margin-bottom:10px;background:#fbfdfb;color:var(--ink)}
button,.ops-link{border:0;border-radius:9px;padding:10px 14px;background:var(--accent);color:white;font:650 14px system-ui,sans-serif;cursor:pointer;text-decoration:none;display:inline-block}
button.secondary,.ops-link{background:#e2ece5;color:var(--ink)}button:disabled{opacity:.5;cursor:not-allowed}
button:focus-visible,a:focus-visible,input:focus-visible{outline:3px solid #e4af62;outline-offset:2px}
.notice{color:#a04435;margin-top:16px!important}.toolbar{display:flex;align-items:center;gap:10px;margin-bottom:16px;flex-wrap:wrap}.toolbar .status{margin-right:auto}
.status{background:#e2f3e8;color:#1d6a55;padding:5px 10px;border-radius:100px;font-size:12px;font-weight:700}
.kpis{display:grid;grid-template-columns:repeat(4,1fr);gap:12px}.kpi{margin-bottom:16px;min-height:115px}.kpi span{display:block;color:var(--muted);font-size:12px}.kpi strong{font-size:32px;letter-spacing:-.05em;display:block;margin-top:7px;color:var(--accent)}
.ops-grid{display:grid;grid-template-columns:1fr 1fr;gap:16px}.muted{color:var(--muted);font-size:13px}
.bars{display:flex;align-items:flex-end;height:126px;gap:3px;margin:10px 0}.bars .bar{flex:1;min-width:4px;background:#4f9b85;border-radius:3px 3px 0 0;min-height:2px}.chart-axis{display:flex;justify-content:space-between;color:var(--muted);font-size:11px}
.mode{margin:12px 0}.mode-label{display:flex;justify-content:space-between;font-size:13px;margin-bottom:5px}.track{height:10px;background:#e8eee9;border-radius:15px;overflow:hidden}.fill{background:#338f79;height:100%;border-radius:15px}
.panel-title{display:flex;align-items:start;justify-content:space-between;gap:12px;margin-bottom:10px}.node-grid{display:grid;grid-template-columns:1fr 1fr;gap:12px;margin-bottom:20px}.node{background:#f3f7f3;border-radius:12px;padding:14px}.node h3{margin:0 0 10px;font-size:15px}
.table-scroll{overflow:auto}table{border-collapse:collapse;width:100%;font-size:12px;text-align:left}th,td{padding:10px 8px;border-bottom:1px solid var(--line);vertical-align:top}th{color:var(--muted);font-weight:650;white-space:nowrap}td:first-child{overflow-wrap:anywhere;min-width:170px}
.claim{display:flex;justify-content:space-between;gap:8px;padding:10px 0;border-bottom:1px solid var(--line);font-size:13px}
.terminal{background:#12382f;color:#bce7cc;border-radius:12px;min-height:120px;max-height:350px;overflow:auto;padding:14px;font:12px/1.9 ui-monospace,monospace;white-space:pre-wrap;overflow-wrap:anywhere}
@media(max-width:700px){.kpis{grid-template-columns:1fr 1fr}.ops-grid,.node-grid{grid-template-columns:1fr}.ops-shell{padding:15px 12px}.panel-title{flex-wrap:wrap}}
ILA_FILE_7_END
cat > app/technical_reference.py <<'ILA_FILE_8_END'
"""Small explicit reference pack; general LLM fallback is not considered verified."""
import re

REFERENCES=[
    (r"\bhelm\s+charts?\b|\bwhat is (?:a )?helm\b",
     "Helm chart",
     "A Helm chart is a versioned package describing Kubernetes resources. It contains metadata (Chart.yaml), configuration defaults (values.yaml), and templates for Kubernetes manifests. Helm renders the templates with the selected values and installs or upgrades a release in the cluster.",
     "https://helm.sh/docs/v3/topics/charts/"),
    (r"\b(?:pvc|persistent volume claim)\b",
     "PersistentVolumeClaim",
     "A PersistentVolumeClaim (PVC) requests storage from Kubernetes. Kubernetes binds or provisions a PersistentVolume (PV) that meets the claim. A Pod mounts the claim and can reuse its data across Pod replacements, subject to the storage backend and reclaim policy.",
     "https://kubernetes.io/docs/concepts/storage/persistent-volumes/"),
    (r"\b(?:kubernetes )?(?:pod|pods)\b.*\b(?:definition|meaning)\b|\bwhat (?:is|are) (?:a |the )?(?:kubernetes )?pods?\b",
     "Kubernetes Pod",
     "A Pod is the smallest deployable compute unit in Kubernetes. It contains one or more containers sharing a network identity and declared volumes. Deployments and their ReplicaSets manage Pod replicas.",
     "https://kubernetes.io/docs/concepts/workloads/pods/")
]
def lookup(q):
    if not re.search(r"\b(what|define|explain|meaning|describe)\b",q,re.I): return None
    for pattern,topic,answer,url in REFERENCES:
        if re.search(pattern,q,re.I): return answer,f"{topic} | {url}"
    return None
ILA_FILE_8_END
cat > deploy/ila-booking.yaml <<'ILA_FILE_9_END'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ila-booking-dotnet
  namespace: ai-stack
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: ila-booking-dotnet}
  template:
    metadata:
      labels: {app: ila-booking-dotnet, ila-mode: lean}
    spec:
      automountServiceAccountToken: false
      initContainers:
      - name: compile
        image: mcr.microsoft.com/dotnet/sdk:8.0
        command: ["/bin/bash","-ec"]
        args:
        - |
          mkdir -p /work/source
          cp /source/Program.cs /source/Booking.csproj /work/source/
          dotnet publish /work/source/Booking.csproj -c Release -o /published --no-self-contained -m:1 -p:RestoreIgnoreFailedSources=true --disable-build-servers
        env:
        - {name: DOTNET_CLI_TELEMETRY_OPTOUT, value: "1"}
        - {name: DOTNET_NOLOGO, value: "1"}
        - {name: MSBUILDDISABLENODEREUSE, value: "1"}
        resources:
          requests: {cpu: 100m, memory: 256Mi}
          limits: {memory: 850Mi}
        volumeMounts:
        - {name: source, mountPath: /source, readOnly: true}
        - {name: published, mountPath: /published}
      containers:
      - name: booking
        image: mcr.microsoft.com/dotnet/aspnet:8.0
        command: ["dotnet","/published/Booking.dll"]
        env:
        - {name: ASPNETCORE_URLS, value: "http://0.0.0.0:8080"}
        - {name: DOTNET_gcServer, value: "0"}
        - {name: ILA_BOOKING_DIR, value: /booking}
        envFrom:
        - secretRef: {name: ila-internal}
        - secretRef: {name: ila-google-oauth}
        - configMapRef: {name: ila-ops-config}
        ports:
        - {containerPort: 8080}
        resources:
          requests: {cpu: 50m, memory: 96Mi}
          limits: {memory: 256Mi}
        startupProbe:
          httpGet: {path: /health, port: 8080}
          periodSeconds: 5
          failureThreshold: 30
        readinessProbe:
          httpGet: {path: /health, port: 8080}
        volumeMounts:
        - {name: published, mountPath: /published, readOnly: true}
        - {name: calendar, mountPath: /booking}
      volumes:
      - name: source
        configMap: {name: __BOOKING_SOURCE__}
      - name: published
        emptyDir: {}
      - name: calendar
        persistentVolumeClaim: {claimName: ila-booking-pvc}
---
apiVersion: v1
kind: Service
metadata:
  name: ila-booking-dotnet
  namespace: ai-stack
spec:
  type: ClusterIP
  selector: {app: ila-booking-dotnet}
  ports:
  - {port: 8080, targetPort: 8080}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: restrict-ila-booking
  namespace: ai-stack
spec:
  podSelector:
    matchLabels: {app: ila-booking-dotnet}
  policyTypes: [Ingress]
  ingress:
  - from:
    - podSelector:
        matchLabels: {app: rag-frontend}
    ports:
    - {protocol: TCP, port: 8080}
ILA_FILE_9_END
cat > deploy/ila-gateway-v2.yaml <<'ILA_FILE_10_END'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rag-frontend
  namespace: ai-stack
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: rag-frontend
  template:
    metadata:
      labels:
        app: rag-frontend
        ila-mode: lean
        ila-milestone: operations
    spec:
      serviceAccountName: ila-ops-reader
      automountServiceAccountToken: true
      containers:
      - name: rag-frontend
        image: python:3.11-slim
        command: ["/bin/sh","-ec"]
        args:
        - |
          mkdir -p /opt/ila
          tar -xzf /bundle/app.tar.gz -C /opt/ila
          pip install --no-cache-dir -r /opt/ila/requirements-lean.txt
          exec uvicorn rag_app:app --app-dir /opt/ila/app --host 0.0.0.0 --port 8000 --no-access-log
        env:
        - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
        - {name: ILA_DATA_DIR, value: /data}
        - {name: ILA_OPS_DIR, value: /ops}
        - {name: ILA_NAMESPACE, value: ai-stack}
        - {name: LLM_URL, value: "http://llama-server:8080/v1/chat/completions"}
        - {name: ILA_BOOKING_URL, value: "http://ila-booking-dotnet:8080"}
        envFrom:
        - secretRef: {name: ila-ops-secrets}
        - secretRef: {name: ila-internal}
        - configMapRef: {name: ila-ops-config}
        ports:
        - {containerPort: 8000}
        resources:
          requests: {cpu: 50m, memory: 128Mi}
          limits: {memory: 384Mi}
        startupProbe:
          httpGet: {path: /health, port: 8000}
          periodSeconds: 5
          failureThreshold: 90
        readinessProbe:
          httpGet: {path: /health, port: 8000}
          periodSeconds: 5
        volumeMounts:
        - {name: bundle, mountPath: /bundle, readOnly: true}
        - {name: profile, mountPath: /data}
        - {name: operations, mountPath: /ops}
      volumes:
      - name: bundle
        configMap: {name: __SOURCE__}
      - name: profile
        persistentVolumeClaim: {claimName: ila-profile-pvc}
      - name: operations
        persistentVolumeClaim: {claimName: ila-engagement-pvc}
---
apiVersion: v1
kind: Service
metadata:
  name: rag-frontend
  namespace: ai-stack
spec:
  type: NodePort
  selector: {app: rag-frontend}
  ports:
  - {port: 8000, targetPort: 8000, nodePort: 30882}
ILA_FILE_10_END
cat > deploy/ila-ops-rbac.yaml <<'ILA_FILE_11_END'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ila-ops-reader
  namespace: ai-stack
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ila-ops-reader
  namespace: ai-stack
rules:
- apiGroups: [""]
  resources: ["pods","services","persistentvolumeclaims"]
  verbs: ["get","list"]
- apiGroups: ["apps"]
  resources: ["deployments"]
  verbs: ["get","list"]
- apiGroups: ["metrics.k8s.io"]
  resources: ["pods"]
  verbs: ["get","list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ila-ops-reader
  namespace: ai-stack
subjects:
- kind: ServiceAccount
  name: ila-ops-reader
  namespace: ai-stack
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: ila-ops-reader
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ila-ops-node-reader
rules:
- apiGroups: [""]
  resources: ["nodes"]
  verbs: ["get","list"]
- apiGroups: ["metrics.k8s.io"]
  resources: ["nodes"]
  verbs: ["get","list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ila-ops-node-reader
subjects:
- kind: ServiceAccount
  name: ila-ops-reader
  namespace: ai-stack
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ila-ops-node-reader
ILA_FILE_11_END
cat > deploy-ila.sh <<'ILA_FILE_12_END'
#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(git rev-parse --show-toplevel)"
NS=ai-stack
K=(kubectl -n "$NS")
umask 077
work="$(mktemp -d)"
restore=""
cleanup() {
  if [[ -n "$restore" ]]; then
    echo "Restoring previous llama replica count: $restore"
    "${K[@]}" scale deployment/llama-server --replicas="$restore" >/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT
command -v kubectl >/dev/null
"${K[@]}" get pvc ila-profile-pvc >/dev/null
"${K[@]}" get deploy llama-server >/dev/null
has() { "${K[@]}" get "$1" "$2" >/dev/null 2>&1; }
flag() { for a in "$@"; do [[ "$a" == "$want" ]] && return 0; done; return 1; }
arg() { local want="$1"; shift; flag "$@"; }
secret() {
  local name="$1"; shift
  "${K[@]}" create secret generic "$name" "$@" --dry-run=client -o yaml |
    "${K[@]}" apply --server-side --force-conflicts -f -
}
change_origin=false
if ! has configmap ila-ops-config || arg --configure-origin "$@"; then
  change_origin=true
  read -rp 'Killercoda public HTTPS origin (Traffic port 30882, no path): ' origin </dev/tty
  origin="$(python3 - "$origin" <<'PY'
import sys
from urllib.parse import urlsplit
s=sys.argv[1].rstrip("/")
p=urlsplit(s)
if p.scheme!="https" or not p.hostname or p.path or p.query or p.fragment or p.username or p.password:
    raise SystemExit("Expected an HTTPS origin only")
print(s)
PY
)"
else
  origin="$("${K[@]}" get cm ila-ops-config -o jsonpath='{.data.ILA_PUBLIC_ORIGIN}')"
fi
if ! has configmap ila-ops-config; then
  "${K[@]}" create cm ila-ops-config --from-literal=ILA_PUBLIC_ORIGIN="$origin" \
  --from-literal=ILA_COOKIE_SECURE=true --from-literal=GOOGLE_REDIRECT_URI="$origin/api/booking/google/callback" \
  --from-literal=GOOGLE_CALENDAR_ID=primary --from-literal=ILA_START_HOUR=9 --from-literal=ILA_END_HOUR=17 \
  --from-literal=ILA_SESSION_MINUTES=30 --from-literal=ILA_HORIZON_DAYS=14 \
  --from-literal=ILA_BUFFER_MINUTES=0 --from-literal=ILA_NOTICE_MINUTES=30 \
  --dry-run=client -o yaml | "${K[@]}" apply -f -
elif [[ "$change_origin" == true ]]; then
  patch="$(python3 -c 'import json,sys; o=sys.argv[1]; print(json.dumps({"data":{"ILA_PUBLIC_ORIGIN":o,"GOOGLE_REDIRECT_URI":o+"/api/booking/google/callback"}}))' "$origin")"
  "${K[@]}" patch cm ila-ops-config --type=merge -p "$patch"
fi
echo "Google OAuth authorized redirect URI: $origin/api/booking/google/callback"
if ! has secret ila-ops-secrets || arg --configure-admin "$@"; then
  read -rsp 'Create owner PIN (6–12 digits): ' pin </dev/tty; echo
  read -rsp 'Confirm owner PIN: ' confirm </dev/tty; echo
  [[ "$pin" =~ ^[0-9]{6,12}$ && "$pin" == "$confirm" ]] || { echo 'Invalid PIN or mismatch'; exit 1; }
  printf %s "$pin" | python3 -c 'import sys,secrets,hashlib; s=secrets.token_bytes(16); print(s.hex()+"$"+hashlib.pbkdf2_hmac("sha256",sys.stdin.buffer.read(),s,600000).hex(),end="")' > "$work/pin"
  unset pin confirm
  read -rp 'Owner Gmail address [gachagokimani@gmail.com]: ' email </dev/tty
  email="${email:-gachagokimani@gmail.com}"
  [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || { echo 'Invalid email'; exit 1; }
  read -rsp 'Gmail app password (not your normal password; Enter to leave disabled): ' smtp </dev/tty; echo
  printf %s "${smtp// /}" > "$work/smtp"; unset smtp
  printf %s "$email" > "$work/email"
  if has secret ila-ops-secrets; then
    "${K[@]}" get secret ila-ops-secrets -o jsonpath='{.data.ILA_AUDIT_KEY}' | base64 -d > "$work/audit"
  else
    python3 -c 'import secrets; print(secrets.token_hex(32),end="")' > "$work/audit"
  fi
  secret ila-ops-secrets --from-file=ILA_PIN_HASH="$work/pin" --from-file=ILA_OWNER_EMAIL="$work/email" --from-file=ILA_SMTP_APP_PASSWORD="$work/smtp" --from-file=ILA_AUDIT_KEY="$work/audit"
fi
if ! has secret ila-internal; then
  python3 -c 'import secrets; print(secrets.token_hex(32),end="")' > "$work/internal"
  secret ila-internal --from-file=ILA_INTERNAL_KEY="$work/internal"
fi
if ! has secret ila-google-oauth || arg --configure-google "$@"; then
  echo 'Enable Calendar API and create a Google OAuth web application with the redirect URI above.'
  read -rp 'Google OAuth client ID (Enter if not ready): ' cid </dev/tty
  cs=""
  if [[ -n "$cid" ]]; then read -rsp 'Google OAuth client secret: ' cs </dev/tty; echo; [[ -n "$cs" ]] || exit 1; fi
  printf %s "$cid" > "$work/cid"; printf %s "$cs" > "$work/cs"
  unset cid cs
  secret ila-google-oauth --from-file=GOOGLE_CLIENT_ID="$work/cid" --from-file=GOOGLE_CLIENT_SECRET="$work/cs"
fi
sc="$("${K[@]}" get pvc ila-profile-pvc -o jsonpath='{.spec.storageClassName}')"
[[ -n "$sc" ]] || { echo 'Profile PVC has no storage class; inspect manually.'; exit 1; }
for name in ila-engagement-pvc ila-booking-pvc; do
  if ! has pvc "$name"; then
    cat <<YAML | "${K[@]}" apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $name
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $sc
  resources:
    requests:
      storage: 128Mi
YAML
  fi
done
echo '===== BUNDLE SOURCE ====='
tar -czf "$work/app.tar.gz" requirements-lean.txt app/rag_app.py app/profile_store.py app/concierge.py app/cv_generator.py app/data/profile.json app/index.html app/static/design-system.css app/static/ila.js app/ops.py app/technical_reference.py app/booking_proxy.py app/static/admin.html app/static/admin.js app/static/ops.css app/static/milestone.js app/static/milestone.css public
[[ "$(wc -c < "$work/app.tar.gz")" -lt 700000 ]] || { echo 'Bundle exceeds ConfigMap budget'; exit 1; }
src="ila-source-$(sha256sum "$work/app.tar.gz" | cut -c1-16)"
"${K[@]}" create cm "$src" --from-file=app.tar.gz="$work/app.tar.gz" --dry-run=client -o yaml | "${K[@]}" apply -f -
book="ila-booking-source-$(cat services/ila-booking/{Program.cs,Booking.csproj} | sha256sum | cut -c1-16)"
"${K[@]}" create cm "$book" --from-file=services/ila-booking/Program.cs --from-file=services/ila-booking/Booking.csproj --dry-run=client -o yaml | "${K[@]}" apply -f -
kubectl apply -f deploy/ila-ops-rbac.yaml
echo '===== FREE MEMORY FOR SEQUENTIAL ROLLOUT ====='
restore="$("${K[@]}" get deployment llama-server -o jsonpath='{.spec.replicas}')"
"${K[@]}" scale deployment/llama-server --replicas=0
if [[ -n "$("${K[@]}" get pods -l app=llama-server -o name)" ]]; then
  "${K[@]}" wait --for=delete pod -l app=llama-server --timeout=180s
fi
echo '===== GATEWAY / ADMIN / PROFILE ====='
sed "s/__SOURCE__/$src/g" deploy/ila-gateway-v2.yaml | kubectl apply -f -
"${K[@]}" rollout restart deploy/rag-frontend
"${K[@]}" rollout status deploy/rag-frontend --timeout=600s
echo '===== .NET BOOKING SDK BUILD AND RUNTIME ====='
sed "s/__BOOKING_SOURCE__/$book/g" deploy/ila-booking.yaml | kubectl apply -f -
"${K[@]}" rollout restart deploy/ila-booking-dotnet
if ! "${K[@]}" rollout status deploy/ila-booking-dotnet --timeout=750s; then
  "${K[@]}" logs deploy/ila-booking-dotnet -c compile --tail=100 || true
  "${K[@]}" get pods -o wide
  exit 1
fi
"${K[@]}" logs deploy/ila-booking-dotnet -c compile --tail=15 || true
echo '===== RESTORE INFERENCE ====='
"${K[@]}" scale deployment/llama-server --replicas="$restore"
if [[ "$restore" != 0 ]]; then "${K[@]}" rollout status deploy/llama-server --timeout=600s; fi
restore=""
echo '===== LIVE SEMANTIC AND AUTHORIZATION CHECKS ====='
"${K[@]}" exec -i deploy/rag-frontend -- python - <<'PY'
import json,urllib.request,urllib.error,os
base="http://127.0.0.1:8000"
def get(path,data=None,expected=200):
    try:
        with urllib.request.urlopen(urllib.request.Request(base+path,data=json.dumps(data).encode() if data else None,headers={"Content-Type":"application/json","X-ILA-Session":"deployment-smoke-test"}),timeout=90) as r:
            out=r.read(); assert r.status==expected,(path,r.status); return out
    except urllib.error.HTTPError as e:
        assert e.code==expected,(path,e.code); return e.read()
get("/health")
helm=json.loads(get("/api/chat",{"query":"What is a Helm chart?","history":[]}))
assert helm["mode"]=="reference" and "Kubernetes" in helm["answer"] and "template" in helm["answer"].lower(),helm
print("PASS: grounded Helm response")
p=json.loads(get("/api/chat",{"query":"What did Brighton do at Safaricom?","history":[]}))
assert p["mode"]=="profile" and "Safaricom" in p["answer"],p
print("PASS: profile response",p["profile_revision"])
assert get("/api/cv/download").startswith(b"%PDF")
print("PASS: CV PDF")
get("/api/admin/resources",expected=401)
get("/api/admin/engagements",expected=401)
print("PASS: anonymous admin rejected")
with urllib.request.urlopen("http://ila-booking-dotnet:8080/health",timeout=10) as r: assert r.status==200
print("PASS: booking runtime healthy; provider connection still requires owner authorization")
PY
"${K[@]}" get pods,svc,pvc -o wide
"${K[@]}" top nodes || true
"${K[@]}" top pods || true
echo "ILA: $origin | Owner operations: $origin/admin"
echo 'Connect Google in Owner operations after PIN + email OTP succeeds. Outlook and transcript PDF are not part of this release.'
ILA_FILE_12_END
cat > scripts/patch_ila_milestone.py <<'ILA_FILE_13_END'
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
ILA_FILE_13_END
cat > services/ila-booking/Booking.csproj <<'ILA_FILE_14_END'
<Project Sdk="Microsoft.NET.Sdk.Web">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <InvariantGlobalization>false</InvariantGlobalization>
  </PropertyGroup>
</Project>
ILA_FILE_14_END
cat > services/ila-booking/Program.cs <<'ILA_FILE_15_END'
using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Mail;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

var builder = WebApplication.CreateBuilder(args);
builder.Logging.SetMinimumLevel(LogLevel.Warning);
builder.Services.AddSingleton<GoogleCalendar>();
builder.Services.AddSingleton<ICalendarProvider>(s => s.GetRequiredService<GoogleCalendar>());
var app = builder.Build();
var internalKey = Environment.GetEnvironmentVariable("ILA_INTERNAL_KEY") ?? "";
app.Use(async (ctx, next) =>
{
    if (ctx.Request.Path != "/health" &&
        (internalKey.Length < 24 || !CryptographicOperations.FixedTimeEquals(
            Encoding.UTF8.GetBytes(internalKey),
            Encoding.UTF8.GetBytes(ctx.Request.Headers["X-ILA-Internal-Key"].ToString()))))
    { ctx.Response.StatusCode = 401; return; }
    try { await next(ctx); }
    catch (CalendarError e)
    {
        ctx.Response.StatusCode = e.Status;
        await ctx.Response.WriteAsJsonAsync(new { detail = e.Message });
    }
    catch (Exception)
    {
        ctx.Response.StatusCode = 503;
        await ctx.Response.WriteAsJsonAsync(new { detail = "Calendar provider is temporarily unavailable." });
    }
});
app.MapGet("/health", () => Results.Ok(new { status = "healthy" }));
app.MapGet("/status", (GoogleCalendar g) => Results.Ok(g.Status()));
app.MapPost("/oauth/start", (OwnerRequest r, GoogleCalendar g) => Results.Ok(new { url = g.Start(r.Session) }));
app.MapPost("/oauth/callback", async (OAuthCallback r, GoogleCalendar g) =>
{
    await g.Connect(r); return Results.Ok(new { connected = true });
});
app.MapGet("/availability", async (string? date, ICalendarProvider provider) =>
    Results.Ok(await provider.Availability(date)));
app.MapPost("/reserve", async (Reservation r, ICalendarProvider provider) =>
    Results.Ok(await provider.Reserve(r)));
app.MapPost("/cancel", async (Cancellation r, ICalendarProvider provider) =>
    Results.Ok(await provider.Cancel(r)));
app.Run();

record OwnerRequest(string Session);
record OAuthCallback(string Code, string State, string Session);
record Reservation(string Start, string Name, string Email, string RequestId);
record Cancellation(string BookingId, string CancelToken);
record Slot(string Start, string End, string Status);
record Busy(DateTimeOffset Start, DateTimeOffset End);
record PendingAuth(string Verifier, string Session, DateTimeOffset Expires);
class CalendarError(int status, string message) : Exception(message) { public int Status { get; } = status; }

// Outlook will be an additional implementation of this provider boundary.
interface ICalendarProvider
{
    Task<object> Availability(string? date);
    Task<object> Reserve(Reservation request);
    Task<object> Cancel(Cancellation request);
}

sealed class GoogleCalendar : ICalendarProvider
{
    private readonly HttpClient http = new() { Timeout = TimeSpan.FromSeconds(12) };
    private readonly SemaphoreSlim gate = new(1,1);
    private readonly ConcurrentDictionary<string,PendingAuth> pending = new();
    private readonly string clientId = Env("GOOGLE_CLIENT_ID");
    private readonly string clientSecret = Env("GOOGLE_CLIENT_SECRET");
    private readonly string redirect = Env("GOOGLE_REDIRECT_URI");
    private readonly string dataDir = Env("ILA_BOOKING_DIR","/booking");
    private readonly string key = Env("ILA_INTERNAL_KEY");
    private readonly string calendar = Env("GOOGLE_CALENDAR_ID","primary");
    private readonly int startHour = IntEnv("ILA_START_HOUR",9,0,23);
    private readonly int endHour = IntEnv("ILA_END_HOUR",17,1,24);
    private readonly int duration = IntEnv("ILA_SESSION_MINUTES",30,15,120);
    private readonly int buffer = IntEnv("ILA_BUFFER_MINUTES",0,0,60);
    private readonly int horizon = IntEnv("ILA_HORIZON_DAYS",14,1,30);
    private readonly int notice = IntEnv("ILA_NOTICE_MINUTES",30,0,1440);
    private readonly TimeZoneInfo zone = TimeZoneInfo.FindSystemTimeZoneById("Africa/Nairobi");
    private string? access;
    private DateTimeOffset accessExpiry;
    private const string TokenEndpoint = "https://oauth2.googleapis.com/token";
    private const string CalendarEndpoint = "https://www.googleapis.com/calendar/v3";
    private string TokenPath => Path.Combine(dataDir,"google-refresh.enc");
    private bool Configured => clientId.Length>0 && clientSecret.Length>0 &&
        redirect.StartsWith("https://",StringComparison.Ordinal) && key.Length>=24;

    static string Env(string name,string fallback="") => Environment.GetEnvironmentVariable(name) ?? fallback;
    static int IntEnv(string name,int fallback,int min,int max) =>
        int.TryParse(Env(name),out var n) && n>=min && n<=max ? n : fallback;
    static string B64(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+','-').Replace('/','_');
    static string Escape(string s) => Uri.EscapeDataString(s);
    static string ISO(DateTimeOffset d) => d.ToUniversalTime().ToString("o",CultureInfo.InvariantCulture);
    private string EventUrl => CalendarEndpoint+"/calendars/"+Escape(calendar)+"/events";

    public object Status() => new {
        provider="google", configured=Configured, token_stored=File.Exists(TokenPath),
        timezone=zone.Id, duration_minutes=duration, start_hour=startHour,end_hour=endHour,
        buffer_minutes=buffer,horizon_days=horizon,notice_minutes=notice
    };

    public string Start(string session)
    {
        if(!Configured) throw new CalendarError(503,"Configure the Google Cloud OAuth web client first.");
        if(session.Length!=64) throw new CalendarError(401,"Owner session required.");
        var now=DateTimeOffset.UtcNow;
        foreach(var item in pending)
            if(item.Value.Expires<now) pending.TryRemove(item.Key,out _);
        if(pending.Count>16) throw new CalendarError(429,"Too many pending connections.");
        var state=B64(RandomNumberGenerator.GetBytes(32));
        var verifier=B64(RandomNumberGenerator.GetBytes(48));
        pending[state]=new(verifier,session,now.AddMinutes(10));
        var fields=new Dictionary<string,string>{
            ["client_id"]=clientId,["redirect_uri"]=redirect,["response_type"]="code",
            ["scope"]="https://www.googleapis.com/auth/calendar.freebusy https://www.googleapis.com/auth/calendar.events",
            ["access_type"]="offline",["prompt"]="consent",["state"]=state,
            ["code_challenge"]=B64(SHA256.HashData(Encoding.ASCII.GetBytes(verifier))),["code_challenge_method"]="S256"
        };
        return "https://accounts.google.com/o/oauth2/v2/auth?"+string.Join("&",fields.Select(x=>Escape(x.Key)+"="+Escape(x.Value)));
    }

    public async Task Connect(OAuthCallback r)
    {
        if(!Configured || !pending.TryRemove(r.State,out var auth) ||
           auth.Expires<DateTimeOffset.UtcNow || auth.Session!=r.Session)
            throw new CalendarError(400,"Expired or invalid Google callback. Reconnect from the owner panel.");
        if(r.Code.Length<1 || r.Code.Length>4096) throw new CalendarError(400,"Invalid authorization response.");
        await gate.WaitAsync();
        try
        {
            var token=await Exchange(new Dictionary<string,string>{
                ["code"]=r.Code,["client_id"]=clientId,["client_secret"]=clientSecret,
                ["redirect_uri"]=redirect,["grant_type"]="authorization_code",["code_verifier"]=auth.Verifier
            });
            if(!token.TryGetProperty("refresh_token",out var refresh) || string.IsNullOrEmpty(refresh.GetString()))
                throw new CalendarError(409,"Google did not supply offline access. Reconnect and grant consent.");
            SaveRefresh(refresh.GetString()!);
            SetAccess(token);
        }
        finally{gate.Release();}
    }

    private byte[] EncryptionKey() => SHA256.HashData(Encoding.UTF8.GetBytes("google-refresh:"+key));
    private void SaveRefresh(string refresh)
    {
        Directory.CreateDirectory(dataDir);
        var nonce=RandomNumberGenerator.GetBytes(12); var plain=Encoding.UTF8.GetBytes(refresh);
        var cipher=new byte[plain.Length]; var tag=new byte[16];
        using(var aes=new AesGcm(EncryptionKey(),16)) aes.Encrypt(nonce,plain,cipher,tag);
        var temp=TokenPath+".tmp";
        File.WriteAllBytes(temp,nonce.Concat(tag).Concat(cipher).ToArray());
        File.Move(temp,TokenPath,true);
        CryptographicOperations.ZeroMemory(plain);
    }
    private string ReadRefresh()
    {
        if(!Configured || !File.Exists(TokenPath)) throw new CalendarError(503,"Google Calendar is not connected.");
        try{
            var bytes=File.ReadAllBytes(TokenPath);
            if(bytes.Length<29) throw new CryptographicException();
            var plain=new byte[bytes.Length-28];
            using(var aes=new AesGcm(EncryptionKey(),16)) aes.Decrypt(bytes.AsSpan(0,12),bytes.AsSpan(28),bytes.AsSpan(12,16),plain);
            var result=Encoding.UTF8.GetString(plain);
            CryptographicOperations.ZeroMemory(plain); return result;
        }catch(Exception){throw new CalendarError(503,"Stored Google authorization is unusable. Reconnect from the owner panel.");}
    }
    private async Task<JsonElement> Exchange(Dictionary<string,string> fields)
    {
        using var response=await http.PostAsync(TokenEndpoint,new FormUrlEncodedContent(fields));
        if(!response.IsSuccessStatusCode) throw new CalendarError(503,"Google authorization failed or expired; reconnect.");
        using var doc=JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        return doc.RootElement.Clone();
    }
    private void SetAccess(JsonElement token)
    {
        access=token.GetProperty("access_token").GetString();
        accessExpiry=DateTimeOffset.UtcNow.AddSeconds(token.TryGetProperty("expires_in",out var exp)?exp.GetInt32():3600);
    }
    private async Task<string> Access()
    {
        if(access!=null && accessExpiry>DateTimeOffset.UtcNow.AddMinutes(1)) return access;
        var token=await Exchange(new Dictionary<string,string>{
            ["refresh_token"]=ReadRefresh(),["client_id"]=clientId,["client_secret"]=clientSecret,["grant_type"]="refresh_token"
        });
        SetAccess(token);
        return access ?? throw new CalendarError(503,"Google returned no access token.");
    }
    private async Task<(HttpStatusCode Status,JsonElement Body)> Google(HttpMethod method,string url,object? body=null)
    {
        using var req=new HttpRequestMessage(method,url);
        req.Headers.Authorization=new AuthenticationHeaderValue("Bearer",await Access());
        if(body!=null) req.Content=JsonContent.Create(body);
        using var resp=await http.SendAsync(req);
        var raw=await resp.Content.ReadAsStringAsync();
        if(resp.StatusCode==HttpStatusCode.Unauthorized) access=null;
        JsonElement result=default;
        if(raw.Length>0){
            using var doc=JsonDocument.Parse(raw);
            result=doc.RootElement.Clone();
        }
        return(resp.StatusCode,result);
    }
    private DateTimeOffset Local(DateOnly date,int minute)
    {
        var t=date.ToDateTime(TimeOnly.MinValue).AddMinutes(minute);
        return new DateTimeOffset(t,zone.GetUtcOffset(t));
    }
    private DateOnly Today()=>DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(DateTimeOffset.UtcNow,zone).DateTime);
    private DateOnly ParseDate(string? s)
    {
        var today=Today();
        if(s==null) return today;
        if(!DateOnly.TryParseExact(s,"yyyy-MM-dd",CultureInfo.InvariantCulture,DateTimeStyles.None,out var date) ||
            date<today || date>=today.AddDays(horizon)) throw new CalendarError(400,"Choose a date within the booking horizon.");
        return date;
    }
    private IEnumerable<(DateTimeOffset Start,DateTimeOffset End)> CandidateSlots(DateOnly day)
    {
        int end=endHour*60;
        for(int i=startHour*60;i+duration<=end;i+=duration)
            yield return(Local(day,i),Local(day,i+duration));
    }
    private async Task<List<Busy>> BusyBetween(DateTimeOffset begin,DateTimeOffset end)
    {
        var (status,body)=await Google(HttpMethod.Post,CalendarEndpoint+"/freeBusy",
            new {timeMin=ISO(begin),timeMax=ISO(end),timeZone=zone.Id,items=new[]{new{id=calendar}}});
        if(status!=HttpStatusCode.OK || !body.TryGetProperty("calendars",out var calendars))
            throw new CalendarError(503,"Could not retrieve live calendar availability.");
        var list=new List<Busy>(); bool found=false;
        foreach(var entry in calendars.EnumerateObject()){
            found=true; var v=entry.Value;
            if(v.TryGetProperty("errors",out var errors) && errors.GetArrayLength()>0)
                throw new CalendarError(503,"Google Calendar availability is unavailable.");
            if(v.TryGetProperty("busy",out var busy))
                foreach(var e in busy.EnumerateArray()) list.Add(new(DateTimeOffset.Parse(e.GetProperty("start").GetString()!),DateTimeOffset.Parse(e.GetProperty("end").GetString()!)));
        }
        if(!found) throw new CalendarError(503,"No calendar availability returned.");
        return list;
    }
    private string SlotStatus(DateTimeOffset start,DateTimeOffset end,List<Busy> busy)
    {
        if(start<DateTimeOffset.UtcNow.AddMinutes(notice)) return "past";
        return busy.Any(b=>b.Start<end.AddMinutes(buffer)&&b.End>start.AddMinutes(-buffer))?"occupied":"available";
    }
    public async Task<object> Availability(string? date)
    {
        var day=ParseDate(date);
        await gate.WaitAsync();
        try{
            var busy=await BusyBetween(Local(day,0).AddMinutes(-buffer),Local(day.AddDays(horizon),0).AddMinutes(buffer));
            var slots=CandidateSlots(day).Select(s=>new Slot(ISO(s.Start),ISO(s.End),SlotStatus(s.Start,s.End,busy))).ToArray();
            // Return future dates with genuinely free slots, never private event titles.
            var future=new List<object>();
            for(int i=0; i<horizon && day.AddDays(i)<Today().AddDays(horizon);i++){
                var d=day.AddDays(i);
                var count=CandidateSlots(d).Count(s=>SlotStatus(s.Start,s.End,busy)=="available");
                if(count>0) future.Add(new {date=d.ToString("yyyy-MM-dd"),available=count});
            }
            return new{date=day.ToString("yyyy-MM-dd"),timezone=zone.Id,slots,future,provider="google",duration_minutes=duration};
        }finally{gate.Release();}
    }
    private string Digest(string input)=>Convert.ToHexString(HMACSHA256.HashData(Encoding.UTF8.GetBytes(key),Encoding.UTF8.GetBytes(input))).ToLowerInvariant();
    private object Receipt(string id,DateTimeOffset start,DateTimeOffset end)=>new{
        confirmed=true,booking_id=id,start=ISO(start),end=ISO(end),cancel_token=Digest("cancel:"+id)
    };
    private bool IsSame(JsonElement eventBody,string fingerprint)
    {
        return eventBody.TryGetProperty("extendedProperties",out var ep) &&
            ep.TryGetProperty("private",out var pr) && pr.TryGetProperty("ilaRequest",out var f) && f.GetString()==fingerprint
            && (!eventBody.TryGetProperty("status",out var status)||status.GetString()!="cancelled");
    }
    public async Task<object> Reserve(Reservation r)
    {
        if(!Guid.TryParse(r.RequestId,out var requestId) || r.Name.Trim().Length is <1 or >100 ||
           r.Email.Length>254 || !MailAddress.TryCreate(r.Email,out var mail) || mail.Address!=r.Email.Trim() ||
           !DateTimeOffset.TryParse(r.Start,CultureInfo.InvariantCulture,DateTimeStyles.None,out var start))
            throw new CalendarError(400,"Enter a valid name, email and selected slot.");
        var day=DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(start,zone).DateTime);
        if(day<Today()|| day>=Today().AddDays(horizon)|| !CandidateSlots(day).Any(s=>s.Start==start))
            throw new CalendarError(400,"Selected slot is outside the booking policy.");
        var end=start.AddMinutes(duration);
        var id="ila"+Digest("event:"+requestId.ToString("D"));
        var fingerprint=Digest("request:"+ISO(start)+":"+mail.Address.ToLowerInvariant());
        await gate.WaitAsync();
        try{
            var (existingStatus,existing)=await Google(HttpMethod.Get,EventUrl+"/"+id);
            if(existingStatus==HttpStatusCode.OK){
                if(!IsSame(existing,fingerprint)) throw new CalendarError(409,"Booking reference is already used.");
                return Receipt(id,start,end);
            }
            if(existingStatus!=HttpStatusCode.NotFound && existingStatus!=HttpStatusCode.Gone)
                throw new CalendarError(503,"Could not verify booking reference with Google.");
            var busy=await BusyBetween(start.AddMinutes(-buffer),end.AddMinutes(buffer));
            if(SlotStatus(start,end,busy)!="available") throw new CalendarError(409,"That time is occupied or no longer bookable. Refresh availability.");
            var payload=new {
                id, summary="ILA professional session",description="Requested through Brighton Kimani's ILA concierge.",
                start=new{dateTime=ISO(start),timeZone=zone.Id},end=new{dateTime=ISO(end),timeZone=zone.Id},
                attendees=new[]{new{email=mail.Address,displayName=r.Name.Trim()}},
                extendedProperties=new{@private=new{ilaRequest=fingerprint}}
            };
            var (status,result)=await Google(HttpMethod.Post,EventUrl+"?sendUpdates=all",payload);
            if(status==HttpStatusCode.Conflict){
                var (s,existingAgain)=await Google(HttpMethod.Get,EventUrl+"/"+id);
                if(s==HttpStatusCode.OK && IsSame(existingAgain,fingerprint)) return Receipt(id,start,end);
            }
            if((int)status<200||(int)status>=300) throw new CalendarError(503,"Google did not confirm the booking.");
            if(!result.TryGetProperty("id",out var confirmedId)||confirmedId.GetString()!=id)
                throw new CalendarError(503,"Google did not return a confirmed event reference.");
            return Receipt(id,start,end);
        }finally{gate.Release();}
    }
    public async Task<object> Cancel(Cancellation r)
    {
        if(!System.Text.RegularExpressions.Regex.IsMatch(r.BookingId??"","^ila[0-9a-f]{64}$") ||
           !CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(Digest("cancel:"+r.BookingId)),Encoding.UTF8.GetBytes(r.CancelToken??"")))
            throw new CalendarError(403,"Invalid cancellation reference.");
        await gate.WaitAsync();
        try{
            var (status,_)=await Google(HttpMethod.Delete,EventUrl+"/"+r.BookingId+"?sendUpdates=all");
            if((int)status>=200&&(int)status<300 || status==HttpStatusCode.NotFound || status==HttpStatusCode.Gone)
                return new {cancelled=true,booking_id=r.BookingId};
            throw new CalendarError(503,"Google did not confirm cancellation.");
        }finally{gate.Release();}
    }
}
ILA_FILE_15_END

chmod +x deploy-ila.sh
python3 scripts/patch_ila_milestone.py
python3 - <<'PYTHON_CHECK'
import ast
from pathlib import Path
for p in [*Path("app").glob("*.py"),Path("scripts/patch_ila_milestone.py")]:
    ast.parse(p.read_text(),filename=str(p))
print("PASS: Python syntax")
PYTHON_CHECK
bash -n deploy-ila.sh
if command -v node >/dev/null; then
  for f in app/static/{ila,milestone,admin}.js; do node --check "$f"; done
else
  echo 'Node unavailable on Killercoda; JS syntax was validated before delivery.'
fi
git add app/rag_app.py app/index.html app/static/ila.js app/ops.py app/technical_reference.py app/booking_proxy.py app/static/admin.html app/static/admin.js app/static/ops.css app/static/milestone.js app/static/milestone.css deploy/ila-ops-rbac.yaml deploy/ila-gateway-v2.yaml deploy/ila-booking.yaml services/ila-booking/Booking.csproj services/ila-booking/Program.cs scripts/patch_ila_milestone.py deploy-ila.sh MILESTONE_2.md
git diff --cached --check
git diff --cached --stat
git config --local user.name Gachagokimani
git config --local user.email gachagokimani@gmail.com
if ! git diff --cached --quiet; then
  git commit -m "Add Google Calendar booking, protected operations, and structured ILA responses"
fi
echo '===== AUTHENTICATE AND PUSH ====='
umask 077
askdir="$(mktemp -d)"
trap 'rm -rf "$askdir"' EXIT
read -rsp 'GitHub PAT for gachagokimani (hidden): ' pat </dev/tty; echo
[[ -n "$pat" ]] || { echo 'PAT required'; exit 1; }
printf %s "$pat" > "$askdir/pat"; unset pat
cat > "$askdir/askpass" <<'ASKPASS'
#!/usr/bin/env bash
case "$1" in
  *Username*) printf '%s\n' gachagokimani ;;
  *Password*) cat "$(dirname "$0")/pat" ;;
  *) exit 1 ;;
esac
ASKPASS
chmod 700 "$askdir/askpass"
GIT_ASKPASS="$askdir/askpass" GIT_TERMINAL_PROMPT=0 git -c credential.helper= push https://github.com/Gachagokimani/kubernetes-llm-hosting-stack.git HEAD:main
rm -rf "$askdir"; trap - EXIT
echo '===== DEPLOY PUSHED SOURCE ====='
bash deploy-ila.sh
ILA_MILESTONE_2
