# ILA — lean Kubernetes deployment

Run bash deploy-ila.sh from Killercoda.

UI NodePort: 30882.

The gateway reads a versioned profile on ila-profile-pvc and
generates a fresh CV.

Technical queries and owner drafts use llama.cpp.
Career responses do not depend on model inference.

The original .NET, Java and SearXNG source remains in Git.
Those deployments are scaled down in lean mode.

Use the separate ILA owner token only through a trusted HTTPS UI.

Back up approved profile data before the disposable cluster resets:

    kubectl -n ai-stack exec deploy/rag-frontend -- cat /data/profile.json > profile-backup.json

Do not apply legacy full-stack manifests over the lean deployment.
