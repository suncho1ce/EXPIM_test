import pytest
from fastapi.testclient import TestClient


@pytest.fixture()
def client(tmp_path, monkeypatch):
    """Приложение на отдельной базе с тестовыми данными из задания."""
    monkeypatch.setenv("EXPIM_DB", str(tmp_path / "test.db"))
    from app import main

    main._writes.clear()
    with TestClient(main.app) as c:
        yield c


def rub(value: float) -> int:
    """Рубли → копейки, чтобы сверять с эталоном в привычных цифрах."""
    return round(value * 100)
