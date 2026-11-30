FROM python:3.10.12-slim-bookworm@sha256:4d440b214e447deddc0a94de23a3d97d28dfafdf125a8b4bb8073381510c9ee2 AS wheels
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libpq-dev libffi-dev libssl-dev pkg-config libjpeg62-turbo-dev zlib1g-dev && rm -rf /var/lib/apt/lists/*
RUN python -m pip install --no-cache-dir pip==24.3.1 wheel==0.45.1
WORKDIR /build
COPY requirements.lock .
RUN python -m pip wheel --no-deps --wheel-dir /wheels -r requirements.lock

FROM python:3.10.12-slim-bookworm@sha256:4d440b214e447deddc0a94de23a3d97d28dfafdf125a8b4bb8073381510c9ee2
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates tzdata libpq5 && rm -rf /var/lib/apt/lists/*
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 HOME=/root
COPY --from=wheels /wheels /wheels
COPY requirements.lock /opt/requirements.lock
RUN python -m pip install --no-cache-dir --no-deps --no-index --find-links=/wheels -r /opt/requirements.lock && rm -rf /wheels
WORKDIR /root/SeenBot
COPY . ./
LABEL personal.application="seen-bot" personal.migration="20261130"
ENTRYPOINT ["python"]
