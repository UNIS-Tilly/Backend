# TILLY 백엔드 AWS 배포 가이드

EC2 한 대에 Docker Compose로 올리는 구성이다. 아래 `<...>` 는 전부 자리표시자이며, 실제 값은 이 문서나 레포에 적지 않는다.

```
 GitHub Actions ──(OIDC)──> ECR(이미지 저장)
        │
        └──(SSM Run Command)──> EC2 ── docker compose ─┬─ caddy  (80/443, HTTPS 자동 인증서)
                                                       ├─ app    (Spring Boot, 밖으로 포트 미개방)
                                                       └─ redis  (밖으로 포트 미개방, AOF 영속화)
                                  app ──(3306)──> RDS MySQL
```

## 파일 구성

| 파일 | 역할 |
|---|---|
| `Dockerfile`, `.dockerignore` (루트) | 앱 이미지 빌드. `.env` 등은 빌드 컨텍스트에서 제외 |
| `deploy/docker-compose.prod.yml` | EC2에서 띄우는 구성 (app + redis + caddy). MySQL은 RDS |
| `deploy/Caddyfile` | HTTPS 종단 + 앱으로 프록시 |
| `deploy/parameters.example` | 운영 값 목록(이름·형식 설명). 실제 값은 Parameter Store(SecureString)에 저장 |
| `deploy/deploy.sh` | EC2에서 Parameter Store의 값을 읽어 환경변수로 올리고, 이미지를 교체한 뒤 헬스체크 |
| `.github/workflows/deploy.yml` | 이미지 빌드 → ECR 푸시 → SSM으로 `deploy.sh` 실행 (수동 실행) |

## 1회 설정 순서

### 1. 리전·이름 정하기
리전 `<REGION>`, ECR 레포 이름(예: `tilly-backend`), 서비스 도메인 `<DOMAIN>`을 먼저 정한다.

### 2. RDS (MySQL)
- 엔진은 로컬과 같은 MySQL 8.4 계열을 권장한다 (RDS에서 지원하는 마이너 버전은 콘솔에서 확인).
- **퍼블릭 액세스 끔.** 보안그룹 인바운드 3306은 **EC2 보안그룹에서만** 허용한다.
- DB를 만들 때 문자셋은 `utf8mb4`. Flyway가 기동 시 스키마를 만들므로 빈 DB면 된다.
- 접속 정보는 7단계의 Parameter Store(`DB_URL`·`DB_USERNAME`·`DB_PASSWORD`)에만 넣는다.

### 3. ECR · EC2
- ECR: 프라이빗 레포 1개 생성.
- EC2: Amazon Linux 2023, **x86_64**(이미지를 amd64로 빌드한다), 메모리 2GB 이상(`t3.small` 이상 권장), EBS 20GB 이상.
  - 보안그룹 인바운드: **80, 443만** 전체 허용. **22번은 열지 않는다** (접속은 SSM Session Manager).
  - 탄력적 IP(Elastic IP)를 붙이고, `<DOMAIN>`의 DNS **A 레코드**를 그 IP로 지정한다.
  - 인스턴스 프로파일(IAM 역할)에 `AmazonSSMManagedInstanceCore`, `AmazonEC2ContainerRegistryReadOnly` 연결.
  - 같은 역할에 **Parameter Store 읽기 권한**을 인라인 정책으로 추가한다 (7단계에서 저장한 값을 배포 때 읽는다).
    ```json
    {
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Action": "ssm:GetParameter",
        "Resource": "arn:aws:ssm:<REGION>:<ACCOUNT_ID>:parameter/tilly/prod/*"
      }]
    }
    ```
    기본 KMS 키(`alias/aws/ssm`)로 저장하면 보통 별도 KMS 권한은 필요 없다. 직접 만든 KMS 키를 쓰면 `kms:Decrypt`도 필요하다.

### 4. EC2 초기 세팅 (Session Manager로 접속, root 권한으로 진행)
```bash
sudo dnf install -y docker git
sudo systemctl enable --now docker

# Docker Compose 플러그인 (설치 방법은 Docker 공식 문서에서 최신 내용을 확인)
sudo mkdir -p /usr/local/lib/docker/cli-plugins
sudo curl -SL https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64 \
  -o /usr/local/lib/docker/cli-plugins/docker-compose
sudo chmod +x /usr/local/lib/docker/cli-plugins/docker-compose

# 레포 clone (SSM이 root로 실행하므로 root 소유로 둔다. 경로는 deploy.yml의 APP_DIR과 같아야 함)
sudo mkdir -p /opt/tilly
sudo git clone <레포 URL> /opt/tilly/app
```
AWS CLI v2와 SSM 에이전트는 Amazon Linux 2023에 기본 포함되어 있다.
서버에 `deploy/.env` 같은 비밀 파일은 만들지 않는다. 운영 값은 7단계의 Parameter Store에서 배포 때 읽는다.

### 5. GitHub → AWS 연결 (OIDC)
1. IAM에서 ID 공급자 `token.actions.githubusercontent.com`(대상 `sts.amazonaws.com`)을 한 번 등록한다.
2. 배포용 IAM 역할을 만들고 아래 신뢰 정책·권한 정책을 붙인다.

신뢰 정책 (`production` 환경에서 실행된 워크플로만 허용):
```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": "repo:<ORG>/<REPO>:environment:production"
      }
    }
  }]
}
```

권한 정책:
```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "ecr:GetAuthorizationToken", "Resource": "*" },
    {
      "Effect": "Allow",
      "Action": [
        "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"
      ],
      "Resource": "arn:aws:ecr:<REGION>:<ACCOUNT_ID>:repository/<ECR_REPOSITORY>"
    },
    {
      "Effect": "Allow",
      "Action": "ssm:SendCommand",
      "Resource": [
        "arn:aws:ec2:<REGION>:<ACCOUNT_ID>:instance/<INSTANCE_ID>",
        "arn:aws:ssm:<REGION>::document/AWS-RunShellScript"
      ]
    },
    { "Effect": "Allow", "Action": ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"], "Resource": "*" }
  ]
}
```

### 6. GitHub 설정 (레포 → Settings → Environments → `production`)
| 종류 | 이름 | 값 |
|---|---|---|
| Variable | `AWS_REGION` | `<REGION>` |
| Variable | `ECR_REPOSITORY` | ECR 레포 이름 |
| Variable | `EC2_INSTANCE_ID` | `i-...` |
| Secret | `AWS_DEPLOY_ROLE_ARN` | 5단계에서 만든 역할의 ARN |

필요하면 `production` 환경에 **Required reviewers**를 걸어 배포 전에 승인을 받게 한다.

### 7. 운영 값 저장 (SSM Parameter Store)
앱이 쓰는 값은 서버의 파일이 아니라 **Parameter Store(SecureString, 암호화)** 에 `/tilly/prod/<이름>` 으로 저장한다.
배포 때 `deploy.sh`가 EC2의 IAM 역할로 읽어서 컨테이너 환경변수로만 넣는다 (서버에 `.env` 같은 파일을 만들지 않는다).

- 이름 목록과 값 형식은 `deploy/parameters.example` 참고. 목록의 항목은 **모두 있어야** 한다 (없으면 배포가 멈추고 어떤 이름이 없는지 알려 준다).
- 값은 ECR·EC2와 **같은 리전**에 만든다. 빈 값은 저장할 수 없다.
- 처음 입력은 AWS 콘솔의 **CloudShell**에서 한다. `read -rs`를 쓰면 값이 화면과 셸 기록에 남지 않는다.
```bash
export AWS_REGION=<REGION>
for k in DOMAIN DB_URL DB_USERNAME DB_PASSWORD REDIS_PASSWORD JWT_SECRET \
         GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET GOOGLE_REDIRECT_URI \
         GEMINI_API_KEY GEMINI_BASE_URL GEMINI_MODEL GEMINI_ALLOWED_MODELS CORS_ALLOWED_ORIGINS; do
  read -rs -p "$k: " v; echo
  aws ssm put-parameter --name "/tilly/prod/$k" --type SecureString --value="$v" --overwrite > /dev/null
done
```
- 값을 바꿀 때도 같은 방법으로 덮어쓰고(`--overwrite`), **배포를 다시 실행**해야 적용된다.

입력할 때 특히 아래는 다른 설정과 맞아야 한다.
- `JWT_SECRET`: 로컬과 **다른** 32바이트 이상 랜덤 값 (`openssl rand -base64 48`).
- `GOOGLE_REDIRECT_URI`: 구글 콘솔(OAuth 클라이언트)에 등록한 운영 Redirect URI와 **글자 그대로 동일**해야 한다.
- `CORS_ALLOWED_ORIGINS`: 운영 프론트 출처(`https://...`). 프론트 개발자에게 받는다. 틀리면 모든 API 호출이 브라우저에서 막힌다.
- Refresh Token 쿠키가 `Secure` + `SameSite=None`이라 **HTTPS가 필수**다. 도메인·인증서가 정상이어야 로그인이 된다.

## 배포

GitHub → Actions → **Deploy** → Run workflow (브랜치: `main`).
이미지는 커밋 SHA로 태그되어 ECR에 올라가고, EC2에서 같은 커밋의 `deploy/` 파일로 `deploy.sh`가 실행된다.
EC2의 앱이 healthy가 될 때까지 기다리며(최대 약 3분), 실패하면 로그와 롤백 명령이 출력된다.

## 롤백

Session Manager로 EC2에 접속해 이전 이미지로 다시 실행한다 (실패 로그에 이전 이미지 주소가 나온다).
```bash
cd /opt/tilly/app && sudo bash deploy/deploy.sh <계정ID>.dkr.ecr.<REGION>.amazonaws.com/<ECR_REPOSITORY>:<이전 커밋 SHA>
```
> Flyway 마이그레이션은 앞으로만 간다. DB 스키마를 바꾼 배포를 되돌릴 때는 이전 버전 앱이 새 스키마와 호환되는지 먼저 확인한다.

## 알아 둘 점

- 앱 상태 확인은 포트가 열렸는지만 본다 (`/actuator` 의존성이 없다). 상세 헬스체크가 필요하면 의존성 추가 승인이 필요하다.
- Swagger는 `prod` 프로파일에서 꺼진다 (`application.yml`). 이미지는 기본으로 `prod` 프로파일로 뜬다.
- 운영 값은 서버 파일이 아니라 Parameter Store에 있다. 컨테이너 환경변수로는 들어가므로, EC2에서 root(SSM 접속 권한자)는 `docker inspect`로 볼 수 있다. 인스턴스 접속 권한과 역할 권한은 최소한으로 준다.
- 레포가 퍼블릭이면 Actions 실행 로그도 공개된다. 그래서 `deploy.sh`는 앱 로그를 출력하지 않는다. 실패 원인은 EC2에서 `sudo docker logs --tail 100 <컨테이너>`로 확인한다.
- Redis와 Caddy 인증서는 Docker 볼륨(`tilly_redis_data`, `tilly_caddy_data`)에 저장된다. 인스턴스를 교체하면 사라지므로 Redis의 Refresh Token은 모두 무효가 된다 (재로그인 필요).
- 현재는 EC2 한 대 구성이다. 서버를 늘리면 자동 질문·알림 스케줄러는 ShedLock으로 중복 실행이 막히지만, Redis·HTTPS 종단 구성은 다시 설계해야 한다.
