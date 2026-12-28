"""Creates the knowledge base's bucket and queues in the S3 and SQS emulator.

Run by the emulator's healthcheck, so it is safe to repeat. An AWS account
needs the same: the queue, its failed-message queue, and the bucket reporting
every created and removed file under knowledge/ to the queue.
"""

import json

import boto3

BUCKET = "switchyard-knowledge"
QUEUE = "knowledge-files"
TRIES_BEFORE_FAILED = "5"

_EMULATOR = {
    "endpoint_url": "http://127.0.0.1:5000",
    "region_name": "us-east-1",
    "aws_access_key_id": "emulator",
    "aws_secret_access_key": "emulator",
}


def main() -> None:
    """Create whatever is missing."""
    s3, sqs = boto3.client("s3", **_EMULATOR), boto3.client("sqs", **_EMULATOR)
    if any(bucket["Name"] == BUCKET for bucket in s3.list_buckets()["Buckets"]):
        return

    def create_queue(name: str, **attributes: str) -> str:
        url = sqs.create_queue(QueueName=name, Attributes=attributes)["QueueUrl"]
        return sqs.get_queue_attributes(QueueUrl=url, AttributeNames=["QueueArn"])["Attributes"]["QueueArn"]

    failed = create_queue(f"{QUEUE}-failed")
    redrive = {"deadLetterTargetArn": failed, "maxReceiveCount": TRIES_BEFORE_FAILED}
    queue = create_queue(QUEUE, RedrivePolicy=json.dumps(redrive))
    s3.create_bucket(Bucket=BUCKET)
    s3.put_bucket_notification_configuration(
        Bucket=BUCKET,
        NotificationConfiguration={
            "QueueConfigurations": [
                {
                    "QueueArn": queue,
                    "Events": ["s3:ObjectCreated:*", "s3:ObjectRemoved:*"],
                    "Filter": {"Key": {"FilterRules": [{"Name": "prefix", "Value": "knowledge/"}]}},
                }
            ]
        },
    )


if __name__ == "__main__":
    main()
