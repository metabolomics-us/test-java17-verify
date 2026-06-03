#!/bin/bash

for repo in $(aws ecr describe-repositories --query "repositories[].repositoryName" --output text); do
    echo "Repository: $repo"
    aws ecr list-images --repository-name "$repo" \
        --query "imageIds[].[imageTag,imageDigest]" --output text
done
