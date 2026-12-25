"""SeyoAWE troubleshooting assistant: a small RAG service.

  GET  /          chat page
  POST /api/ask   {"question": "..."} -> {"answer": "...", "sources": [...]}
  GET  /healthz   liveness and readiness (does not call Bedrock)
  GET  /metrics   Prometheus metrics

Configuration (environment):
  AWS_REGION          Bedrock region (default eu-central-1)
  RAG_MODEL_ID        chat model or inference profile
  RAG_EMBED_MODEL_ID  embedding model
  RAG_DOCS_DIR        mounted documentation (ConfigMap rag-docs)
  RAG_LOGS_DIR        the engine's logs/ directory (read-only)
  PROMETHEUS_URL      for the live status in every answer
"""
import logging
import os
import threading
import time

from flask import Flask, Response, jsonify, request, send_from_directory
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest

from assistant import Assistant

VERSION = os.environ.get("RAG_VERSION", "dev")
MAX_QUESTION = 2000

QUESTIONS = Counter("rag_questions_total", "Questions answered", ["result"])
ANSWER_SECONDS = Histogram("rag_answer_seconds", "Time to answer a question",
                           buckets=(1, 2, 4, 8, 16, 32, 64))
INDEX_CHUNKS = Gauge("rag_index_chunks", "Chunks in the index", ["kind"])

log = logging.getLogger("rag")


def assistant_from_env():
    from bedrock import Bedrock
    from status import PrometheusStatus

    llm = Bedrock(
        region=os.environ.get("AWS_REGION", "eu-central-1"),
        model_id=os.environ.get("RAG_MODEL_ID", "eu.amazon.nova-2-lite-v1:0"),
        embed_model_id=os.environ.get("RAG_EMBED_MODEL_ID", "amazon.titan-embed-text-v2:0"),
    )
    prometheus = os.environ.get("PROMETHEUS_URL")
    return Assistant(
        llm,
        docs_dir=os.environ.get("RAG_DOCS_DIR", "/opt/rag/docs"),
        logs_dir=os.environ.get("RAG_LOGS_DIR", "/opt/rag/logs"),
        status=PrometheusStatus(prometheus) if prometheus else None,
    )


def _warm_up(assistant):
    """Build the index in the background so the first question is fast."""
    try:
        assistant.refresh()
    except Exception:  # noqa: BLE001 - the next question retries
        log.exception("initial indexing failed")


def create_app(assistant=None, warm_up=True):
    app = Flask(__name__, static_folder="static")
    if assistant is None:
        assistant = assistant_from_env()
    if warm_up:
        threading.Thread(target=_warm_up, args=(assistant,), daemon=True).start()

    @app.get("/")
    def index():
        return send_from_directory(app.static_folder, "index.html")

    @app.get("/healthz")
    def healthz():
        return jsonify(status="ok", version=VERSION)

    @app.post("/api/ask")
    def ask():
        data = request.get_json(silent=True) or {}
        question = str(data.get("question", "")).strip()
        if not question:
            return jsonify(error="question is required"), 400
        if len(question) > MAX_QUESTION:
            return jsonify(error=f"question is longer than {MAX_QUESTION} characters"), 400
        started = time.monotonic()
        try:
            result = assistant.answer(question)
        except Exception:  # noqa: BLE001 - report any model or index failure as 502
            log.exception("answer failed")
            QUESTIONS.labels("error").inc()
            return jsonify(error="the assistant could not answer, see the service log"), 502
        ANSWER_SECONDS.observe(time.monotonic() - started)
        QUESTIONS.labels("ok").inc()
        return jsonify(result)

    @app.get("/metrics")
    def metrics():
        for kind, count in assistant.counts().items():
            INDEX_CHUNKS.labels(kind).set(count)
        return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)

    return app


logging.basicConfig(level=logging.INFO, format="[%(asctime)s] [%(levelname)s] [%(name)s] %(message)s")

if __name__ == "__main__":
    create_app().run(host="0.0.0.0", port=int(os.environ.get("PORT", "8000")))
