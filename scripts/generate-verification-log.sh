#!/usr/bin/env bash
set -euo pipefail

LOG_FILE="verification-log.txt"
exec > >(tee "$LOG_FILE") 2>&1

cleanup() {
  docker rm -f test-inventory >/dev/null 2>&1 || true
  k3d cluster delete local-cicd >/dev/null 2>&1 || true
}
trap cleanup EXIT

run_cmd() {
  echo ""
  echo "\$ $*"
  "$@"
}

echo "=== Experiment 10 Verification Log (inventory-service) ==="
date -u

# 1. Maven Compile & JUnit 5 Quality Gate
run_cmd mvn -B -s .mvn/settings.xml clean test

# 2. Multi-Stage Docker Build, Non-Root Check & Layer Caching
docker rm -f test-inventory >/dev/null 2>&1 || true
run_cmd docker build -t inventory-service:1.0.0-local .
run_cmd docker run -d --name test-inventory -p 8080:8080 -e APP_VERSION=1.0.0-local inventory-service:1.0.0-local

echo ""
echo "Waiting for container on http://localhost:8080/healthz ..."
for i in $(seq 1 20); do
  if curl -fsS http://localhost:8080/healthz >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

run_cmd curl -s http://localhost:8080/api/v1/status
echo ""
run_cmd curl -s http://localhost:8080/api/v1/items
echo ""
run_cmd docker exec test-inventory whoami
run_cmd docker rm -f test-inventory

echo ""
echo "\$ docker build --progress=plain -t inventory-service:1.0.0-local . | grep -E \"CACHED|builder\""
docker build --progress=plain -t inventory-service:1.0.0-local . 2>&1 | grep -E "CACHED|builder" || true

# 3. Local k3d Deployment
k3d cluster delete local-cicd >/dev/null 2>&1 || true
run_cmd k3d cluster create local-cicd -p "8081:30080@server:0" --wait
run_cmd k3d image import inventory-service:1.0.0-local -c local-cicd

echo ""
echo "\$ sed -e \"s|IMAGE_PLACEHOLDER|inventory-service:1.0.0-local|g\" -e \"s|VERSION_PLACEHOLDER|1.0.0-local|g\" k8s/deployment.yaml | kubectl apply -f -"
sed -e "s|IMAGE_PLACEHOLDER|inventory-service:1.0.0-local|g" \
    -e "s|VERSION_PLACEHOLDER|1.0.0-local|g" k8s/deployment.yaml | kubectl apply -f -

run_cmd kubectl rollout status deployment/inventory-service --timeout=120s
run_cmd kubectl get pods

echo ""
echo "Waiting for NodePort endpoint on http://localhost:8081/api/v1/status ..."
for i in $(seq 1 15); do
  if curl -fsS http://localhost:8081/api/v1/status >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

run_cmd curl -s http://localhost:8081/api/v1/status
echo ""
run_cmd curl -s http://localhost:8081/api/v1/items
echo ""

# 4. Fault-Injection & Kubernetes Rollback Drill
run_cmd kubectl set image deployment/inventory-service inventory-service=inventory-service:broken-tag
sleep 15
run_cmd kubectl get pods
run_cmd curl -s http://localhost:8081/api/v1/status
echo ""
run_cmd kubectl rollout undo deployment/inventory-service
run_cmd kubectl rollout status deployment/inventory-service --timeout=90s
run_cmd kubectl rollout history deploy/inventory-service
run_cmd kubectl describe deploy inventory-service

# 5. GitHub Actions Broken PR Quality Gate Drill
echo ""
echo "=== GitHub Actions Quality Gate Drill (test/broken-status) ==="
PR_NUM=$(gh pr list --head test/broken-status --state open --json number --jq '.[0].number' 2>/dev/null || true)
if [ -z "$PR_NUM" ]; then
  run_cmd gh pr create --head test/broken-status --base main \
    --title "test: broken status quality gate drill" \
    --body "Intentional status break to verify Stage 1 JUnit 5 gate blocks Stages 2 and 3"
  PR_NUM=$(gh pr list --head test/broken-status --state open --json number --jq '.[0].number')
fi

# Give GitHub a moment to register the check suite if newly opened
sleep 5
echo ""
echo "\$ gh pr checks $PR_NUM --watch"
gh pr checks "$PR_NUM" --watch || true
run_cmd gh run list --limit 3

echo ""
echo "=== Verification complete. Output saved to $LOG_FILE ==="
