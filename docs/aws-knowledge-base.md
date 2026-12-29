# The knowledge base on AWS

The local stack imitates S3 and SQS. This guide sets up the real ones: a bucket for the files, a queue that hears of every change, a queue for messages that keep failing, and the least permissions each process can work with. Where the containers run (ECS, EKS or a server) is up to you.

You need the AWS CLI, signed in to an account where you may create S3, SQS, KMS and IAM resources. All of it is in one template, [`deploy/aws/knowledge-base.yaml`](../deploy/aws/knowledge-base.yaml). `make check-aws` checks the template, and it has been created in an emulator, but not yet in a real account: try it in a test account first.

## Before you start

- **Never put payroll, HR or finance folders in this bucket.** The sensitive-data check is a second line of defence, not a reason to rely on it.
- **The original files stay in the bucket, unchecked.** Anyone who may read the bucket reads everything in them. Keep that list short.
- **Whoever may write under `knowledge/shared/` publishes to every team.** Give each team write access to its own `knowledge/teams/<team-slug>/` only.

## 1. Create the bucket and the queues

```sh
aws cloudformation deploy --stack-name switchyard-knowledge \
  --template-file deploy/aws/knowledge-base.yaml \
  --parameter-overrides BucketName=<a-name-unique-in-all-of-AWS> \
  --capabilities CAPABILITY_IAM

aws cloudformation describe-stacks --stack-name switchyard-knowledge \
  --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table
```

The bucket is private, versioned and encrypted with a key of its own, refuses unencrypted connections, and stays if the stack is deleted, as does the key. A second bucket, `<bucket>-access-log`, records for a year who read and wrote which file. The key costs about a dollar a month.

Whoever uploads files needs `s3:PutObject` on their folder, and `kms:GenerateDataKey` and `kms:Decrypt` on the key (output `FilesKeyArn`).

## 2. Give each process its permissions

Run `api` and `worker` under a role each (an ECS task role, or an EKS service account's role) and attach the policy from the outputs. No access keys are needed.

```sh
aws iam attach-role-policy --role-name <api-role>    --policy-arn <ApiPolicyArn>
aws iam attach-role-policy --role-name <worker-role> --policy-arn <WorkerPolicyArn>
```

## 3. Configure the service

Add a profile to the knowledge-base repo, `resources/config/configuration-<profile>.yaml`, as a copy of the `local` one, and start both processes with `PROFILE=<profile>`. Change:

| Key | Value |
|---|---|
| `aws.region` | the stack's region |
| `aws.endpoint_url` | `null`: the real AWS |
| `aws.bucket`, `aws.queue_url`, `aws.failed_queue_url` | the outputs `Bucket`, `QueueUrl` and `FailedQueueUrl` |
| `qdrant.url`, `team_manager.url`, `llm_gateway.url` | where these run |
| `protection.company_email_domains` | your own domains |

The secrets it needs are in the [knowledge-base README](https://github.com/switchyard-hq/knowledge-base#configuration); keep them in AWS Secrets Manager. PostgreSQL, Qdrant and `/metrics` must be reachable from inside your network only. Qdrant holds the checked text of every file: use an encrypted disk.

## 4. Try it

```sh
echo "The test canteen opens at eight." > canteen.txt
aws s3 cp canteen.txt s3://<bucket>/knowledge/shared/canteen.txt
curl https://<your-edge>/v1/knowledge/query -H "Authorization: Bearer <team-key>" \
  -H "Content-Type: application/json" -d '{"question": "When does the test canteen open?"}'
aws s3 rm s3://<bucket>/knowledge/shared/canteen.txt
```

If the answer does not come within a minute, look at the console's *Files* page: a file missing there was never reported (check the prefix `knowledge/`), a refused one says why.

## 5. Watch it

Scrape `/metrics` of both processes (the jobs `knowledge-base-api` and `knowledge-base-worker` in `deploy/prometheus/prometheus.yml`), set `ALERT_WEBHOOK_URL` for Grafana, and prove the alert once: stop the worker, upload a file, and wait. *A Switchyard service replica is down* comes after about 2 minutes, *Knowledge queue stuck* after 10 to 20. Then start the worker again.

## Bringing things back

| Lost | What to do |
|---|---|
| A file someone deleted or overwrote | Within 30 days (`OldVersionDays`), copy its old version back; it is processed like any upload |
| Qdrant's data | Restart both processes, then run `python -m knowledge_base check-all` in the worker's container |
| The PostgreSQL database | Delete the `passages` collection in Qdrant as well, restart both processes, then `check-all` |

### When files failed

After an outage, let the messages be tried again. This puts them back into the queue:

```sh
aws sqs start-message-move-task --source-arn <arn-of-the-failed-queue>
```

### When a file should never have been there

Deleting it takes it out of search within seconds, but **its old versions stay in the bucket for 30 days**. Remove those too:

```sh
aws s3api list-object-versions --bucket <bucket> --prefix "<key>" \
  --query '[Versions,DeleteMarkers][][].[Key,VersionId]' --output text
aws s3api delete-object --bucket <bucket> --key "<key>" --version-id "<version-id>"   # for each
```
