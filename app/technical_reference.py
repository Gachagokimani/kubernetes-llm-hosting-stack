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
