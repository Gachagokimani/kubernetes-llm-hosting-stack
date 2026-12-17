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
