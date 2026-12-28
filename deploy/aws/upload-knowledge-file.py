"""Puts stdin in the emulator's knowledge bucket under the key given (make upload-knowledge)."""

import sys

import boto3

s3 = boto3.client(
    "s3",
    endpoint_url="http://127.0.0.1:5000",
    region_name="us-east-1",
    aws_access_key_id="emulator",
    aws_secret_access_key="emulator",
)
key = sys.argv[1]
s3.put_object(Bucket="switchyard-knowledge", Key=key, Body=sys.stdin.buffer.read())
print(f"uploaded {key}")
