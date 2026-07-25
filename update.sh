#!/bin/bash
ECR_URL=$(terraform output -raw ecr_repository_url) && \
aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin $ECR_URL && \
docker buildx build --platform linux/arm64 --provenance=false -t ${ECR_URL}:latest --push . && \
terraform apply
