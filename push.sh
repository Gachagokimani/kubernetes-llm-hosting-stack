#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(git rev-parse --show-toplevel)"

git diff --quiet && git diff --cached --quiet || {
    echo "Commit changes first."
    exit 1
}

git push origin HEAD
