FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /srv

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app

# Sin root: Docker permite a usuarios normales abrir puertos bajos como el 83.
RUN useradd --no-create-home --shell /usr/sbin/nologin biotime
USER biotime

ENTRYPOINT ["python", "-m", "app.main"]
