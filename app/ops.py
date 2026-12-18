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
    return {"authenticated":True,"role":"owner"}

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
