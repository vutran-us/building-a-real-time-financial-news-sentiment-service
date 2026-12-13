# Task 4: FastAPI inference service image.
# Docs: https://docs.docker.com/reference/dockerfile/
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    HF_HOME=/opt/hf-cache

WORKDIR /srv

# Dependencies first so this layer is cached across code-only changes.
# requirements-prod.txt = runtime deps with CPU-only torch (see the file header).
COPY requirements-prod.txt .
RUN pip install --no-cache-dir -r requirements-prod.txt

# Bake the HuggingFace model into the image and apply the starter's id2label
# patch (scripts/smoke_test.py). The running container then needs no outbound
# access to huggingface.co, and every task starts from identical weights.
ARG HF_MODEL_ID=baptle/FinBERT_market_based
ENV HF_MODEL_ID=${HF_MODEL_ID}
COPY scripts/smoke_test.py /tmp/smoke_test.py
RUN python /tmp/smoke_test.py \
    && rm -f /tmp/smoke_test.py \
    && chmod -R a+rX "$HF_HOME"

# Unprivileged runtime user; model cache and code stay root-owned (read-only).
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin appuser

COPY app/ app/

ENV MODEL_SOURCE=huggingface \
    HF_HUB_OFFLINE=1 \
    API_HOST=0.0.0.0 \
    API_PORT=8000

USER 10001
EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=90s --retries=3 \
  CMD ["python", "-c", "import os, urllib.request; urllib.request.urlopen('http://127.0.0.1:%s/health' % os.getenv('API_PORT', '8000'), timeout=4)"]

# app/main.py starts uvicorn on API_HOST:API_PORT.
CMD ["python", "app/main.py"]
