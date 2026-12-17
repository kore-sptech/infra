#!/bin/bash
set -Eeuo pipefail
exec > >(tee -a /var/log/kore-backend-bootstrap.log) 2>&1
trap 'status=$?; echo "Bootstrap do backend falhou na linha $${LINENO} (status $${status})." >&2; exit "$${status}"' ERR

retry() {
  local attempt=1
  until "$@"; do
    if [ "$attempt" -ge 5 ]; then
      return 1
    fi
    sleep "$((attempt * 10))"
    attempt=$((attempt + 1))
  done
}

wait_for_health() {
  local container="$1"
  local attempt status
  for ((attempt = 1; attempt <= 60; attempt++)); do
    status="$(docker inspect --format='{{.State.Health.Status}}' "$container" 2>/dev/null || true)"
    if [ "$status" = "healthy" ]; then
      return 0
    fi
    sleep 10
  done
  docker logs "$container" >&2 || true
  echo "Container $container não ficou saudável após 10 minutos." >&2
  return 1
}

seed_container=""
cleanup_seed() {
  if [ -n "$seed_container" ] && docker inspect "$seed_container" >/dev/null 2>&1; then
    docker rm -f "$seed_container" >/dev/null || true
  fi
}
trap cleanup_seed EXIT

# Atualizacao do sistema e instalacao de dependencias via NAT Gateway
export DEBIAN_FRONTEND=noninteractive
retry apt-get update -y
retry apt-get install -y ca-certificates curl gnupg lsb-release openssl

# Instalacao do Docker e Docker Compose
install -m 0755 -d /etc/apt/keyrings
retry curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /tmp/docker.gpg
gpg --dearmor -o /etc/apt/keyrings/docker.gpg /tmp/docker.gpg
rm -f /tmp/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo \
  "deb [arch="$(dpkg --print-architecture)" signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  "$(. /etc/os-release && echo "$VERSION_CODENAME")" stable" | \
  tee /etc/apt/sources.list.d/docker.list > /dev/null

retry apt-get update -y
retry apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
usermod -aG docker ubuntu

# Pasta do projeto no servidor privado
mkdir -p /home/ubuntu/app
cat << 'EOF' > /home/ubuntu/app/docker-compose.yml
${backend_docker_compose}
EOF

cat << 'EOF' > /home/ubuntu/app/.env
${backend_env_file}
EOF
chmod 600 /home/ubuntu/app/.env

# Os dois serviços compartilham esta chave para validar os mesmos tokens.
if ! grep -Eq '^JWT_SECRET=[^[:space:]]{32,}$' /home/ubuntu/app/.env; then
  sed -i '/^JWT_SECRET=/d' /home/ubuntu/app/.env
  printf 'JWT_SECRET=%s\n' "$(openssl rand -hex 32)" >> /home/ubuntu/app/.env
fi
chmod 600 /home/ubuntu/app/.env

# Credenciais e configuracao do S3, lidas apenas pelo container kore-main
cat << 'EOF' > /home/ubuntu/app/aws.env
${backend_aws_env_file}
EOF
chmod 600 /home/ubuntu/app/aws.env

chown -R ubuntu:ubuntu /home/ubuntu/app
cd /home/ubuntu/app
docker compose config -q
retry docker compose pull

# Banco, RabbitMQ e Redis precisam estar prontos antes do seed ou das APIs.
docker compose up -d database rabbitmq redis
wait_for_health kore-database
wait_for_health kore-rabbitmq
wait_for_health kore-redis

# O seed executa sem portas publicadas e sem iniciar o servidor HTTP. Assim,
# os dados de demonstração são criados antes das APIs de produção.
docker compose run -d --no-deps --name kore-seed \
  -e SPRING_PROFILES_ACTIVE=dev \
  -e SPRING_MAIN_WEB_APPLICATION_TYPE=none \
  -e JAVA_TOOL_OPTIONS=-Xmx512m \
  kore-main > /tmp/kore-seed-container-id
seed_container="$(cat /tmp/kore-seed-container-id)"
seed_completed=false
for ((attempt = 1; attempt <= 120; attempt++)); do
  if docker logs "$seed_container" 2>&1 | grep -Eq 'Database Seeder executado com sucesso|Banco de dados já populado\. Seed ignorado'; then
    seed_completed=true
    break
  fi

  seed_status="$(docker inspect --format='{{.State.Status}}' "$seed_container" 2>/dev/null || true)"
  if [ "$seed_status" = "exited" ] || [ "$seed_status" = "dead" ]; then
    docker logs "$seed_container" >&2 || true
    echo "O seed de demonstração terminou antes de informar sucesso." >&2
    exit 1
  fi
  sleep 10
done

if [ "$seed_completed" != "true" ]; then
  docker logs "$seed_container" >&2 || true
  echo "O seed de demonstração excedeu o limite de 20 minutos." >&2
  exit 1
fi
docker stop "$seed_container" >/dev/null
docker rm "$seed_container" >/dev/null
seed_container=""
rm -f /tmp/kore-seed-container-id

docker compose up -d kore-main kore-notification
wait_for_health kore-main
wait_for_health kore-notification

echo "Backend configurado com sucesso!" > /tmp/user_data_backend_finished.log
