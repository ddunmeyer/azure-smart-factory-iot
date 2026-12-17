"""Reads connection settings from environment variables or a local .env file."""
import os
import sys

try:
    from dotenv import load_dotenv
    load_dotenv()
except ImportError:  # python-dotenv is optional
    pass


def require(name: str) -> str:
    value = os.getenv(name)
    if not value or "<" in value:
        sys.exit(f"Missing setting {name}. Copy .env.example to .env and fill it in.")
    return value
