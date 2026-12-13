"""
Sentiment Prediction API.

Endpoints:
    GET  /health          — service health status
    POST /predict         — single headline sentiment
    POST /predict/batch   — batch headline sentiment
    GET  /metrics         — Prometheus metrics
"""

import json
import logging
import os
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone

from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from pydantic import BaseModel
from utils import load_classifier

# Structured logs go to stdout as one JSON object per line, so Docker,
# CloudWatch Logs (awslogs driver) and any log shipper can parse them directly.
logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"), format="%(message)s")
logger = logging.getLogger("finbert-api")

MAX_TEXT_CHARS = 2000  # longer inputs are truncated by the tokenizer
MAX_BATCH_SIZE = int(os.getenv("MAX_BATCH_SIZE", "64"))  # bounds memory per request


def log(level: str, message: str, **kwargs) -> None:
    """Emit one structured JSON log entry (timestamp, level, message, extras)."""
    entry = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "level": level.upper(),
        "message": message,
        **kwargs,
    }
    logger.log(
        getattr(logging, level.upper(), logging.INFO), json.dumps(entry, default=str)
    )


PREDICTION_REQUESTS = Counter(
    "prediction_requests_total",
    "Total number of predictions served, labelled by predicted sentiment.",
    ["sentiment"],
)
PREDICTION_LATENCY = Histogram(
    "prediction_latency_ms",
    "Model inference latency per prediction call, in milliseconds.",
    buckets=(5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000),
)
PREDICTION_ERRORS = Counter(
    "prediction_errors_total",
    "Total number of failed prediction calls.",
)

load_dotenv()

classifiers = {}


class PredictRequest(BaseModel):
    text: str


class PredictBatchRequest(BaseModel):
    texts: list[str]


class PredictionResult(BaseModel):
    text: str
    sentiment: str
    confidence: float
    latency_ms: float


@asynccontextmanager
async def lifespan(app: FastAPI):
    log("INFO", "Loading model...", model_source=os.getenv("MODEL_SOURCE", "mlflow"))
    try:
        classifiers["sentiment"] = load_classifier()
        log("INFO", "Model loaded successfully")
    except Exception as e:
        # Keep the process up so /health reports 503 (and the orchestrator
        # replaces the task) instead of crash-looping without a useful signal.
        log("ERROR", "Model failed to load", error=str(e), error_type=type(e).__name__)
    yield
    classifiers.clear()
    log("INFO", "Model unloaded")


app = FastAPI(title="Sentiment Analysis API", lifespan=lifespan)


def run_prediction(text: str | list[str]) -> tuple[list[dict], float]:
    """Run the model on one text (or a list of texts).

    Returns the raw pipeline predictions ({"label", "score"} dicts, one per
    input) and the measured inference latency in milliseconds.
    """
    texts = [text] if isinstance(text, str) else list(text)
    start = time.perf_counter()
    predictions = classifiers["sentiment"](texts, truncation=True, max_length=512)
    latency_ms = (time.perf_counter() - start) * 1000
    return predictions, latency_ms


def run_predictions(texts: list[str]) -> list[PredictionResult]:
    try:
        long_inputs = [i for i, t in enumerate(texts) if len(t) > MAX_TEXT_CHARS]
        if long_inputs:
            log(
                "WARNING",
                "Input text exceeds max length and will be truncated",
                max_chars=MAX_TEXT_CHARS,
                indexes=long_inputs,
            )

        predictions, latency_ms = run_prediction(texts)

        results = [
            PredictionResult(
                text=text,
                sentiment=pred["label"],
                confidence=round(float(pred["score"]), 4),
                latency_ms=round(latency_ms, 2),
            )
            for text, pred in zip(texts, predictions)
        ]

        PREDICTION_LATENCY.observe(latency_ms)
        for result in results:
            PREDICTION_REQUESTS.labels(sentiment=result.sentiment).inc()
            # Log metadata only, not the input text, to keep logs small and
            # avoid persisting user-submitted content.
            log(
                "INFO",
                "prediction",
                sentiment=result.sentiment,
                confidence=result.confidence,
                latency_ms=result.latency_ms,
                text_chars=len(result.text),
            )
        return results
    except Exception as e:
        PREDICTION_ERRORS.inc()
        log(
            "ERROR",
            "Prediction failed",
            error=str(e),
            error_type=type(e).__name__,
            batch_size=len(texts),
        )
        raise


def _require_model() -> None:
    if "sentiment" not in classifiers:
        raise HTTPException(status_code=503, detail="Model not loaded")


@app.get("/metrics")
def metrics():
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/health")
def health():
    _require_model()
    return {"status": "ok"}


@app.post("/predict", response_model=PredictionResult)
def predict(request: PredictRequest):
    _require_model()
    if not request.text.strip():
        raise HTTPException(status_code=422, detail="text must not be empty")
    return run_predictions([request.text])[0]


@app.post("/predict/batch", response_model=list[PredictionResult])
def predict_batch(request: PredictBatchRequest):
    _require_model()
    if not request.texts:
        raise HTTPException(status_code=422, detail="texts must not be empty")
    if len(request.texts) > MAX_BATCH_SIZE:
        raise HTTPException(
            status_code=422, detail=f"texts must contain at most {MAX_BATCH_SIZE} items"
        )
    if any(not t.strip() for t in request.texts):
        raise HTTPException(status_code=422, detail="texts must not contain empty strings")
    return run_predictions(request.texts)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(
        app,
        host=os.getenv("API_HOST", "0.0.0.0"),
        port=int(os.getenv("API_PORT", "8000")),
    )
