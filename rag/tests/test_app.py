import pytest

import app as rag_app


class StubAssistant:
    def __init__(self, fail=False):
        self.fail = fail
        self.questions = []

    def answer(self, question):
        self.questions.append(question)
        if self.fail:
            raise RuntimeError("model unavailable")
        return {"answer": "42", "sources": [{"source": "logs/logger.log", "ref": "lines 1-1",
                                             "kind": "log", "score": 0.9}]}

    def counts(self):
        return {"doc": 3, "log": 1}


@pytest.fixture
def stub():
    return StubAssistant()


@pytest.fixture
def client(stub):
    return rag_app.create_app(stub, warm_up=False).test_client()


def test_healthz(client):
    response = client.get("/healthz")
    assert response.status_code == 200
    assert response.get_json()["status"] == "ok"


def test_chat_page(client):
    response = client.get("/")
    assert response.status_code == 200
    assert b"troubleshooting assistant" in response.data


def test_ask_returns_the_answer(client, stub):
    response = client.post("/api/ask", json={"question": "  why?  "})
    assert response.status_code == 200
    assert response.get_json()["answer"] == "42"
    assert stub.questions == ["why?"]


@pytest.mark.parametrize("body", [None, {}, {"question": "   "}, {"question": "x" * 2001}])
def test_ask_rejects_bad_questions(client, body):
    response = client.post("/api/ask", json=body) if body is not None else client.post("/api/ask")
    assert response.status_code == 400


def test_model_failure_is_a_502():
    client = rag_app.create_app(StubAssistant(fail=True), warm_up=False).test_client()
    response = client.post("/api/ask", json={"question": "why?"})
    assert response.status_code == 502
    assert "error" in response.get_json()


def test_metrics(client):
    client.post("/api/ask", json={"question": "why?"})
    text = client.get("/metrics").get_data(as_text=True)
    assert 'rag_questions_total{result="ok"}' in text
    assert 'rag_index_chunks{kind="doc"} 3.0' in text
