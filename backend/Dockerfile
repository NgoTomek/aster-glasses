FROM python:3.14-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PORT=8080
WORKDIR /app
COPY requirements.cloud.txt ./
RUN pip install --no-cache-dir -r requirements.cloud.txt \
    && useradd --uid 10001 --create-home aster
# Explicit extensions keep local keys, recording data and browser artifacts out.
COPY *.py *.html *.js *.css *.svg *.webmanifest ./
RUN python build_wearer.py && chown -R aster:aster /app
USER aster
EXPOSE 8080
CMD ["python", "run_cloud.py"]
