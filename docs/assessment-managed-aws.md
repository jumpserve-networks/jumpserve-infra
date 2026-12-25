# Managed AWS experiments for hosted assessments

Hosted uploads can also use registered Systems Manager Automation runbooks.
Each runbook supplies the measurement procedure and an IAM role for the AWS
APIs it needs. Services can be added without a coordinator code change.

Use a dedicated commercial AWS **member account** for managed test resources.
Deploy [assessment-managed-aws-access.json](../assessment-managed-aws-access.json)
in both that account and the coordinator account with the same
`ExperimentAccountId` and named-IAM capability. The coordinator gets access
to assume the dedicated member account's Automation client role. Install the
first capability with [assessment-managed-s3-roundtrip.json](../assessment-managed-s3-roundtrip.json)
in the chosen Region of the experiment account with the same account parameter
and named-IAM capability.
That stack provides the `JumpServeExperiment-S3RoundTrip` document and an IAM
role limited to its temporary buckets and test object.

From the experiment account, describe the installed SSM document in its
Region. Use the numeric `DocumentVersion` and the AWS-reported `Hash` with
`HashType` equal to `Sha256`. Put a coordinator-owned JSON file at the path
configured by `JUMPSERVE_AWS_RUNBOOK_CATALOG` in the uploaded assessment
service's environment. The JSON object's `account` is the experiment account
ID as a string. Its `capabilities` is a list of objects with these fields.

| Field | S3 capability value |
| --- | --- |
| `capability` | `S3RoundTrip` |
| `revision` | Exact installed numeric document version as a string |
| `document_sha256` | AWS-reported SHA-256 in lowercase hexadecimal |
| `regions` | Array of Regions with that exact installed version and hash |
| `inputs` | `["InputBytes"]` |
| `services` | `["s3"]` |

Use separate entries for Regions where the same capability has different
document hashes or revision numbers. Each capability appears once per Region.

Each registered document is named `JumpServeExperiment-<capability>`. Pin its
numeric version, use an immutable workload role in the experiment account
under `JumpServeExperimentWorkload-*`, and accept the coordinator parameters
`JumpServeAssessment`, `JumpServeRequest`, and `JumpServeExpiresAt`. Accept
worker parameters only under explicit `Input…` names and validate them as data.
Use the request identity to tag or name the resources it owns. Configure
bounded provider calls and runbook steps, follow the lease deadline, and
implement teardown on failure and cancellation. Publish measurement outputs
as `Observe.<name>` and emit `Cleanup.Verified` as the string `true` only after
the service confirms cleanup. Provide service-side expiration or independent
reconciliation for resources that can outlive cancellation. Verify this
lifecycle on the dedicated account before publishing a capability.

The coordinator retains the request and execution ID before accepting
measurements. If the start outcome is unknown, reconcile it in Systems
Manager using the document and recorded request identity before any retry.
AWS does not make every service available in every Region. Enable and qualify
each required service and Region on the experiment account.
