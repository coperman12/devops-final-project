# logger

Writes a message to the engine log (`logs/logger.log`) and returns it.

| Argument | Required | Description |
|---|---|---|
| `message` | yes | Text to log; templates such as `{{ context.run_id }}` are rendered by the engine |
| `level` | no | `debug`, `info` (default), `warning` or `error` |

```yaml
- id: greet
  type: action
  action: logger.Logger.run
  input:
    message: "Hello, {{ context.user }}"
```

Output: `{"status": "ok", "data": {"message": ..., "level": ...}}`.
