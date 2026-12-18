#!/usr/bin/env bash
set -Eeuo pipefail
set +x

cd "$(git rev-parse --show-toplevel)"

git config --local user.name "Gachagokimani"
git config --local user.email "gachagokimani@gmail.com"

if [[ "$(git branch --show-current)" != "main" ]]; then
    echo "ERROR: Expected main branch."
    exit 1
fi

echo "===== VALIDATING SOURCE ====="
git diff --check
git diff --cached --check

echo "===== STAGING CHANGES ====="
git add -u
git status --short

if ! git diff --cached --quiet; then
    git commit -m "${*:-ILA stack update $(date -u +'%Y-%m-%d %H:%M UTC')}"
else
    echo "No new tracked changes."
fi

echo "===== GITHUB AUTHENTICATION ====="

umask 077
AUTH="$(mktemp -d)"
trap 'rm -rf "$AUTH"' EXIT

read -rsp "GitHub PAT: " PAT </dev/tty
echo

test -n "$PAT"
printf '%s' "$PAT" > "$AUTH/pat"
unset PAT

cat > "$AUTH/askpass" <<'AUTH_SCRIPT'
#!/usr/bin/env bash
case "$1" in
    *Username*) printf '%s\n' "Gachagokimani" ;;
    *Password*) cat "$(dirname "$0")/pat" ;;
    *) exit 1 ;;
esac
AUTH_SCRIPT

chmod 700 "$AUTH/askpass"

echo "===== PUSHING SOURCE ====="

GIT_ASKPASS="$AUTH/askpass" \
GIT_TERMINAL_PROMPT=0 \
git -c credential.helper= push \
https://github.com/Gachagokimani/kubernetes-llm-hosting-stack.git \
HEAD:main

echo "===== PUSH SUCCESSFUL ====="
git log -1 --oneline
