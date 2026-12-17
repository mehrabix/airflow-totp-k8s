# Custom Airflow image with TOTP 2FA and the DagSmith visual DAG editor.
# Build context: this `app/` directory.
#
#   docker build -t ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith ./app
#   docker push ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith
FROM apache/airflow:3.4.1

USER airflow

RUN pip install --no-cache-dir "pyotp==2.12.5" "segno==1.6.6" "airflow-dagsmith==0.2.0"

COPY --chown=airflow:root totp_auth /opt/airflow/totp_auth
COPY --chown=airflow:root config/webserver_config.py /opt/airflow/config/webserver_config.py

ENV PYTHONPATH=/opt/airflow
