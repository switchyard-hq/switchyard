"""Creates the knowledge base's bucket and queues in the S3 and SQS emulator.

Run by the emulator's healthcheck, so it is safe to repeat. An AWS account
needs the same: the queue, its failed-message queue, and the bucket reporting
every created and removed file under knowledge/ to the queue. The address and
the credentials are the container's (compose.knowledge-base.yaml).
"""

import json

import boto3

BUCKET = "switchyard-knowledge"
QUEUE = "knowledge-files"

s3, sqs = boto3.client("s3"), boto3.client("sqs")


def create_queue(name: str, attributes: dict[str, str]) -> str:
    """Create a queue and return its ARN."""
    url = sqs.create_queue(QueueName=name, Attributes=attributes)["QueueUrl"]
    return sqs.get_queue_attributes(QueueUrl=url, AttributeNames=["QueueArn"])["Attributes"]["QueueArn"]


if BUCKET not in [bucket["Name"] for bucket in s3.list_buckets()["Buckets"]]:
    # A file that fails five times goes to the failed-message queue.
    redrive = {"deadLetterTargetArn": create_queue(f"{QUEUE}-failed", {}), "maxReceiveCount": "5"}
    report = {
        "QueueArn": create_queue(QUEUE, {"RedrivePolicy": json.dumps(redrive)}),
        "Events": ["s3:ObjectCreated:*", "s3:ObjectRemoved:*"],
        "Filter": {"Key": {"FilterRules": [{"Name": "prefix", "Value": "knowledge/"}]}},
    }
    s3.create_bucket(Bucket=BUCKET)
    s3.put_bucket_notification_configuration(
        Bucket=BUCKET, NotificationConfiguration={"QueueConfigurations": [report]}
    )
