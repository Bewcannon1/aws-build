# syntax=docker/dockerfile:1
#
# Recipe for the app's container image. Build it with:
#   docker build -t aws-build:dev .
#
# It has two STAGES. The first installs dependencies; the second is the small,
# clean image we actually ship. Only what we explicitly copy crosses between them.

# ─────────────────────────── Stage 1: builder ───────────────────────────
# "slim" = Debian Linux with just enough to run Python. "trixie" = Debian 13.
# Naming the Debian release means a future Debian upgrade can't surprise us.
FROM python:3.12-slim-trixie AS builder

# Install dependencies into a virtual environment so we can copy them as one folder.
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

# Copy ONLY the requirements first. Docker caches each step ("layer"); as long as
# requirements.txt hasn't changed, the slow pip install below is reused from cache
# even when the app code changes.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt


# ─────────────────────────── Stage 2: runtime ───────────────────────────
# Start fresh from the same base. Nothing from the builder comes along unless we COPY it.
FROM python:3.12-slim-trixie AS runtime

ENV PATH="/opt/venv/bin:$PATH" \
    # Don't write .pyc files (the filesystem doesn't need to change at runtime)
    PYTHONDONTWRITEBYTECODE=1 \
    # Print logs immediately instead of buffering them, so CloudWatch gets them in real time
    PYTHONUNBUFFERED=1

# Install the latest Debian SECURITY FIXES. The python base image is only rebuilt
# every so often, but Debian publishes fixes in between (e.g. for OpenSSL). Without
# this step, a fix that already exists wouldn't reach our image until the base image
# catches up, and the Trivy scan in CI would (rightly) fail the build.
# Deleting the package lists afterwards saves ~20 MB; they're only needed to install.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*

# Create an unprivileged user. If an attacker ever breaks into the app, they get
# this powerless user instead of root.
RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app

WORKDIR /app

# Bring over the installed dependencies, then the app code.
# Files are owned by root, so the app user can READ them but not change them.
COPY --from=builder /opt/venv /opt/venv
COPY app/ ./app/

# From here on, everything (including the running app) runs as the app user.
USER app

# Documentation: the app listens on port 8000 inside the container.
EXPOSE 8000

# The commit this image was built from, stamped on by the build:
#   docker build --build-arg GIT_SHA=abc1234 ...
# It's near the END on purpose: when its value changes, Docker only rebuilds from here down.
ARG GIT_SHA=unknown
ENV GIT_SHA=${GIT_SHA}

# Start the web server. 0.0.0.0 = listen on every network interface, so traffic from
# OUTSIDE the container can reach it. (127.0.0.1 would only accept traffic from inside.)
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
