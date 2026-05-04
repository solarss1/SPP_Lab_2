# Linguistic Lab NLP API

Це cloud-ready NLP API для лабораторної роботи з sentiment analysis, emotion analysis, explainability та інтеграцією з Azure AI Language як альтернативним managed backend.

Збережено основний функціонал:

- багатомовний / український sentiment analysis через `cardiffnlp/twitter-xlm-roberta-base-sentiment`;
- англомовний sentiment analysis через `distilbert-base-uncased-finetuned-sst-2-english`;
- granular emotion analysis через `SamLowe/roberta-base-go_emotions`;
- XAI endpoint: швидкий word-occlusion explanation + опційний SHAP;
- HTML UI на `/` з confidence gauge, bar charts, donut chart для емоцій і token-contribution візуалізацією;
- Swagger/OpenAPI документація на `/docs`;
- інтеграція з Azure AI Language для managed sentiment analysis і порівняння з локальною моделлю;
- автоматизований деплой в Azure App Service через Docker + Azure Container Registry.

## Структура

```text
ling-api/
├── app/
│   ├── main.py           # FastAPI endpoints
│   ├── models.py         # локальна ML-логіка Hugging Face
│   ├── azure_language.py # інтеграція з Azure AI Language
│   ├── schemas.py        # Pydantic-схеми запитів
│   └── static/index.html # HTML dashboard UI
├── scripts/
│   ├── run-local.sh
│   ├── deploy-azure.sh
│   └── destroy-azure.sh
├── Dockerfile
├── docker-compose.yml
├── requirements.txt
└── README.md
```

## Локальний запуск без Docker

```bash
cd ling-api
./scripts/run-local.sh
```

Після запуску:

- UI dashboard: <http://localhost:8000/>
- Swagger: <http://localhost:8000/docs>
- health check: <http://localhost:8000/health>

## Локальний запуск через Docker

```bash
cd ling-api
docker compose up --build
```

Перший запит до кожної моделі може бути повільним, бо Hugging Face моделі завантажуються lazy-loading під час першого використання.

## API endpoints

### Health

```bash
curl http://localhost:8000/health
```

### Український / багатомовний sentiment

```bash
curl -X POST http://localhost:8000/api/sentiment/multilingual \
  -H 'Content-Type: application/json' \
  -d '{"text":"Дуже задоволений покупкою, телефон працює ідеально, камера супер."}'
```

### English sentiment

```bash
curl -X POST http://localhost:8000/api/sentiment/english \
  -H 'Content-Type: application/json' \
  -d '{"text":"The acting was brilliant, but the plot was predictable."}'
```


### Azure AI Language sentiment

Цей endpoint викликає готовий Azure AI Language Sentiment Analysis API. Перед запуском потрібно задати змінні середовища:

```bash
export AZURE_LANGUAGE_ENDPOINT="https://<your-language-resource>.cognitiveservices.azure.com"
export AZURE_LANGUAGE_KEY="<your-key>"
```

Виклик:

```bash
curl -X POST http://localhost:8000/api/sentiment/azure \
  -H 'Content-Type: application/json' \
  -d '{"text":"Сервіс повільний, але підтримка була корисною.","language":"uk","opinion_mining":true}'
```

### Local model vs Azure comparison

```bash
curl -X POST http://localhost:8000/api/sentiment/compare \
  -H 'Content-Type: application/json' \
  -d '{"text":"Сервіс повільний, але підтримка була корисною.","language":"uk","local_model":"multilingual"}'
```

Цей endpoint повертає два результати в одній відповіді: прогноз локальної Hugging Face моделі та прогноз Azure AI Language. Це зручно для лабораторного порівняння managed AI service і self-hosted ML inference.

### Batch multilingual sentiment

```bash
curl -X POST http://localhost:8000/api/sentiment/multilingual/batch \
  -H 'Content-Type: application/json' \
  -d '{"texts":["Мені дуже сподобалось.","Це було погано."]}'
```

### Emotion analysis

```bash
curl -X POST http://localhost:8000/api/emotions \
  -H 'Content-Type: application/json' \
  -d '{"text":"I finally got the promotion, but I am terrified of the responsibilities.","top_k":8}'
```

Відповідь містить:

- `emotions` — відсортований список top-k емоцій;
- `dominant_emotion` — найімовірніша емоція;
- `score` для кожної емоції, який UI використовує для bar chart і donut chart.

### XAI explanation

Швидкий production-friendly варіант:

```bash
curl -X POST http://localhost:8000/api/explain \
  -H 'Content-Type: application/json' \
  -d '{"text":"The acting was absolutely brilliant, but the plot was predictable and boring.","method":"occlusion"}'
```

SHAP варіант:

```bash
curl -X POST http://localhost:8000/api/explain \
  -H 'Content-Type: application/json' \
  -d '{"text":"The acting was absolutely brilliant, but the plot was predictable and boring.","method":"shap"}'
```

На Azure CPU SHAP може бути повільним, тому UI використовує `occlusion` за замовчуванням.

## UI visualization

HTML-сторінка `/` тепер показує:

1. **Sentiment confidence gauge** — прогноз, confidence і raw label.
2. **Emotion dashboard** — dominant emotion, confidence, bar chart для top-k емоцій і donut chart.
3. **XAI visualization** — слова, які підтримують прогноз, слова, які його послаблюють, і token cloud.
4. **Azure AI Language panel** — managed sentiment analysis і порівняння з локальною моделлю.
5. **Raw JSON blocks** — для перевірки відповіді API та подальшої інтеграції.

UI не потребує зовнішніх CDN або JS-бібліотек: графіки зроблено на vanilla HTML/CSS/Canvas, тому це стабільніше для деплою в Azure.

## Azure deployment

### Передумови

1. Встановлений Azure CLI.
2. Docker встановлений і запущений, якщо у твоїй Azure-підписці заблоковані ACR Tasks або якщо використовуєш `BUILD_MODE=local`.
3. Активна авторизація:

```bash
az login
```

4. Увімкнена підписка Azure:

```bash
az account show
```

### Автоматичний деплой

```bash
cd ling-api
./scripts/deploy-azure.sh
```

Скрипт зроблено у більш надійному стилі: `set -euo pipefail`, `DEBUG=1`, aliases `RG/RESOURCE_GROUP` і `REGION/LOCATION`, перевірка `az login`, реєстрація Azure providers з очікуванням, повторне використання вже створених ресурсів і зрозумілі фінальні команди для логів та cleanup.

За замовчуванням використовується `BUILD_MODE=auto`: скрипт спочатку пробує Azure-native build через ACR Tasks, але якщо бачить помилку `TasksOperationsNotAllowed`, автоматично переходить на локальну збірку Docker image і push в ACR.

Скрипт автоматично:

1. перевіряє Azure CLI і активний login;
2. реєструє `Microsoft.ContainerRegistry`, `Microsoft.Web`, `Microsoft.OperationalInsights`;
3. створює або перевикористовує Resource Group;
4. створює або перевикористовує Azure Container Registry;
5. збирає Docker image: спочатку пробує `az acr build`, а якщо ACR Tasks заборонені у підписці, автоматично переходить на локальний `docker build` + `docker push`;
6. створює або перевикористовує Linux App Service Plan;
7. створює або перевикористовує Azure Web App;
8. підключає Web App до container image;
9. виставляє `WEBSITES_PORT=8000`, `PORT=8000`, `MAX_LENGTH=512` і, якщо задано, `AZURE_LANGUAGE_ENDPOINT` / `AZURE_LANGUAGE_KEY`;
10. вмикає container logs;
11. перезапускає сервіс і виводить URL.

### Налаштування через змінні середовища

```bash
RG=ling-lab-rg \
REGION=westeurope \
ACR_NAME=myuniquelingacr \
APP_NAME=my-unique-ling-api \
PLAN_NAME=ling-lab-plan \
SKU=B2 \
IMAGE_TAG=v1 \
./scripts/deploy-azure.sh
```

Також підтримуються старі назви змінних `RESOURCE_GROUP` і `LOCATION`.

Корисні варіанти:

```bash
# Детальний trace Bash-команд
DEBUG=1 ./scripts/deploy-azure.sh

# Redeploy з новим тегом image
IMAGE_TAG=v2 ./scripts/deploy-azure.sh

# Примусово збирати локально, якщо ACR Tasks заблоковані
BUILD_MODE=local IMAGE_TAG=v2 ./scripts/deploy-azure.sh

# Примусово використовувати тільки ACR Tasks без fallback
BUILD_MODE=acr IMAGE_TAG=v2 ./scripts/deploy-azure.sh

# На Apple Silicon / ARM можна залишити linux/amd64, це default
PLATFORM=linux/amd64 BUILD_MODE=local ./scripts/deploy-azure.sh

# Збільшити час cold start для контейнера можна в самому скрипті через appsettings,
# за замовчуванням виставлено WEBSITES_CONTAINER_START_TIME_LIMIT=1800.

# Увімкнути інтеграцію Azure AI Language під час деплою
AZURE_LANGUAGE_ENDPOINT="https://<your-language-resource>.cognitiveservices.azure.com" \
AZURE_LANGUAGE_KEY="<your-key>" \
IMAGE_TAG=v7 \
./scripts/deploy-azure.sh
```

Рекомендація: для моделей Transformers краще починати з `B2` або вище. На слабших SKU перший cold start може бути довгим.

### Логи Azure

```bash
az webapp log tail --name <APP_NAME> --resource-group <RESOURCE_GROUP>
```

### Видалення Azure-ресурсів

```bash
CONFIRM_DELETE=1 ./scripts/destroy-azure.sh
```

Або вручну:

```bash
az group delete --name ling-lab-rg --yes --no-wait
```

## Notes

- Моделі завантажуються lazy-loading, тому старт контейнера не блокується завантаженням усіх моделей одразу.
- Для довгих текстів використовується `truncation=True` і `MAX_LENGTH=512`.
- SHAP-пояснення в API повертається як компактний JSON зі словами/токенами та внесками, а UI малює власну візуалізацію.
- IMDb evaluation повністю прибрано з backend, UI, README і Python-залежностей.

## Azure Container Apps deployment

If App Service Basic/Standard quota is unavailable, deploy the same Docker image to Azure Container Apps instead:

```bash
RG=ling-lab-rg \
REGION=northeurope \
DEPLOY_TARGET=containerapps \
CPU=1 \
MEMORY=2Gi \
MIN_REPLICAS=0 \
MAX_REPLICAS=1 \
IMAGE_TAG=v3 \
BUILD_MODE=local \
./scripts/deploy-azure.sh
```

This path does **not** create an App Service Plan and therefore avoids App Service `Basic VMs: 0` quota errors. It creates or reuses:

- Azure Container Registry;
- Log Analytics Workspace;
- Azure Container Apps Environment;
- Azure Container App with external HTTP ingress on port `8000`.

Useful variables:

```bash
DEPLOY_TARGET=appservice      # default legacy mode
DEPLOY_TARGET=containerapps   # deploy to Azure Container Apps
CPU=1
MEMORY=2Gi
MIN_REPLICAS=0
MAX_REPLICAS=1
CONTAINERAPP_ENV=ling-lab-env
LOG_WORKSPACE=ling-lab-logs
```

Logs:

```bash
az containerapp logs show --name ling-lab-api-<suffix> --resource-group ling-lab-rg --follow
```

## Azure AI Language integration

The project supports two sentiment providers:

- `local_huggingface` — self-hosted model inside the container;
- `azure_ai_language` — managed Azure AI Language Sentiment Analysis API.

Required environment variables:

```bash
AZURE_LANGUAGE_ENDPOINT="https://<your-language-resource>.cognitiveservices.azure.com"
AZURE_LANGUAGE_KEY="<your-key>"
AZURE_LANGUAGE_API_VERSION="2023-04-01"
```

When these variables are missing, the local Hugging Face endpoints continue to work, while `/api/sentiment/azure` and `/api/sentiment/compare` return a clear configuration error.

For Azure Container Apps deployment:

```bash
RG=ling-lab-rg \
REGION=northeurope \
DEPLOY_TARGET=containerapps \
CPU=1 \
MEMORY=2Gi \
MIN_REPLICAS=0 \
MAX_REPLICAS=1 \
BUILD_MODE=local \
IMAGE_TAG=v7 \
AZURE_LANGUAGE_ENDPOINT="https://<your-language-resource>.cognitiveservices.azure.com" \
AZURE_LANGUAGE_KEY="<your-key>" \
./scripts/deploy-azure.sh
```
