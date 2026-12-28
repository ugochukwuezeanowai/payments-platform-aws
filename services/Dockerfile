FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /srv

# Pull in the latest security fixes for the operating system packages in the base image.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app ./app

RUN useradd --system --uid 10001 appuser
USER appuser

# One image, three services: SERVICE is accounts, statements or transfers.
ENV SERVICE=transfers
EXPOSE 8080
CMD ["sh", "-c", "exec gunicorn --bind 0.0.0.0:8080 --workers 2 --threads 4 --access-logfile - app.${SERVICE}:app"]
