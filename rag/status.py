"""Live monitoring status from Prometheus, added to every question."""
import requests

QUERIES = {
    "engine API probe (1 = up)": 'probe_success{job="engine-api"}',
    "engine ready replicas": 'kube_statefulset_status_replicas_ready{namespace="seyoawe"}',
    "engine restarts in the last hour":
        'sum(increase(kube_pod_container_status_restarts_total{namespace="seyoawe"}[1h]))',
}


class PrometheusStatus:
    def __init__(self, url, timeout=3):
        self.url = url.rstrip("/")
        self.timeout = timeout

    def _query(self, expr):
        response = requests.get(f"{self.url}/api/v1/query", params={"query": expr}, timeout=self.timeout)
        response.raise_for_status()
        return response.json()["data"]["result"]

    def snapshot(self):
        try:
            lines = []
            for label, expr in QUERIES.items():
                result = self._query(expr)
                value = result[0]["value"][1] if result else "no data"
                lines.append(f"- {label}: {value}")
            firing = self._query('ALERTS{alertstate="firing"}')
            names = sorted({r["metric"].get("alertname", "?") for r in firing})
            lines.append(f"- firing alerts: {', '.join(names) if names else 'none'}")
            return "\n".join(lines)
        except (requests.RequestException, KeyError, ValueError) as error:
            return f"Prometheus is not reachable ({error.__class__.__name__})"
