#!/usr/bin/env bash
# EC2에서 실행: 지정한 이미지로 앱을 교체한다. GitHub Actions가 SSH로 호출한다.
# 사용법(Actions 안에서만 사용): 운영 값을 환경변수로 export 한 뒤 bash deploy.sh <Docker Hub 이미지:태그>
#   예) bash deploy.sh <도커허브계정>/<레포>:<커밋SHA>
#
# 운영 비밀값은 서버에 파일로 두지 않는다. Actions가 SSH 입력으로 환경변수를 올려 주고,
# docker compose가 그 값을 컨테이너에 넘긴다. 직접 실행하면 값이 비어 아래 검사에서 멈춘다.
# (롤백은 EC2에서 직접 하지 말고 Actions의 rollback_tag 로 실행한다.)
# 값을 화면에 출력하지 않는다. 디버깅하려고 set -x 를 켜지 말 것.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

IMAGE="${1:?이미지 주소(<도커허브계정>/<레포>:<태그>)를 인자로 넘겨 주세요}"
if ! [[ "$IMAGE" =~ ^[a-z0-9][a-z0-9._-]*(/[a-z0-9][a-z0-9._-]*)+:[A-Za-z0-9._-]+$ ]]; then
  echo "이미지 주소 형식이 올바르지 않습니다 (예: 계정/레포:태그)" >&2
  exit 1
fi

# 운영 값 목록 — docker-compose.prod.yml 의 "이름만 적은" 항목, secrets.example, deploy.yml 과 같아야 한다.
REQUIRED_KEYS=(
  DOMAIN
  DB_URL DB_USERNAME DB_PASSWORD
  REDIS_PASSWORD
  JWT_SECRET
  GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET GOOGLE_REDIRECT_URI
  GEMINI_API_KEY GEMINI_BASE_URL GEMINI_MODEL GEMINI_ALLOWED_MODELS
  CORS_ALLOWED_ORIGINS
)

missing=()
for key in "${REQUIRED_KEYS[@]}" DOCKER_USERNAME DOCKER_PASSWORD; do
  [ -n "${!key:-}" ] || missing+=("$key")
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "값이 비어 있습니다 (GitHub Secrets 확인): ${missing[*]}" >&2
  exit 1
fi

# docker 그룹에 없으면 sudo 로 실행 (환경변수는 -E 로 유지)
if docker info > /dev/null 2>&1; then
  DOCKER=(docker)
else
  DOCKER=(sudo -E docker)
fi
COMPOSE=("${DOCKER[@]}" compose -f docker-compose.prod.yml)

# Docker Hub 로그인 정보는 임시 폴더에만 두고, 스크립트가 끝나면(실패해도) 지운다. 서버에 토큰이 남지 않는다.
DOCKER_CONFIG="$(mktemp -d)"
export DOCKER_CONFIG
trap 'rm -rf "$DOCKER_CONFIG"' EXIT
printf '%s' "$DOCKER_PASSWORD" | "${DOCKER[@]}" login --username "$DOCKER_USERNAME" --password-stdin > /dev/null
unset DOCKER_PASSWORD

# 실행 중인 현재 이미지 (실패 시 롤백 안내용). compose 상태가 아니라 라벨로 찾는다
PREV=""
PREV_CID="$("${DOCKER[@]}" ps -q \
  --filter label=com.docker.compose.project=tilly-prod \
  --filter label=com.docker.compose.service=app | head -n 1)"
if [ -n "$PREV_CID" ]; then
  PREV="$("${DOCKER[@]}" inspect --format '{{.Config.Image}}' "$PREV_CID" 2>/dev/null || true)"
fi

export APP_IMAGE="$IMAGE"
"${COMPOSE[@]}" pull app
"${COMPOSE[@]}" up -d --remove-orphans

# 앱이 healthy 가 될 때까지 대기 (Flyway 마이그레이션 포함 최대 약 3분)
CID="$("${COMPOSE[@]}" ps -q app)"
for _ in $(seq 1 36); do
  STATUS="$("${DOCKER[@]}" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CID")"
  if [ "$STATUS" = "healthy" ]; then
    echo "배포 완료: 태그 ${IMAGE##*:}"
    # 7일 넘게 쓰이지 않은 이미지를 정리 (최근 이미지는 롤백용으로 남김)
    "${DOCKER[@]}" image prune -af --filter "until=168h" > /dev/null
    exit 0
  fi
  sleep 5
done

# 레포가 퍼블릭이면 Actions 로그도 공개되므로, 앱 로그는 여기서 출력하지 않는다
echo "헬스체크 실패: 태그 ${IMAGE##*:}" >&2
echo "원인 확인(EC2에서): docker logs --tail 100 ${CID:0:12}  (권한 오류면 앞에 sudo)" >&2
[ -n "$PREV" ] && echo "이전 버전으로 되돌리려면: Actions → Deploy → Run workflow → rollback_tag = ${PREV##*:}" >&2
exit 1
