#!/bin/bash
set -Eeuo pipefail
exec > >(tee -a /var/log/kore-proxy-bootstrap.log) 2>&1
trap 'status=$?; echo "Bootstrap do proxy falhou na linha $${LINENO} (status $${status})." >&2; exit "$${status}"' ERR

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

wait_for_frontend() {
  local port="$1"
  local attempt status
  for ((attempt = 1; attempt <= 60; attempt++)); do
    status="$(curl -sS -o /dev/null -w '%%{http_code}' --connect-timeout 3 --max-time 5 "http://127.0.0.1:$port/" || true)"
    if [ "$status" = "200" ]; then
      return 0
    fi
    sleep 5
  done
  echo "Frontend na porta $port não ficou pronto após 5 minutos." >&2
  return 1
}

# Atualizacao do sistema e instalacao do Nginx e utilitarios
export DEBIAN_FRONTEND=noninteractive
retry apt-get update -y
retry apt-get install -y ca-certificates curl gnupg lsb-release nginx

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

# Aplicar configuracao do Nginx
cat << 'EOF' > /etc/nginx/nginx.conf
${nginx_config}
EOF

# Container do Frontend React servido localmente para o Nginx do host
mkdir -p /home/ubuntu/app
cat << 'EOF' > /home/ubuntu/app/docker-compose.yml
${proxy_docker_compose}
EOF

chown -R ubuntu:ubuntu /home/ubuntu/app
cd /home/ubuntu/app
docker compose config -q
retry docker compose pull
docker compose up -d

# Pagina de fallback usada quando o container do frontend ainda nao subiu
cat << 'EOF' > /var/www/html/index.html
<!DOCTYPE html>
<html lang="pt-BR">
<head>
  <meta charset="UTF-8">
  <title>Projeto Kore - Iniciando</title>
</head>
<body>
  <h1>Projeto Kore</h1>
  <p>Frontend em inicializacao. Backend privado: ${backend_private_ip}:8080</p>
</body>
</html>
EOF

# Testar e reiniciar o Nginx
nginx -t
systemctl restart nginx
systemctl enable nginx

wait_for_frontend "${frontend_port}"
wait_for_frontend "${frontend_port_2}"

echo "Proxy configurado com sucesso!" > /tmp/user_data_finished.log
