#!/usr/bin/env bash
# One-shot AWS ECS/Fargate deploy.
# Usage:
#   ./deploy.sh           # first deploy
#   ./deploy.sh --update  # rebuild image + force new deployment
#   ./deploy.sh --destroy # tear down all resources

set -euo pipefail

APP_NAME="${APP_NAME:-crud-api}"
AWS_REGION="${AWS_REGION:-us-east-1}"
PORT="${PORT:-3000}"
CPU="${CPU:-256}"
MEMORY="${MEMORY:-512}"

MODE="deploy"
for arg in "$@"; do
  case $arg in
    --update)  MODE="update"  ;;
    --destroy) MODE="destroy" ;;
  esac
done

# Derive resource names
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
ECR_URI="${ECR_REGISTRY}/${APP_NAME}"
EXECUTION_ROLE_NAME="${APP_NAME}-ecs-execution-role"
CLUSTER_NAME="${APP_NAME}-cluster"
SERVICE_NAME="${APP_NAME}-service"
TASK_FAMILY="${APP_NAME}-task"
LOG_GROUP="/ecs/${APP_NAME}"

# ── helpers ────────────────────────────────────────────────────────────────────

ecr_create() {
  echo "→ Creating ECR repository..."
  aws ecr create-repository \
    --repository-name "$APP_NAME" \
    --region "$AWS_REGION" \
    --image-scanning-configuration scanOnPush=true 2>/dev/null \
    || echo "  ECR repo already exists"
}

image_build_push() {
  echo "→ Building and pushing Docker image..."
  aws ecr get-login-password --region "$AWS_REGION" \
    | docker login --username AWS --password-stdin "$ECR_REGISTRY"
  docker build --platform linux/amd64 -t "${APP_NAME}:latest" .
  docker tag "${APP_NAME}:latest" "${ECR_URI}:latest"
  docker push "${ECR_URI}:latest"
}

iam_ensure_role() {
  echo "→ Ensuring IAM execution role..."
  if ! aws iam get-role --role-name "$EXECUTION_ROLE_NAME" &>/dev/null; then
    aws iam create-role \
      --role-name "$EXECUTION_ROLE_NAME" \
      --assume-role-policy-document '{
        "Version":"2012-10-17",
        "Statement":[{
          "Effect":"Allow",
          "Principal":{"Service":"ecs-tasks.amazonaws.com"},
          "Action":"sts:AssumeRole"
        }]
      }'
    aws iam attach-role-policy \
      --role-name "$EXECUTION_ROLE_NAME" \
      --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
    # Allow pull from ECR (already covered by above policy, but wait for propagation)
    sleep 10
  fi
  EXECUTION_ROLE_ARN=$(aws iam get-role --role-name "$EXECUTION_ROLE_NAME" \
    --query 'Role.Arn' --output text)
}

logs_ensure() {
  echo "→ Ensuring CloudWatch log group..."
  aws logs create-log-group --log-group-name "$LOG_GROUP" --region "$AWS_REGION" 2>/dev/null \
    || echo "  Log group already exists"
}

cluster_ensure() {
  echo "→ Ensuring ECS cluster..."
  aws ecs create-cluster --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" 2>/dev/null \
    || echo "  Cluster already exists"
}

networking_ensure() {
  echo "→ Setting up networking..."
  VPC_ID=$(aws ec2 describe-vpcs \
    --filters "Name=isDefault,Values=true" \
    --query 'Vpcs[0].VpcId' --output text --region "$AWS_REGION")

  SG_ID=$(aws ec2 describe-security-groups \
    --filters "Name=group-name,Values=${APP_NAME}-sg" "Name=vpc-id,Values=${VPC_ID}" \
    --query 'SecurityGroups[0].GroupId' --output text --region "$AWS_REGION" 2>/dev/null || true)

  if [[ -z "$SG_ID" || "$SG_ID" == "None" ]]; then
    SG_ID=$(aws ec2 create-security-group \
      --group-name "${APP_NAME}-sg" \
      --description "Security group for ${APP_NAME}" \
      --vpc-id "$VPC_ID" \
      --query 'GroupId' --output text --region "$AWS_REGION")
    aws ec2 authorize-security-group-ingress \
      --group-id "$SG_ID" \
      --protocol tcp \
      --port "$PORT" \
      --cidr 0.0.0.0/0 \
      --region "$AWS_REGION"
  fi

  SUBNET_IDS=$(aws ec2 describe-subnets \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=defaultForAz,Values=true" \
    --query 'Subnets[*].SubnetId' --output text --region "$AWS_REGION" | tr '\t' ',')
}

task_register() {
  echo "→ Registering task definition..."
  aws ecs register-task-definition \
    --family "$TASK_FAMILY" \
    --network-mode awsvpc \
    --requires-compatibilities FARGATE \
    --cpu "$CPU" \
    --memory "$MEMORY" \
    --execution-role-arn "$EXECUTION_ROLE_ARN" \
    --region "$AWS_REGION" \
    --container-definitions "[
      {
        \"name\": \"${APP_NAME}\",
        \"image\": \"${ECR_URI}:latest\",
        \"essential\": true,
        \"portMappings\": [{\"containerPort\": ${PORT}, \"protocol\": \"tcp\"}],
        \"environment\": [
          {\"name\": \"NODE_ENV\", \"value\": \"production\"},
          {\"name\": \"PORT\",     \"value\": \"${PORT}\"},
          {\"name\": \"DB_PATH\",  \"value\": \"/app/data/items.db\"}
        ],
        \"logConfiguration\": {
          \"logDriver\": \"awslogs\",
          \"options\": {
            \"awslogs-group\":         \"${LOG_GROUP}\",
            \"awslogs-region\":        \"${AWS_REGION}\",
            \"awslogs-stream-prefix\": \"ecs\"
          }
        },
        \"healthCheck\": {
          \"command\":     [\"CMD-SHELL\", \"wget -qO- http://localhost:${PORT}/health || exit 1\"],
          \"interval\":    30,
          \"timeout\":     5,
          \"retries\":     3,
          \"startPeriod\": 60
        }
      }
    ]" > /dev/null
}

service_deploy() {
  echo "→ Deploying Fargate service..."
  SERVICE_STATUS=$(aws ecs describe-services \
    --cluster "$CLUSTER_NAME" --services "$SERVICE_NAME" \
    --query 'services[0].status' --output text --region "$AWS_REGION" 2>/dev/null || echo "MISSING")

  if [[ "$SERVICE_STATUS" == "ACTIVE" ]]; then
    aws ecs update-service \
      --cluster "$CLUSTER_NAME" \
      --service "$SERVICE_NAME" \
      --task-definition "$TASK_FAMILY" \
      --force-new-deployment \
      --region "$AWS_REGION" > /dev/null
  else
    aws ecs create-service \
      --cluster "$CLUSTER_NAME" \
      --service-name "$SERVICE_NAME" \
      --task-definition "$TASK_FAMILY" \
      --desired-count 1 \
      --launch-type FARGATE \
      --network-configuration "awsvpcConfiguration={subnets=[${SUBNET_IDS}],securityGroups=[${SG_ID}],assignPublicIp=ENABLED}" \
      --region "$AWS_REGION" > /dev/null
  fi
}

wait_and_print_url() {
  echo "→ Waiting for service to stabilize (this may take ~2 min)..."
  aws ecs wait services-stable \
    --cluster "$CLUSTER_NAME" --services "$SERVICE_NAME" --region "$AWS_REGION"

  TASK_ARN=$(aws ecs list-tasks \
    --cluster "$CLUSTER_NAME" --service-name "$SERVICE_NAME" \
    --query 'taskArns[0]' --output text --region "$AWS_REGION")

  ENI_ID=$(aws ecs describe-tasks \
    --cluster "$CLUSTER_NAME" --tasks "$TASK_ARN" \
    --query 'tasks[0].attachments[0].details[?name==`networkInterfaceId`].value' \
    --output text --region "$AWS_REGION")

  PUBLIC_IP=$(aws ec2 describe-network-interfaces \
    --network-interface-ids "$ENI_ID" \
    --query 'NetworkInterfaces[0].Association.PublicIp' \
    --output text --region "$AWS_REGION")

  echo ""
  echo "✓ Deployment complete!"
  echo "  Health : http://${PUBLIC_IP}:${PORT}/health"
  echo "  Items  : http://${PUBLIC_IP}:${PORT}/api/items"
}

# ── destroy ────────────────────────────────────────────────────────────────────

destroy() {
  echo "Destroying ${APP_NAME} resources..."

  aws ecs update-service --cluster "$CLUSTER_NAME" --service "$SERVICE_NAME" \
    --desired-count 0 --region "$AWS_REGION" 2>/dev/null || true
  aws ecs delete-service --cluster "$CLUSTER_NAME" --service "$SERVICE_NAME" \
    --force --region "$AWS_REGION" 2>/dev/null || true
  aws ecs delete-cluster --cluster "$CLUSTER_NAME" \
    --region "$AWS_REGION" 2>/dev/null || true
  aws logs delete-log-group --log-group-name "$LOG_GROUP" \
    --region "$AWS_REGION" 2>/dev/null || true
  aws iam detach-role-policy --role-name "$EXECUTION_ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy 2>/dev/null || true
  aws iam delete-role --role-name "$EXECUTION_ROLE_NAME" 2>/dev/null || true
  aws ecr delete-repository --repository-name "$APP_NAME" \
    --force --region "$AWS_REGION" 2>/dev/null || true

  VPC_ID=$(aws ec2 describe-vpcs --filters "Name=isDefault,Values=true" \
    --query 'Vpcs[0].VpcId' --output text --region "$AWS_REGION" 2>/dev/null || true)
  if [[ -n "$VPC_ID" && "$VPC_ID" != "None" ]]; then
    SG_ID=$(aws ec2 describe-security-groups \
      --filters "Name=group-name,Values=${APP_NAME}-sg" "Name=vpc-id,Values=${VPC_ID}" \
      --query 'SecurityGroups[0].GroupId' --output text --region "$AWS_REGION" 2>/dev/null || true)
    if [[ -n "$SG_ID" && "$SG_ID" != "None" ]]; then
      aws ec2 delete-security-group --group-id "$SG_ID" --region "$AWS_REGION" 2>/dev/null || true
    fi
  fi

  echo "✓ Destroy complete."
}

# ── main ───────────────────────────────────────────────────────────────────────

case "$MODE" in
  destroy)
    destroy
    ;;
  deploy|update)
    ecr_create
    image_build_push
    iam_ensure_role
    logs_ensure
    cluster_ensure
    networking_ensure
    task_register
    service_deploy
    wait_and_print_url
    ;;
esac
