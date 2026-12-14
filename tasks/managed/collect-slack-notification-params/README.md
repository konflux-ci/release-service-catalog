# collect-slack-notification-params

Tekton task that collects the name and key of the Slack webhook Secret for send-slack-notification.

The Release, ReleasePlan and ReleasePlanAdmission are read directly from the cluster and their data merged
with the precedence collect-data uses, so the task does not depend on the collect-data results and can run
as a root task that still reports failures in or before it.

Only the Secret name and key are collected; send-slack-notification builds the message itself. The task
never fails: on error the results are empty, which skips the sender through its when expression.

## Parameters

| Name                 | Description                                         | Optional | Default value |
|----------------------|-----------------------------------------------------|----------|---------------|
| release              | Namespace/name of the Release resource              | No       | -             |
| releasePlan          | Namespace/name of the ReleasePlan resource          | No       | -             |
| releasePlanAdmission | Namespace/name of the ReleasePlanAdmission resource | No       | -             |
