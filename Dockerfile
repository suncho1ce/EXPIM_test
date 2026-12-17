FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    EXPIM_DB=/data/expim.db

WORKDIR /srv
COPY requirements.txt .
RUN pip install -r requirements.txt

COPY app ./app

# Приложение работает не от root; база лежит в томе /data.
RUN useradd --system --uid 10001 expim && mkdir /data && chown expim /data
USER expim
VOLUME ["/data"]

EXPOSE 8000
HEALTHCHECK --interval=60s --timeout=3s --start-period=20s --start-interval=2s \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)"

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1"]
