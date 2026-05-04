from __future__ import annotations

import os
from typing import Any, Dict

from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

from .models import (
    MULTILINGUAL_MODEL,
    ENGLISH_MODEL,
    EMOTION_MODEL,
    analyze_multilingual_text,
    analyze_english_text,
    analyze_emotions,
    explain_by_word_occlusion,
    explain_with_shap,
    get_device_id,
)
from .azure_language import analyze_azure_sentiment, get_azure_language_config
from .schemas import (
    AzureSentimentRequest,
    BatchTextRequest,
    CompareSentimentRequest,
    EmotionRequest,
    ExplainRequest,
    TextRequest,
)

app = FastAPI(
    title="Linguistic Lab NLP API",
    description="Cloud-ready NLP API for sentiment analysis, emotion analysis, and lightweight explainability.",
    version="1.3.0",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=os.getenv("CORS_ALLOW_ORIGINS", "*").split(","),
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

static_dir = os.path.join(os.path.dirname(__file__), "static")
app.mount("/static", StaticFiles(directory=static_dir), name="static")


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(os.path.join(static_dir, "index.html"))


@app.get("/health")
def health() -> Dict[str, Any]:
    return {
        "status": "ok",
        "device": "cuda" if get_device_id() == 0 else "cpu",
        "models": {
            "multilingual": MULTILINGUAL_MODEL,
            "english": ENGLISH_MODEL,
            "emotions": EMOTION_MODEL,
        },
        "azure_ai_language": get_azure_language_config().as_dict(),
    }


@app.post("/api/sentiment/multilingual")
def sentiment_multilingual(req: TextRequest) -> Dict[str, Any]:
    return {"text": req.text, "prediction": analyze_multilingual_text(req.text).as_dict()}


@app.post("/api/sentiment/english")
def sentiment_english(req: TextRequest) -> Dict[str, Any]:
    return {"text": req.text, "prediction": analyze_english_text(req.text).as_dict()}


@app.post("/api/sentiment/azure")
def sentiment_azure(req: AzureSentimentRequest) -> Dict[str, Any]:
    try:
        result = analyze_azure_sentiment(
            text=req.text,
            language=req.language,
            opinion_mining=req.opinion_mining,
        )
        return {"text": req.text, **result}
    except Exception as exc:
        raise HTTPException(status_code=503, detail=str(exc)) from exc


@app.post("/api/sentiment/compare")
def sentiment_compare(req: CompareSentimentRequest) -> Dict[str, Any]:
    local_prediction = (
        analyze_english_text(req.text)
        if req.local_model == "english"
        else analyze_multilingual_text(req.text)
    )
    try:
        azure_result = analyze_azure_sentiment(
            text=req.text,
            language=req.language,
            opinion_mining=req.opinion_mining,
        )
    except Exception as exc:
        raise HTTPException(status_code=503, detail=str(exc)) from exc

    return {
        "text": req.text,
        "local_model": req.local_model,
        "local": {
            "provider": "local_huggingface",
            "prediction": local_prediction.as_dict(),
        },
        "azure": azure_result,
    }


@app.post("/api/sentiment/multilingual/batch")
def sentiment_multilingual_batch(req: BatchTextRequest) -> Dict[str, Any]:
    return {
        "results": [
            {"text": text, "prediction": analyze_multilingual_text(text).as_dict()}
            for text in req.texts
        ]
    }


@app.post("/api/emotions")
def emotions(req: EmotionRequest) -> Dict[str, Any]:
    emotions_result = analyze_emotions(req.text, req.top_k)
    return {
        "text": req.text,
        "top_k": req.top_k,
        "emotions": emotions_result,
        "dominant_emotion": emotions_result[0] if emotions_result else None,
    }


@app.post("/api/explain")
def explain(req: ExplainRequest) -> Dict[str, Any]:
    try:
        if req.method == "shap":
            return explain_with_shap(req.text)
        return explain_by_word_occlusion(req.text)
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"Explanation failed: {exc}") from exc
