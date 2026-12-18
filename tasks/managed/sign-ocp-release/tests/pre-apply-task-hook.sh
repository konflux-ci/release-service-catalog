#!/usr/bin/env bash
set -euo pipefail
kubectl create configmap ocp-test-signing --dry-run=client -o yaml \
  --from-literal=SIG_KEY_NAME=redhate2etesting \
  --from-literal=KERBEROS_KEYTAB_SECRET=test-keytab \
  --from-literal=KERBEROS_KEYTAB=keytab \
  --from-literal=KERBEROS_PRINCIPAL=signer@EXAMPLE.COM | kubectl apply -f -
