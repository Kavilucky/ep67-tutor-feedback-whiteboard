# Локальный faster-whisper для голосовых преподавателя (эпизод 67, пример, образ не собирался). Модель скачивается при первом запуске в том /models.
FROM python:3.12-slim
RUN pip install --no-cache-dir "faster-whisper==1.2.1"
RUN useradd --create-home --uid 10001 app && mkdir /models && chown app /models
COPY whisper_service.py /app/whisper_service.py
USER app
ENV HF_HOME=/models PYTHONUNBUFFERED=1
EXPOSE 9000
CMD ["python", "/app/whisper_service.py"]
