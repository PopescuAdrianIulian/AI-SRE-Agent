#!/bin/bash
set -euxo pipefail

dnf install -y docker
systemctl enable --now docker

aws ecr get-login-password --region ${region} |
  docker login --username AWS --password-stdin ${split("/", repository)[0]}

docker run -d --name app --init --restart always --network host \
  -e AWS_DEFAULT_REGION=${region} \
  -e TABLE_NAME=${table} \
  -e VERSION=${tag} \
  -e INSTANCE_ID="$(ec2-metadata --instance-id | cut -d' ' -f2)" \
  ${repository}:${tag}