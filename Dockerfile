# SnackScout server image. Built by .github/workflows/deploy.yml for linux/arm64 (the AWS server).
# Everything that changes at runtime lives OUTSIDE the image, in volumes the server mounts:
#   /data/snackscout.db   notes database (SNACKSCOUT_DB)
#   /app/.env             settings (the Settings page edits it)
#   /app/clips /app/cache /app/analysis
FROM python:3.12-slim

# ffmpeg cuts match clips. libgl1/libglib2.0-0 are needed by opencv-contrib-python. unzip for the deno install.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg libgl1 libglib2.0-0 curl unzip ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# yt-dlp uses a JavaScript runtime (deno) to keep YouTube downloads working.
RUN curl -fsSL https://deno.land/install.sh | DENO_INSTALL=/usr/local sh -s -- -y \
 && deno --version

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY . .

RUN useradd --uid 1000 --create-home snack \
 && mkdir -p /data clips cache analysis \
 && chown -R snack:snack /data /app
USER snack

ARG GIT_SHA=dev
ENV HOST=0.0.0.0 \
    PORT=5000 \
    SNACKSCOUT_DB=/data/snackscout.db \
    PYTHONUNBUFFERED=1 \
    SNACKSCOUT_GIT_SHA=$GIT_SHA
EXPOSE 5000
CMD ["python", "app.py"]
