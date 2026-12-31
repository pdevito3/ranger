FROM python:3.14-alpine
COPY requirements.txt /app/
RUN apk add --no-cache curl \
    && pip install --no-cache-dir --root-user-action=ignore -r /app/requirements.txt \
    && adduser -D -H -u 10001 ranger \
    && install -d -o ranger /data
COPY alerts.py docker_api.py push.py ranger_monitor.py timeline.py /app/
ENV RANGER_DB=/data/ranger.sqlite3
USER ranger
VOLUME /data
CMD ["python", "/app/ranger_monitor.py"]
