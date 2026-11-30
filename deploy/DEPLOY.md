# TILLY 백엔드 AWS 배포 가이드

EC2 한 대에 Docker Compose로 올리는 구성이다. 이미지는 Docker Hub, 운영 값은 GitHub Secrets에 두고, GitHub Actions가 SSH로 EC2에 접속해 배포한다 (EFUB 세미나 WEEK7·8 방식을 Tilly에 맞게 확장). 아래 `<...>` 는 전부 자리표시자이며, 실제 값은 이 문서나 레포에 적지 않는다.

```
 main 푸시 ─> GitHub Actions ─ 이미지 빌드 ─> Docker Hub (private)
                   │
                   └──(SSH 22)──> EC2 ── docker compose ─┬─ caddy  (80/443, HTTPS 자동 인증서)
                                  (운영 값은 SSH 입력으로만 전달) ├─ app    (Spring Boot, 밖으로 포트 미개방)
                                                          └─ redis  (밖으로 포트 미개방, AOF 영속화)
                                     app ──(3306)──> RDS MySQL
```

## 세미나(PDF) 방식과 다른 점
| PDF | Tilly | 이유 |
|---|---|---|
| `APPLICATION` 시크릿으로 `application.yml`을 만들어 jar에 포함 | 값별 시크릿 → 컨테이너 환경변수 | 이미지에 비밀이 들어가면 이미지를 받는 사람이 꺼낼 수 있다 |
| Docker Hub **Public** 저장소 | **Private** 저장소 + 액세스 토큰 | 무료 계정도 private 1개 가능 |
| `docker run -p 8080:8080` | Compose(app + redis + caddy) | Redis 필요, 쿠키가 `Secure`라 HTTPS 필수 |
| 태그 `latest`만 | `latest` + 커밋 SHA | SHA 태그로 롤백 |
| JDK 17 | JDK 21 | 프로젝트 기준 |
| 액션 `appleboy/ssh-action` | 일반 `ssh` 명령 | 값 전달·이스케이프를 직접 통제, 외부 액션 의존 제거 |

## 파일 구성

| 파일 | 역할 |
|---|---|
| `Dockerfile`, `.dockerignore` (루트) | 앱 이미지 빌드(컨테이너 안에서 Gradle 빌드, 테스트는 제외). `.env` 등은 빌드 컨텍스트에서 제외 |
| `deploy/docker-compose.prod.yml` | EC2에서 띄우는 구성 (app + redis + caddy). MySQL은 RDS |
| `deploy/Caddyfile` | HTTPS 종단 + 앱으로 프록시 |
| `deploy/secrets.example` | 등록할 GitHub Secrets 목록(이름·형식 설명) |
| `deploy/deploy.sh` | EC2에서 실행. 값 검사 → Docker Hub 임시 로그인 → 이미지 교체 → 헬스체크 |
| `.github/workflows/deploy.yml` | 빌드 → Docker Hub 푸시 → SSH 배포 (main 푸시 시 자동, 수동 실행·롤백 가능) |

## 1회 설정 순서 (AWS는 세미나 PDF 순서와 같다)

### 1. RDS (MySQL)
- 엔진은 로컬과 같은 MySQL 8.4 계열 권장 (RDS 지원 버전은 콘솔에서 확인). 문자셋 `utf8mb4`, 빈 DB면 된다 (Flyway가 기동 시 스키마를 만든다).
- **퍼블릭 액세스 끔.** 보안그룹 인바운드 3306은 **EC2 보안그룹에서만** 허용한다.
- 접속 정보는 아래 6단계의 GitHub Secrets(`DB_URL`·`DB_USERNAME`·`DB_PASSWORD`)에만 넣는다.

### 2. EC2
- Ubuntu, **x86_64**(워크플로가 amd64로 빌드. `t3.small` 이상 권장, 메모리 2GB 이상), EBS 20GB 이상.
  - 세미나의 ARM(`t4g`)을 쓰려면 `deploy.yml`의 `platforms`를 `linux/arm64`로 바꾼다.
- 보안그룹 인바운드: **80, 443**(전체) + **22**(SSH). GitHub Actions 실행기의 IP는 매번 달라 22번을 내 IP로만 제한할 수 없다. 대신 비밀번호 로그인을 막고(Ubuntu 기본) **배포 전용 키**를 쓴다. 8080은 열지 않는다.
- **탄력적 IP(Elastic IP)** 를 붙인다 (재시작해도 IP가 바뀌지 않게). 이 값이 `EC2_HOST`다.

### 3. EC2 초기 세팅 (SSH로 접속)
```bash
curl -fsSL https://get.docker.com | sudo sh     # Docker + Compose 플러그인
sudo usermod -aG docker $USER                   # sudo 없이 docker 사용 (적용하려면 로그아웃 후 재접속)
docker compose version                          # 재접속 후 확인
```

### 4. 배포 전용 SSH 키
인스턴스를 만들 때 받은 pem 키를 그대로 `EC2_KEY`에 넣어도 동작하지만, 유출 시 서버 전체 권한이므로 **배포 전용 키를 따로** 만드는 것을 권장한다. 내 컴퓨터에서:
```bash
ssh-keygen -t ed25519 -f tilly_deploy -N "" -C tilly-deploy
```
- `tilly_deploy.pub` 내용을 EC2의 `~/.ssh/authorized_keys` 끝에 한 줄 추가한다.
- `tilly_deploy`(개인키) 파일의 **전체 내용**을 `EC2_KEY` 시크릿에 넣는다 (VS Code로 열어 전부 복사, `-----BEGIN`부터 `END-----`까지). 등록 후 내 컴퓨터의 개인키 파일은 지운다.

### 5. Docker Hub
- 저장소 `tilly-backend`(이름은 자유)를 **Private**으로 만든다. `DOCKER_REPO` = `<계정>/tilly-backend`.
- Account Settings → Personal access tokens에서 **액세스 토큰**(Read & Write)을 만들어 `DOCKER_PASSWORD`에 넣는다. 계정 비밀번호는 쓰지 않는다.
- 같은 토큰을 EC2에서 이미지를 받을 때도 쓴다 (배포 때만 임시 폴더에 로그인하고 끝나면 지워서 서버에 남지 않는다).

### 6. GitHub Secrets 등록
레포 → Settings → Secrets and variables → Actions → **New repository secret**.
이름·형식은 `deploy/secrets.example` 참고. **모두 있어야** 배포가 진행된다 (없으면 비어 있는 이름을 알려 주고 멈춘다).

| 구분 | 이름 |
|---|---|
| 배포 접속 | `DOCKER_USERNAME`, `DOCKER_PASSWORD`, `DOCKER_REPO`, `EC2_HOST`, `EC2_KEY`, `EC2_USERNAME` |
| 앱 값 | `DOMAIN`, `DB_URL`, `DB_USERNAME`, `DB_PASSWORD`, `REDIS_PASSWORD`, `JWT_SECRET`, `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REDIRECT_URI`, `GEMINI_API_KEY`, `GEMINI_BASE_URL`, `GEMINI_MODEL`, `GEMINI_ALLOWED_MODELS`, `CORS_ALLOWED_ORIGINS` |

특히 아래는 다른 설정과 맞아야 한다.
- `JWT_SECRET`: 로컬과 **다른** 32바이트 이상 랜덤 값 (`openssl rand -base64 48`).
- `GOOGLE_REDIRECT_URI`: 구글 콘솔(OAuth 클라이언트)에 등록한 운영 Redirect URI와 **글자 그대로 동일**.
- `CORS_ALLOWED_ORIGINS`: 운영 프론트 출처(`https://...`, 쉼표 구분). 틀리면 모든 API 호출이 브라우저에서 막힌다.
- Refresh Token 쿠키가 `Secure` + `SameSite=None`이라 **HTTPS가 필수**다. 도메인·인증서가 정상이어야 로그인이 된다.
- 값을 바꾸면 시크릿을 덮어쓰고 **배포를 다시 실행**해야 적용된다.

### 7. 도메인 (내도메인.한국 등)
- 도메인의 **A 레코드**를 EC2 탄력적 IP로 지정한다. `DOMAIN` 시크릿에는 그 호스트 이름(예: `api.example.p-e.kr`)을 넣는다.
- Caddy가 첫 기동 때 Let's Encrypt 인증서를 자동 발급한다. **DNS가 먼저 EC2를 가리키고 80/443이 열려 있어야** 발급된다.
- `p-e.kr`처럼 여러 사람이 쓰는 공용 도메인은 발급 횟수 제한(도메인당 7일 50개)에 걸릴 수 있다. 실패하면 `docker logs`로 Caddy 로그를 확인한다.

## 배포

- **자동**: `main`에 푸시(머지)하면 실행된다. 문서(`*.md`)만 바뀐 푸시는 건너뛴다.
- **수동**: Actions → **Deploy** → Run workflow (브랜치 `main`).
- 이미지는 `latest`와 커밋 SHA 두 태그로 올라가고, EC2에서는 SHA 태그로 실행한다. 앱이 healthy가 될 때까지 기다리며(최대 약 3분), 실패하면 이전 태그가 출력된다.
- 워크플로 파일은 **main에 있어야** Run workflow 버튼이 보이고 푸시 자동 배포도 동작한다.

## 롤백

Actions → Deploy → Run workflow → **rollback_tag**에 이전 커밋 SHA(전체)를 넣고 실행한다. 빌드 없이 Docker Hub의 그 태그 이미지로 되돌린다. (실패 로그에 이전 태그가 나온다. 이전 SHA는 Actions 실행 기록의 커밋에서 확인.)
> Flyway 마이그레이션은 앞으로만 간다. DB 스키마를 바꾼 배포를 되돌릴 때는 이전 버전 앱이 새 스키마와 호환되는지 먼저 확인한다.

## 알아 둘 점

- 앱 상태 확인은 포트가 열렸는지만 본다 (`/actuator` 의존성이 없다). 상세 헬스체크가 필요하면 의존성 추가 승인이 필요하다.
- Swagger는 `prod` 프로파일에서 꺼진다 (`application.yml`). 이미지는 기본으로 `prod` 프로파일로 뜬다.
- 운영 값은 서버 파일이 아니라 GitHub Secrets에 있고, 배포 때 SSH 입력으로만 전달돼 컨테이너 환경변수가 된다. EC2에서 `docker` 권한이 있는 사용자는 `docker inspect`로 볼 수 있으니 서버 접속 권한은 최소한으로 준다.
- 레포가 퍼블릭이면 Actions 로그도 공개된다. 시크릿 값은 로그에서 `***`로 가려지지만, 그래도 `deploy.sh`는 값과 앱 로그를 출력하지 않는다. 실패 원인은 EC2에서 `docker logs --tail 100 <컨테이너>`로 확인한다.
- 시크릿은 포크에서 온 PR에는 전달되지 않고, 배포는 `main` 푸시에서만 실행된다. `main`은 브랜치 보호(PR 필수)를 걸어 두는 것을 권장한다.
- 배포 단계의 SSH는 서버 호스트 키를 첫 접속 때 받아 쓴다(실행기는 매번 새 환경). 더 엄격히 하려면 호스트 키를 시크릿으로 고정하도록 바꿀 수 있다.
- Redis와 Caddy 인증서는 Docker 볼륨(`tilly_redis_data`, `tilly_caddy_data`)에 저장된다. 인스턴스를 교체하면 사라지므로 Redis의 Refresh Token은 모두 무효가 된다 (재로그인 필요).
- Docker Hub 무료 계정은 private 저장소 1개, 익명 pull 횟수 제한이 있다 (이 구성은 로그인 상태로 pull 한다).
- 현재는 EC2 한 대 구성이다. 서버를 늘리면 자동 질문·알림 스케줄러는 ShedLock으로 중복 실행이 막히지만, Redis·HTTPS 종단 구성은 다시 설계해야 한다.
