#!/usr/bin/env bash
# EC2에서 실행: 지정한 이미지로 앱을 교체한다. (GitHub Actions가 SSM으로 호출. 롤백 때는 직접 실행)
# 사용법: sudo bash deploy/deploy.sh <이미지 전체 주소:태그>
#   예) sudo bash deploy/deploy.sh <계정ID>.dkr.ecr.<리전>.amazonaws.com/tilly-backend:<커밋SHA>
#
# 운영 비밀값은 파일로 두지 않는다. 배포 때마다 SSM Parameter Store(SecureString)에서
# EC2의 IAM 역할로 읽어 이 스크립트의 환경변수로만 올리고, docker compose가 컨테이너에 넘긴다.
# 값을 화면에 출력하지 않는다. 디버깅하려고 set -x 를 켜지 말 것.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

IMAGE="${1:?이미지 주소를 인자로 넘겨 주세요}"
if ! [[ "$IMAGE" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/[a-z0-9._/-]+:[A-Za-z0-9._-]+$ ]]; then
  echo "이미지 주소 형식이 올바르지 않습니다: $IMAGE" >&2
  exit 1
fi

REGISTRY="${IMAGE%%/*}"
REGION="$(echo "$REGISTRY" | cut -d. -f4)"   # <계정ID>.dkr.ecr.<리전>.amazonaws.com
PARAM_PREFIX="${PARAM_PREFIX:-/tilly/prod}"
if ! [[ "$PARAM_PREFIX" =~ ^/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]]; then
  echo "PARAM_PREFIX 형식이 올바르지 않습니다: $PARAM_PREFIX" >&2
  exit 1
fi

# 운영 값 목록 — docker-compose.prod.yml 의 "이름만 적은" 항목, parameters.example 과 같아야 한다.
# 고정된 이름 목록만 읽으므로, Parameter Store에 다른 이름이 있어도 환경에 올라가지 않는다.
REQUIRED_KEYS=(
  DOMAIN
  DB_URL DB_USERNAME DB_PASSWORD
  REDIS_PASSWORD
  JWT_SECRET
  GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET GOOGLE_REDIRECT_URI
  GEMINI_API_KEY GEMINI_BASE_URL GEMINI_MODEL GEMINI_ALLOWED_MODELS
  CORS_ALLOWED_ORIGINS
)

for key in "${REQUIRED_KEYS[@]}"; do
  if ! value="$(aws ssm get-parameter --region "$REGION" --name "${PARAM_PREFIX}/${key}" \
        --with-decryption --query Parameter.Value --output text 2>/dev/null)"; then
    echo "Parameter Store에서 읽지 못했습니다: ${PARAM_PREFIX}/${key}" >&2
    echo "  확인: ① 파라미터를 만들었는지 ② ECR과 같은 리전(${REGION})인지 ③ EC2 역할의 ssm:GetParameter 권한" >&2
    exit 1
  fi
  export "${key}=${value}"
done
unset value

COMPOSE=(docker compose -f docker-compose.prod.yml)

# 실행 중인 현재 이미지 (실패 시 롤백 안내용). compose 상태가 아니라 라벨로 찾는다
PREV=""
PREV_CID="$(docker ps -q \
  --filter label=com.docker.compose.project=tilly-prod \
  --filter label=com.docker.compose.service=app | head -n 1)"
if [ -n "$PREV_CID" ]; then
  PREV="$(docker inspect --format '{{.Config.Image}}' "$PREV_CID" 2>/dev/null || true)"
fi

aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY"

export APP_IMAGE="$IMAGE"
"${COMPOSE[@]}" pull app
"${COMPOSE[@]}" up -d --remove-orphans

# 앱이 healthy 가 될 때까지 대기 (Flyway 마이그레이션 포함 최대 약 3분)
CID="$("${COMPOSE[@]}" ps -q app)"
for _ in $(seq 1 36); do
  STATUS="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CID")"
  if [ "$STATUS" = "healthy" ]; then
    echo "배포 완료: $IMAGE"
    # 7일 넘게 쓰이지 않은 이미지를 정리 (최근 이미지는 롤백용으로 남김)
    docker image prune -af --filter "until=168h" > /dev/null
    exit 0
  fi
  sleep 5
done

# 레포가 퍼블릭이면 Actions 로그도 공개되므로, 앱 로그는 여기서 출력하지 않는다
echo "헬스체크 실패: $IMAGE" >&2
echo "원인 확인(EC2에서): sudo docker logs --tail 100 ${CID:0:12}" >&2
[ -n "$PREV" ] && echo "이전 이미지로 되돌리려면: sudo bash deploy/deploy.sh $PREV" >&2
exit 1
