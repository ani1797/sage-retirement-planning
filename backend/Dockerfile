# Backend (FastAPI, uv for the build only). Build context is ./backend.
FROM python:3.12-slim AS build
COPY --from=ghcr.io/astral-sh/uv:0.13.9 /uv /bin/uv
WORKDIR /app
ENV UV_COMPILE_BYTECODE=1 UV_LINK_MODE=copy UV_PYTHON_DOWNLOADS=never
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

FROM python:3.12-slim
WORKDIR /app
ENV PATH="/app/.venv/bin:$PATH" PYTHONUNBUFFERED=1 PORT=8172
RUN useradd --system --uid 10001 --no-create-home sage
COPY --from=build /app/.venv /app/.venv
COPY --chown=sage:sage . .
USER sage
EXPOSE 8172
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8172"]
