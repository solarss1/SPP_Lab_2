from __future__ import annotations

import json
import os
import urllib.error
import urllib.request
from dataclasses import dataclass
from typing import Any, Dict, Optional


AZURE_LANGUAGE_ENDPOINT = os.getenv("AZURE_LANGUAGE_ENDPOINT", "").rstrip("/")
AZURE_LANGUAGE_KEY = os.getenv("AZURE_LANGUAGE_KEY", "")
AZURE_LANGUAGE_API_VERSION = os.getenv("AZURE_LANGUAGE_API_VERSION", "2023-04-01")


@dataclass
class AzureLanguageConfig:
    enabled: bool
    endpoint_configured: bool
    key_configured: bool
    api_version: str

    def as_dict(self) -> Dict[str, Any]:
        return {
            "enabled": self.enabled,
            "endpoint_configured": self.endpoint_configured,
            "key_configured": self.key_configured,
            "api_version": self.api_version,
        }


def get_azure_language_config() -> AzureLanguageConfig:
    endpoint_configured = bool(AZURE_LANGUAGE_ENDPOINT)
    key_configured = bool(AZURE_LANGUAGE_KEY)
    return AzureLanguageConfig(
        enabled=endpoint_configured and key_configured,
        endpoint_configured=endpoint_configured,
        key_configured=key_configured,
        api_version=AZURE_LANGUAGE_API_VERSION,
    )


def normalize_azure_sentiment(label: str) -> str:
    low = label.lower()
    if low == "positive":
        return "Позитивний 😃"
    if low == "negative":
        return "Негативний 😡"
    if low == "neutral":
        return "Нейтральний 😐"
    if low == "mixed":
        return "Змішаний 😐"
    return label


def _confidence_for_label(confidence_scores: Dict[str, Any], label: str) -> float:
    low = label.lower()
    value = confidence_scores.get(low)
    if value is None and low == "mixed":
        value = max(float(confidence_scores.get("positive", 0)), float(confidence_scores.get("negative", 0)))
    return float(value or 0.0)


def analyze_azure_sentiment(text: str, language: str = "auto", opinion_mining: bool = False) -> Dict[str, Any]:
    """Call Azure AI Language Sentiment Analysis.

    The endpoint and key are read from AZURE_LANGUAGE_ENDPOINT and AZURE_LANGUAGE_KEY.
    The function returns a compact structure that is easy to compare with local models,
    while still preserving the raw Azure response for debugging and lab reporting.
    """
    config = get_azure_language_config()
    if not config.enabled:
        raise RuntimeError(
            "Azure AI Language is not configured. Set AZURE_LANGUAGE_ENDPOINT and AZURE_LANGUAGE_KEY."
        )

    document: Dict[str, Any] = {"id": "1", "text": text}
    if language and language.lower() != "auto":
        document["language"] = language

    payload = {
        "kind": "SentimentAnalysis",
        "parameters": {
            "modelVersion": "latest",
            "opinionMining": bool(opinion_mining),
        },
        "analysisInput": {
            "documents": [document]
        },
    }

    url = f"{AZURE_LANGUAGE_ENDPOINT}/language/:analyze-text?api-version={AZURE_LANGUAGE_API_VERSION}"
    data = json.dumps(payload).encode("utf-8")
    request = urllib.request.Request(
        url,
        data=data,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Ocp-Apim-Subscription-Key": AZURE_LANGUAGE_KEY,
        },
    )

    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Azure AI Language request failed with HTTP {exc.code}: {body}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"Azure AI Language request failed: {exc.reason}") from exc

    documents = raw.get("results", {}).get("documents", [])
    errors = raw.get("results", {}).get("errors", [])
    if errors:
        raise RuntimeError(f"Azure AI Language returned errors: {errors}")
    if not documents:
        raise RuntimeError(f"Azure AI Language returned no documents: {raw}")

    doc = documents[0]
    sentiment = str(doc.get("sentiment", "unknown"))
    scores = doc.get("confidenceScores", {}) or {}

    sentences = []
    for sentence in doc.get("sentences", []) or []:
        s_label = str(sentence.get("sentiment", "unknown"))
        s_scores = sentence.get("confidenceScores", {}) or {}
        sentences.append({
            "text": sentence.get("text", ""),
            "sentiment": s_label,
            "label": normalize_azure_sentiment(s_label),
            "score": _confidence_for_label(s_scores, s_label),
            "confidence_scores": s_scores,
            "opinions": sentence.get("opinions", []),
        })

    return {
        "provider": "azure_ai_language",
        "prediction": {
            "label": normalize_azure_sentiment(sentiment),
            "score": _confidence_for_label(scores, sentiment),
            "raw_label": sentiment,
            "confidence_scores": scores,
        },
        "sentences": sentences,
        "opinion_mining": bool(opinion_mining),
        "language": language,
        "raw": raw,
    }
