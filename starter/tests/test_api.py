"""
Integration tests for the Sentiment Analysis API.
"""

import pytest
from fastapi.testclient import TestClient

VALID_SENTIMENTS = {"positive", "negative", "neutral"}
RESULT_FIELDS = {"text", "sentiment", "confidence", "latency_ms"}

HEADLINES = [
    "The company reported record profits and raised its dividend.",
    "The firm filed for bankruptcy after massive losses.",
    "Stocks closed flat on Friday amid low trading volume.",
]


def assert_valid_result(body: dict, text: str) -> None:
    assert set(body) == RESULT_FIELDS
    assert body["text"] == text
    assert body["sentiment"] in VALID_SENTIMENTS
    assert 0.0 <= body["confidence"] <= 1.0
    assert body["latency_ms"] >= 0.0


def test_health_ok(client: TestClient):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


@pytest.mark.parametrize("text", HEADLINES)
def test_predict_returns_valid_response(client: TestClient, text):
    response = client.post("/predict", json={"text": text})
    assert response.status_code == 200
    assert_valid_result(response.json(), text)


@pytest.mark.parametrize("text", ["", "   "])
def test_predict_empty_text_returns_422(client: TestClient, text):
    response = client.post("/predict", json={"text": text})
    assert response.status_code == 422


def test_predict_batch(client: TestClient):
    response = client.post("/predict/batch", json={"texts": HEADLINES})
    assert response.status_code == 200
    body = response.json()
    assert isinstance(body, list)
    assert len(body) == len(HEADLINES)
    for item, text in zip(body, HEADLINES):
        assert_valid_result(item, text)


def test_predict_batch_empty_list_returns_422(client: TestClient):
    response = client.post("/predict/batch", json={"texts": []})
    assert response.status_code == 422


def test_metrics_exposes_prediction_metrics(client: TestClient):
    client.post("/predict", json={"text": HEADLINES[0]})
    response = client.get("/metrics")
    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/plain")
    assert "prediction_requests_total" in response.text
    assert "prediction_latency_ms_bucket" in response.text
    assert "prediction_errors_total" in response.text


def test_returns_503_when_model_not_loaded(client: TestClient, monkeypatch):
    from app import main

    # Temporarily empty the shared classifier registry; monkeypatch restores it.
    monkeypatch.setattr(main, "classifiers", {})
    assert client.get("/health").status_code == 503
    assert client.post("/predict", json={"text": HEADLINES[0]}).status_code == 503
    assert client.post("/predict/batch", json={"texts": HEADLINES}).status_code == 503
