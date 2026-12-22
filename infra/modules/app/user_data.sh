#!/bin/bash
set -euxo pipefail

dnf install -y docker
systemctl enable --now docker

aws ecr get-login-password --region ${region} |
  docker login --username AWS --password-stdin ${split("/", repository)[0]}

INSTANCE_ID="$(ec2-metadata --instance-id | cut -d' ' -f2)"

docker run -d --name app --init --restart always --network host \
  --log-driver awslogs \
  --log-opt awslogs-region=${region} \
  --log-opt awslogs-group=/ai-sre/app \
  --log-opt awslogs-stream="$INSTANCE_ID" \
  -e AWS_DEFAULT_REGION=${region} \
  -e TABLE_NAME=${table} \
  -e VERSION=${tag} \
  -e INSTANCE_ID="$INSTANCE_ID" \
  ${repository}:${tag}