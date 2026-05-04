from __future__ import annotations

import os
import threading
from dataclasses import dataclass
from functools import lru_cache
from typing import Any, Dict, List, Optional

import numpy as np
import torch
from transformers import pipeline


MULTILINGUAL_MODEL = os.getenv("MULTILINGUAL_MODEL", "cardiffnlp/twitter-xlm-roberta-base-sentiment")
ENGLISH_MODEL = os.getenv("ENGLISH_MODEL", "distilbert-base-uncased-finetuned-sst-2-english")
EMOTION_MODEL = os.getenv("EMOTION_MODEL", "SamLowe/roberta-base-go_emotions")
MAX_LENGTH = int(os.getenv("MAX_LENGTH", "512"))

_MODEL_LOCK = threading.Lock()


def get_device_id() -> int:
    """Return Hugging Face pipeline device id: 0 for CUDA, -1 for CPU."""
    return 0 if torch.cuda.is_available() else -1


@dataclass
class Prediction:
    label: str
    score: float
    raw_label: str

    def as_dict(self) -> Dict[str, Any]:
        return {"label": self.label, "score": self.score, "raw_label": self.raw_label}


def normalize_multilingual_label(label: str) -> str:
    low = label.lower()
    if "0" in low or "negative" in low:
        return "Негативний 😡"
    if "1" in low or "neutral" in low:
        return "Нейтральний 😐"
    return "Позитивний 😃"


def normalize_binary_label(label: str) -> str:
    return "Positive" if label.upper() == "POSITIVE" else "Negative"


@lru_cache(maxsize=1)
def multilingual_pipeline():
    with _MODEL_LOCK:
        return pipeline(
            task="text-classification",
            model=MULTILINGUAL_MODEL,
            tokenizer=MULTILINGUAL_MODEL,
            device=get_device_id(),
            truncation=True,
            max_length=MAX_LENGTH,
        )


@lru_cache(maxsize=1)
def english_pipeline():
    with _MODEL_LOCK:
        return pipeline(
            task="sentiment-analysis",
            model=ENGLISH_MODEL,
            device=get_device_id(),
            truncation=True,
            max_length=MAX_LENGTH,
        )


@lru_cache(maxsize=1)
def emotion_pipeline():
    with _MODEL_LOCK:
        return pipeline(
            task="text-classification",
            model=EMOTION_MODEL,
            device=get_device_id(),
            top_k=None,
            truncation=True,
            max_length=MAX_LENGTH,
        )


def analyze_multilingual_text(text: str) -> Prediction:
    result = multilingual_pipeline()(text)[0]
    return Prediction(
        label=normalize_multilingual_label(result["label"]),
        score=float(result["score"]),
        raw_label=str(result["label"]),
    )


def analyze_english_text(text: str) -> Prediction:
    result = english_pipeline()(text)[0]
    return Prediction(
        label=normalize_binary_label(result["label"]),
        score=float(result["score"]),
        raw_label=str(result["label"]),
    )


def analyze_emotions(text: str, top_k: int = 5) -> List[Dict[str, Any]]:
    raw = emotion_pipeline()(text)[0]
    raw = sorted(raw, key=lambda item: item["score"], reverse=True)
    return [
        {"label": str(item["label"]), "score": float(item["score"])}
        for item in raw[:top_k]
    ]


def explain_by_word_occlusion(text: str, max_words: int = 80) -> Dict[str, Any]:
    """Lightweight XAI fallback: remove one word at a time and measure confidence drop.

    Positive contribution means that the removed word supported the original predicted class.
    This preserves the explainability idea from the notebook while keeping the API reliable
    in low-memory Azure CPU deployments where full SHAP can be expensive.
    """
    words = text.split()[:max_words]
    if not words:
        return {"prediction": None, "tokens": []}

    base = english_pipeline()(text)[0]
    base_label = base["label"]
    base_score = float(base["score"])
    rows = []
    for i, word in enumerate(words):
        shortened = " ".join(words[:i] + words[i + 1 :]) or word
        result = english_pipeline()(shortened)[0]
        if result["label"] == base_label:
            contribution = base_score - float(result["score"])
        else:
            contribution = base_score + float(result["score"])
        rows.append({"token": word, "contribution": float(contribution)})

    rows = sorted(rows, key=lambda item: abs(item["contribution"]), reverse=True)
    return {
        "prediction": {
            "label": normalize_binary_label(base_label),
            "raw_label": base_label,
            "score": base_score,
        },
        "method": "word_occlusion",
        "tokens": rows,
    }


def explain_with_shap(text: str) -> Dict[str, Any]:
    """Run SHAP if available. Returns a compact summary, not a notebook plot."""
    import shap

    classifier = english_pipeline()
    explainer = shap.Explainer(classifier)
    shap_values = explainer([text])
    values = np.array(shap_values.values)
    data = shap_values.data[0]

    # SHAP output shape differs across versions. Collapse class dimension if present.
    token_scores: List[float]
    if values.ndim == 3:
        pred = classifier(text)[0]
        class_idx = 1 if pred["label"] == "POSITIVE" else 0
        token_scores = values[0, :, class_idx].tolist()
    elif values.ndim == 2:
        token_scores = values[0].tolist()
    else:
        token_scores = values.reshape(-1).tolist()

    rows = [
        {"token": str(token), "contribution": float(score)}
        for token, score in zip(data, token_scores)
    ]
    rows = sorted(rows, key=lambda item: abs(item["contribution"]), reverse=True)
    return {
        "prediction": analyze_english_text(text).as_dict(),
        "method": "shap",
        "tokens": rows[:50],
    }
