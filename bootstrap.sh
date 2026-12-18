#!/usr/bin/env bash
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
DEPLOY_ARGS=()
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
  --configure-origin   explicitly configure HTTPS origin
  --configure-admin    explicitly configure PIN and Gmail OTP
  --configure-google   explicitly configure Google OAuth
Env overrides: MODEL_PATH, MODEL_REPO, MODEL_FILE, LLAMA_URL, SEARXNG_URL
USAGE
}

cleanup() {
  if [[ -n "$LLAMA_PID" ]]; then kill "$LLAMA_PID" 2>/dev/null || true; fi
}


run_k8s() (
    set -Eeuo pipefail
    cd "$SCRIPT_DIR"
    set -- "${DEPLOY_ARGS[@]}"

    NS=ai-stack
    K=(kubectl -n "$NS")

    umask 077
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT

    has() { "${K[@]}" get "$1" "$2" >/dev/null 2>&1; }

    arg() {
        local wanted="$1"
        shift
        local item
        for item in "$@"; do
            [[ "$item" == "$wanted" ]] && return 0
        done
        return 1
    }

    secret() {
        local name="$1"
        shift
        "${K[@]}" create secret generic "$name" "$@" \
            --dry-run=client -o yaml |
            "${K[@]}" apply --server-side --force-conflicts -f -
    }

    echo '===== CLUSTER AND STORAGE ====='

    kubectl cluster-info
    kubectl get nodes -o wide

    kubectl create namespace "$NS" --dry-run=client -o yaml |
        kubectl apply -f -

    kubectl wait --for=condition=Ready nodes --all --timeout=120s

    sc="$(kubectl get storageclass -o json | python3 -c '
import json,sys
items=json.load(sys.stdin)["items"]
print(next((x["metadata"]["name"] for x in items
    if x["metadata"].get("annotations",{}).get(
        "storageclass.kubernetes.io/is-default-class")=="true"),
    next((x["metadata"]["name"] for x in items
        if x["metadata"]["name"]=="local-path"),"")))
')"

    [[ -n "$sc" ]] || die "No usable StorageClass"

    for claim in rag-shared-pvc ila-profile-pvc ila-engagement-pvc ila-booking-pvc; do
        if ! has pvc "$claim"; then

            size=128Mi
            [[ "$claim" != rag-shared-pvc ]] || size=2Gi

            cat <<YAML | "${K[@]}" apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $claim
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: "$sc"
  resources:
    requests:
      storage: $size
YAML
        fi
    done

    echo '===== NONINTERACTIVE CONFIGURATION ====='

    if ! has configmap ila-ops-config; then
        "${K[@]}" create cm ila-ops-config \
            --from-literal=ILA_PUBLIC_ORIGIN= \
            --from-literal=GOOGLE_REDIRECT_URI= \
            --from-literal=ILA_COOKIE_SECURE=true \
            --from-literal=GOOGLE_CALENDAR_ID=primary \
            --from-literal=ILA_START_HOUR=9 \
            --from-literal=ILA_END_HOUR=17 \
            --from-literal=ILA_SESSION_MINUTES=30 \
            --from-literal=ILA_HORIZON_DAYS=14 \
            --from-literal=ILA_BUFFER_MINUTES=0 \
            --from-literal=ILA_NOTICE_MINUTES=30
    fi

    if ! has secret ila-ops-secrets; then
        python3 -c 'import secrets;print(secrets.token_hex(32),end="")' > "$work/audit"

        secret ila-ops-secrets \
            --from-literal=ILA_PIN_HASH= \
            --from-literal=ILA_OWNER_EMAIL=gachagokimani@gmail.com \
            --from-literal=ILA_SMTP_APP_PASSWORD= \
            --from-file=ILA_AUDIT_KEY="$work/audit"
    fi

    if ! has secret ila-google-oauth; then
        secret ila-google-oauth \
            --from-literal=GOOGLE_CLIENT_ID= \
            --from-literal=GOOGLE_CLIENT_SECRET=
    fi

    if ! has secret ila-internal; then
        python3 -c 'import secrets;print(secrets.token_hex(32),end="")' > "$work/internal"

        secret ila-internal --from-file=ILA_INTERNAL_KEY="$work/internal"
    fi

    if ! has configmap ai-stack-config; then
        "${K[@]}" create cm ai-stack-config \
            --from-literal=UPLOAD_DIR=/shared/uploads \
            --from-literal=CHAT_DIR=/shared/chats \
            --from-literal=KB_FILE=/shared/kb/knowledge_base.json \
            --from-literal=PROPOSALS_FILE=/shared/kb/proposals_offers.json \
            --from-literal=ADMIN_ALLOWED_IDS=Gachagokimani,gachagokimani@gmail.com
    fi

    if ! has secret ai-stack-secrets; then
        python3 -c 'import secrets;print(secrets.token_hex(32),end="")' > "$work/jwt"

        secret ai-stack-secrets \
            --from-literal=DATABASE_URL= \
            --from-literal=OAUTH_CLIENT_ID= \
            --from-literal=OAUTH_CLIENT_SECRET= \
            --from-file=RBAC_JWT_SECRET="$work/jwt"
    fi

    if ! has secret ila-searxng-config; then
        python3 - <<'SEARCH' > "$work/settings.yml"
import secrets
print("use_default_settings: true")
print("server:")
print("  secret_key: "+secrets.token_hex(32))
print("  limiter: false")
print("search:")
print("  formats: [html, json]")
SEARCH

        secret ila-searxng-config --from-file=settings.yml="$work/settings.yml"
    fi

# ILA_CONFIGURATION_BEGIN
change_origin=false
if arg --configure-origin "$@"; then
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
if [[ -n "$origin" ]]; then echo "Google redirect URI: $origin/api/booking/google/callback"; fi
if arg --configure-admin "$@"; then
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
if arg --configure-google "$@"; then
  echo 'Enable Calendar API and create a Google OAuth web application with the redirect URI above.'
  read -rp 'Google OAuth client ID (Enter if not ready): ' cid </dev/tty
  cs=""
  if [[ -n "$cid" ]]; then read -rsp 'Google OAuth client secret: ' cs </dev/tty; echo; [[ -n "$cs" ]] || exit 1; fi
  printf %s "$cid" > "$work/cid"; printf %s "$cs" > "$work/cs"
  unset cid cs
  secret ila-google-oauth --from-file=GOOGLE_CLIENT_ID="$work/cid" --from-file=GOOGLE_CLIENT_SECRET="$work/cs"
fi
# ILA_CONFIGURATION_END

    echo '===== PACKAGING LOCAL SOURCE ====='

    tar -czf "$work/app.tar.gz" \
        requirements-lean.txt app/*.py app/data/profile.json \
        app/index.html app/static public

    [[ "$(wc -c < "$work/app.tar.gz")" -lt 900000 ]] ||
        die "Source bundle too large"

    src="ila-source-$(sha256sum "$work/app.tar.gz" | cut -c1-16)"

    if ! has cm "$src"; then
        "${K[@]}" create cm "$src" --from-file=app.tar.gz="$work/app.tar.gz"
    fi

    # CRITICAL: select the original corrected source explicitly.
    java_source="services/spring-indexer/IndexerApplication.java"

    grep -q 'catch (Exception' "$java_source" ||
        die "Incorrect Java indexer selected"

    build="$(cat \
        services/dotnet-upload/Program.cs \
        services/dotnet-upload/TranscriptPdf.cs \
        services/dotnet-upload/PdfUpload.csproj \
        services/dotnet-rbac/Program.cs \
        services/dotnet-rbac/Rbac.csproj \
        services/ila-booking/Program.cs \
        services/ila-booking/Booking.csproj \
        "$java_source" \
        deploy/ila-seven-backends.json |
        sha256sum | cut -c1-16)"

    service_source="ila-services-$build"
    job="ila-build-$build"

    if ! has cm "$service_source"; then
        "${K[@]}" create cm "$service_source" \
            --from-file=pdf.cs=services/dotnet-upload/Program.cs \
            --from-file=TranscriptPdf.cs=services/dotnet-upload/TranscriptPdf.cs \
            --from-file=pdf.csproj=services/dotnet-upload/PdfUpload.csproj \
            --from-file=rbac.cs=services/dotnet-rbac/Program.cs \
            --from-file=rbac.csproj=services/dotnet-rbac/Rbac.csproj \
            --from-file=booking.cs=services/ila-booking/Program.cs \
            --from-file=booking.csproj=services/ila-booking/Booking.csproj \
            --from-file=IndexerApplication.java="$java_source"
    fi

    kubectl apply -f deploy/ila-ops-rbac.yaml

    if has deployment rag-frontend; then
        "${K[@]}" scale deployment/rag-frontend --replicas=0

        if [[ -n "$("${K[@]}" get pods -l app=rag-frontend -o name)" ]]; then
            "${K[@]}" wait --for=delete pod \
                -l app=rag-frontend --timeout=180s
        fi
    fi

    echo '===== DEPLOYING ALL SIX BACKENDS CONCURRENTLY ====='

    kubectl apply -f deploy/ila-llama.yaml

    "${K[@]}" scale deployment/llama-server --replicas=1

    if has job "$job"; then
        failed="$("${K[@]}" get job "$job" \
            -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')"

        if [[ "$failed" == True ]]; then
            "${K[@]}" delete job "$job" --wait=true
        fi
    fi

    sed \
        -e "s/__BUILD__/$build/g" \
        -e "s/__SERVICE_SOURCE__/$service_source/g" \
        deploy/ila-seven-backends.json |
        kubectl apply -f -

    echo '===== WAITING FOR .NET PUBLISH ====='

    deadline=$((SECONDS + 1200))

    while true; do
        complete="$("${K[@]}" get job "$job" \
            -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}')"

        failed="$("${K[@]}" get job "$job" \
            -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')"

        [[ "$complete" != True ]] || break

        if [[ "$failed" == True || "$SECONDS" -ge "$deadline" ]]; then
            "${K[@]}" logs "job/$job" --tail=100 || true
            die "Build failed or timed out"
        fi

        sleep 5
    done

    "${K[@]}" logs "job/$job" --tail=15

    if arg --configure-google "$@" || arg --configure-origin "$@"; then
        "${K[@]}" rollout restart deployment/ila-booking-dotnet
    fi

    backends=(
        llama-server
        searxng
        pdf-ingest-dotnet
        rbac-sso-dotnet
        doc-indexer-spring
        ila-booking-dotnet
    )

    endpoints_ready() {
        local name="$1"

        for attempt in {1..30}; do
            if "${K[@]}" get endpointslices \
                -l "kubernetes.io/service-name=$name" -o json |
                python3 -c '
import json,sys
d=json.load(sys.stdin)
sys.exit(0 if any(
    e.get("conditions",{}).get("ready") is True
    for i in d.get("items",[]) for e in i.get("endpoints",[])
) else 1)
'; then
                echo "PASS: $name endpoint ready"
                return 0
            fi

            sleep 2
        done

        die "No ready endpoint for $name"
    }

    echo '===== BACKEND READINESS ====='

    for name in "${backends[@]}"; do
        if ! "${K[@]}" rollout status deployment/"$name" --timeout=600s; then
            "${K[@]}" logs deployment/"$name" --tail=80 || true
            "${K[@]}" logs deployment/"$name" --previous --tail=80 || true
            die "$name rollout failed"
        fi

        endpoints_ready "$name"
    done

    "${K[@]}" delete job "$job" --wait=true

    echo '===== ALL SIX BACKENDS HEALTHY: STARTING UI LAST ====='

    sed "s/__SOURCE__/$src/g" deploy/ila-gateway-v2.yaml |
        kubectl apply -f -

    "${K[@]}" scale deployment/rag-frontend --replicas=1

    "${K[@]}" rollout status deployment/rag-frontend --timeout=600s
    endpoints_ready rag-frontend

    for claim in rag-shared-pvc ila-profile-pvc ila-engagement-pvc ila-booking-pvc; do
        "${K[@]}" wait --for=jsonpath='{.status.phase}'=Bound \
            pvc/"$claim" --timeout=180s
    done

    echo '===== KUBERNETES RBAC ====='

    identity=(
        --as=system:serviceaccount:ai-stack:ila-ops-reader
        --as-group=system:serviceaccounts
        --as-group=system:serviceaccounts:ai-stack
        --as-group=system:authenticated
    )

    permission() {
        local expected="$1"
        shift

        local result

        result="$(kubectl auth can-i "$@" -n "$NS" \
            "${identity[@]}" 2>/dev/null || true)"

        [[ "$result" == "$expected" ]] ||
            die "RBAC verification failed: $* -> $result"

        echo "PASS: $* -> $result"
    }

    for kind in pods services persistentvolumeclaims deployments.apps nodes; do
        permission yes get "$kind"
        permission yes list "$kind"
    done

    permission no get secrets
    permission no list secrets
    permission no delete pods
    permission no patch deployments.apps
    permission no create pods --subresource=exec

    echo '===== INTEGRATED ILA ACCEPTANCE TESTS ====='

    "${K[@]}" exec -i deploy/rag-frontend -- python - <<'VERIFY'
import json
import os
import re
import uuid
import sqlite3
import hmac
import hashlib
import urllib.request
import urllib.error
from pathlib import Path
from html.parser import HTMLParser

base = "http://127.0.0.1:8000"
session = uuid.uuid4().hex

def request(path, body=None, allowed=(200,), headers=None):
    url = path if path.startswith("http") else base+path
    h = {"Content-Type":"application/json","X-ILA-Session":session}
    h.update(headers or {})
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode() if body is not None else None,
        headers=h
    )
    try:
        with urllib.request.urlopen(req,timeout=90) as r:
            status,data=r.status,r.read()
    except urllib.error.HTTPError as e:
        status,data=e.code,e.read()

    assert status in allowed,(path,status,allowed)
    return data

def get(path):
    return json.loads(request(path))

def chat(q):
    return json.loads(request("/api/chat",{"query":q,"history":[]}))

def norm(s):
    return re.sub(r"\s+"," ",s).strip().casefold()

for service in (
    "llama-server","searxng","pdf-ingest-dotnet",
    "rbac-sso-dotnet","doc-indexer-spring","ila-booking-dotnet"
):
    path="/" if service=="searxng" else "/health"
    request(f"http://{service}:8080{path}")
    print("PASS: Service connectivity",service)

p=get("/api/profile")
revision=p["revision"]
experience=[r for r in p["records"] if r["category"]=="experience"]

assert experience

for record in experience:
    company=re.split(r"\s+[—–-]\s+",record["topic"],maxsplit=1)[0]
    answer=chat(f"What did Brighton do at {company}?")

    assert answer["mode"]=="profile",company
    assert answer["profile_revision"]==revision,company
    assert norm(record["content"]) in norm(answer["answer"]),company

    print("PASS:",record["topic"])
    print(answer["answer"])

topics=re.sub(r"[^a-z0-9]","",
              " ".join(r["topic"] for r in experience).lower())

assert "howam" in topics
assert "journeypalette" in topics or "journeypallette" in topics

helm=chat("What is a Helm chart?")
assert helm["mode"]=="reference"
assert "kubernetes" in helm["answer"].lower()
assert "template" in helm["answer"].lower()

general=chat("What is photosynthesis?")
assert general["mode"] not in ("profile","degraded")
assert any(x in general["answer"].lower() for x in ("plant","light","chlorophyll"))

print("PASS: ILA grounded responses and general inference")

assert request("/api/cv/download").startswith(b"%PDF")

pdf=request("/api/transcript/pdf",{"messages":[
    {"role":"user","text":"Tell me about ILA."},
    {"role":"assistant","text":"ILA is a portfolio concierge."}
]})

assert pdf.startswith(b"%PDF") and pdf.rstrip().endswith(b"%%EOF")

print("PASS: CV and .NET transcript PDF")

for path in (
    "/api/admin/me","/api/admin/resources","/api/admin/engagements",
    "/api/admin/stream","/api/admin/calendar"
):
    request(path,allowed=(401,403))

payload={"record":experience[0],"expected_revision":revision+1}

request("/api/profile/approve",payload,allowed=(401,403))
request("/api/profile/propose",{
    **payload,"instruction":"Authorization test"
},allowed=(401,403))

request("/api/admin/documents/index",{},allowed=(401,403))
request("/api/admin/documents/upload",{},allowed=(401,403))

request("http://rbac-sso-dotnet:8080/api/rbac/authorize",allowed=(401,))

request(
    "http://rbac-sso-dotnet:8080/api/rbac/authorize",
    allowed=(403,),
    headers={"X-ILA-Internal-Key":os.environ["ILA_INTERNAL_KEY"]}
)

request("http://pdf-ingest-dotnet:8080/api/analytics",allowed=(401,))
request("http://ila-booking-dotnet:8080/status",allowed=(401,))

class Editor(HTMLParser):
    hidden=False
    def handle_starttag(self,tag,attrs):
        a=dict(attrs)
        if a.get("id")=="profile-editor":
            self.hidden="hidden" in a

editor=Editor()
editor.feed(request("/").decode())
assert editor.hidden

assert get("/api/profile")["revision"]==revision
assert json.loads(Path("/data/profile.json").read_text())["revision"]==revision

sid=hmac.new(
    os.environ["ILA_AUDIT_KEY"].encode(),session.encode(),hashlib.sha256
).hexdigest()[:16]

with sqlite3.connect("/ops/operations.sqlite3") as db:
    count=db.execute(
        "SELECT count(*) FROM events WHERE session=?",(sid,)
    ).fetchone()[0]

assert count>=len(experience)

print("PASS: Owner RBAC and persistent profile/engagement storage")

request("/api/booking/availability",allowed=(200,503))

print("PASS: Booking runtime reachable; provider configuration may be pending")
print("ALL AUTOMATED ACCEPTANCE TESTS PASSED")
VERIFY

    echo '===== FINAL SEVEN-SERVICE STATUS ====='

    "${K[@]}" get deployments,pods,services,pvc -o wide

    kubectl top nodes || true
    "${K[@]}" top pods --containers || true

    echo '===== ILA READY ====='
    echo 'Killercoda Traffic port: 30882'
    echo 'Google and email OTP configuration deferred.'
)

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
    --clean|--killercoda|--web) shift ;;
    --configure-origin|--configure-admin|--configure-google) DEPLOY_ARGS+=("$1"); shift ;;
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
