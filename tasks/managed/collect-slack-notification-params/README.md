# collect-slack-notification-params

Tekton task that collects the Slack configuration from the release resources and builds a notification from the
Release resource. The data of the collectors, the Release, the ReleasePlan and the ReleasePlanAdmission are read
directly from the cluster and merged with the same precedence collect-data uses, so the task has no dependency
on the collect-data results and can run in a pipeline finally block. The application named in the message and
in its links is read from the Snapshot being released. A formatted message is emitted as a task result for
downstream tasks to use.

## Parameters

| Name                 | Description                                                                             | Optional | Default value                                                      |
|----------------------|-----------------------------------------------------------------------------------------|----------|--------------------------------------------------------------------|
| release              | Namespace/name of the Release resource                                                  | No       | -                                                                  |
| releasePlan          | Namespace/name of the ReleasePlan resource                                              | No       | -                                                                  |
| releasePlanAdmission | Namespace/name of the ReleasePlanAdmission resource                                     | No       | -                                                                  |
| snapshot             | Namespace/name of the Snapshot resource. Defaults to the Snapshot the Release refers to | Yes      | ""                                                                 |
| hacUrl               | Root URL of HAC UI (hybrid access console)                                              | Yes      | https://console.redhat.com/preview/application-pipeline/workspaces |
| caTrustConfigMapName | The name of the ConfigMap to read CA bundle data from                                   | Yes      | trusted-ca                                                         |
| caTrustConfigMapKey  | The name of the key in the ConfigMap that contains the CA bundle data                   | Yes      | ca-bundle.crt                                                      |
