FROM python:3.13-alpine

ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /srv

# Alpine ships without Perl and the full util-linux toolset, which removes the packages the
# first scan flagged. Still apply any newer security fixes available at build time.
RUN apk upgrade --no-cache

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY schema.sql ./schema.sql
COPY app ./app

RUN adduser -S -u 10001 appuser
USER appuser

# One image, three services: SERVICE is accounts, statements or transfers.
ENV SERVICE=transfers
EXPOSE 8080
CMD ["sh", "-c", "exec gunicorn --bind 0.0.0.0:8080 --workers 2 --threads 4 --keep-alive 75 --access-logfile - app.${SERVICE}:app"]
