# send-slack-notification

Sends a message to Slack through an incoming webhook. The task reads nothing from the data directory and takes
part in no trusted artifact handoff, so it can run on its own in a pipeline finally block.

The task builds the message from release and releasePlan, read directly from the cluster, so the links come
from a finished Release status. secretName cannot be discovered that way: a pod mounts its Secret volume by
a name that must exist before the task starts, so it arrives as a parameter.

The task never fails. It runs after a release has already failed, so raising here would replace the real
failure with a notification failure; a missing Secret or an unreadable Release is logged and skipped.

## Parameters

| Name                 | Description                                                                                                                                                                                     | Optional | Default value |
|----------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------|---------------|
| tasksStatus          | Aggregate status of the pipeline's tasks, shown in the message. Only available in a finally task                                                                                                | No       | -             |
| secretName           | Name of secret which contains authentication token for app                                                                                                                                      | No       | -             |
| secretKeyName        | Name of key within secret which contains webhook URL                                                                                                                                            | No       | -             |
| release              | Namespace/name of the Release resource the message describes                                                                                                                                    | No       | -             |
| releasePlan          | Namespace/name of the ReleasePlan, naming the application shown in the message and in its release link                                                                                          | Yes      | ""            |
| konfluxUiUrl         | Root URL the Konflux UI serves namespaces under, so it ends in /ns. Empty by default, which builds no links: the root is per cluster, and a wrong link in a failure alert is worse than no link | Yes      | ""            |
| caTrustConfigMapName | The name of the ConfigMap to read CA bundle data from                                                                                                                                           | Yes      | trusted-ca    |
| caTrustConfigMapKey  | The name of the key in the ConfigMap that contains the CA bundle data                                                                                                                           | Yes      | ca-bundle.crt |
