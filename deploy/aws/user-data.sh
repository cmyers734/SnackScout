#!/usr/bin/env bash
# First boot of the SnackScout server (EC2 user data, runs once as root). Log: /var/log/cloud-init-output.log
#
# The server never pulls code. It runs the container image GitHub Actions builds and pushes to ECR:
#   /etc/snackscout/image.env   IMAGE=<ecr repo>:<git sha>   (the deploy writes this, then restarts)
#   /srv/snackscout/            everything that must survive a new image: database, .env, clips, cache, analysis
# Caddy (on the host) serves https and forwards to the container on 127.0.0.1:5000.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive

DOMAIN="${domain}"
REGION="${region}"
ECR_REPO="${ecr_repo}"
LOG_GROUP="${log_group}"
REGISTRY="$${ECR_REPO%%/*}"

# ---- packages: docker, ECR login helper, aws cli, caddy
apt-get update -y
apt-get install -y docker.io amazon-ecr-credential-helper curl gnupg debian-keyring debian-archive-keyring apt-transport-https
snap wait system seed.loaded   # snap refuses installs until the image's snaps are seeded
snap install aws-cli --classic
AWS=/snap/bin/aws               # cloud-init's PATH may not include /snap/bin
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
apt-get update -y
apt-get install -y caddy
systemctl enable --now docker

# Docker signs in to ECR with the server's IAM role (no stored password).
mkdir -p /root/.docker
cat > /root/.docker/config.json <<EOF
{ "credHelpers": { "$REGISTRY": "ecr-login" } }
EOF

# 2 GB swap: OpenCV video analysis can spike past the 2 GB of memory.
if [ ! -f /swapfile ]; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ---- data folder (owned by uid 1000 = the container's "snack" user)
mkdir -p /srv/snackscout/data /srv/snackscout/clips /srv/snackscout/cache /srv/snackscout/analysis
touch /srv/snackscout/.env
add_env() {  # add KEY=VALUE only if KEY isn't in .env yet (the Settings page edits .env too)
  grep -q "^$1=" /srv/snackscout/.env || printf '%s=%s\n' "$1" "$2" >> /srv/snackscout/.env
}
# Every SSM parameter under /snackscout/env/ becomes one .env line, e.g. /snackscout/env/FTC_EVENTS_TOKEN.
"$AWS" ssm get-parameters-by-path --region "$REGION" --path /snackscout/env/ --with-decryption \
  --query 'Parameters[].[Name,Value]' --output text |
  while IFS=$'\t' read -r name value; do
    [ -n "$name" ] && add_env "$${name##*/}" "$value"
  done
add_env FTC_SEASON 2026
add_env OUR_TEAM_NUMBER 34672
add_env LOCAL_NO_PASSWORD 0
add_env SECRET_KEY "$(openssl rand -hex 32)"
chown -R 1000:1000 /srv/snackscout
chmod 600 /srv/snackscout/.env

# ---- which image to run (the deploy replaces this line)
mkdir -p /etc/snackscout
[ -f /etc/snackscout/image.env ] || echo "IMAGE=$ECR_REPO:latest" > /etc/snackscout/image.env

# ---- the service: pull the image, run it, restart if it stops.
# The container's output goes to CloudWatch (log group $LOG_GROUP, one stream per start) and, through
# the attached "docker run", to the journal as well. non-blocking: a slow CloudWatch never stalls the app.
cat > /etc/snackscout/logging.env <<EOF
LOG_OPTS=--log-driver=awslogs --log-opt awslogs-region=$REGION --log-opt awslogs-group=$LOG_GROUP --log-opt mode=non-blocking --log-opt max-buffer-size=4m
EOF

cat > /etc/systemd/system/snackscout.service <<'EOF'
[Unit]
Description=SnackScout (container)
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
EnvironmentFile=/etc/snackscout/image.env
# HOME so docker finds /root/.docker/config.json (the ECR login helper).
EnvironmentFile=/etc/snackscout/logging.env
Environment=HOME=/root
ExecStartPre=-/usr/bin/docker rm -f snackscout
# "-": if ECR can't be reached after a reboot, run the copy already on disk.
ExecStartPre=-/usr/bin/docker pull $${IMAGE}
ExecStart=/usr/bin/docker run --rm --name snackscout \
  -p 127.0.0.1:5000:5000 \
  $LOG_OPTS \
  -v /srv/snackscout/data:/data \
  -v /srv/snackscout/.env:/app/.env \
  -v /srv/snackscout/clips:/app/clips \
  -v /srv/snackscout/cache:/app/cache \
  -v /srv/snackscout/analysis:/app/analysis \
  $${IMAGE}
ExecStop=/usr/bin/docker stop -t 20 snackscout
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF

# Deploy helper the GitHub action calls through SSM:  snackscout-deploy <image:tag>
cat > /usr/local/bin/snackscout-deploy <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export HOME=/root
IMAGE="$${1:?usage: snackscout-deploy <image:tag>}"
docker pull "$IMAGE"                       # fail here, before touching the running copy
echo "IMAGE=$IMAGE" > /etc/snackscout/image.env
systemctl restart snackscout
for i in $(seq 1 30); do
  if curl -fsS -o /dev/null http://127.0.0.1:5000/api/public/status; then
    echo "SnackScout is up on $IMAGE"
    docker image prune -af --filter "until=168h" >/dev/null || true
    exit 0
  fi
  sleep 2
done
echo "SnackScout did not answer after 60 s:" >&2
journalctl -u snackscout -n 50 --no-pager >&2
exit 1
EOF
chmod 755 /usr/local/bin/snackscout-deploy

systemctl daemon-reload
systemctl enable snackscout
systemctl start snackscout || true   # keeps retrying every 15 s until the first image is pushed

# ---- https
cat > /etc/caddy/Caddyfile <<EOF
$DOMAIN {
    encode gzip
    reverse_proxy 127.0.0.1:5000
}
EOF
systemctl reload caddy || systemctl restart caddy
