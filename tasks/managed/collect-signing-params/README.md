# collect-signing-params

Tekton task to collect Konflux configuration parameters related to signing
using cosign. The task attempts to read the "cluster-config" ConfigMap in
the "konflux-info" namespace to extract keyless signing parameters, and
extracts the attestation verification public key from the
EnterpriseContractPolicy JSON (falling back to defaultPublicKey if absent).

In case the ConfigMap is not found, the task will output empty strings for
ConfigMap parameters (with enableKeylessSigning set to "false"), allowing
the pipeline to continue without keyless signing parameters.

## Parameters

| Name                     | Description                                                                       | Optional | Default value  |
|--------------------------|-----------------------------------------------------------------------------------|----------|----------------|
| configMapName            | The name of the ConfigMap to read signing parameters from                         | Yes      | cluster-config |
| configMapNamespace       | The namespace where the ConfigMap is located                                      | Yes      | konflux-info   |
| enterpriseContractPolicy | JSON representation of the EnterpriseContractPolicy to extract publicKey from     | Yes      | ""             |
| defaultPublicKey         | Fallback public key used when EnterpriseContractPolicy does not specify publicKey | Yes      | ""             |
| caTrustConfigMapName     | The name of the ConfigMap to read CA bundle data from                             | Yes      | trusted-ca     |
| caTrustConfigMapKey      | The name of the key in the ConfigMap that contains the CA bundle data             | Yes      | ca-bundle.crt  |
