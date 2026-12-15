FROM python:3.12-alpine

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN addgroup -S relay && adduser -S -G relay -H -s /sbin/nologin relay

WORKDIR /srv
COPY relay.py .

USER relay
EXPOSE 8080
CMD ["python3", "relay.py"]
