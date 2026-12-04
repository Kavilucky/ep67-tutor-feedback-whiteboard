"""Локальная расшифровка голосовых голосовых преподавателя (эп. 67). Пример, не проверялся в контейнере.

POST /transcribe  тело запроса: аудиофайл (ogg из Telegram, wav, mp3). Ответ: {"text": "...", "duration": 12.3, "speech": 10.8}
GET  /health      ответ 200, когда модель загружена

Пределы: размер тела (MAX_BYTES), длительность (MAX_SECONDS). Тишину отрезает VAD. Тексты и аудио не пишутся ни в лог, ни на диск.
Запросы обрабатываются по одному: на слабом сервере две расшифровки сразу только замедлят друг друга.
"""
import io
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer

from faster_whisper import WhisperModel
from faster_whisper.audio import decode_audio

MAX_BYTES = int(os.environ.get("MAX_BYTES", str(2 * 1024 * 1024)))
MAX_SECONDS = float(os.environ.get("MAX_SECONDS", "60"))
MODEL_NAME = os.environ.get("WHISPER_MODEL", "small")
LANGUAGE = os.environ.get("WHISPER_LANGUAGE", "ru")
PORT = int(os.environ.get("PORT", "9000"))
HOST = os.environ.get("BIND_HOST", "0.0.0.0")
RATE = 16000


def transcribe(model, body):
    """Возвращает (код ответа, словарь). Ничего не сохраняет."""
    try:
        audio = decode_audio(io.BytesIO(body), sampling_rate=RATE)
    except Exception:  # неизвестный или поврежденный формат
        return 400, {"error": "bad_audio"}
    duration = len(audio) / RATE
    if duration == 0:
        return 400, {"error": "bad_audio"}
    if duration > MAX_SECONDS + 0.5:  # секунда округления в Telegram
        return 413, {"error": "too_long", "duration": round(duration, 1)}
    segments, info = model.transcribe(audio, language=LANGUAGE, vad_filter=True, vad_parameters={"min_silence_duration_ms": 500},
                                      beam_size=5, condition_on_previous_text=False)
    text = " ".join(s.text.strip() for s in segments).strip()
    return 200, {"text": text[:2000], "duration": round(duration, 1), "speech": round(float(info.duration_after_vad), 1)}


class Handler(BaseHTTPRequestHandler):
    timeout = 30          # медленный клиент не должен держать очередь
    model = None

    def reply(self, code, data):
        out = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_GET(self):
        self.reply(200 if self.path == "/health" else 404, {"ok": self.path == "/health"})

    def do_POST(self):
        if self.path != "/transcribe":
            return self.reply(404, {"error": "not_found"})
        try:
            size = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "no_length"})
        if size <= 0:
            return self.reply(400, {"error": "empty"})
        if size > MAX_BYTES:
            self.close_connection = True
            left = min(size, 8 * MAX_BYTES)  # дочитываем и выбрасываем, чтобы клиент получил ответ, а не обрыв
            while left > 0:
                chunk = self.rfile.read(min(left, 65536))
                if not chunk:
                    break
                left -= len(chunk)
            return self.reply(413, {"error": "too_big"})
        body = self.rfile.read(size)
        try:
            code, data = transcribe(self.model, body)
        except Exception as e:  # сбой модели: сценарий попросит преподавателя прислать голосовое ещё раз
            print("ошибка расшифровки:", type(e).__name__, flush=True)
            code, data = 500, {"error": "failed"}
        self.reply(code, data)

    def log_message(self, fmt, *args):  # только метод, путь и код: без содержимого
        print("%s %s" % (self.address_string(), fmt % args), flush=True)


def main():
    Handler.model = WhisperModel(MODEL_NAME, device="cpu", compute_type="int8")
    print(f"модель {MODEL_NAME} загружена, порт {PORT}, предел {MAX_SECONDS:.0f} с и {MAX_BYTES} байт", flush=True)
    HTTPServer((HOST, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
