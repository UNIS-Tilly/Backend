# syntax=docker/dockerfile:1

# TILLY 백엔드 운영 이미지 (멀티 스테이지)
# - 빌드 컨텍스트에는 소스와 Gradle 파일만 복사한다 (.dockerignore가 .env·guideline 등을 막는다)
# - 비밀값은 이미지에 넣지 않는다. 실행할 때 환경변수로 주입한다 (deploy/docker-compose.prod.yml)

# ---- 1단계: 빌드 ----
FROM eclipse-temurin:21-jdk AS build
WORKDIR /workspace

# 의존성 다운로드를 별도 레이어로 두어, 소스만 바뀌면 캐시를 재사용한다
COPY gradlew settings.gradle build.gradle ./
COPY gradle gradle
RUN chmod +x gradlew && ./gradlew --no-daemon --console=plain dependencies > /dev/null

COPY src src
# 테스트는 CI에서 실행한다 (Testcontainers가 Docker를 필요로 하므로 이미지 빌드에서는 생략)
RUN ./gradlew --no-daemon --console=plain bootJar -x test \
 && cp "$(ls build/libs/*.jar | grep -v -- '-plain.jar' | head -n 1)" /workspace/app.jar

# ---- 2단계: 실행 ----
FROM eclipse-temurin:21-jre
# prod 프로파일: Swagger 비활성, 쿠키 Secure (application.yml)
ENV TZ=Asia/Seoul \
    SPRING_PROFILES_ACTIVE=prod

RUN groupadd --system tilly \
 && useradd --system --gid tilly --no-create-home --shell /usr/sbin/nologin tilly
WORKDIR /app
COPY --from=build --chown=tilly:tilly /workspace/app.jar app.jar

USER tilly
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
