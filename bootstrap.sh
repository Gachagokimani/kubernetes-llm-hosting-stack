#!/usr/bin/env bash
# ILA_CONSOLIDATED_V2
set -Eeuo pipefail

ila_local() (
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly NAMESPACE="ai-stack"   # must match metadata.namespace in manifests/

MODEL_REPO="${MODEL_REPO:-Qwen/Qwen2.5-0.5B-Instruct-GGUF}"
MODEL_FILE="${MODEL_FILE:-qwen2.5-0.5b-instruct-q4_k_m.gguf}"
MODEL_PATH="${MODEL_PATH:-${SCRIPT_DIR}/models/${MODEL_FILE}}"
LLAMA_PORT="${LLAMA_PORT:-8080}"
UI_HOST="${UI_HOST:-127.0.0.1}"
UI_PORT="${UI_PORT:-8000}"

MODE="k8s"
CLEAN=false
LLAMA_PID=""

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { log "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' not found in PATH. $2"; }

usage() {
  cat <<USAGE
Usage: $0 [--mode k8s|local] [--clean] [--help]
  --mode   k8s (default): apply manifests to the current cluster
           local: run the stack natively on Ubuntu/Linux
  --clean  k8s only: prune unused container images first
Env overrides: MODEL_PATH, MODEL_REPO, MODEL_FILE, LLAMA_URL, SEARXNG_URL
USAGE
}

cleanup() {
  if [[ -n "$LLAMA_PID" ]]; then kill "$LLAMA_PID" 2>/dev/null || true; fi
}

run_k8s() { exec bash "$SCRIPT_DIR/bootstrap.sh"; }

run_local() {
  need python3 "Try: sudo apt install python3 python3-venv"
  need curl "Try: sudo apt install curl"

  python3 -m venv "${SCRIPT_DIR}/.venv"
  set +u; source "${SCRIPT_DIR}/.venv/bin/activate"; set -u
  python -m pip install --quiet --upgrade pip
  python -m pip install --quiet -r "${SCRIPT_DIR}/requirements.txt"

  if [[ ! -f "$MODEL_PATH" ]]; then
    [[ "$MODEL_PATH" == "${SCRIPT_DIR}/models/${MODEL_FILE}" ]] \
      || die "MODEL_PATH not found: $MODEL_PATH"
    log "Downloading ${MODEL_FILE} from ${MODEL_REPO}"
    mkdir -p "${SCRIPT_DIR}/models"
    python - <<PY
from huggingface_hub import hf_hub_download
hf_hub_download(repo_id="${MODEL_REPO}", filename="${MODEL_FILE}",
                local_dir="${SCRIPT_DIR}/models")
PY
  fi

  if [[ -z "${LLAMA_URL:-}" ]]; then
    need llama-server "Install llama.cpp, or set LLAMA_URL to an existing endpoint."
    log "Starting llama-server on 127.0.0.1:${LLAMA_PORT}"
    llama-server -m "$MODEL_PATH" --host 127.0.0.1 --port "$LLAMA_PORT" -c 2048 \
      >"${SCRIPT_DIR}/llama.log" 2>&1 &
    LLAMA_PID=$!
    trap cleanup EXIT

    ready=false
    for _ in $(seq 1 60); do
      if curl -fs "http://127.0.0.1:${LLAMA_PORT}/health" >/dev/null; then ready=true; break; fi
      kill -0 "$LLAMA_PID" 2>/dev/null || die "llama-server exited. See llama.log"
      sleep 2
    done
    $ready || die "llama-server did not become healthy. See llama.log"
    export LLAMA_URL="http://127.0.0.1:${LLAMA_PORT}/v1/chat/completions"
  else
    log "Using external LLAMA_URL=${LLAMA_URL}"
  fi

  if [[ -z "${SEARXNG_URL:-}" ]]; then
    log "WARN: SEARXNG_URL not set. Web Search will not work until you point it at a SearXNG instance."
  else
    export SEARXNG_URL
  fi

  log "UI on http://${UI_HOST}:${UI_PORT}"
  uvicorn rag_app:app --app-dir "${SCRIPT_DIR}/app" --host "$UI_HOST" --port "$UI_PORT"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)  [[ $# -ge 2 ]] || die "--mode needs a value"; MODE="$2"; shift 2 ;;
    --clean) CLEAN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "Unknown argument: $1" ;;
  esac
done

log "AI stack bootstrap (mode: ${MODE})"
case "$MODE" in
  k8s)          run_k8s ;;
  local|ubuntu) run_local ;;
  *)            usage; die "Unknown mode: $MODE" ;;
esac
)

ila_k8s() (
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

kubectl cluster-info
kubectl get nodes -o wide

kubectl create namespace "$NS" --dry-run=client -o yaml |
    kubectl apply -f -

kubectl wait --for=condition=Ready nodes --all --timeout=120s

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

echo '===== INITIALIZING PERSISTENT STORAGE ====='

python3 - <<'STORAGE'
import json, subprocess

ns = "ai-stack"

def get(kind, name=None, namespaced=False):
    args = ["kubectl"]
    if namespaced:
        args += ["-n", ns]
    args += ["get", kind]
    if name:
        args += [name, "--ignore-not-found"]
    raw = subprocess.check_output(args + ["-o", "json"], text=True)
    return json.loads(raw) if raw.strip() else None

def apply(obj):
    subprocess.run(
        ["kubectl", "apply", "-f", "-"],
        input=json.dumps(obj), text=True, check=True
    )

classes = get("storageclass")["items"]
profile = get("pvc", "ila-profile-pvc", True)

sc = next((
    x["metadata"]["name"] for x in classes
    if x["metadata"].get("annotations", {}).get(
        "storageclass.kubernetes.io/is-default-class"
    ) == "true"
), next((
    x["metadata"]["name"] for x in classes
    if x["metadata"]["name"] == "local-path"
), ""))

if profile:
    sc = profile["spec"].get("storageClassName") or ""

node = next((
    n["metadata"]["labels"]["kubernetes.io/hostname"]
    for n in get("nodes")["items"]
    if not n.get("spec", {}).get("unschedulable")
    and not any(
        t.get("effect") in ("NoSchedule", "NoExecute")
        for t in n.get("spec", {}).get("taints", [])
    )
    and any(
        c["type"] == "Ready" and c["status"] == "True"
        for c in n["status"]["conditions"]
    )
), None)

if profile and profile["spec"].get("volumeName"):
    pv = get("pv", profile["spec"]["volumeName"])
    if pv:
        node = next((
            e["values"][0]
            for t in pv["spec"].get("nodeAffinity", {})
                .get("required", {}).get("nodeSelectorTerms", [])
            for e in t.get("matchExpressions", [])
            if e["key"] == "kubernetes.io/hostname"
            and e["operator"] == "In"
        ), node)

for name in (
    "ila-profile-pvc",
    "ila-engagement-pvc",
    "ila-booking-pvc"
):
    if get("pvc", name, True):
        print("Preserving existing PVC:", name)
        continue

    spec = {
        "accessModes": ["ReadWriteOnce"],
        "storageClassName": sc,
        "resources": {"requests": {"storage": "128Mi"}}
    }

    if not sc:
        assert node, "No suitable node for lab storage"

        pv = "ila-ai-stack-" + name
        assert not get("pv", pv), "Existing retained PV requires review"

        apply({
            "apiVersion": "v1",
            "kind": "PersistentVolume",
            "metadata": {"name": pv},
            "spec": {
                "capacity": {"storage": "128Mi"},
                "accessModes": ["ReadWriteOnce"],
                "storageClassName": "",
                "persistentVolumeReclaimPolicy": "Retain",
                "claimRef": {"namespace": ns, "name": name},
                "hostPath": {
                    "path": "/var/lib/ila/" + name,
                    "type": "DirectoryOrCreate"
                },
                "nodeAffinity": {
                    "required": {
                        "nodeSelectorTerms": [{
                            "matchExpressions": [{
                                "key": "kubernetes.io/hostname",
                                "operator": "In",
                                "values": [node]
                            }]
                        }]
                    }
                }
            }
        })

        spec["volumeName"] = pv

    apply({
        "apiVersion": "v1",
        "kind": "PersistentVolumeClaim",
        "metadata": {"namespace": ns, "name": name},
        "spec": spec
    })

print("PASS: PVC prerequisites ready")
STORAGE

echo '===== BUNDLE SOURCE ====='
tar -czf "$work/app.tar.gz" requirements-lean.txt app/rag_app.py app/profile_store.py app/concierge.py app/cv_generator.py app/data/profile.json app/index.html app/static/design-system.css app/static/ila.js app/ops.py app/technical_reference.py app/booking_proxy.py app/static/admin.html app/static/admin.js app/static/ops.css app/static/milestone.js app/static/milestone.css public
[[ "$(wc -c < "$work/app.tar.gz")" -lt 700000 ]] || { echo 'Bundle exceeds ConfigMap budget'; exit 1; }
src="ila-source-$(sha256sum "$work/app.tar.gz" | cut -c1-16)"
"${K[@]}" create cm "$src" --from-file=app.tar.gz="$work/app.tar.gz" --dry-run=client -o yaml | "${K[@]}" apply -f -
book="ila-booking-source-$(cat services/ila-booking/{Program.cs,Booking.csproj} | sha256sum | cut -c1-16)"
"${K[@]}" create cm "$book" --from-file=services/ila-booking/Program.cs --from-file=services/ila-booking/Booking.csproj --dry-run=client -o yaml | "${K[@]}" apply -f -
kubectl apply -f deploy/ila-ops-rbac.yaml
echo '===== FREE MEMORY FOR SEQUENTIAL ROLLOUT ====='

restore=1

if has deployment llama-server; then
    restore="$("${K[@]}" get deployment llama-server -o jsonpath='{.spec.replicas}')"
    [[ "$restore" != 0 ]] || restore=1

    "${K[@]}" scale deploy/llama-server --replicas=0

    if [[ -n "$("${K[@]}" get pods -l app=llama-server -o name)" ]]; then
        "${K[@]}" wait --for=delete pod -l app=llama-server --timeout=180s
    fi
fi

sed -E 's/^([[:space:]]+replicas:)[[:space:]]*[0-9]+/\1 0/' \
    deploy/ila-llama.yaml | kubectl apply -f -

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


echo '===== VERIFYING INFRASTRUCTURE ====='

for deployment in rag-frontend llama-server ila-booking-dotnet; do

    "${K[@]}" rollout status deploy/"$deployment" --timeout=600s

    "${K[@]}" wait --for=condition=Ready pod \
        -l app="$deployment" --timeout=180s

    "${K[@]}" get svc "$deployment"

    "${K[@]}" get endpointslices \
        -l "kubernetes.io/service-name=$deployment" -o json |
        python3 -c '
import json,sys
assert any(
    e.get("conditions",{}).get("ready") is True
    for x in json.load(sys.stdin)["items"]
    for e in x.get("endpoints",[])
)
print("PASS: Ready endpoint")
'
done

for claim in ila-profile-pvc ila-engagement-pvc ila-booking-pvc; do
    "${K[@]}" wait --for=jsonpath='{.status.phase}'=Bound \
        pvc/"$claim" --timeout=180s
done

echo '===== VERIFYING KUBERNETES RBAC ====='

identity=(
    --as=system:serviceaccount:ai-stack:ila-ops-reader
    --as-group=system:serviceaccounts
    --as-group=system:serviceaccounts:ai-stack
    --as-group=system:authenticated
)

permission() {
    local expected="$1"
    shift

    actual="$(kubectl auth can-i "$@" \
        -n "$NS" "${identity[@]}" 2>/dev/null || true)"

    [[ "$actual" == "$expected" ]] || {
        echo "FAIL: $* expected=$expected actual=$actual"
        exit 1
    }

    echo "PASS: $* -> $actual"
}

for resource in pods services persistentvolumeclaims deployments.apps nodes; do
    permission yes get "$resource"
    permission yes list "$resource"
done

permission no get secrets
permission no list secrets
permission no delete pods
permission no patch deployments.apps
permission no create pods --subresource=exec

echo '===== VERIFYING ILA AND APPLICATION AUTHORIZATION ====='

"${K[@]}" exec -i deploy/rag-frontend -- python - <<'VERIFY'
import json
import re
import os
import uuid
import hmac
import hashlib
import sqlite3
import urllib.request
import urllib.error
from pathlib import Path
from html.parser import HTMLParser

session = uuid.uuid4().hex

def request(path, body=None, expected=(200,)):
    url = path if path.startswith("http") else "http://127.0.0.1:8000" + path
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode() if body is not None else None,
        headers={
            "Content-Type": "application/json",
            "X-ILA-Session": session
        }
    )
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            status, data = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, data = e.code, e.read()

    assert status in expected, (path, status)
    return status, data

def get(path):
    return json.loads(request(path)[1])

def chat(question):
    return json.loads(request("/api/chat", {
        "query": question, "history": []
    })[1])

def norm(value):
    return re.sub(r"\s+", " ", value).casefold().strip()

p = get("/api/profile")
experience = [
    r for r in p["records"]
    if r["category"] == "experience"
]

assert experience

for r in experience:
    company = re.split(r"\s+[—–-]\s+", r["topic"], maxsplit=1)[0]
    answer = chat("What did Brighton do at " + company + "?")

    assert answer["mode"] == "profile", company
    assert answer["profile_revision"] == p["revision"], company
    assert norm(r["content"]) in norm(answer["answer"]), company

    print("\nPASS:", r["topic"])
    print(answer["answer"])

topics = re.sub(
    r"[^a-z0-9]", "",
    " ".join(r["topic"] for r in experience).lower()
)

assert "howam" in topics
assert "journeypalette" in topics or "journeypallette" in topics

print("PASS: Both marketing experiences restored")

helm = chat("What is a Helm chart?")
assert helm["mode"] == "reference"
assert "kubernetes" in helm["answer"].lower()
assert "template" in helm["answer"].lower()

technical = chat("What is photosynthesis?")
assert technical["mode"] not in ("profile", "degraded")
assert any(w in technical["answer"].lower() for w in ("plant", "light", "chlorophyll"))

print("PASS: Live technical inference")

request("http://llama-server:8080/health")
request("http://ila-booking-dotnet:8080/health")
request("http://ila-booking-dotnet:8080/status", expected=(401,403))

assert request("/api/cv/download")[1].startswith(b"%PDF")
print("PASS: CV PDF generated")

for route in (
    "/api/admin/me",
    "/api/admin/engagements",
    "/api/admin/resources",
    "/api/admin/stream",
    "/api/admin/calendar"
):
    request(route, expected=(401,403))
    print("PASS: Anonymous access rejected:", route)

payload = {
    "record": experience[0],
    "expected_revision": p["revision"] + 1
}

request("/api/profile/approve", payload, expected=(401,403))
request("/api/profile/propose", {
    **payload, "instruction": "Authorization smoke test"
}, expected=(401,403))

assert get("/api/profile")["revision"] == p["revision"]

class Editor(HTMLParser):
    hidden = False
    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if a.get("id") == "profile-editor":
            self.hidden = "hidden" in a

editor = Editor()
editor.feed(request("/")[1].decode())
assert editor.hidden

stored = json.loads(Path("/data/profile.json").read_text())
assert stored["revision"] == p["revision"]

sid = hmac.new(
    os.environ["ILA_AUDIT_KEY"].encode(),
    session.encode(),
    hashlib.sha256
).hexdigest()[:16]

with sqlite3.connect("/ops/operations.sqlite3") as db:
    count = db.execute(
        "SELECT count(*) FROM events WHERE session=?", (sid,)
    ).fetchone()[0]

assert count >= len(experience)

print("PASS: Profile modification authorization")
print("PASS: Owner-only editor visibility")
print("PASS: Persistent profile and engagement storage")

status, _ = request("/api/booking/availability", expected=(200,503))

print(
    "PASS: Calendar availability"
    if status == 200 else
    "PENDING: Calendar provider connection"
)
VERIFY

if arg --verify-owner "$@"; then

    "${K[@]}" exec -it deploy/rag-frontend -- python -c "$(cat <<'OWNER'
import json, os, getpass, urllib.request, urllib.error
from http.cookies import SimpleCookie

if not os.getenv("ILA_SMTP_APP_PASSWORD"):
    print("PENDING: Gmail app password not configured")
    raise SystemExit(0)

cookie = ""

def api(path, body=None, expected=200):
    headers = {
        "Content-Type": "application/json",
        "Origin": os.environ["ILA_PUBLIC_ORIGIN"]
    }
    if cookie:
        headers["Cookie"] = cookie

    req = urllib.request.Request(
        "http://127.0.0.1:8000" + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers
    )

    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            assert r.status == expected
            return json.loads(r.read()), r.headers
    except urllib.error.HTTPError as e:
        assert e.code == expected, (path, e.code)
        return {}, e.headers

challenge, _ = api("/api/admin/challenge", {
    "pin": getpass.getpass("Owner PIN: ")
})

verified, headers = api("/api/admin/verify", {
    "challenge": challenge["challenge"],
    "otp": getpass.getpass("Email OTP: ")
})

assert verified["authenticated"]

cookies = SimpleCookie()
cookies.load(headers["Set-Cookie"])
owner = cookies["ila_owner"]

assert owner["httponly"] and owner["secure"]

cookie = "ila_owner=" + owner.value

try:
    me, _ = api("/api/admin/me")
    assert me["authenticated"] and me["role"] == "owner"

    api("/api/admin/resources")
    api("/api/admin/engagements")
    api("/api/admin/calendar")

    profile, _ = api("/api/profile")

    api("/api/profile/approve", {
        "record": profile["records"][0],
        "expected_revision": profile["revision"] + 1
    }, expected=409)

    print("PASS: Real PIN and email OTP")
    print("PASS: Authenticated owner permissions")

finally:
    api("/api/admin/logout", {})
    api("/api/admin/me", expected=401)

print("PASS: Session revoked on logout")
OWNER
)" </dev/tty

fi

echo '===== FINAL CLUSTER STATUS ====='

kubectl get nodes -o wide
"${K[@]}" get deploy,pods,svc,pvc -o wide
kubectl top nodes || true
"${K[@]}" top pods --containers || true
"${K[@]}" exec deploy/rag-frontend -- df -h /data /ops

echo '===== ILA AUTOMATED VERIFICATION PASSED ====='
)

mode=k8s
original_args=("$@")
args=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)
            mode="${2:?Specify k8s or local}"
            shift 2
            ;;
        --killercoda|--verify-owner|--configure-origin|--configure-admin|--configure-google)
            args+=("$1")
            shift
            ;;
        --clean)
            echo "Image pruning omitted."
            shift
            ;;
        --web)
            echo "SearXNG is not part of the lean Milestone 2 runtime."
            shift
            ;;
        -h|--help)
            echo "Usage: ./bootstrap.sh [--mode k8s|local] [--verify-owner]"
            echo "Configuration: --configure-admin --configure-google --configure-origin"
            exit 0
            ;;
        *)
            echo "Unknown argument: $1"
            exit 1
            ;;
    esac
done

case "$mode" in
    k8s) ila_k8s "${args[@]}" ;;
    local|ubuntu) ila_local "${original_args[@]}" ;;
    *) exit 1 ;;
esac
