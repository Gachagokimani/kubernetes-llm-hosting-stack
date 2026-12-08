#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(git rev-parse --show-toplevel)"

BRANCH="$(git branch --show-current)"

if [[ "$BRANCH" != "main" ]]; then
    echo "ERROR: Expected main branch; found $BRANCH"
    exit 1
fi

echo "===== CONFIGURING GIT IDENTITY ====="

git config --local user.name "Gachagokimani"
git config --local user.email "gachagokimani@gmail.com"

echo "Git author: $(git config user.name)"
echo "Git email:  $(git config user.email)"

echo
echo "===== VALIDATING SOURCE ====="

for f in a.sh upgrade-ila.sh app/rag_app.py app/cv_generator.py \
         app/index.html requirements.txt manifests/ai-stack.yaml; do
    [[ -f "$f" ]] || {
        echo "ERROR: Missing $f"
        exit 1
    }
done

bash -n a.sh
bash -n upgrade-ila.sh
python3 - <<'PY'
from pathlib import Path

for name in ("app/rag_app.py", "app/cv_generator.py"):
    compile(Path(name).read_text(encoding="utf-8"), name, "exec")

print("Python syntax validation passed.")
PY

git diff --check

echo
echo "===== STAGING ILA CHANGES ====="

git add \
    a.sh \
    push.sh \
    upgrade-ila.sh \
    app/rag_app.py \
    app/cv_generator.py \
    app/index.html \
    requirements.txt \
    manifests/ai-stack.yaml

git status --short

if ! git diff --cached --quiet; then
    git commit -m "Improve ILA portfolio assistant and add CV download"
else
    echo "No new changes to commit."
fi

echo
echo "===== GITHUB AUTHENTICATION ====="
echo "Repository: $(git remote get-url origin)"
echo "Username: Gachagokimani"
echo "Email: gachagokimani@gmail.com"
echo
echo "Create a GitHub PAT with repository Contents read/write access."
echo "Do NOT paste your PAT into this chat."

read -rsp "Paste your GitHub PAT (input hidden): " GITHUB_PAT
echo

if [[ -z "$GITHUB_PAT" ]]; then
    echo "ERROR: Empty token."
    exit 1
fi

ASKPASS="$(mktemp)"
chmod 700 "$ASKPASS"

cleanup() {
    unset GITHUB_PAT
    rm -f "$ASKPASS"
}
trap cleanup EXIT

cat > "$ASKPASS" <<'ASK'
#!/bin/sh
case "$1" in
    *Username*)
        printf '%s\n' "Gachagokimani"
        ;;
    *Password*)
        printf '%s\n' "$GITHUB_PAT"
        ;;
    *)
        printf '\n'
        ;;
esac
ASK

echo
echo "===== PUSHING TO GITHUB ====="

GIT_ASKPASS="$ASKPASS" \
GITHUB_PAT="$GITHUB_PAT" \
GIT_TERMINAL_PROMPT=0 \
git -c credential.helper= push origin "$BRANCH"

unset GITHUB_PAT

echo
echo "===== APPLYING FRONTEND MANIFEST ====="

kubectl apply -f manifests/ai-stack.yaml

echo
echo "===== RESTARTING FRONTEND ====="

kubectl rollout restart deployment/rag-frontend -n ai-stack

kubectl rollout status deployment/rag-frontend \
    -n ai-stack --timeout=300s

echo
echo "===== FINAL STATUS ====="

kubectl get pods -n ai-stack
git status --short

echo
echo "SUCCESS: Changes pushed and frontend rollout completed."
