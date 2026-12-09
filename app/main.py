"""A tiny web app whose job is to tell you exactly what is running."""

import os

from fastapi import FastAPI

from app import __version__

app = FastAPI(title="aws-build demo app", version=__version__)


@app.get("/")
def read_root() -> dict[str, str]:
    """Report which version is running and which git commit it was built from.

    The commit and environment come from environment variables, because the code
    itself can't know them: the build pipeline (Phase 7) will set GIT_SHA, and
    ECS will set APP_ENV to "staging" or "prod".
    """
    return {
        "message": "Hello from the pipeline!",
        "version": __version__,
        "commit": os.getenv("GIT_SHA", "unknown"),
        "environment": os.getenv("APP_ENV", "local"),
    }


@app.get("/health")
def health() -> dict[str, str]:
    """Health check. The load balancer calls this every few seconds; a 200 means "I'm alive"."""
    return {"status": "broken"}
