#!/usr/bin/env bash

set -x

# Install the CRDs and the RBAC so the task can read the Release and the
# ReleasePlan it builds the message from
.github/scripts/install_crds.sh
kubectl apply -f .github/resources/crd_rbac.yaml

# Create a dummy slack-notification-secret secret (and delete it first if it exists)
kubectl delete secret my-secret --ignore-not-found

kubectl create secret generic my-secret --from-literal=my-team=ABCDEF
