import os
import re
import sys

import pytest

# Make the "app" package importable when pytest is run from any directory.
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from app import create_app  # noqa: E402
from app.data import DataUnavailable  # noqa: E402
from app.demo import DemoRepository  # noqa: E402


class DownRepository:
    """Every call fails as if SQL Server were unreachable (or the views missing)."""

    def __init__(self, kind="connection"):
        self.kind = kind
        self.calls = []

    def __getattr__(self, name):
        def fail(*args, **kwargs):
            self.calls.append(name)
            raise DataUnavailable(f"simulated {self.kind} failure", self.kind)
        return fail


def make_app(repository):
    return create_app({"TESTING": True, "SECRET_KEY": "test-secret", "HK_DB_CONN": "Driver=x;Database=ConfigMgrHousekeeping"},
                      repository=repository)


@pytest.fixture
def repo():
    return DemoRepository()


@pytest.fixture
def app(repo):
    return make_app(repo)


@pytest.fixture
def client(app):
    return app.test_client()


def csrf_from(client, url):
    html = client.get(url).get_data(as_text=True)
    match = re.search(r'name="csrf_token" value="([^"]+)"', html)
    assert match, "page has no CSRF token"
    return match.group(1)
