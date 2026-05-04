from typing import List
from pydantic import BaseModel, Field


class TextRequest(BaseModel):
    text: str = Field(..., min_length=1, max_length=20000)


class BatchTextRequest(BaseModel):
    texts: List[str] = Field(..., min_length=1, max_length=100)


class EmotionRequest(TextRequest):
    top_k: int = Field(5, ge=1, le=28)


class ExplainRequest(TextRequest):
    method: str = Field("occlusion", pattern="^(occlusion|shap)$")


class AzureSentimentRequest(TextRequest):
    language: str = Field("auto", min_length=2, max_length=8, description="BCP-47 language code such as 'en' or 'uk'. Use 'auto' to let Azure detect the language.")
    opinion_mining: bool = Field(False, description="Enable Azure opinion mining / aspect-based sentiment when supported.")


class CompareSentimentRequest(AzureSentimentRequest):
    local_model: str = Field("multilingual", pattern="^(multilingual|english)$", description="Local Hugging Face model used for comparison.")
