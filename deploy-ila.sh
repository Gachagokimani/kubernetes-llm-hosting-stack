#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

NS=ai-stack
work="$(mktemp -d)"

trap 'rm -rf "$work"' EXIT

kubectl create namespace "$NS" \
    --dry-run=client -o yaml | kubectl apply -f -

echo "===== CONFIGURING PERSISTENT STORAGE ====="

if ! kubectl -n "$NS" get pvc ila-profile-pvc >/dev/null 2>&1; then

    SC="$(kubectl get storageclass -o json | python3 -c '
import json,sys
print(next((
    x["metadata"]["name"]
    for x in json.load(sys.stdin)["items"]
    if x["metadata"].get("annotations",{}).get(
        "storageclass.kubernetes.io/is-default-class"
    ) == "true"
),""))
')"

    if [[ -z "$SC" ]]; then

        NODE="$(kubectl get nodes -o json | python3 -c '
import json,sys
print(next((
    n["metadata"]["labels"]["kubernetes.io/hostname"]
    for n in json.load(sys.stdin)["items"]
    if not n.get("spec",{}).get("unschedulable")
    and not any(
        t.get("effect") in ("NoSchedule","NoExecute")
        for t in n.get("spec",{}).get("taints",[])
    )
    and any(
        c.get("type")=="Ready" and c.get("status")=="True"
        for c in n.get("status",{}).get("conditions",[])
    )
),""))
')"

        [[ -n "$NODE" ]] || {
            echo "No schedulable node for local PV."
            exit 1
        }

        if kubectl get pv ila-profile-killercoda >/dev/null 2>&1; then
            echo "Retained PV exists without its PVC. Inspect it before reclaiming."
            exit 1
        fi

        cat <<YAML | kubectl apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: ila-profile-killercoda
spec:
  capacity:
    storage: 128Mi
  accessModes:
  - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  claimRef:
    namespace: ai-stack
    name: ila-profile-pvc
  hostPath:
    path: /var/lib/ila/profile
    type: DirectoryOrCreate
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values: ["$NODE"]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ila-profile-pvc
  namespace: ai-stack
spec:
  storageClassName: ""
  volumeName: ila-profile-killercoda
  accessModes:
  - ReadWriteOnce
  resources:
    requests:
      storage: 128Mi
YAML

    else

        cat <<YAML | kubectl apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ila-profile-pvc
  namespace: ai-stack
spec:
  storageClassName: "$SC"
  accessModes:
  - ReadWriteOnce
  resources:
    requests:
      storage: 128Mi
YAML

    fi
fi

echo "===== CONFIGURING ILA OWNER SECRET ====="

if ! kubectl -n "$NS" get secret ila-admin >/dev/null 2>&1; then

    python3 -c '
import secrets,sys
sys.stdout.write(secrets.token_urlsafe(32))
' > "$work/token"

    chmod 600 "$work/token"

    kubectl -n "$NS" create secret generic ila-admin \
        --from-file=token="$work/token"

    rm -f "$work/token"
fi

echo "===== BUNDLING LOCAL APPLICATION SOURCE ====="

tar -czf "$work/app.tar.gz" \
    requirements-lean.txt \
    app/rag_app.py \
    app/profile_store.py \
    app/concierge.py \
    app/cv_generator.py \
    app/data/profile.json \
    app/index.html \
    app/static/design-system.css \
    app/static/ila.js \
    public

[[ "$(wc -c < "$work/app.tar.gz")" -lt 700000 ]] || {
    echo "Application bundle exceeds safe ConfigMap size."
    exit 1
}

CM="ila-source-$(sha256sum "$work/app.tar.gz" | cut -c1-16)"

if ! kubectl -n "$NS" get cm "$CM" >/dev/null 2>&1; then
    kubectl -n "$NS" create cm "$CM" \
        --from-file=app.tar.gz="$work/app.tar.gz"
fi

echo "===== RELEASING MEMORY FROM OPTIONAL SERVICES ====="

for d in \
    searxng \
    pdf-ingest-dotnet \
    rbac-sso-dotnet \
    doc-indexer-spring
do
    if kubectl -n "$NS" get deploy "$d" >/dev/null 2>&1; then

        kubectl -n "$NS" scale deploy "$d" --replicas=0

    fi
done

echo "===== MIGRATING OLD CORE DEPLOYMENTS ====="

for d in rag-frontend llama-server; do

    if kubectl -n "$NS" get deploy "$d" >/dev/null 2>&1; then

        mode="$(kubectl -n "$NS" get deploy "$d" \
            -o jsonpath='{.spec.template.metadata.labels.ila-mode}')"

        if [[ "$mode" != lean ]]; then
            kubectl -n "$NS" delete deploy "$d" \
                --wait=true \
                --timeout=120s
        fi
    fi
done

echo "===== PHASE 1: FASTAPI AND PROFILE STORAGE ====="

sed "s/__SOURCE__/$CM/g" deploy/ila-gateway.yaml \
    | kubectl apply -f -

kubectl -n "$NS" rollout restart deployment/rag-frontend

if ! kubectl -n "$NS" rollout status \
    deployment/rag-frontend --timeout=480s
then
    kubectl -n "$NS" get pods -o wide
    kubectl -n "$NS" logs deploy/rag-frontend --tail=100 || true
    exit 1
fi

echo "===== LIVE PROFILE AND CV TEST ====="

kubectl -n "$NS" exec deploy/rag-frontend -- python -c '
import json,urllib.request

u="http://127.0.0.1:8000"

q=urllib.request.Request(
    u+"/api/chat",
    data=json.dumps({
        "query":"What did Brighton build at Safaricom?"
    }).encode(),
    headers={"Content-Type":"application/json"}
)

result=json.load(urllib.request.urlopen(q,timeout=10))

assert result["mode"]=="profile", result
assert "Safaricom" in result["answer"], result

assert urllib.request.urlopen(
    u+"/api/cv/download"
).read(4)==b"%PDF"

print("PASSED: live concierge and CV generation")
print(result["answer"])
'

echo "===== PHASE 2: LLAMA.CPP INFERENCE ====="

kubectl apply -f deploy/ila-llama.yaml

if ! kubectl -n "$NS" rollout status \
    deployment/llama-server --timeout=600s
then
    kubectl -n "$NS" get pods -o wide
    kubectl -n "$NS" logs deploy/llama-server --tail=100 || true

    echo "Profile and CV remain available; inference is not ready."
    exit 1
fi

echo "===== LIVE LLM INFERENCE TEST ====="

kubectl -n "$NS" exec deploy/rag-frontend -- python -c '
import json,urllib.request

q=urllib.request.Request(
    "http://127.0.0.1:8000/api/chat",
    data=json.dumps({
        "query":"What is a Helm chart?"
    }).encode(),
    headers={"Content-Type":"application/json"}
)

r=json.load(urllib.request.urlopen(q,timeout=90))

assert r["mode"]=="llm",r

print("PASSED: live llama.cpp inference")
print(r["answer"])
'

echo "===== FINAL CLUSTER STATUS ====="

kubectl -n "$NS" get pods,svc,pvc -o wide

kubectl top nodes 2>/dev/null || true
kubectl top pods -n "$NS" 2>/dev/null || true

echo
echo "ILA DEPLOYED SUCCESSFULLY"
echo "Killercoda Traffic port: 30882"
echo
echo "Retrieve owner token privately:"
echo "kubectl -n ai-stack get secret ila-admin -o jsonpath='{.data.token}' | base64 -d; echo"
